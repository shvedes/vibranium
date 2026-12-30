#include "backendtypes.h"

#include "pathkey.h"
#include "requestidentity.h"

#include <QJsonArray>

#include <charconv>
#include <variant>

namespace {

QString patternStamp(const ListingPattern &pattern)
{
    return QStringLiteral("%1:%2").arg(pattern.type).arg(pattern.pattern);
}

template<typename Number>
void appendNumber(QByteArray &out, Number value)
{
    char buffer[32];
    const auto result = std::to_chars(buffer, buffer + sizeof(buffer), value);
    out.append(buffer, result.ptr - buffer);
}

void appendBool(QByteArray &out, bool value)
{
    out += value ? "true" : "false";
}

void appendAdminEntryBody(QByteArray &out, const EntryFacts &facts)
{
    out += "\"name\":";
    appendJsonString(out, facts.name);
    out += ",\"path\":";
    appendJsonString(out, facts.path);
    out += ",\"isDir\":";
    appendBool(out, facts.isDir);
    out += ",\"isSymlink\":";
    appendBool(out, facts.isSymlink);
    out += ",\"broken\":";
    appendBool(out, facts.broken);
    out += ",\"size\":";
    appendNumber(out, facts.size);
    out += ",\"modified\":";
    appendNumber(out, facts.modified);
    out += ",\"created\":";
    appendNumber(out, facts.created);
    out += ",\"hidden\":";
    appendBool(out, facts.hidden);
    out += ",\"mime\":";
    appendJsonString(out, facts.mime);
    out += ",\"kind\":";
    appendJsonString(out, facts.kind);
    out += ",\"typeLabel\":";
    appendJsonString(out, facts.typeLabel);
    out += ",\"permissions\":";
    appendJsonString(out, facts.permissions);
    out += ",\"octal\":";
    appendJsonString(out, facts.octal);
    out += ",\"owner\":";
    appendJsonString(out, facts.owner);
    out += ",\"group\":";
    appendJsonString(out, facts.group);
    out += ",\"uid\":";
    appendNumber(out, facts.uid);
    out += ",\"gid\":";
    appendNumber(out, facts.gid);
    out += ",\"mode\":";
    appendNumber(out, facts.mode);
    out += ",\"readable\":";
    appendBool(out, facts.readable);
    out += ",\"writable\":";
    appendBool(out, facts.writable);
    out += ",\"executable\":";
    appendBool(out, facts.executable);
    out += ",\"executableEditable\":";
    appendBool(out, facts.executableEditable);
    out += ",\"target\":";
    appendJsonString(out, facts.target);
    out += ",\"isGitRepo\":";
    appendBool(out, facts.isGitRepo);
    out += ",\"isEmpty\":";
    appendBool(out, facts.isEmpty);
}

void appendListingEntry(QByteArray &out, const ListingEntry &entry)
{
    out += '{';
    if (entry.standard)
        appendEntryBody(out, entry.facts);
    else
        appendAdminEntryBody(out, entry.facts);
    if (entry.hasPending) {
        out += ",\"pending\":";
        appendBool(out, entry.pending);
    }
    if (entry.hasRequestId) {
        out += ",\"requestId\":";
        out += vb::ipc::encodeId(entry.requestId);
    }
    if (entry.hasOutputPath) {
        out += ",\"outputPath\":";
        appendJsonString(out, entry.outputPath);
    }
    out += '}';
}

QJsonArray entriesToJsonArray(const QVector<ListingEntry> &entries)
{
    QJsonArray array;
    for (const ListingEntry &entry : entries)
        array.append(listingEntryToJsonObject(entry));
    return array;
}

template<typename Get, typename Has>
ListingOrder parseOrder(Get get, Has has)
{
    ListingOrder order;
    const bool hasSort = has("sortKey") || has("sortDescending")
        || has("foldersFirst") || has("hiddenLast");
    const QJsonValue patterns = get("filterPatterns");
    const bool hasSize = has("minSize") || has("maxSize");
    if (!hasSort && !patterns.isArray() && !hasSize)
        return order;
    order.active = true;
    const QString key = get("sortKey").toString();
    if (key == QLatin1String("size") || key == QLatin1String("modified")
        || key == QLatin1String("created") || key == QLatin1String("type"))
        order.key = key;
    order.descending = get("sortDescending").toBool();
    order.foldersFirst = get("foldersFirst").toBool(true);
    order.hiddenLast = get("hiddenLast").toBool();
    if (hasSize) {
        order.minSize = get("minSize").toInteger(-1);
        order.maxSize = get("maxSize").toInteger(-1);
    }
    if (patterns.isArray()) {
        for (const QJsonValue &entry : patterns.toArray()) {
            const QJsonObject pattern = entry.toObject();
            order.patterns.append(
                {quint32(pattern.value(QStringLiteral("type")).toInt()),
                 pattern.value(QStringLiteral("pattern")).toString()});
        }
    }
    return order;
}

ListingPathIdentity parsePath(const QJsonValue &pathValue, bool hasKey,
                              const QJsonValue &keyValue)
{
    ListingPathIdentity path;
    path.pathFieldString = pathValue.toString();
    if (hasKey) {
        if (keyValue.isString()
            && decodePathKey(keyValue.toString().toLatin1(), &path.rawPath)) {
            path.localState = ListingPathIdentity::LocalState::Ready;
            path.requested = displayPathText(path.rawPath);
        } else {
            path.localState = ListingPathIdentity::LocalState::InvalidKey;
            path.requested = QString();
        }
        return path;
    }
    path.requested = requestPathText(pathValue);
    if (decodeRequestPath(pathValue, &path.rawPath))
        path.localState = ListingPathIdentity::LocalState::Ready;
    else
        path.localState = ListingPathIdentity::LocalState::InvalidField;
    return path;
}

template<typename Get, typename Has>
ListingRequest parseListing(Get get, Has has, bool interactive)
{
    ListingRequest request;
    request.path = parsePath(get("path"), has("pathKey"), get("pathKey"));
    request.showHidden = get("showHidden").toBool();
    request.username = get("username").toString();
    request.password = get("password").toString();
    request.stream = get("stream").toBool();
    request.watchSlot = get("watchSlot").toString();
    const QJsonValue cursor = get("cursor");
    if (cursor.isUndefined() || cursor.isNull()) {
        request.cursorState = ListingRequest::CursorState::Absent;
    } else if (!cursor.isString()
               || !decodePathKey(cursor.toString().toLatin1(), &request.cursorPath)) {
        request.cursorState = ListingRequest::CursorState::Invalid;
    } else {
        request.cursorState = ListingRequest::CursorState::Valid;
    }
    request.snapshot = get("snapshot").toString();
    request.limit = get("limit").toInteger(20000);
    request.order = parseOrder(get, has);
    request.replaceKey = get("replaceKey").toString();
    request.interactive = interactive;
    return request;
}

template<typename Get>
UnwatchRequest parseUnwatch(Get get, bool interactive)
{
    UnwatchRequest request;
    request.watchSlot = get("watchSlot").toString();
    request.replaceKey = get("replaceKey").toString();
    request.interactive = interactive;
    return request;
}

template<typename Get, typename Has>
std::optional<ListingCommandRequest> parseCommand(const QString &command, Get get,
                                                  Has has, bool interactive)
{
    if (command == QLatin1String("list"))
        return ListingCommandRequest(parseListing(get, has, interactive));
    if (command == QLatin1String("unwatch"))
        return ListingCommandRequest(parseUnwatch(get, interactive));
    return std::nullopt;
}

} // namespace

