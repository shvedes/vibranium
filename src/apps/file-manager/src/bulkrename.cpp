#include "bulkrename.h"
#include "fileaccess.h"
#include "filestat.h"
#include "operationprogress.h"
#include "pathkey.h"
#include "protectednames.h"
#include "requestidentity.h"

#include <QCryptographicHash>
#include <QDateTime>
#include <QJsonArray>
#include <QJsonDocument>
#include <QRegularExpression>
#include <QSet>
#include <QUuid>

#include <algorithm>
#include <cerrno>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#ifndef RENAME_NOREPLACE
#define RENAME_NOREPLACE (1 << 0)
#endif

namespace {

constexpr int maxCandidates = 250'000;
constexpr int maxJournalEntries = 20'000;
constexpr int maxJournals = 8;
constexpr qsizetype maxNameBytes = 255;

enum class Status { Ok, Unchanged, Exists, Duplicate, Invalid, Unsupported,
                    Excluded, Protected, Inaccessible, ProtectedTarget };

const char *statusName(Status status)
{
    switch (status) {
    case Status::Ok: return "ok";
    case Status::Unchanged: return "unchanged";
    case Status::Exists: return "exists";
    case Status::Duplicate: return "duplicate";
    case Status::Invalid: return "invalid";
    case Status::Unsupported: return "unsupported";
    case Status::Excluded: return "excluded";
    case Status::Protected: return "protected";
    case Status::Inaccessible: return "inaccessible";
    case Status::ProtectedTarget: return "protected-target";
    }
    return "invalid";
}

bool isConflict(Status status)
{
    return status == Status::Exists || status == Status::Duplicate
        || status == Status::Invalid || status == Status::Unsupported
        || status == Status::ProtectedTarget;
}


struct Rule {
    QString type;
    QString find;
    QString replace;
    bool regex = false;
    bool caseSensitive = true;
    bool all = true;
    QString text;
    int position = 0;
    int count = 0;
    int start = 1;
    int step = 1;
    int padding = 0;
    QString place = QStringLiteral("suffix");
    QString pattern;
    QString mode;
};

struct Settings {
    QByteArray root;
    QVector<Rule> rules;
    QString sort = QStringLiteral("name");
    bool showHidden = false;
    QString applyTo = QStringLiteral("both");
    QVector<QByteArray> selection;
    QSet<QByteArray> excluded;
    qint64 timestamp = 0;
};

struct Candidate {
    QByteArray path;
    QByteArray name;
    FileStat stat;
    bool directory = false;
    bool hidden = false;
    bool included = true;
    int sequence = 0;
    QByteArray proposed;
    Status status = Status::Ok;
    QString reason;
    bool writable = true;
    QString writeReason;
    QString protectedReason;
};

struct Plan {
    Settings settings;
    // The opened directory's identity. Execution refuses a folder replaced
    // between the plan and the first rename, even when its path still exists.
    FileStat rootStat;
    QVector<Candidate> entries;
    QByteArray digest;
    bool truncated = false;
};

struct FdGuard {
    int fd = -1;
    ~FdGuard() { if (fd >= 0) ::close(fd); }
};

// A display string is used for rule text and for names that are valid UTF-8.
// Names that are not are still renamed with byte-preserving rules, but any
// rule that would have to interpret them is refused rather than lossily
// decoded.
bool textOf(const QByteArray &bytes, QString *text)
{
    const QString candidate = QString::fromUtf8(bytes);
    if (candidate.contains(QChar::ReplacementCharacter))
        return false;
    if (candidate.toUtf8() != bytes)
        return false;
    *text = candidate;
    return true;
}

void splitName(const QByteArray &name, bool directory, QByteArray *stem, QByteArray *extension)
{
    if (directory) {
        *stem = name;
        extension->clear();
        return;
    }
    const qsizetype dot = name.lastIndexOf('.');
    if (dot <= 0 || dot == name.size() - 1) {
        *stem = name;
        extension->clear();
        return;
    }
    *stem = name.left(dot);
    *extension = name.mid(dot);
}

QString sequenceText(int value, int padding)
{
    QString text = QString::number(value);
    if (padding > 0 && text.size() < padding)
        text = QString(padding - text.size(), QLatin1Char('0')) + text;
    return text;
}

QString titleCase(QString text)
{
    text = text.toLower();
    bool boundary = true;
    for (qsizetype i = 0; i < text.size(); ++i) {
        QChar &ch = text[i];
        if (ch.isSpace() || ch == QLatin1Char('-') || ch == QLatin1Char('_')
            || ch == QLatin1Char('.')) {
            boundary = true;
            continue;
        }
        if (boundary) {
            ch = ch.toUpper();
            boundary = false;
        }
    }
    return text;
}

QString expandTemplate(const QString &pattern, const QString &name, const QString &extension,
                       int sequence, int padding, const QDateTime &now, QString *error)
{
    QString out;
    out.reserve(pattern.size() + name.size() + 16);
    for (qsizetype i = 0, step = 1; i < pattern.size(); i += step) {
        step = 1;
        const QChar ch = pattern.at(i);
        if (ch == QLatin1Char('{')) {
            if (i + 1 < pattern.size() && pattern.at(i + 1) == QLatin1Char('{')) {
                out += QLatin1Char('{');
                step = 2;
                continue;
            }
            const qsizetype close = pattern.indexOf(QLatin1Char('}'), i + 1);
            if (close < 0) {
                *error = QStringLiteral("The template has an unclosed placeholder");
                return {};
            }
            const QString token = pattern.mid(i + 1, close - i - 1);
            step = close - i + 1;
            if (token == QLatin1String("name")) {
                out += name;
            } else if (token == QLatin1String("ext")) {
                out += extension;
            } else if (token == QLatin1String("n")) {
                out += sequenceText(sequence, padding);
            } else if (token.startsWith(QLatin1String("n:"))) {
                const int digits = token.mid(2).toInt();
                out += sequenceText(sequence, digits > 0 ? digits : 0);
            } else if (token == QLatin1String("date")) {
                out += now.toString(QStringLiteral("yyyy-MM-dd"));
            } else if (token.startsWith(QLatin1String("date:"))) {
                out += now.toString(token.mid(5));
            } else if (token == QLatin1String("time")) {
                out += now.toString(QStringLiteral("HH-mm-ss"));
            } else if (token.startsWith(QLatin1String("time:"))) {
                out += now.toString(token.mid(5));
            } else if (token == QLatin1String("datetime")) {
                out += now.toString(QStringLiteral("yyyy-MM-dd_HH-mm-ss"));
            } else if (token.startsWith(QLatin1String("datetime:"))) {
                out += now.toString(token.mid(9));
            } else {
                *error = QStringLiteral("Unknown template placeholder {%1}").arg(token);
                return {};
            }
            continue;
        }
        if (ch == QLatin1Char('}') && i + 1 < pattern.size()
            && pattern.at(i + 1) == QLatin1Char('}')) {
            out += QLatin1Char('}');
            step = 2;
            continue;
        }
        out += ch;
    }
    return out;
}

bool parseRules(const QJsonArray &array, QVector<Rule> *rules, QString *error)
{
    for (const QJsonValue &value : array) {
        const QJsonObject object = value.toObject();
        if (object.value(QStringLiteral("enabled")).toBool(true) == false)
            continue;
        Rule rule;
        rule.type = object.value(QStringLiteral("type")).toString();
        rule.find = object.value(QStringLiteral("find")).toString();
        rule.replace = object.value(QStringLiteral("replace")).toString();
        rule.regex = object.value(QStringLiteral("regex")).toBool(false);
        rule.caseSensitive = object.value(QStringLiteral("caseSensitive")).toBool(true);
        rule.all = object.value(QStringLiteral("all")).toBool(true);
        rule.text = object.value(QStringLiteral("text")).toString();
        rule.position = object.value(QStringLiteral("position")).toInt(0);
        rule.count = object.value(QStringLiteral("count")).toInt(0);
        rule.start = object.value(QStringLiteral("start")).toInt(1);
        rule.step = object.value(QStringLiteral("step")).toInt(1);
        rule.padding = object.value(QStringLiteral("padding")).toInt(0);
        rule.place = object.value(QStringLiteral("place")).toString(QStringLiteral("suffix"));
        rule.pattern = object.value(QStringLiteral("pattern")).toString();
        rule.mode = object.value(QStringLiteral("mode")).toString();

        // A rule the user has only just added is incomplete, not broken: it
        // is skipped until it has the text it needs, exactly as the dialog
        // shows it disabled in the live preview.
        if (rule.type == QLatin1String("replace")) {
            if (rule.find.isEmpty())
                continue;
            if (rule.regex) {
                const QRegularExpression expression(rule.find,
                    rule.caseSensitive ? QRegularExpression::NoPatternOption
                                       : QRegularExpression::CaseInsensitiveOption);
                if (!expression.isValid()) {
                    *error = QStringLiteral("Invalid regular expression: %1")
                                 .arg(expression.errorString());
                    return false;
                }
            }
        } else if (rule.type == QLatin1String("prefix") || rule.type == QLatin1String("suffix")) {
            if (rule.text.isEmpty())
                continue;
        } else if (rule.type == QLatin1String("insert") || rule.type == QLatin1String("remove")) {
            if (rule.type == QLatin1String("insert") && rule.text.isEmpty())
                continue;
        } else if (rule.type == QLatin1String("numbering")) {
            if (rule.step == 0)
                rule.step = 1;
        } else if (rule.type == QLatin1String("template")) {
            if (rule.pattern.isEmpty())
                continue;
        } else if (rule.type == QLatin1String("case")) {
            if (!QStringList{QStringLiteral("lower"), QStringLiteral("upper"),
                             QStringLiteral("title")}.contains(rule.mode)) {
                *error = QStringLiteral("Unknown case mode");
                return false;
            }
        } else if (rule.type == QLatin1String("extension")) {
            // value arrives in `text`; a leading dot is optional.
            rule.text = rule.text.trimmed();
            while (rule.text.startsWith(QLatin1Char('.')))
                rule.text.remove(0, 1);
            if (rule.text.contains(QLatin1Char('/'))) {
                *error = QStringLiteral("An extension cannot contain a slash");
                return false;
            }
        } else if (rule.type == QLatin1String("whitespace")) {
            // No parameters.
        } else {
            *error = QStringLiteral("Unknown transformation rule");
            return false;
        }
        rules->append(rule);
    }
    return true;
}

bool requestRoot(const QJsonObject &request, QByteArray *raw, Reply *failure)
{
    // A supplied rootKey is authoritative even when malformed; falling back
    // to the display path would silently target a different directory.
    if (request.contains(QStringLiteral("rootKey"))) {
        const QJsonValue key = request.value(QStringLiteral("rootKey"));
        if (key.isString() && decodePathKey(key.toString().toLatin1(), raw))
            return true;
        *failure = Reply::fail(QStringLiteral("invalid-path"),
                               QStringLiteral("The folder identity is malformed"));
        return false;
    }
    if (!decodeRequestPath(request.value(QStringLiteral("root")), raw)) {
        *failure = Reply::fail(QStringLiteral("invalid-argument"),
                               QStringLiteral("An absolute local folder is required"));
        return false;
    }
    return true;
}

bool parseSettings(const QJsonObject &request, Settings *settings, Reply *failure)
{
    QByteArray root;
    if (!requestRoot(request, &root, failure))
        return false;
    if (!root.startsWith('/') || root.contains('\0')) {
        *failure = Reply::fail(QStringLiteral("invalid-path"),
                               QStringLiteral("An absolute local folder is required"));
        return false;
    }
    settings->root = root;
    settings->sort = request.value(QStringLiteral("sort")).toString(QStringLiteral("name"));
    if (!QStringList{QStringLiteral("name"), QStringLiteral("nameDesc"),
                     QStringLiteral("modified"), QStringLiteral("modifiedDesc"),
                     QStringLiteral("size"), QStringLiteral("sizeDesc")}
             .contains(settings->sort))
        settings->sort = QStringLiteral("name");
    settings->showHidden = request.value(QStringLiteral("showHidden")).toBool(false);
    settings->applyTo = request.value(QStringLiteral("applyTo")).toString(QStringLiteral("both"));
    if (settings->applyTo != QLatin1String("files")
        && settings->applyTo != QLatin1String("folders"))
        settings->applyTo = QStringLiteral("both");
    settings->timestamp = qint64(request.value(QStringLiteral("timestamp")).toDouble(0));
    if (settings->timestamp <= 0)
        settings->timestamp = QDateTime::currentMSecsSinceEpoch();

    QString ruleError;
    if (!parseRules(request.value(QStringLiteral("rules")).toArray(), &settings->rules, &ruleError)) {
        *failure = Reply::fail(QStringLiteral("invalid-rule"), ruleError);
        return false;
    }

    const QJsonValue selection = request.value(QStringLiteral("selection"));
    if (selection.isArray()) {
        for (const QJsonValue &value : selection.toArray()) {
            QByteArray raw;
            if (!decodeRequestPath(value, &raw)) {
                *failure = Reply::fail(QStringLiteral("invalid-path"),
                                       QStringLiteral("A selected entry has a malformed identity"));
                return false;
            }
            settings->selection.append(raw);
        }
    } else if (!selection.isUndefined() && !selection.isNull()) {
        *failure = Reply::fail(QStringLiteral("invalid-argument"),
                               QStringLiteral("selection must be an array"));
        return false;
    }

    const QJsonValue excluded = request.value(QStringLiteral("excluded"));
    if (excluded.isArray()) {
        for (const QJsonValue &value : excluded.toArray()) {
            QByteArray raw;
            if (!value.isString() || !decodePathKey(value.toString().toLatin1(), &raw)) {
                *failure = Reply::fail(QStringLiteral("invalid-path"),
                                       QStringLiteral("An excluded entry has a malformed identity"));
                return false;
            }
            settings->excluded.insert(raw);
        }
    }
    return true;
}

// One directory read for both preview and execution. Names are raw bytes; a
// folder larger than the historical 250 000-entry ceiling reports truncation
// instead of silently dropping the tail.
bool enumerate(int rootFd, const CancelToken &cancel,
               QVector<QPair<QByteArray, FileStat>> *out, bool *truncated, int *error)
{
    *truncated = false;
    // fdopendir owns its descriptor, so the caller's anchored fd stays open
    // and no later path lookup can redirect the read to another directory.
    DIR *directory = ::fdopendir(::dup(rootFd));
    if (directory == nullptr) {
        *error = errno;
        return false;
    }
    const int fd = ::dirfd(directory);
    while (true) {
        if (cancel.cancelled()) {
            ::closedir(directory);
            *error = EINTR;
            return false;
        }
        errno = 0;
        const dirent *entry = ::readdir(directory);
        if (entry == nullptr)
            break;
        const QByteArray name(entry->d_name);
        if (name == "." || name == "..")
            continue;
        if (out->size() >= maxCandidates) {
            *truncated = true;
            break;
        }
        FileStat stat;
        int statError = 0;
        if (!statAt(fd, entry->d_name, false, &stat, &statError))
            continue;
        out->append({name, stat});
    }
    ::closedir(directory);
    return true;
}

void sortCandidates(QVector<Candidate> *entries, const QString &sort)
{
    const bool descending = sort.endsWith(QLatin1String("Desc"));
    const QString key = descending ? sort.chopped(4) : sort;
    std::sort(entries->begin(), entries->end(), [&](const Candidate &a, const Candidate &b) {
        int comparison = 0;
        if (key == QLatin1String("modified"))
            comparison = a.stat.modifiedMs < b.stat.modifiedMs ? -1
                : a.stat.modifiedMs > b.stat.modifiedMs ? 1 : 0;
        else if (key == QLatin1String("size"))
            comparison = a.stat.size < b.stat.size ? -1
                : a.stat.size > b.stat.size ? 1 : 0;
        if (comparison == 0)
            comparison = a.name < b.name ? -1 : a.name > b.name ? 1 : 0;
        return descending ? comparison > 0 : comparison < 0;
    });
}

QByteArray applyRules(const Settings &settings, const Candidate &candidate, int sequence,
                      const QDateTime &now, Status *status, QString *reason)
{
    QByteArray stem;
    QByteArray extension;
    splitName(candidate.name, candidate.directory, &stem, &extension);
    QByteArray work = stem;
    bool wholeName = false;
    // Rules run as a pipeline over the stem bytes; the extension
    // is carried untouched unless a template rule rewrites the
    // whole name (wholeName) or an extension rule replaces it.
    // Rules that need character semantics go through requireText,
    // so a name that is not valid UTF-8 fails those rules instead
    // of being mangled by a lossy decode.

    const auto requireText = [&](const char *what) -> bool {
        QString ignored;
        if (textOf(work, &ignored))
            return true;
        *status = Status::Unsupported;
        *reason = QStringLiteral("%1 needs a name that is valid UTF-8").arg(QLatin1String(what));
        return false;
    };

    for (const Rule &rule : settings.rules) {
        if (rule.type == QLatin1String("prefix")) {
            work = rule.text.toUtf8() + work;
        } else if (rule.type == QLatin1String("suffix")) {
            work += rule.text.toUtf8();
        } else if (rule.type == QLatin1String("replace")) {
            if (!rule.regex) {
                const QByteArray find = rule.find.toUtf8();
                if (find.isEmpty())
                    continue;
                if (rule.caseSensitive) {
                    if (rule.all)
                        work.replace(find, rule.replace.toUtf8());
                    else {
                        const qsizetype at = work.indexOf(find);
                        if (at >= 0)
                            work = work.left(at) + rule.replace.toUtf8()
                                + work.mid(at + find.size());
                    }
                    continue;
                }
            }
            if (!requireText(rule.regex ? "A regular expression" : "Case-insensitive replace"))
                return {};
            QString text = QString::fromUtf8(work);
            if (rule.regex) {
                QRegularExpression expression(rule.find,
                    rule.caseSensitive ? QRegularExpression::NoPatternOption
                                       : QRegularExpression::CaseInsensitiveOption);
                text.replace(expression, rule.replace);
            } else {
                text.replace(rule.find, rule.replace,
                    rule.caseSensitive ? Qt::CaseSensitive : Qt::CaseInsensitive);
            }
            work = text.toUtf8();
        } else if (rule.type == QLatin1String("insert") || rule.type == QLatin1String("remove")) {
            if (!requireText("Positional editing"))
                return {};
            QString text = QString::fromUtf8(work);
            qsizetype position = rule.position;
            if (position < 0)
                position += text.size();
            position = std::clamp<qsizetype>(position, 0, text.size());
            if (rule.type == QLatin1String("insert")) {
                text.insert(position, rule.text);
            } else {
                text.remove(position, rule.count > 0 ? rule.count : 0);
            }
            work = text.toUtf8();
        } else if (rule.type == QLatin1String("numbering")) {
            const QString number = sequenceText(
                rule.start + (sequence - 1) * rule.step, rule.padding);
            if (rule.place == QLatin1String("prefix"))
                work = number.toUtf8() + work;
            else
                work += number.toUtf8();
        } else if (rule.type == QLatin1String("template")) {
            if (!requireText("A filename template"))
                return {};
            QString stemText;
            QString extensionText;
            textOf(stem, &stemText);
            textOf(extension, &extensionText);
            QString templateError;
            const QString expanded = expandTemplate(rule.pattern, stemText, extensionText,
                sequence, rule.padding, now, &templateError);
            if (!templateError.isEmpty()) {
                *status = Status::Invalid;
                *reason = templateError;
                return {};
            }
            work = expanded.toUtf8();
            wholeName = true;
            extension.clear();
        } else if (rule.type == QLatin1String("case")) {
            if (!requireText("A case change"))
                return {};
            QString text = QString::fromUtf8(work);
            if (rule.mode == QLatin1String("lower"))
                text = text.toLower();
            else if (rule.mode == QLatin1String("upper"))
                text = text.toUpper();
            else
                text = titleCase(text);
            work = text.toUtf8();
        } else if (rule.type == QLatin1String("whitespace")) {
            if (!requireText("Whitespace normalization"))
                return {};
            work = QString::fromUtf8(work).simplified().toUtf8();
        } else if (rule.type == QLatin1String("extension")) {
            if (!candidate.directory) {
                extension = rule.text.isEmpty() ? QByteArray()
                                                : QByteArray(".") + rule.text.toUtf8();
            }
        }
    }

    // The result must be one path component; the length cap is
    // the 255-byte NAME_MAX the rename itself assumes.
    QByteArray proposed = work;
    if (!wholeName)
        proposed += extension;
    if (proposed.isEmpty() || proposed.contains('\0') || proposed.contains('/')
        || proposed == "." || proposed == "..") {
        *status = Status::Invalid;
        *reason = QStringLiteral("The new name is empty or contains a slash");
        return {};
    }
    if (proposed.size() > maxNameBytes) {
        *status = Status::Invalid;
        *reason = QStringLiteral("The new name is longer than 255 bytes");
        return {};
    }
    return proposed;
}

void digestPlan(Plan *plan)
{
    QCryptographicHash hash(QCryptographicHash::Sha256);
    const Settings &settings = plan->settings;
    hash.addData(QByteArrayView("v1", 2));
    hash.addData(settings.root);
    for (const quint64 value : {plan->rootStat.device, plan->rootStat.inode})
        hash.addData(QByteArrayView(reinterpret_cast<const char *>(&value), sizeof(value)));
    QJsonArray rules;
    for (const Rule &rule : settings.rules) {
        rules.append(QJsonObject{
            {QStringLiteral("type"), rule.type}, {QStringLiteral("find"), rule.find},
            {QStringLiteral("replace"), rule.replace}, {QStringLiteral("regex"), rule.regex},
            {QStringLiteral("caseSensitive"), rule.caseSensitive},
            {QStringLiteral("all"), rule.all}, {QStringLiteral("text"), rule.text},
            {QStringLiteral("position"), rule.position}, {QStringLiteral("count"), rule.count},
            {QStringLiteral("start"), rule.start}, {QStringLiteral("step"), rule.step},
            {QStringLiteral("padding"), rule.padding}, {QStringLiteral("place"), rule.place},
            {QStringLiteral("pattern"), rule.pattern}, {QStringLiteral("mode"), rule.mode},
        });
    }
    hash.addData(QJsonDocument(rules).toJson(QJsonDocument::Compact));
    hash.addData(settings.sort.toUtf8());
    hash.addData(QByteArrayView(settings.showHidden ? "1" : "0", 1));
    hash.addData(settings.applyTo.toUtf8());
    hash.addData(QByteArray::number(settings.timestamp));
    QList<QByteArray> excluded = settings.excluded.values();
    std::sort(excluded.begin(), excluded.end());
    for (const QByteArray &path : excluded)
        hash.addData(path);
    for (const Candidate &entry : plan->entries) {
        hash.addData(entry.path);
        hash.addData(entry.proposed);
        hash.addData(QByteArrayView(entry.included ? "1" : "0", 1));
        for (const qint64 value : {qint64(entry.stat.inode), qint64(entry.stat.size),
                                   qint64(entry.stat.modifiedMs), qint64(entry.status)}) {
            hash.addData(QByteArrayView(reinterpret_cast<const char *>(&value), sizeof(value)));
        }
    }
    plan->digest = hash.result().toHex();
}

bool buildPlan(const QJsonObject &request, const CancelToken &cancel, Plan *plan,
               Reply *failure)
{
    if (!parseSettings(request, &plan->settings, failure))
        return false;
    const Settings &settings = plan->settings;

    int openError = 0;
    const int rootFd = openDirectoryFd(settings.root, &plan->rootStat, &openError);
    if (rootFd < 0) {
        *failure = Reply::fail(QStringLiteral("invalid-path"),
            QStringLiteral("Could not open the folder: %1")
                .arg(QString::fromLocal8Bit(::strerror(openError))));
        return false;
    }
    const FdGuard rootGuard{rootFd};
    const AccessCheck directoryAccess = directoryModifiable(rootFd);
    if (!directoryAccess.allowed) {
        *failure = Reply::fail(QStringLiteral("permission"), directoryAccess.reason);
        return false;
    }

    QVector<QPair<QByteArray, FileStat>> children;
    int error = 0;
    if (!enumerate(rootFd, cancel, &children, &plan->truncated, &error)) {
        if (cancel.cancelled()) {
            *failure = Reply::fail(QStringLiteral("cancelled"),
                                   QStringLiteral("The rename was cancelled"));
        } else {
            *failure = Reply::fail(QStringLiteral("failed"),
                                   QStringLiteral("Could not read the folder: %1")
                                       .arg(QString::fromLocal8Bit(::strerror(error))));
        }
        return false;
    }

    QHash<QByteArray, FileStat> siblings;
    siblings.reserve(children.size());
    QSet<QByteArray> names;
    for (const auto &child : children) {
        siblings.insert(child.first, child.second);
        names.insert(child.first);
    }

    QVector<QByteArray> selected;
    if (!settings.selection.isEmpty()) {
        QSet<QByteArray> wanted;
        for (const QByteArray &raw : settings.selection) {
            const QByteArray name = nameRawPath(raw);
            if (parentRawPath(raw) != settings.root || name.isEmpty()
                || name == "." || name == ".." || name.contains('/')
                || name.contains('\0')) {
                *failure = Reply::fail(QStringLiteral("invalid-selection"),
                                       QStringLiteral("A selected entry is not an immediate child of this folder"));
                return false;
            }
            wanted.insert(name);
        }
        for (const auto &child : children)
            if (wanted.contains(child.first))
                selected.append(child.first);
        if (selected.size() != wanted.size()) {
            *failure = Reply::fail(QStringLiteral("not-found"),
                                   QStringLiteral("A selected entry no longer exists"));
            return false;
        }
    }

    const QDateTime now = QDateTime::fromMSecsSinceEpoch(settings.timestamp);
    for (const auto &child : children) {
        const QByteArray &name = child.first;
        if (!settings.selection.isEmpty() && !selected.contains(name))
            continue;
        // Directory detection uses the entry itself, never a symlink target.
        const bool directory = child.second.isDir();
        if (directory && settings.applyTo == QLatin1String("files"))
            continue;
        if (!directory && settings.applyTo == QLatin1String("folders"))
            continue;
        const bool hidden = name.startsWith('.');
        // A protected dot entry stays visible even when hidden files are off:
        // the dialog must be able to explain why it is not part of the batch.
        const QString protectedReason = protectionReason(name, directory);
        if (settings.selection.isEmpty() && hidden && !settings.showHidden
            && protectedReason.isEmpty())
            continue;
        Candidate candidate;
        candidate.path = joinRawPath(settings.root, name);
        candidate.name = name;
        candidate.stat = child.second;
        candidate.directory = directory;
        candidate.hidden = hidden;
        candidate.included = !settings.excluded.contains(candidate.path);
        const AccessCheck access = entryModifiable(rootFd, name.constData(),
            child.second, plan->rootStat);
        candidate.writable = access.allowed;
        candidate.writeReason = access.reason;
        candidate.protectedReason = protectedReason;
        plan->entries.append(candidate);
    }

    sortCandidates(&plan->entries, settings.sort);

    int nextSequence = 0;
    for (Candidate &entry : plan->entries) {
        // Protection and permission are automatic exclusions, evaluated before
        // the user's exclusion set so a crafted request cannot opt out. They
        // never consume a numbering slot.
        if (!entry.protectedReason.isEmpty()) {
            entry.included = false;
            entry.status = Status::Protected;
            entry.reason = QStringLiteral("Protected: ") + entry.protectedReason;
            continue;
        }
        if (!entry.writable) {
            entry.included = false;
            entry.status = Status::Inaccessible;
            entry.reason = QStringLiteral("Not writable: ") + entry.writeReason;
            continue;
        }
        if (!entry.included) {
            entry.status = Status::Excluded;
            entry.reason = QStringLiteral("Excluded by the user");
            continue;
        }
        ++nextSequence;
        entry.sequence = nextSequence;
        entry.proposed = applyRules(settings, entry, nextSequence, now,
            &entry.status, &entry.reason);
        if (entry.status != Status::Ok && entry.status != Status::Unchanged)
            continue;
        if (entry.proposed == entry.name) {
            entry.status = Status::Unchanged;
            continue;
        }
        entry.status = Status::Ok;
        const QString targetProtection = protectionReason(entry.proposed, entry.directory);
        if (!targetProtection.isEmpty()) {
            entry.status = Status::ProtectedTarget;
            entry.reason = QStringLiteral("Would create a protected name: ")
                + targetProtection;
        }
    }

    // Duplicates first. An unchanged entry keeps its name and therefore also
    // blocks a moving entry from taking that name.
    QHash<QByteArray, int> proposedCounts;
    for (const Candidate &entry : plan->entries) {
        if (entry.included && !isConflict(entry.status))
            proposedCounts[entry.proposed] += 1;
    }
    for (Candidate &entry : plan->entries) {
        if (!entry.included || isConflict(entry.status)
            || entry.status == Status::Unchanged)
            continue;
        if (proposedCounts.value(entry.proposed) > 1) {
            entry.status = Status::Duplicate;
            entry.reason = QStringLiteral("Another entry would get the same name");
        }
    }

    // Only names still vacated after the duplicate pass count as free. Chains
    // and swaps stay valid because execution moves every source aside first.
    QSet<QByteArray> vacated;
    for (const Candidate &entry : plan->entries) {
        if (entry.included && entry.status == Status::Ok && entry.proposed != entry.name)
            vacated.insert(entry.name);
    }
    for (Candidate &entry : plan->entries) {
        if (!entry.included || entry.status != Status::Ok)
            continue;
        if (names.contains(entry.proposed) && !vacated.contains(entry.proposed)) {
            entry.status = Status::Exists;
            entry.reason = QStringLiteral("An entry with this name already exists");
        }
    }

    digestPlan(plan);
    return true;
}

QJsonObject summaryOf(const Plan &plan)
{
    int files = 0;
    int folders = 0;
    int changed = 0;
    int unchanged = 0;
    int conflicts = 0;
    int excluded = 0;
    int protectedCount = 0;
    int inaccessible = 0;
    for (const Candidate &entry : plan.entries) {
        if (entry.directory) ++folders; else ++files;
        if (entry.status == Status::Ok) ++changed;
        else if (entry.status == Status::Unchanged) ++unchanged;
        else if (entry.status == Status::Protected) ++protectedCount;
        else if (entry.status == Status::Inaccessible) ++inaccessible;
        else if (entry.status == Status::Excluded) ++excluded;
        else if (isConflict(entry.status)) ++conflicts;
    }
    const int autoExcluded = protectedCount + inaccessible + excluded;
    return {
        {QStringLiteral("total"), plan.entries.size()},
        {QStringLiteral("files"), files},
        {QStringLiteral("folders"), folders},
        {QStringLiteral("changed"), changed},
        {QStringLiteral("unchanged"), unchanged},
        {QStringLiteral("conflicts"), conflicts},
        {QStringLiteral("excluded"), autoExcluded},
        {QStringLiteral("protected"), protectedCount},
        {QStringLiteral("inaccessible"), inaccessible},
        {QStringLiteral("userExcluded"), excluded},
        {QStringLiteral("truncated"), plan.truncated},
    };
}

QJsonArray entriesOf(const Plan &plan)
{
    QJsonArray entries;
    for (const Candidate &entry : plan.entries) {
        QJsonObject row{
            {QStringLiteral("pathKey"), QString::fromLatin1(pathKeyOf(entry.path))},
            {QStringLiteral("path"), displayPathText(entry.path)},
            {QStringLiteral("original"), displayNameText(entry.name)},
            {QStringLiteral("proposed"), displayNameText(entry.proposed)},
            {QStringLiteral("isDir"), entry.directory},
            {QStringLiteral("size"), double(entry.stat.size)},
            {QStringLiteral("modified"), double(entry.stat.modifiedMs)},
            {QStringLiteral("status"), QLatin1String(statusName(entry.status))},
            {QStringLiteral("included"), entry.included && !isConflict(entry.status)},
            {QStringLiteral("writable"), entry.writable},
            {QStringLiteral("protected"), entry.status == Status::Protected},
            {QStringLiteral("inaccessible"), entry.status == Status::Inaccessible},
            {QStringLiteral("protectedTarget"), entry.status == Status::ProtectedTarget},
            {QStringLiteral("sequence"), entry.sequence},
        };
        if (!entry.reason.isEmpty())
            row.insert(QStringLiteral("reason"), entry.reason);
        entries.append(row);
    }
    return entries;
}

int renameNoReplace(int directoryFd, const char *from, const char *to)
{
#ifdef SYS_renameat2
    if (::syscall(SYS_renameat2, directoryFd, from, directoryFd, to, RENAME_NOREPLACE) == 0)
        return 0;
    if (errno == EINVAL || errno == ENOSYS || errno == EOPNOTSUPP)
        return -2;
    return -1;
#else
    Q_UNUSED(directoryFd)
    Q_UNUSED(from)
    Q_UNUSED(to)
    return -2;
#endif
}

QByteArray temporaryName(int index)
{
    const QByteArray random = QUuid::createUuid().toByteArray().mid(1, 8);
    return QByteArray(".vb-bulk-") + random + '-' + QByteArray::number(index);
}

struct Operation {
    Candidate *entry = nullptr;
    QByteArray temp;
    // 0 untouched, 1 at temp, 2 at final, 3 left at final by a failed rollback
    int stage = 0;
};

int rollback(int directoryFd, QVector<Operation> *operations, QVector<QByteArray> *remaining)
{
    int restored = 0;
    for (qsizetype i = operations->size() - 1; i >= 0; --i) {
        Operation &operation = (*operations)[i];
        if (operation.stage != 2)
            continue;
        if (renameNoReplace(directoryFd, operation.entry->proposed.constData(),
                            operation.temp.constData()) != 0) {
            remaining->append(operation.entry->proposed);
            operation.stage = 3;
            continue;
        }
        operation.stage = 1;
    }
    for (qsizetype i = operations->size() - 1; i >= 0; --i) {
        Operation &operation = (*operations)[i];
        if (operation.stage == 1) {
            if (renameNoReplace(directoryFd, operation.temp.constData(),
                                operation.entry->name.constData()) != 0) {
                remaining->append(operation.temp);
                continue;
            }
            operation.stage = 0;
        }
        if (operation.stage == 0)
            ++restored;
    }
    return restored;
}

QJsonArray bytesArray(const QVector<QByteArray> &values)
{
    QJsonArray array;
    for (const QByteArray &value : values)
        array.append(displayNameText(value));
    return array;
}

} // namespace

