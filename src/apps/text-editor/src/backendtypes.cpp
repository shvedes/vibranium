#include "backendtypes.h"

#include <QJsonArray>
#include <QJsonValue>
#include <QMetaType>

#include <cmath>
#include <limits>

namespace {

DocumentCommand commandFromString(const QString &command)
{
    if (command == QLatin1String("ping")) return DocumentCommand::Ping;
    if (command == QLatin1String("shutdown")) return DocumentCommand::Shutdown;
    if (command == QLatin1String("setHistoryPath")) return DocumentCommand::SetHistoryPath;
    if (command == QLatin1String("setUndoLimit")) return DocumentCommand::SetUndoLimit;
    if (command == QLatin1String("setAutoSave")) return DocumentCommand::SetAutoSave;
    if (command == QLatin1String("createDoc")) return DocumentCommand::CreateDoc;
    if (command == QLatin1String("open")) return DocumentCommand::Open;
    if (command == QLatin1String("blobBegin")) return DocumentCommand::BlobBegin;
    if (command == QLatin1String("blobChunk")) return DocumentCommand::BlobChunk;
    if (command == QLatin1String("blobEnd")) return DocumentCommand::BlobEnd;
    if (command == QLatin1String("edit")) return DocumentCommand::Edit;
    if (command == QLatin1String("vimKey")) return DocumentCommand::VimKey;
    if (command == QLatin1String("vimPaste")) return DocumentCommand::VimPaste;
    if (command == QLatin1String("vimGet")) return DocumentCommand::VimGet;
    if (command == QLatin1String("vimSetEnabled")) return DocumentCommand::VimSetEnabled;
    if (command == QLatin1String("undo")) return DocumentCommand::Undo;
    if (command == QLatin1String("redo")) return DocumentCommand::Redo;
    if (command == QLatin1String("replaceAll")) return DocumentCommand::ReplaceAll;
    if (command == QLatin1String("analyse")) return DocumentCommand::Analyse;
    if (command == QLatin1String("stats")) return DocumentCommand::Stats;
    if (command == QLatin1String("findAll")) return DocumentCommand::FindAll;
    if (command == QLatin1String("getRange")) return DocumentCommand::GetRange;
    if (command == QLatin1String("save")) return DocumentCommand::Save;
    if (command == QLatin1String("flushHistory")) return DocumentCommand::FlushHistory;
    if (command == QLatin1String("conflictResolve")) return DocumentCommand::ConflictResolve;
    if (command == QLatin1String("setPosition")) return DocumentCommand::SetPosition;
    if (command == QLatin1String("drop")) return DocumentCommand::Drop;
    return DocumentCommand::Unknown;
}

IntValue intFromNumber(const QJsonValue &value, bool present)
{
    IntValue field;
    field.present = present;
    if (!value.isDouble())
        return field;
    const double number = value.toDouble();
    if (!std::isfinite(number) || number < 0 || number > double(std::numeric_limits<int>::max())
        || std::floor(number) < number)
        return field;
    field.valid = true;
    field.value = int(number);
    return field;
}

Int64Value qintFromNumber(const QJsonValue &value, bool present)
{
    Int64Value field;
    field.present = present;
    if (!value.isDouble())
        return field;
    const double number = value.toDouble();
    if (!std::isfinite(number) || number < 0 || number > 9007199254740991.0
        || std::floor(number) < number)
        return field;
    field.valid = true;
    field.value = qint64(number);
    return field;
}

StringValue stringFromValue(const QJsonValue &value, bool present)
{
    StringValue field;
    field.present = present;
    if (value.isString()) {
        field.valid = true;
        field.value = value.toString();
    }
    return field;
}

BoolValue boolFromValue(const QJsonValue &value, bool present)
{
    BoolValue field;
    field.present = present;
    if (value.isBool()) {
        field.valid = true;
        field.value = value.toBool();
    }
    return field;
}

IntValue intFromVariantValue(const QVariant &value, bool present)
{
    IntValue field;
    field.present = present;
    bool numeric = false;
    switch (value.typeId()) {
    case QMetaType::Int:
    case QMetaType::UInt:
    case QMetaType::LongLong:
    case QMetaType::ULongLong:
    case QMetaType::Double:
    case QMetaType::Float:
        numeric = true;
        break;
    default:
        break;
    }
    if (!numeric)
        return field;
    const double number = value.toDouble();
    if (!std::isfinite(number) || number < 0 || number > double(std::numeric_limits<int>::max())
        || std::floor(number) < number)
        return field;
    field.valid = true;
    field.value = int(number);
    return field;
}

Int64Value qintFromVariantValue(const QVariant &value, bool present)
{
    Int64Value field;
    field.present = present;
    bool numeric = false;
    switch (value.typeId()) {
    case QMetaType::Int:
    case QMetaType::UInt:
    case QMetaType::LongLong:
    case QMetaType::ULongLong:
    case QMetaType::Double:
    case QMetaType::Float:
        numeric = true;
        break;
    default:
        break;
    }
    if (!numeric)
        return field;
    const double number = value.toDouble();
    if (!std::isfinite(number) || number < 0 || number > 9007199254740991.0
        || std::floor(number) < number)
        return field;
    field.valid = true;
    field.value = qint64(number);
    return field;
}

StringValue stringFromVariantValue(const QVariant &value, bool present)
{
    StringValue field;
    field.present = present;
    if (value.typeId() == QMetaType::QString) {
        field.valid = true;
        field.value = value.toString();
    }
    return field;
}

BoolValue boolFromVariantValue(const QVariant &value, bool present)
{
    BoolValue field;
    field.present = present;
    if (value.typeId() == QMetaType::Bool) {
        field.valid = true;
        field.value = value.toBool();
    }
    return field;
}

void putMeta(QJsonObject &out, const DocumentMeta &meta)
{
    out.insert(QStringLiteral("seq"), double(meta.seq));
    out.insert(QStringLiteral("dirty"), meta.dirty);
    out.insert(QStringLiteral("canUndo"), meta.canUndo);
    out.insert(QStringLiteral("canRedo"), meta.canRedo);
    out.insert(QStringLiteral("undoDepth"), meta.undoDepth);
    out.insert(QStringLiteral("redoDepth"), meta.redoDepth);
    out.insert(QStringLiteral("length"), meta.length);
    out.insert(QStringLiteral("lines"), meta.lines);
    out.insert(QStringLiteral("bytes"), double(meta.bytes));
    out.insert(QStringLiteral("conflict"), meta.conflict);
    out.insert(QStringLiteral("externalDiverged"), meta.externalDiverged);
    out.insert(QStringLiteral("encoding"), meta.encoding);
    out.insert(QStringLiteral("bom"), meta.bom);
    out.insert(QStringLiteral("newline"), meta.newline);
    out.insert(QStringLiteral("formatValid"), meta.formatValid);
    out.insert(QStringLiteral("mixedNewlines"), meta.mixedNewlines);
}

void putStats(QJsonObject &out, const DocumentStats &stats)
{
    out.insert(QStringLiteral("lines"), double(stats.lines));
    out.insert(QStringLiteral("words"), double(stats.words));
    out.insert(QStringLiteral("bytes"), double(stats.bytes));
    out.insert(QStringLiteral("longestLine"), stats.longestLine);
    out.insert(QStringLiteral("columns"), stats.columns);
    out.insert(QStringLiteral("tabs"), stats.tabs);
}

QJsonObject vimObject(const VimProjection &vim)
{
    QJsonObject out;
    out.insert(QStringLiteral("mode"), vim.mode);
    out.insert(QStringLiteral("cursor"), vim.cursor);
    out.insert(QStringLiteral("anchor"), vim.anchor);
    out.insert(QStringLiteral("count"), vim.count);
    out.insert(QStringLiteral("operator"), vim.op);
    out.insert(QStringLiteral("opCount"), vim.opCount);
    out.insert(QStringLiteral("pending"), vim.pending);
    out.insert(QStringLiteral("pendingArg"), vim.pendingArg);
    out.insert(QStringLiteral("desiredColumn"), vim.desiredColumn);
    out.insert(QStringLiteral("registerName"), vim.registerName);
    out.insert(QStringLiteral("register"), vim.registerText);
    out.insert(QStringLiteral("registerLinewise"), vim.registerLinewise);
    out.insert(QStringLiteral("command"), vim.command);
    out.insert(QStringLiteral("commandCursor"), vim.commandCursor);
    out.insert(QStringLiteral("commandPrefix"), vim.commandPrefix);
    out.insert(QStringLiteral("lastSearch"), vim.lastSearch);
    out.insert(QStringLiteral("lastSearchDirection"), vim.lastSearchDirection);
    out.insert(QStringLiteral("highlightSearch"), vim.highlightSearch);
    out.insert(QStringLiteral("replace"), vim.replace);
    out.insert(QStringLiteral("yankSerial"), vim.yankSerial);
    out.insert(QStringLiteral("message"), vim.message);
    return out;
}

QJsonArray changesArray(const QVector<EditChange> &changes)
{
    QJsonArray out;
    for (const EditChange &change : changes)
        out.append(QJsonArray{change.offset, change.removedLength, change.inserted});
    return out;
}

} // namespace