QString ListingOrder::stamp() const
{
    QStringList parts{key, descending ? QStringLiteral("1") : QStringLiteral("0"),
                      foldersFirst ? QStringLiteral("1") : QStringLiteral("0"),
                      hiddenLast ? QStringLiteral("1") : QStringLiteral("0"),
                      QStringLiteral("%1:%2").arg(minSize).arg(maxSize)};
    for (const ListingPattern &pattern : patterns)
        parts.append(patternStamp(pattern));
    return parts.join(QLatin1Char('|'));
}

std::optional<ListingCommandRequest> listingCommandFromJson(const QJsonObject &request)
{
    const auto get = [&request](const char *key) {
        return request.value(QLatin1String(key));
    };
    const auto has = [&request](const char *key) {
        return request.contains(QLatin1String(key));
    };
    return parseCommand(request.value(QStringLiteral("cmd")).toString(), get, has,
                        request.value(QStringLiteral("interactive")).toBool());
}

std::optional<ListingCommandRequest> listingCommandFromVariant(const QString &command,
                                                               const QVariantMap &args)
{
    const auto get = [&args](const char *key) {
        const auto it = args.constFind(QLatin1String(key));
        if (it == args.constEnd() || !it.value().isValid())
            return QJsonValue(QJsonValue::Undefined);
        return QJsonValue::fromVariant(it.value());
    };
    const auto has = [&args](const char *key) {
        const auto it = args.constFind(QLatin1String(key));
        return it != args.constEnd() && it.value().isValid();
    };
    // QML callers are always interactive, exactly like the old bridge request
    // that inserted interactive=true after copying the argument map.
    return parseCommand(command, get, has, true);
}

