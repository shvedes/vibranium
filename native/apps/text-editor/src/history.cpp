#include "history.h"

#include <QJsonDocument>
#include <QJsonObject>
#include <QLatin1String>

#include <algorithm>
#include <cmath>
#include <limits>

namespace history {

namespace {

bool nonNegativeInt(const QJsonValue &value, int *out)
{
    if (!value.isDouble())
        return false;
    const double number = value.toDouble();
    if (!std::isfinite(number) || number < 0 || number > double(std::numeric_limits<int>::max())
        || std::floor(number) != number)
        return false;
    *out = int(number);
    return true;
}

QByteArray compactJson(const QJsonValue &value)
{
    return QJsonDocument(QJsonArray{value}).toJson(QJsonDocument::Compact);
}

int jsonBytes(const QJsonValue &value)
{
    // The old module measured JSON.stringify(record); the array wrapper
    // here adds a constant two bytes, identical for every record, so the
    // budgets compare the same relative sizes.
    return int(compactJson(value).size()) - 2;
}

} // namespace

int cost(const Transaction &transaction)
{
    int size = 32;
    for (const Edit &edit : transaction.edits)
        size += 24 + edit.removed.size() + edit.inserted.size();
    return size;
}

QVector<Transaction> trim(const QVector<Transaction> &stack, int limit, int budget)
{
    int start = int(stack.size());
    int remaining = budget;
    while (start > 0 && int(stack.size()) - start < limit) {
        remaining -= cost(stack.at(start - 1));
        if (remaining < 0)
            break;
        --start;
    }
    return stack.sliced(start);
}

void appendMerge(Transaction *transaction, const Edit &edit, int cursorAfter)
{
    QVector<Edit> &edits = transaction->edits;
    const int offset = edit.offset;
    const QString &removed = edit.removed;
    const QString &inserted = edit.inserted;
    if (!edits.isEmpty()) {
        Edit &last = edits.last();
        if (offset == last.offset && removed == last.inserted) {
            if (inserted == last.removed)
                edits.removeLast();
            else
                last.inserted = inserted;
        } else if (last.removed.isEmpty() && inserted.isEmpty() && !removed.isEmpty()
                   && offset >= last.offset
                   && offset + removed.size() == last.offset + last.inserted.size()
                   && last.inserted.endsWith(removed)) {
            last.inserted = last.inserted.sliced(0, last.inserted.size() - removed.size());
        } else if (last.removed.isEmpty() && removed.isEmpty()
                   && offset == last.offset + last.inserted.size()) {
            last.inserted += inserted;
        } else if (last.inserted.isEmpty() && inserted.isEmpty()
                   && offset + removed.size() == last.offset) {
            last = {offset, removed + last.removed, QString()};
        } else if (last.inserted.isEmpty() && inserted.isEmpty() && offset == last.offset) {
            last = {offset, last.removed + removed, QString()};
        } else {
            edits.append(edit);
        }
    } else {
        edits.append(edit);
    }
    transaction->cursorAfter = cursorAfter;
}

bool validStack(const QVector<Transaction> &stack)
{
    for (const Transaction &row : stack) {
        if (row.cursorBefore < 0 || row.cursorAfter < 0 || row.edits.isEmpty())
            return false;
        for (const Edit &edit : row.edits) {
            if (edit.offset < 0 || edit.removed == edit.inserted)
                return false;
        }
    }
    return true;
}

QJsonArray transactionJson(const Transaction &transaction)
{
    QJsonArray edits;
    for (const Edit &edit : transaction.edits)
        edits.append(QJsonArray{edit.offset, edit.removed, edit.inserted});
    return QJsonArray{transaction.cursorBefore, transaction.cursorAfter, edits};
}

std::optional<Transaction> transactionFromJson(const QJsonValue &value)
{
    if (!value.isArray() || value.toArray().size() != 3)
        return std::nullopt;
    const QJsonArray row = value.toArray();
    Transaction transaction;
    if (!nonNegativeInt(row.at(0), &transaction.cursorBefore)
        || !nonNegativeInt(row.at(1), &transaction.cursorAfter) || !row.at(2).isArray())
        return std::nullopt;
    for (const QJsonValue &item : row.at(2).toArray()) {
        if (!item.isArray() || item.toArray().size() != 3)
            return std::nullopt;
        const QJsonArray edit = item.toArray();
        Edit parsed;
        if (!nonNegativeInt(edit.at(0), &parsed.offset) || !edit.at(1).isString()
            || !edit.at(2).isString())
            return std::nullopt;
        parsed.removed = edit.at(1).toString();
        parsed.inserted = edit.at(2).toString();
        transaction.edits.append(parsed);
    }
    if (!validStack({transaction}))
        return std::nullopt;
    return transaction;
}

static std::optional<QVector<Transaction>> stackFromJson(const QJsonValue &value)
{
    if (!value.isArray())
        return std::nullopt;
    QVector<Transaction> stack;
    for (const QJsonValue &item : value.toArray()) {
        const auto transaction = transactionFromJson(item);
        if (!transaction)
            return std::nullopt;
        stack.append(*transaction);
    }
    return stack;
}

QJsonArray entryJson(const JournalEntry &entry)
{
    QJsonArray undo;
    for (const Transaction &tx : entry.undo)
        undo.append(transactionJson(tx));
    QJsonArray redo;
    for (const Transaction &tx : entry.redo)
        redo.append(transactionJson(tx));
    return QJsonArray{entry.path, entry.fingerprint, undo, redo};
}

std::optional<JournalEntry> checkpoint(const QString &path, const QString &fingerprint,
                                       const QVector<Transaction> &undo,
                                       const QVector<Transaction> &redo)
{
    JournalEntry entry;
    entry.path = path;
    entry.fingerprint = fingerprint;
    int remaining = FileLimit - jsonBytes(entryJson(entry));
    int offsets[2] = {int(undo.size()) - 1, int(redo.size()) - 1};
    const QVector<Transaction> *stacks[2] = {&undo, &redo};
    QVector<Transaction> *into[2] = {&entry.undo, &entry.redo};
    while (offsets[0] >= 0 || offsets[1] >= 0) {
        for (int side = 0; side < 2; ++side) {
            const int index = offsets[side];
            if (index < 0)
                continue;
            const Transaction &record = stacks[side]->at(index);
            const int bytes = jsonBytes(transactionJson(record)) + 1;
            if (bytes > remaining) {
                offsets[side] = -1;
            } else {
                into[side]->append(record);
                remaining -= bytes;
                --offsets[side];
            }
        }
    }
    if (entry.undo.isEmpty() && entry.redo.isEmpty())
        return std::nullopt;
    std::reverse(entry.undo.begin(), entry.undo.end());
    std::reverse(entry.redo.begin(), entry.redo.end());
    return entry;
}

QString serialize(const QVector<JournalEntry> &entries)
{
    return serialize(entries, {});
}

QString serialize(const QVector<JournalEntry> &entries,
                  const QHash<QString, PositionRecord> &positions)
{
    QStringList rows;
    int bytes = 32;
    for (const JournalEntry &entry : entries) {
        const QByteArray row = compactJson(entryJson(entry));
        const int size = int(row.size()) - 2 + 1;
        if (bytes + size > DiskLimit)
            break;
        // compactJson wraps in an array; strip the brackets to recover the
        // record's own JSON text.
        rows.append(QString::fromUtf8(row.sliced(1, row.size() - 2)));
        bytes += size;
    }
    QStringList positionRows;
    QStringList paths = positions.keys();
    std::sort(paths.begin(), paths.end());
    for (const QString &path : paths) {
        const PositionRecord &record = positions.value(path);
        const QByteArray row = compactJson(QJsonArray{path, record.fingerprint, record.line});
        positionRows.append(QString::fromUtf8(row.sliced(1, row.size() - 2)));
    }
    return QStringLiteral("{\"version\":1,\"files\":[%1],\"positions\":[%2]}")
        .arg(rows.join(QLatin1Char(',')), positionRows.join(QLatin1Char(',')));
}

ParsedJournal parse(const QString &text)
{
    ParsedJournal out;
    if (text.isEmpty())
        return out;
    const QJsonDocument doc = QJsonDocument::fromJson(text.toUtf8());
    if (!doc.isObject())
        return out;
    const QJsonObject root = doc.object();
    if (root.value(QStringLiteral("version")).toInt(-1) != Version
        || !root.value(QStringLiteral("files")).isArray())
        return out;
    for (const QJsonValue &item : root.value(QStringLiteral("files")).toArray()) {
        if (!item.isArray() || item.toArray().size() != 4)
            continue;
        const QJsonArray row = item.toArray();
        if (!row.at(0).isString() || !row.at(1).isString())
            continue;
        const auto undo = stackFromJson(row.at(2));
        const auto redo = stackFromJson(row.at(3));
        if (!undo || !redo)
            continue;
        out.entries.append(JournalEntry{row.at(0).toString(), row.at(1).toString(), *undo, *redo});
    }
    const QJsonValue positions = root.value(QStringLiteral("positions"));
    if (positions.isArray()) {
        for (const QJsonValue &item : positions.toArray()) {
            if (!item.isArray() || item.toArray().size() != 3)
                continue;
            const QJsonArray row = item.toArray();
            int line = 0;
            if (!row.at(0).isString() || !row.at(1).isString() || !nonNegativeInt(row.at(2), &line)
                || line < 1)
                continue;
            out.positions.insert(row.at(0).toString(),
                                 PositionRecord{row.at(1).toString(), line});
        }
    }
    return out;
}

std::optional<Plan> replay(const Transaction &transaction, bool redo, int length,
                           const std::function<QString(int, int)> &read)
{
    QVector<Edit> edits = transaction.edits;
    if (!redo)
        std::reverse(edits.begin(), edits.end());
    const auto oldText = [&redo](const Edit &edit) { return redo ? edit.removed : edit.inserted; };
    const auto newText = [&redo](const Edit &edit) { return redo ? edit.inserted : edit.removed; };

    int low = length;
    int high = 0;
    int shrink = 0;
    for (const Edit &edit : edits) {
        low = std::min(low, edit.offset);
        high = std::max(high, edit.offset + int(oldText(edit).size()));
        shrink += std::max(0, int(oldText(edit).size()) - int(newText(edit).size()));
    }

    if (edits.size() == 1) {
        const Edit &edit = edits.first();
        const int end = edit.offset + oldText(edit).size();
        if (end <= length && read(edit.offset, end) == oldText(edit))
            return Plan{edit.offset, end, newText(edit)};
        return std::nullopt;
    }

    // Descending disjoint edits (Replace All): assemble the replacement for
    // the covered span in one pass.
    bool descending = true;
    for (int i = 1; i < transaction.edits.size(); ++i) {
        const Edit &edit = transaction.edits.at(i);
        const Edit &prev = transaction.edits.at(i - 1);
        if (edit.offset + edit.removed.size() > prev.offset)
            descending = false;
    }
    if (descending) {
        QVector<Edit> ascending = transaction.edits;
        std::reverse(ascending.begin(), ascending.end());
        QStringList parts;
        int shift = 0;
        int cursor = ascending.first().offset + (redo ? 0 : 0);
        const int start = ascending.first().offset;
        cursor = start;
        for (const Edit &edit : ascending) {
            const int at = edit.offset + (redo ? 0 : shift);
            const int end = at + oldText(edit).size();
            if (at < cursor || end > length || read(at, end) != oldText(edit))
                return std::nullopt;
            parts.append(read(cursor, at));
            parts.append(newText(edit));
            cursor = end;
            shift += edit.inserted.size() - edit.removed.size();
        }
        return Plan{start, cursor, parts.join(QString())};
    }

    high = std::min(length, high + shrink);
    if (low > high)
        return std::nullopt;
    QString text = read(low, high);
    for (const Edit &edit : edits) {
        const int at = edit.offset - low;
        const int end = at + oldText(edit).size();
        if (at < 0 || at > text.size() || end > text.size() || text.sliced(at, end - at) != oldText(edit))
            return std::nullopt;
        text = text.sliced(0, at) + newText(edit) + text.sliced(end);
    }
    return Plan{low, high, text};
}

} // namespace history