DocumentRequest documentRequestFromJson(const QJsonObject &request)
{
    DocumentRequest r;
    r.rawCommand = request.value(QStringLiteral("cmd")).toString();
    r.command = commandFromString(r.rawCommand);

    r.doc = request.value(QStringLiteral("doc")).toString();
    r.path = request.value(QStringLiteral("path")).toString();
    r.kind = request.value(QStringLiteral("kind")).toString();
    r.key = request.value(QStringLiteral("key")).toString();
    r.query = request.value(QStringLiteral("query")).toString();
    r.replacement = request.value(QStringLiteral("replacement")).toString();
    r.action = request.value(QStringLiteral("action")).toString();
    r.format = request.value(QStringLiteral("format")).toString();
    r.encoding = request.value(QStringLiteral("encoding")).toString();
    r.newline = request.value(QStringLiteral("newline")).toString();

    r.text = stringFromValue(request.value(QStringLiteral("text")), request.contains(QStringLiteral("text")));
    r.removed = stringFromValue(request.value(QStringLiteral("removed")), request.contains(QStringLiteral("removed")));
    r.enabled = boolFromValue(request.value(QStringLiteral("enabled")), request.contains(QStringLiteral("enabled")));

    r.limit = intFromNumber(request.value(QStringLiteral("limit")), request.contains(QStringLiteral("limit")));
    r.intervalMs = intFromNumber(request.value(QStringLiteral("intervalMs")), request.contains(QStringLiteral("intervalMs")));
    r.length = intFromNumber(request.value(QStringLiteral("length")), request.contains(QStringLiteral("length")));
    r.start = intFromNumber(request.value(QStringLiteral("start")), request.contains(QStringLiteral("start")));
    r.end = intFromNumber(request.value(QStringLiteral("end")), request.contains(QStringLiteral("end")));
    r.cursorBefore = intFromNumber(request.value(QStringLiteral("cursorBefore")), request.contains(QStringLiteral("cursorBefore")));
    r.cursorAfter = intFromNumber(request.value(QStringLiteral("cursorAfter")), request.contains(QStringLiteral("cursorAfter")));
    r.cursor = intFromNumber(request.value(QStringLiteral("cursor")), request.contains(QStringLiteral("cursor")));
    r.viewTopLine = intFromNumber(request.value(QStringLiteral("viewTopLine")), request.contains(QStringLiteral("viewTopLine")));
    r.viewBottomLine = intFromNumber(request.value(QStringLiteral("viewBottomLine")), request.contains(QStringLiteral("viewBottomLine")));
    r.count = intFromNumber(request.value(QStringLiteral("count")), request.contains(QStringLiteral("count")));
    r.line = intFromNumber(request.value(QStringLiteral("line")), request.contains(QStringLiteral("line")));
    r.baseSeq = qintFromNumber(request.value(QStringLiteral("baseSeq")), request.contains(QStringLiteral("baseSeq")));

    r.bom = request.value(QStringLiteral("bom")).toBool(false);
    r.clean = request.value(QStringLiteral("clean")).toBool(false);
    r.standalone = request.value(QStringLiteral("standalone")).toBool(false);
    r.matchCase = request.value(QStringLiteral("matchCase")).toBool(false);
    r.wantStats = request.value(QStringLiteral("stats")).toBool(false);
    r.wantCount = request.value(QStringLiteral("count")).toBool(false);
    r.wantDiff = request.value(QStringLiteral("diff")).toBool(false);
    r.force = request.value(QStringLiteral("force")).toBool(false);
    const QJsonValue revision = request.value(QStringLiteral("revision"));
    if (revision.isDouble())
        r.revision = revision.toInt(0);
    else if (revision.isString())
        r.revision = revision.toString().toInt();
    return r;
}