qsizetype listingRequestWireSize(const ListingCommandRequest &request)
{
    if (const auto *unwatch = std::get_if<UnwatchRequest>(&request))
        return 96 + unwatch->watchSlot.toUtf8().size() + unwatch->replaceKey.toUtf8().size();
    const ListingRequest &list = std::get<ListingRequest>(request);
    qsizetype size = 256;
    size += list.path.requested.toUtf8().size();
    size += list.path.pathFieldString.toUtf8().size();
    size += list.path.rawPath.size();
    size += list.username.toUtf8().size();
    size += list.password.toUtf8().size();
    size += list.watchSlot.toUtf8().size();
    size += list.snapshot.toUtf8().size();
    size += list.replaceKey.toUtf8().size();
    size += list.cursorPath.size();
    size += list.order.key.toUtf8().size();
    for (const ListingPattern &pattern : list.order.patterns)
        size += 32 + pattern.pattern.toUtf8().size();
    return size;
}

QJsonObject searchEntryToJsonObject(const EntryFacts &facts)
{
    ListingEntry entry;
    entry.facts = facts;
    entry.standard = true;
    return listingEntryToJsonObject(entry);
}

QJsonObject listingEntryToJsonObject(const ListingEntry &entry)
{
    const EntryFacts &facts = entry.facts;
    QJsonObject object;
    object.insert(QStringLiteral("name"), facts.name);
    object.insert(QStringLiteral("path"), facts.path);
    // Only local entries have raw path bytes; a remote URI is identified by
    // its path and must not carry an empty path key that shadows it.
    if (entry.standard && !facts.pathBytes.isEmpty())
        object.insert(QStringLiteral("pathKey"),
                      QString::fromLatin1(pathKeyOf(facts.pathBytes)));
    object.insert(QStringLiteral("isDir"), facts.isDir);
    object.insert(QStringLiteral("isSymlink"), facts.isSymlink);
    if (entry.standard)
        object.insert(QStringLiteral("isRegular"), facts.isRegular);
    object.insert(QStringLiteral("broken"), facts.broken);
    object.insert(QStringLiteral("size"), double(facts.size));
    object.insert(QStringLiteral("modified"), double(facts.modified));
    object.insert(QStringLiteral("hidden"), facts.hidden);
    object.insert(QStringLiteral("mime"), facts.mime);
    object.insert(QStringLiteral("kind"), facts.kind);
    object.insert(QStringLiteral("typeLabel"), facts.typeLabel);
    object.insert(QStringLiteral("permissions"), facts.permissions);
    object.insert(QStringLiteral("octal"), facts.octal);
    object.insert(QStringLiteral("owner"), facts.owner);
    object.insert(QStringLiteral("group"), facts.group);
    object.insert(QStringLiteral("uid"), double(facts.uid));
    object.insert(QStringLiteral("gid"), double(facts.gid));
    object.insert(QStringLiteral("created"), double(facts.created));
    object.insert(QStringLiteral("mode"), double(facts.mode));
    object.insert(QStringLiteral("readable"), facts.readable);
    object.insert(QStringLiteral("writable"), facts.writable);
    object.insert(QStringLiteral("executable"), facts.executable);
    object.insert(QStringLiteral("executableEditable"), facts.executableEditable);
    object.insert(QStringLiteral("target"), facts.target);
    object.insert(QStringLiteral("isGitRepo"), facts.isGitRepo);
    object.insert(QStringLiteral("gitStatus"), int(facts.gitStatus));
    object.insert(QStringLiteral("gitStaged"), int(facts.gitStaged));
    object.insert(QStringLiteral("gitUnstaged"), int(facts.gitUnstaged));
    if (!facts.gitCounts.isEmpty())
        object.insert(QStringLiteral("gitCounts"), facts.gitCounts);
    if (!facts.gitStagedCounts.isEmpty())
        object.insert(QStringLiteral("gitStagedCounts"), facts.gitStagedCounts);
    if (!facts.gitUnstagedCounts.isEmpty())
        object.insert(QStringLiteral("gitUnstagedCounts"), facts.gitUnstagedCounts);
    object.insert(QStringLiteral("isEmpty"), facts.isEmpty);
    if (entry.hasPending)
        object.insert(QStringLiteral("pending"), entry.pending);
    if (entry.hasRequestId)
        object.insert(QStringLiteral("requestId"), entry.requestId);
    if (entry.hasOutputPath)
        object.insert(QStringLiteral("outputPath"), entry.outputPath);
    return object;
}