Reply BulkRenameService::preview(const QJsonObject &request, const CancelToken &cancel)
{
    Plan plan;
    Reply failure;
    if (!buildPlan(request, cancel, &plan, &failure))
        return failure;
    QJsonObject result{
        {QStringLiteral("root"), displayPathText(plan.settings.root)},
        {QStringLiteral("rootKey"), QString::fromLatin1(pathKeyOf(plan.settings.root))},
        {QStringLiteral("plan"), QString::fromLatin1(plan.digest)},
        {QStringLiteral("timestamp"), double(plan.settings.timestamp)},
        {QStringLiteral("entries"), entriesOf(plan)},
        {QStringLiteral("summary"), summaryOf(plan)},
    };
    return Reply::ok(result);
}

Reply BulkRenameService::execute(const QJsonObject &request, const CancelToken &cancel)
{
    Plan plan;
    Reply failure;
    if (!buildPlan(request, cancel, &plan, &failure))
        return failure;
    if (plan.truncated)
        return Reply::fail(QStringLiteral("too-many"),
            QStringLiteral("This folder has more entries than a bulk rename can address safely"));
    const QString preview = request.value(QStringLiteral("plan")).toString();
    if (preview.isEmpty() || preview != QString::fromLatin1(plan.digest))
        return Reply::fail(QStringLiteral("stale-preview"),
            QStringLiteral("The folder or the preview changed. Review the preview again."));

    QVector<Operation> operations;
    int conflicts = 0;
    for (Candidate &entry : plan.entries) {
        if (!entry.included)
            continue;
        if (isConflict(entry.status))
            ++conflicts;
        if (entry.status != Status::Ok || entry.proposed == entry.name)
            continue;
        operations.append(Operation{&entry, {}, 0});
    }
    if (conflicts > 0)
        return Reply::fail(QStringLiteral("conflicts"),
            QStringLiteral("%1 selected entries would conflict").arg(conflicts));

    FileStat openedRoot;
    int openError = 0;
    const int openedFd = openDirectoryFd(plan.settings.root, &openedRoot, &openError);
    if (openedFd < 0)
        return Reply::fail(QStringLiteral("failed"),
            QStringLiteral("Could not open the folder: %1")
                .arg(QString::fromLocal8Bit(::strerror(openError))));
    FdGuard directoryGuard{openedFd};
    const int directoryFd = openedFd;
    const auto closeDirectory = [&]() {
        if (directoryGuard.fd >= 0) {
            ::close(directoryGuard.fd);
            directoryGuard.fd = -1;
        }
    };

    // The path may still exist while naming a replacement directory. The
    // plan's identity, not the string, is the authority.
    if (openedRoot.device != plan.rootStat.device
        || openedRoot.inode != plan.rootStat.inode) {
        closeDirectory();
        return Reply::fail(QStringLiteral("directory-changed"),
            QStringLiteral("The folder was replaced after the preview"));
    }
    const AccessCheck directoryAccess = directoryModifiable(directoryFd);
    if (!directoryAccess.allowed) {
        closeDirectory();
        return Reply::fail(QStringLiteral("permission"), directoryAccess.reason);
    }
    if (operations.isEmpty()) {
        closeDirectory();
        return Reply::ok({
            {QStringLiteral("renamed"), 0},
            {QStringLiteral("summary"), summaryOf(plan)},
            {QStringLiteral("plan"), QString::fromLatin1(plan.digest)},
            {QStringLiteral("notice"), false},
        });
    }

    // Revalidate every source against the plan's identity just before the
    // first move. A file replaced or modified since the preview is refused.
    for (const Operation &operation : operations) {
        FileStat current;
        int error = 0;
        if (!statAt(directoryFd, operation.entry->name.constData(), false, &current, &error)) {
            closeDirectory();
            return Reply::fail(QStringLiteral("stale"),
                QStringLiteral("An entry disappeared before the rename started"));
        }
        if (current.inode != operation.entry->stat.inode
            || current.size != operation.entry->stat.size
            || current.modifiedMs != operation.entry->stat.modifiedMs) {
            closeDirectory();
            return Reply::fail(QStringLiteral("stale"),
                QStringLiteral("An entry changed before the rename started"));
        }
        // Effective permission can change between the preview and this loop,
        // or between the plan rebuilt above and the first move. Re-check it
        // against the same anchored directory descriptor.
        const AccessCheck access = entryModifiable(directoryFd,
            operation.entry->name.constData(), current, openedRoot);
        if (!access.allowed) {
            closeDirectory();
            return Reply::fail(QStringLiteral("permission"),
                QStringLiteral("An entry is no longer writable: ") + access.reason);
        }
        const QByteArray &proposed = operation.entry->proposed;
        if (proposed.isEmpty() || proposed == "." || proposed == ".."
            || proposed.contains('/') || proposed.contains('\0')) {
            closeDirectory();
            return Reply::fail(QStringLiteral("invalid-name"),
                QStringLiteral("A destination is not an immediate child name"));
        }
    }

    OperationProgress progress(_emitter, request, QStringLiteral("bulkRename"));
    progress.publish(QString(), 0, operations.size(), 0, 0, 0, operations.size(), 0, 0, true);

    int renamed = 0;
    QString problem;
    bool cancelled = false;

    // Phase one vacates every source into a unique temporary name. This is
    // what makes cycles, swaps and case-only renames possible without ever
    // overwriting a destination.
    for (qsizetype i = 0; i < operations.size(); ++i) {
        if (cancel.cancelled()) {
            cancelled = true;
            break;
        }
        Operation &operation = operations[i];
        QByteArray temp;
        int renameError = -2;
        for (int attempt = 0; attempt < 32; ++attempt) {
            temp = temporaryName(int(i));
            renameError = renameNoReplace(directoryFd,
                operation.entry->name.constData(), temp.constData());
            if (renameError == 0 || errno != EEXIST)
                break;
        }
        if (renameError != 0) {
            problem = renameError == -2
                ? QStringLiteral("This filesystem does not support safe no-overwrite renames")
                : QStringLiteral("Could not move %1 aside: %2")
                      .arg(displayNameText(operation.entry->name),
                           QString::fromLocal8Bit(::strerror(errno)));
            break;
        }
        operation.temp = temp;
        operation.stage = 1;
        progress.publish(displayNameText(operation.entry->name), i + 1, operations.size(),
                         0, 0, i + 1, operations.size(), 0, 0);
    }

    if (problem.isEmpty() && !cancelled) {
        for (qsizetype i = 0; i < operations.size(); ++i) {
            if (cancel.cancelled()) {
                cancelled = true;
                break;
            }
            Operation &operation = operations[i];
            if (renameNoReplace(directoryFd, operation.temp.constData(),
                                operation.entry->proposed.constData()) != 0) {
                problem = errno == EEXIST
                    ? QStringLiteral("%1 appeared before the rename reached it")
                          .arg(displayNameText(operation.entry->proposed))
                    : QStringLiteral("Could not rename to %1: %2")
                          .arg(displayNameText(operation.entry->proposed),
                               QString::fromLocal8Bit(::strerror(errno)));
                break;
            }
            operation.stage = 2;
            ++renamed;
        }
    }

    if (!problem.isEmpty() || cancelled) {
        QVector<QByteArray> remaining;
        const int restored = rollback(directoryFd, &operations, &remaining);
        closeDirectory();
        QJsonObject result{
            {QStringLiteral("cancelled"), cancelled},
            {QStringLiteral("failed"), !problem.isEmpty()},
            {QStringLiteral("renamed"), renamed},
            {QStringLiteral("restored"), restored},
            {QStringLiteral("plan"), QString::fromLatin1(plan.digest)},
            {QStringLiteral("summary"), summaryOf(plan)},
            {QStringLiteral("remaining"), bytesArray(remaining)},
            {QStringLiteral("notice"), progress.settle()},
        };
        if (!problem.isEmpty())
            result.insert(QStringLiteral("message"), problem);
        return Reply::ok(result);
    }

    closeDirectory();

    Journal journal;
    journal.token = QUuid::createUuid().toString(QUuid::WithoutBraces);
    journal.root = plan.settings.root;
    journal.rootDevice = openedRoot.device;
    journal.rootInode = openedRoot.inode;
    for (const Operation &operation : operations) {
        if (operation.stage != 2)
            continue;
        journal.entries.append(JournalEntry{operation.entry->name, operation.entry->proposed,
                                            operation.entry->stat.device,
                                            operation.entry->stat.inode,
                                            operation.entry->directory});
    }
    if (!journal.entries.isEmpty() && journal.entries.size() <= maxJournalEntries) {
        _journals.append(journal);
        while (_journals.size() > maxJournals)
            _journals.removeFirst();
    }

    QJsonObject result{
        {QStringLiteral("renamed"), renamed},
        {QStringLiteral("plan"), QString::fromLatin1(plan.digest)},
        {QStringLiteral("summary"), summaryOf(plan)},
        {QStringLiteral("notice"), progress.settle()},
        {QStringLiteral("undoToken"), journal.entries.isEmpty()
             ? QString() : journal.token},
    };
    return Reply::ok(result);
}