DocumentRequest documentRequestFromVariant(const QString &command, const QVariantMap &args)
{
    DocumentRequest r;
    r.rawCommand = command;
    r.command = commandFromString(command);

    const auto stringField = [&args](const char *key) {
        const auto it = args.constFind(QLatin1String(key));
        if (it == args.constEnd() || it.value().typeId() != QMetaType::QString)
            return QString();
        return it.value().toString();
    };
    const auto boolField = [&args](const char *key) {
        const auto it = args.constFind(QLatin1String(key));
        if (it == args.constEnd() || it.value().typeId() != QMetaType::Bool)
            return false;
        return it.value().toBool();
    };

    r.doc = stringField("doc");
    r.path = stringField("path");
    r.kind = stringField("kind");
    r.key = stringField("key");
    r.query = stringField("query");
    r.replacement = stringField("replacement");
    r.action = stringField("action");
    r.format = stringField("format");
    r.encoding = stringField("encoding");
    r.newline = stringField("newline");

    auto textIt = args.constFind(QStringLiteral("text"));
    r.text = stringFromVariantValue(textIt == args.constEnd() ? QVariant() : textIt.value(), textIt != args.constEnd());
    auto removedIt = args.constFind(QStringLiteral("removed"));
    r.removed = stringFromVariantValue(removedIt == args.constEnd() ? QVariant() : removedIt.value(), removedIt != args.constEnd());
    auto enabledIt = args.constFind(QStringLiteral("enabled"));
    r.enabled = boolFromVariantValue(enabledIt == args.constEnd() ? QVariant() : enabledIt.value(), enabledIt != args.constEnd());

    const auto intField = [&args](const char *key) {
        const auto it = args.constFind(QLatin1String(key));
        return intFromVariantValue(it == args.constEnd() ? QVariant() : it.value(), it != args.constEnd());
    };
    const auto qintField = [&args](const char *key) {
        const auto it = args.constFind(QLatin1String(key));
        return qintFromVariantValue(it == args.constEnd() ? QVariant() : it.value(), it != args.constEnd());
    };

    r.limit = intField("limit");
    r.intervalMs = intField("intervalMs");
    r.length = intField("length");
    r.start = intField("start");
    r.end = intField("end");
    r.cursorBefore = intField("cursorBefore");
    r.cursorAfter = intField("cursorAfter");
    r.cursor = intField("cursor");
    r.viewTopLine = intField("viewTopLine");
    r.viewBottomLine = intField("viewBottomLine");
    r.count = intField("count");
    r.line = intField("line");
    r.baseSeq = qintField("baseSeq");

    r.bom = boolField("bom");
    r.clean = boolField("clean");
    r.standalone = boolField("standalone");
    r.matchCase = boolField("matchCase");
    r.wantStats = boolField("stats");
    r.wantCount = boolField("count");
    r.wantDiff = boolField("diff");
    r.force = boolField("force");

    const auto revisionIt = args.constFind(QStringLiteral("revision"));
    if (revisionIt != args.constEnd()) {
        const QVariant &v = revisionIt.value();
        switch (v.typeId()) {
        case QMetaType::Int:
        case QMetaType::UInt:
        case QMetaType::LongLong:
        case QMetaType::ULongLong:
        case QMetaType::Double:
        case QMetaType::Float:
        case QMetaType::QString:
            r.revision = v.toInt();
            break;
        default:
            break;
        }
    }
    return r;
}