QByteArray listingResultToJson(const ListingResult &result)
{
    QByteArray out;
    // Large folders have thousands of rows, so the JSON is written straight
    // into one buffer sized for an average row.
    out.reserve(result.entries.size() * 420 + 512);
    // Admin listings carry only the fields the root session can fill.
    if (result.source == ListingSource::Admin) {
        out += "{\"path\":";
        appendJsonString(out, result.path);
        out += ",\"writable\":";
        appendBool(out, result.writable);
        out += ",\"writableReason\":";
        appendJsonString(out, result.writableReason);
        out += ",\"writableState\":";
        appendJsonString(out, result.writableState);
        out += ",\"entries\":[";
        for (qsizetype i = 0; i < result.entries.size(); ++i) {
            if (i > 0)
                out += ',';
            appendListingEntry(out, result.entries.at(i));
        }
        out += "],\"stats\":{\"folders\":";
        appendNumber(out, result.stats.folders);
        out += ",\"files\":";
        appendNumber(out, result.stats.files);
        out += ",\"bytes\":";
        appendNumber(out, result.stats.bytes);
        out += "},\"freeBytes\":";
        appendNumber(out, result.freeBytes);
        out += ",\"truncated\":";
        appendBool(out, result.truncated);
        out += ",\"admin\":true}";
        return out;
    }

    out += '{';
    if (result.hasEntries) {
        out += "\"entries\":[";
        for (qsizetype i = 0; i < result.entries.size(); ++i) {
            if (i > 0)
                out += ',';
            appendListingEntry(out, result.entries.at(i));
        }
        out += "],";
    }
    out += "\"path\":";
    appendJsonString(out, result.path);
    // Only local listings have path keys, paging and server-side ordering.
    if (result.source == ListingSource::Local) {
        out += ",\"pathKey\":";
        appendJsonString(out, result.pathKey);
        out += ",\"name\":";
        appendJsonString(out, result.name);
        out += ",\"parent\":";
        appendJsonString(out, result.parent);
        out += ",\"parentKey\":";
        appendJsonString(out, result.parentKey);
        out += ",\"rootKey\":";
        appendJsonString(out, result.rootKey);
        out += ",\"owner\":";
        appendJsonString(out, result.owner);
        out += ",\"group\":";
        appendJsonString(out, result.group);
        out += ",\"streamed\":";
        out += result.streamed ? "true" : "false";
        out += ",\"truncated\":";
        appendBool(out, result.truncated);
        out += ",\"hasMore\":";
        appendBool(out, result.hasMore);
        out += ",\"snapshot\":";
        appendJsonString(out, result.snapshot);
        out += ",\"cursor\":";
        appendJsonString(out, result.cursor);
        if (result.ordered) {
            out += ",\"sorted\":true,\"filtered\":";
            appendBool(out, result.filtered);
        }
        out += ",\"showHidden\":";
        appendBool(out, result.showHidden);
        out += ",\"writable\":";
        appendBool(out, result.writable);
        out += ",\"writableReason\":";
        appendJsonString(out, result.writableReason);
        out += ",\"writableState\":";
        appendJsonString(out, result.writableState);
        out += ",\"inGitRepo\":";
        appendBool(out, result.inGitRepo);
        out += ",\"freeBytes\":";
        appendNumber(out, result.freeBytes);
        out += ",\"totalBytes\":";
        appendNumber(out, result.totalBytes);
    } else {
        out += ",\"name\":";
        appendJsonString(out, result.name);
        out += ",\"parent\":";
        appendJsonString(out, result.parent);
        out += ",\"owner\":";
        appendJsonString(out, result.owner);
        out += ",\"group\":";
        appendJsonString(out, result.group);
        out += ",\"streamed\":";
        appendBool(out, result.streamed);
        out += ",\"truncated\":";
        appendBool(out, result.truncated);
        out += ",\"showHidden\":";
        appendBool(out, result.showHidden);
        out += ",\"writable\":";
        appendBool(out, result.writable);
        out += ",\"writableReason\":";
        appendJsonString(out, result.writableReason);
        out += ",\"writableState\":";
        appendJsonString(out, result.writableState);
        out += ",\"freeBytes\":";
        appendNumber(out, result.freeBytes);
        out += ",\"totalBytes\":";
        appendNumber(out, result.totalBytes);
        out += ",\"remote\":true";
    }
    out += ",\"stats\":{\"folders\":";
    appendNumber(out, result.stats.folders);
    out += ",\"files\":";
    appendNumber(out, result.stats.files);
    out += ",\"bytes\":";
    appendNumber(out, result.stats.bytes);
    out += "}}";
    return out;
}