Reply BulkRenameService::undo(const QJsonObject &request, const CancelToken &cancel)
{
    // The journal is only trusted while the folder is still the
    // same inode it was recorded against and every renamed entry
    // still sits at its new name with its recorded inode; any
    // drift aborts as stale-undo before anything moves. The swap
    // is two-phase (aside to temp names, then to the old names)
    // with rollback, so a mid-undo failure restores entries
    // instead of leaving a renamed subset behind.
    const QString token = request.value(QStringLiteral("token")).toString();
    int index = -1;
    for (int i = 0; i < _journals.size(); ++i) {
        if (_journals[i].token == token) {
            index = i;
            break;
        }
    }
    if (index < 0)
        return Reply::fail(QStringLiteral("not-found"),
                           QStringLiteral("That rename is no longer available to undo"));
    const Journal journal = _journals[index];

    FileStat openedRoot;
    int openError = 0;
    const int openedFd = openDirectoryFd(journal.root, &openedRoot, &openError);
    if (openedFd < 0)
        return Reply::fail(QStringLiteral("failed"),
                           QStringLiteral("Could not open the folder"));
    FdGuard directoryGuard{openedFd};
    const int directoryFd = openedFd;
    const auto closeDirectory = [&]() {
        if (directoryGuard.fd >= 0) {
            ::close(directoryGuard.fd);
            directoryGuard.fd = -1;
        }
    };
    if (openedRoot.device != journal.rootDevice
        || openedRoot.inode != journal.rootInode) {
        closeDirectory();
        return Reply::fail(QStringLiteral("stale-undo"),
            QStringLiteral("The folder was replaced; this rename cannot be undone there"));
    }
    const AccessCheck directoryAccess = directoryModifiable(directoryFd);
    if (!directoryAccess.allowed) {
        closeDirectory();
        return Reply::fail(QStringLiteral("permission"),
            QStringLiteral("Undo is not permitted now: ") + directoryAccess.reason);
    }

    QVector<Candidate> candidates;
    candidates.reserve(journal.entries.size());
    for (const JournalEntry &entry : journal.entries) {
        const auto validName = [](const QByteArray &name) {
            return !name.isEmpty() && name != "." && name != ".."
                && !name.contains('/') && !name.contains('\0');
        };
        if (!validName(entry.toName) || !validName(entry.fromName)) {
            closeDirectory();
            return Reply::fail(QStringLiteral("stale-undo"),
                QStringLiteral("This undo journal does not describe immediate child names"));
        }
        FileStat current;
        int error = 0;
        if (!statAt(directoryFd, entry.toName.constData(), false, &current, &error)) {
            closeDirectory();
            return Reply::fail(QStringLiteral("stale-undo"),
                QStringLiteral("A renamed entry is no longer where this undo expects it"));
        }
        if (current.inode != entry.inode) {
            closeDirectory();
            return Reply::fail(QStringLiteral("stale-undo"),
                QStringLiteral("A renamed entry was replaced. Undo was not performed."));
        }
        Candidate candidate;
        candidate.name = entry.toName;
        candidate.proposed = entry.fromName;
        candidate.directory = entry.directory;
        candidate.stat = current;
        candidates.append(candidate);
    }

    QVector<Operation> operations;
    for (Candidate &candidate : candidates)
        operations.append(Operation{&candidate, {}, 0});

    int renamed = 0;
    int restored = 0;
    QString problem;
    QVector<QByteArray> remaining;

    for (qsizetype i = 0; i < operations.size(); ++i) {
        if (cancel.cancelled()) {
            problem = QStringLiteral("The undo was cancelled");
            break;
        }
        Operation &operation = operations[i];
        operation.temp = temporaryName(int(i));
        if (renameNoReplace(directoryFd, operation.entry->name.constData(),
                            operation.temp.constData()) != 0) {
            problem = QStringLiteral("Could not move %1 aside: %2")
                          .arg(displayNameText(operation.entry->name),
                               QString::fromLocal8Bit(::strerror(errno)));
            break;
        }
        operation.stage = 1;
    }
    if (problem.isEmpty()) {
        for (Operation &operation : operations) {
            if (renameNoReplace(directoryFd, operation.temp.constData(),
                                operation.entry->proposed.constData()) != 0) {
                problem = QStringLiteral("Could not restore %1: %2")
                              .arg(displayNameText(operation.entry->proposed),
                                   QString::fromLocal8Bit(::strerror(errno)));
                break;
            }
            operation.stage = 2;
            ++renamed;
        }
    }
    if (!problem.isEmpty()) {
        restored = rollback(directoryFd, &operations, &remaining);
        closeDirectory();
        return Reply::ok({
            {QStringLiteral("failed"), true},
            {QStringLiteral("renamed"), renamed},
            {QStringLiteral("restored"), restored},
            {QStringLiteral("remaining"), bytesArray(remaining)},
            {QStringLiteral("message"), problem},
        });
    }
    closeDirectory();
    _journals.remove(index);
    return Reply::ok({
        {QStringLiteral("renamed"), renamed},
        {QStringLiteral("summary"), QJsonObject{{QStringLiteral("changed"), renamed}}},
    });
}