QJsonObject documentReplyToJsonObject(const DocumentReply &r)
{
    QJsonObject out;
    // The editor bridge builds the same objects as JS values in
    // replyToJsValue. Keep the two in step.
    switch (r.kind) {
    case DocumentReplyKind::Pending:
    case DocumentReplyKind::Empty:
        return out;
    // Errors travel in the reply envelope, not in the result.
    case DocumentReplyKind::Error:
        return out;
    case DocumentReplyKind::Ping:
        out.insert(QStringLiteral("protocol"), r.protocol);
        out.insert(QStringLiteral("version"), r.version);
        out.insert(QStringLiteral("busy"), r.busy);
        return out;
    case DocumentReplyKind::State:
        putMeta(out, r.meta);
        if (r.hasCursor)
            out.insert(QStringLiteral("cursor"), r.cursor);
        return out;
    case DocumentReplyKind::UndoLimit:
        out.insert(QStringLiteral("limit"), r.limit);
        return out;
    case DocumentReplyKind::AutoSave:
        out.insert(QStringLiteral("enabled"), r.enabled);
        out.insert(QStringLiteral("intervalMs"), r.intervalMs);
        return out;
    case DocumentReplyKind::BlobLength:
        out.insert(QStringLiteral("length"), r.length);
        return out;
    case DocumentReplyKind::BlobSaved:
        putMeta(out, r.meta);
        out.insert(QStringLiteral("cursor"), r.cursor);
        out.insert(QStringLiteral("savedHash"), r.savedHash);
        return out;
    case DocumentReplyKind::BlobText:
        putMeta(out, r.meta);
        out.insert(QStringLiteral("cursor"), r.cursor);
        out.insert(QStringLiteral("hash"), r.hash);
        return out;
    case DocumentReplyKind::Edit:
        putMeta(out, r.meta);
        // A stale edit no longer matched the text and was not applied.
        if (r.stale)
            out.insert(QStringLiteral("stale"), true);
        else
            out.insert(QStringLiteral("cursor"), r.cursor);
        return out;
    case DocumentReplyKind::VimKey:
        putMeta(out, r.meta);
        out.insert(QStringLiteral("changes"), changesArray(r.changes));
        out.insert(QStringLiteral("cursor"), r.cursor);
        out.insert(QStringLiteral("selectionStart"), r.selectionStart);
        out.insert(QStringLiteral("selectionEnd"), r.selectionEnd);
        out.insert(QStringLiteral("linewise"), r.linewise);
        out.insert(QStringLiteral("edited"), r.edited);
        out.insert(QStringLiteral("vim"), vimObject(r.vim));
        if (r.hasClipboard)
            out.insert(QStringLiteral("clipboard"), r.clipboard);
        if (r.action) {
            QJsonObject action{{QStringLiteral("type"), r.action->type}};
            if (r.action->type == QLatin1String("saveAs")
                || r.action->type == QLatin1String("open"))
                action.insert(QStringLiteral("path"), r.action->path);
            if (r.action->type == QLatin1String("quit"))
                action.insert(QStringLiteral("force"), r.action->force);
            if (r.action->type == QLatin1String("option")) {
                action.insert(QStringLiteral("name"), r.action->name);
                action.insert(QStringLiteral("value"), QJsonValue::fromVariant(r.action->value));
            }
            out.insert(QStringLiteral("action"), action);
        }
        return out;
    case DocumentReplyKind::VimPaste:
        putMeta(out, r.meta);
        out.insert(QStringLiteral("changes"), changesArray(r.changes));
        out.insert(QStringLiteral("cursor"), r.cursor);
        out.insert(QStringLiteral("selectionStart"), r.selectionStart);
        out.insert(QStringLiteral("selectionEnd"), r.selectionEnd);
        out.insert(QStringLiteral("vim"), vimObject(r.vim));
        return out;
    case DocumentReplyKind::VimGet:
        putMeta(out, r.meta);
        out.insert(QStringLiteral("vim"), vimObject(r.vim));
        out.insert(QStringLiteral("vimActive"), r.vimActive);
        out.insert(QStringLiteral("cursor"), r.cursor);
        return out;
    case DocumentReplyKind::History:
        putMeta(out, r.meta);
        out.insert(QStringLiteral("changes"), changesArray(r.changes));
        out.insert(QStringLiteral("cursor"), r.cursor);
        out.insert(QStringLiteral("invalid"), r.invalid);
        out.insert(QStringLiteral("applied"), r.applied);
        if (r.hasMessage)
            out.insert(QStringLiteral("message"), r.message);
        return out;
    case DocumentReplyKind::ReplaceAll:
        if (r.hasMeta)
            putMeta(out, r.meta);
        out.insert(QStringLiteral("count"), r.count);
        out.insert(QStringLiteral("stale"), r.stale);
        // Too many replacements to list: the UI fetches the whole text instead.
        out.insert(QStringLiteral("changes"), r.needsFetch ? QJsonArray{} : changesArray(r.changes));
        out.insert(QStringLiteral("cursor"), r.cursor);
        if (r.needsFetch)
            out.insert(QStringLiteral("needsFetch"), true);
        return out;
    case DocumentReplyKind::Analyse:
        out.insert(QStringLiteral("revision"), r.revision);
        if (r.stale) {
            out.insert(QStringLiteral("stale"), true);
            return out;
        }
        out.insert(QStringLiteral("seq"), double(r.seq));
        if (r.hasStats) {
            QJsonObject stats;
            putStats(stats, r.stats);
            out.insert(QStringLiteral("stats"), stats);
        }
        if (r.hasWords)
            out.insert(QStringLiteral("words"), double(r.words));
        if (r.hasMarks) {
            QJsonArray lines;
            for (const QString &mark : r.marks)
                lines.append(mark);
            out.insert(QStringLiteral("marks"), lines);
        }
        if (r.hasRuns) {
            QJsonArray runs;
            for (const DiffRunValue &run : r.runs)
                runs.append(QJsonArray{run.start, run.end, run.kind});
            out.insert(QStringLiteral("runs"), runs);
        }
        return out;
    case DocumentReplyKind::Stats:
        if (r.stale) {
            out.insert(QStringLiteral("stale"), true);
            return out;
        }
        out.insert(QStringLiteral("seq"), double(r.seq));
        out.insert(QStringLiteral("stats"), [&] {
            QJsonObject stats;
            putStats(stats, r.stats);
            return stats;
        }());
        out.insert(QStringLiteral("digest"), r.digest);
        return out;
    case DocumentReplyKind::FindAll:
        out.insert(QStringLiteral("revision"), r.revision);
        if (r.stale) {
            out.insert(QStringLiteral("stale"), true);
        } else {
            out.insert(QStringLiteral("seq"), double(r.seq));
        }
        out.insert(QStringLiteral("matches"), [&] {
            QJsonArray matches;
            for (const MatchSpan &match : r.matches)
                matches.append(QJsonArray{match.start, match.length});
            return matches;
        }());
        return out;
    case DocumentReplyKind::GetRange:
        out.insert(QStringLiteral("seq"), double(r.seq));
        out.insert(QStringLiteral("start"), r.rangeStart);
        out.insert(QStringLiteral("end"), r.rangeEnd);
        out.insert(QStringLiteral("text"), r.rangeText);
        out.insert(QStringLiteral("length"), r.rangeLength);
        return out;
    case DocumentReplyKind::Save:
        putMeta(out, r.meta);
        out.insert(QStringLiteral("path"), r.savePath);
        out.insert(QStringLiteral("bytes"), double(r.saveBytes));
        return out;
    case DocumentReplyKind::SaveSkipped:
        out.insert(QStringLiteral("skipped"), true);
        return out;
    case DocumentReplyKind::Journal:
        if (r.hasBytes)
            out.insert(QStringLiteral("bytes"), double(r.bytes));
        return out;
    case DocumentReplyKind::ConflictKeep:
        putMeta(out, r.meta);
        out.insert(QStringLiteral("vim"), vimObject(r.vim));
        return out;
    case DocumentReplyKind::ConflictReload:
        putMeta(out, r.meta);
        out.insert(QStringLiteral("needsFetch"), true);
        out.insert(QStringLiteral("cursor"), 0);
        out.insert(QStringLiteral("vim"), vimObject(r.vim));
        return out;
    }
    return out;
}