QByteArray listingEntriesBodyJson(const QVector<ListingEntry> &entries)
{
    QByteArray body;
    body.reserve(entries.size() * 420 + 16);
    body += "\"entries\":[";
    for (qsizetype i = 0; i < entries.size(); ++i) {
        if (i > 0)
            body += ',';
        appendListingEntry(body, entries.at(i));
    }
    body += ']';
    return body;
}

QByteArray listingBatchEventJsonLine(const ListingBatchEvent &event)
{
    QByteArray line;
    line.reserve(event.entries.size() * 420 + 64);
    line += "{\"id\":";
    line += vb::ipc::encodeId(event.id);
    line += ",\"event\":\"entries\",";
    line += listingEntriesBodyJson(event.entries);
    line += "}\n";
    return line;
}

QJsonObject listingBatchEventToJsonObject(const ListingBatchEvent &event)
{
    return QJsonObject{{QStringLiteral("id"), event.id},
                       {QStringLiteral("event"), QStringLiteral("entries")},
                       {QStringLiteral("entries"), entriesToJsonArray(event.entries)}};
}

QJsonObject listingServiceEventToJsonObject(const ListingServiceEvent &event)
{
    if (const auto *changed = std::get_if<ListingChangedEvent>(&event)) {
        QJsonObject object{{QStringLiteral("event"), QStringLiteral("changed")},
                           {QStringLiteral("path"), changed->path},
                           {QStringLiteral("pathKey"), changed->pathKey}};
        if (changed->hasUpdate) {
            object.insert(QStringLiteral("entries"),
                          entriesToJsonArray(changed->entries));
            QJsonArray removed;
            for (const QString &key : changed->removed)
                removed.append(key);
            object.insert(QStringLiteral("removed"), removed);
            if (changed->hasFreeBytes)
                object.insert(QStringLiteral("freeBytes"), changed->freeBytes);
        }
        return object;
    }
    const auto &outputs = std::get<ListingStagedOutputsEvent>(event);
    return QJsonObject{{QStringLiteral("event"), QStringLiteral("stagedOutputs")},
                       {QStringLiteral("path"), outputs.path},
                       {QStringLiteral("pathKey"), outputs.pathKey},
                       {QStringLiteral("entries"), entriesToJsonArray(outputs.entries)}};
}

Reply listingCommandResultToReply(const ListingCommandResult &result)
{
    if (const auto *error = std::get_if<BackendError>(&result))
        return Reply::fail(error->code, error->message);
    if (std::holds_alternative<UnwatchResult>(result))
        return Reply::ok();
    return Reply::okJson(listingResultToJson(std::get<ListingResult>(result)));
}

bool listingEntryEquals(const ListingEntry &a, const ListingEntry &b)
{
    const EntryFacts &x = a.facts;
    const EntryFacts &y = b.facts;
    return a.standard == b.standard
        && a.hasPending == b.hasPending
        && a.pending == b.pending
        && a.hasRequestId == b.hasRequestId
        && a.requestId == b.requestId
        && a.hasOutputPath == b.hasOutputPath
        && a.outputPath == b.outputPath
        && x.name == y.name
        && x.path == y.path
        && x.pathBytes == y.pathBytes
        && x.mime == y.mime
        && x.kind == y.kind
        && x.typeLabel == y.typeLabel
        && x.permissions == y.permissions
        && x.octal == y.octal
        && x.owner == y.owner
        && x.group == y.group
        && x.target == y.target
        && x.size == y.size
        && x.modified == y.modified
        && x.created == y.created
        && x.accessed == y.accessed
        && x.inode == y.inode
        && x.links == y.links
        && x.uid == y.uid
        && x.gid == y.gid
        && x.mode == y.mode
        && x.isDir == y.isDir
        && x.isRegular == y.isRegular
        && x.isSymlink == y.isSymlink
        && x.broken == y.broken
        && x.hidden == y.hidden
        && x.readable == y.readable
        && x.writable == y.writable
        && x.executable == y.executable
        && x.executableEditable == y.executableEditable
        && x.isGitRepo == y.isGitRepo
        && x.gitStatus == y.gitStatus
        && x.gitStaged == y.gitStaged
        && x.gitUnstaged == y.gitUnstaged
        && x.gitCounts == y.gitCounts
        && x.gitStagedCounts == y.gitStagedCounts
        && x.gitUnstagedCounts == y.gitUnstagedCounts
        && x.isEmpty == y.isEmpty;
}