QJsonObject documentEventToJsonObject(const DocumentEvent &event)
{
    QJsonObject out;
    switch (event.kind) {
    case DocumentEvent::Kind::JournalPending:
        out.insert(QStringLiteral("event"), QStringLiteral("journal"));
        out.insert(QStringLiteral("pending"), event.pending);
        break;
    case DocumentEvent::Kind::Conflict:
        out.insert(QStringLiteral("event"), QStringLiteral("conflict"));
        out.insert(QStringLiteral("doc"), event.doc);
        out.insert(QStringLiteral("path"), event.path);
        out.insert(QStringLiteral("dirty"), event.dirty);
        break;
    case DocumentEvent::Kind::SaveError:
        out.insert(QStringLiteral("event"), QStringLiteral("saveError"));
        out.insert(QStringLiteral("doc"), event.doc);
        out.insert(QStringLiteral("message"), event.message);
        break;
    }
    return out;
}

vb::ipc::Reply documentReplyToReply(const DocumentReply &reply)
{
    if (reply.kind == DocumentReplyKind::Pending)
        return {};
    if (reply.kind == DocumentReplyKind::Error)
        return vb::ipc::Reply::fail(reply.error.code, reply.error.message);
    return vb::ipc::Reply::ok(documentReplyToJsonObject(reply));
}
