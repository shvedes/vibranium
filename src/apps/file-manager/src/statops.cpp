#include "backendtypes.h"

#include "deviceservice.h"
#include "pathkey.h"
#include "remoteservice.h"
#include "requestidentity.h"

#include <QJsonArray>

#include <variant>

namespace {

using Get = std::function<QJsonValue(const char *)>;
using Has = std::function<bool(const char *)>;

OperationPathField parsePathField(const std::function<QJsonValue(const char *)> &get,
                                  const std::function<bool(const char *)> &has,
                                  const char *field, const char *keyField)
{
    OperationPathField out;
    const QJsonValue value = get(field);
    out.fieldString = value.toString();
    if (has(keyField)) {
        const QJsonValue key = get(keyField);
        if (key.isString()
            && decodePathKey(key.toString().toLatin1(), &out.rawPath)) {
            out.localState = OperationPathField::LocalState::Ready;
            out.requested = displayPathText(out.rawPath);
        } else {
            out.localState = OperationPathField::LocalState::InvalidKey;
            out.requested = QString();
        }
        return out;
    }
    out.requested = requestPathText(value);
    if (decodeRequestPath(value, &out.rawPath))
        out.localState = OperationPathField::LocalState::Ready;
    else
        out.localState = OperationPathField::LocalState::InvalidField;
    return out;
}

QVector<OperationPathValue> parsePathArray(const std::function<QJsonValue(const char *)> &get,
                                           const char *field)
{
    QVector<OperationPathValue> out;
    const QJsonArray values = get(field).toArray();
    out.reserve(values.size());
    for (const QJsonValue &value : values) {
        OperationPathValue item;
        item.display = requestPathText(value);
        item.valid = decodeRequestPath(value, &item.rawPath);
        if (!item.valid)
            item.rawPath.clear();
        out.append(std::move(item));
    }
    return out;
}

QHash<QString, QString> parseRenames(const std::function<QJsonValue(const char *)> &get)
{
    QHash<QString, QString> renames;
    const QJsonObject object = get("renames").toObject();
    for (auto it = object.constBegin(); it != object.constEnd(); ++it)
        renames.insert(it.key(), it.value().toString());
    return renames;
}

template<typename GetFn, typename HasFn>
std::optional<StatOperationRequest> parseCommand(const QString &command, GetFn get, HasFn has,
                                                  bool interactive)
{
    // Fields are copied as sent. Path rules are checked by the backend when
    // the operation runs.
    const auto parseField = [&](const char *field, const char *keyField) {
        return parsePathField(get, has, field, keyField);
    };
    if (command == QLatin1String("stat")) {
        StatRequest request;
        request.path = parseField("path", "pathKey");
        request.countChildren = get("countChildren").toBool();
        request.username = get("username").toString();
        request.password = get("password").toString();
        request.replaceKey = get("replaceKey").toString();
        request.interactive = interactive;
        return StatOperationRequest(request);
    }
    if (command == QLatin1String("capabilities")) {
        CapabilitiesRequest request;
        request.path = parseField("path", "pathKey");
        request.replaceKey = get("replaceKey").toString();
        request.interactive = interactive;
        return StatOperationRequest(request);
    }
    if (command == QLatin1String("usage")) {
        UsageRequest request;
        request.path = parseField("path", "pathKey");
        request.replaceKey = get("replaceKey").toString();
        request.interactive = interactive;
        return StatOperationRequest(request);
    }
    // mkdir and newFile differ only in the kind of entry they create.
    if (command == QLatin1String("mkdir") || command == QLatin1String("newFile")) {
        CreateEntryRequest request;
        request.path = parseField("path", "pathKey");
        request.file = command == QLatin1String("newFile");
        request.replaceKey = get("replaceKey").toString();
        request.interactive = interactive;
        return StatOperationRequest(request);
    }
    if (command == QLatin1String("rename")) {
        RenameEntryRequest request;
        request.path = parseField("path", "pathKey");
        request.name = get("name").toString();
        request.replaceKey = get("replaceKey").toString();
        request.interactive = interactive;
        return StatOperationRequest(request);
    }
    if (command == QLatin1String("setExecutable")) {
        SetExecutableRequest request;
        request.path = parseField("path", "pathKey");
        request.executable = get("executable").toBool();
        request.replaceKey = get("replaceKey").toString();
        request.interactive = interactive;
        return StatOperationRequest(request);
    }
    if (command == QLatin1String("conflicts")) {
        ConflictsRequest request;
        request.destination = parseField("destination", "destinationKey");
        request.sources = parsePathArray(get, "sources");
        request.replaceKey = get("replaceKey").toString();
        request.interactive = interactive;
        return StatOperationRequest(request);
    }
    if (command == QLatin1String("copy") || command == QLatin1String("move")) {
        TransferRequest request;
        // A move is a copy that removes its source. It is asked for either by name
        // or with "cut" on a copy.
        request.moveCommand = command == QLatin1String("move");
        request.cutFlag = get("cut").toBool();
        request.overwrite = get("overwrite").toBool();
        const QJsonArray overwritePaths = get("overwritePaths").toArray();
        for (const QJsonValue &value : overwritePaths) {
            if (value.isString() && !value.toString().isEmpty())
                request.overwritePaths.append(value.toString());
        }
        const QJsonArray skipPaths = get("skipPaths").toArray();
        for (const QJsonValue &value : skipPaths) {
            if (value.isString() && !value.toString().isEmpty())
                request.skipPaths.append(value.toString());
        }
        request.destination = parseField("destination", "destinationKey");
        request.sources = parsePathArray(get, "sources");
        request.renames = parseRenames(get);
        request.replaceKey = get("replaceKey").toString();
        request.interactive = interactive;
        return StatOperationRequest(request);
    }
    if (command == QLatin1String("trash")) {
        TrashRequest request;
        request.paths = parsePathArray(get, "paths");
        request.replaceKey = get("replaceKey").toString();
        request.interactive = interactive;
        return StatOperationRequest(request);
    }
    if (command == QLatin1String("trashList")) {
        TrashListRequest request;
        request.replaceKey = get("replaceKey").toString();
        request.interactive = interactive;
        return StatOperationRequest(request);
    }
    if (command == QLatin1String("restoreTrash")) {
        RestoreTrashRequest request;
        request.paths = parsePathArray(get, "paths");
        request.replaceKey = get("replaceKey").toString();
        request.interactive = interactive;
        return StatOperationRequest(request);
    }
    if (command == QLatin1String("emptyTrash")) {
        EmptyTrashRequest request;
        request.replaceKey = get("replaceKey").toString();
        request.interactive = interactive;
        return StatOperationRequest(request);
    }
    if (command == QLatin1String("delete")) {
        DeleteRequest request;
        request.paths = parsePathArray(get, "paths");
        request.replaceKey = get("replaceKey").toString();
        request.interactive = interactive;
        return StatOperationRequest(request);
    }
    if (command == QLatin1String("shred")) {
        ShredRequest request;
        request.paths = parsePathArray(get, "paths");
        // Missing options fall back to three passes and wipesync removal.
        const QJsonValue iterations = get("iterations");
        request.iterations = iterations.isDouble() ? int(iterations.toDouble()) : 3;
        request.zero = get("zero").toBool();
        request.remove = get("remove").toBool(true);
        request.removeMode = get("removeMode").toString().trimmed();
        if (request.removeMode.isEmpty())
            request.removeMode = QStringLiteral("wipesync");
        request.size = get("size").toString().trimmed();
        request.randomSource = get("randomSource").toString().trimmed();
        request.force = get("force").toBool();
        request.exact = get("exact").toBool();
        request.replaceKey = get("replaceKey").toString();
        request.interactive = interactive;
        return StatOperationRequest(request);
    }
    return std::nullopt;
}

QJsonObject summaryObject(const OperationSummary &summary)
{
    return QJsonObject{
        {QStringLiteral("files"), double(summary.files)},
        {QStringLiteral("folders"), double(summary.folders)},
        {QStringLiteral("bytes"), double(summary.bytes)},
        {QStringLiteral("exact"), summary.exact},
        {QStringLiteral("durationMs"), double(summary.durationMs)},
        {QStringLiteral("averageBytesPerSecond"), summary.averageBytesPerSecond},
    };
}

QJsonObject failureObject(const OperationFailure &failure)
{
    QJsonObject object;
    object.insert(QStringLiteral("path"), failure.path);
    if (failure.hasPathKey)
        object.insert(QStringLiteral("pathKey"), failure.pathKey);
    object.insert(QStringLiteral("message"), failure.message);
    if (failure.hasRecoveryPathKey)
        object.insert(QStringLiteral("recoveryPathKey"), failure.recoveryPathKey);
    if (failure.hasCounts) {
        object.insert(QStringLiteral("files"), double(failure.files));
        object.insert(QStringLiteral("folders"), double(failure.folders));
    }
    return object;
}

QJsonArray stringArray(const QStringList &values)
{
    QJsonArray array;
    for (const QString &value : values)
        array.append(value);
    return array;
}

QJsonArray failureArray(const QVector<OperationFailure> &failures)
{
    QJsonArray array;
    for (const OperationFailure &failure : failures)
        array.append(failureObject(failure));
    return array;
}

QJsonObject entryResultObject(const ListingEntry &entry)
{
    QJsonObject object;
    object.insert(QStringLiteral("entry"), listingEntryToJsonObject(entry));
    return object;
}

void appendList(QJsonObject *object, const QString &key, const QStringList &values)
{
    object->insert(key, stringArray(values));
}

} // namespace

OperationSummary operationSummaryTyped(qint64 files, qint64 folders, qint64 bytes,
                                       qint64 durationMs, bool exact)
{
    OperationSummary summary;
    summary.files = files;
    summary.folders = folders;
    summary.bytes = bytes;
    summary.exact = exact;
    summary.durationMs = durationMs;
    summary.averageBytesPerSecond = durationMs > 0
        ? double(bytes) * 1000 / double(durationMs) : 0.0;
    return summary;
}

std::optional<StatOperationRequest> statOperationCommandFromJson(const QJsonObject &request)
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

std::optional<StatOperationRequest> statOperationCommandFromVariant(const QString &command,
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
    return parseCommand(command, get, has, true);
}

qsizetype statOperationRequestWireSize(const StatOperationRequest &request)
{
    auto fieldSize = [](const OperationPathField &path) {
        return 128 + path.requested.toUtf8().size() + path.fieldString.toUtf8().size()
            + path.rawPath.size();
    };
    auto valuesSize = [](const QVector<OperationPathValue> &values) {
        qsizetype total = 64;
        for (const OperationPathValue &value : values)
            total += 64 + value.display.toUtf8().size() + value.rawPath.size();
        return total;
    };
    return std::visit([&](const auto &value) -> qsizetype {
        using T = std::decay_t<decltype(value)>;
        qsizetype size = 256 + value.replaceKey.toUtf8().size();
        if constexpr (std::is_same_v<T, StatRequest>) {
            size += fieldSize(value.path) + value.username.toUtf8().size()
                + value.password.toUtf8().size();
        } else if constexpr (std::is_same_v<T, CapabilitiesRequest>
                             || std::is_same_v<T, UsageRequest>
                             || std::is_same_v<T, CreateEntryRequest>) {
            size += fieldSize(value.path);
        } else if constexpr (std::is_same_v<T, RenameEntryRequest>) {
            size += fieldSize(value.path) + value.name.toUtf8().size();
        } else if constexpr (std::is_same_v<T, SetExecutableRequest>) {
            size += fieldSize(value.path);
        } else if constexpr (std::is_same_v<T, ConflictsRequest>) {
            size += fieldSize(value.destination) + valuesSize(value.sources);
        } else if constexpr (std::is_same_v<T, TransferRequest>) {
            size += fieldSize(value.destination) + valuesSize(value.sources);
            for (auto it = value.renames.constBegin(); it != value.renames.constEnd(); ++it)
                size += 64 + it.key().toUtf8().size() + it.value().toUtf8().size();
            for (const QString &path : value.overwritePaths)
                size += 64 + path.toUtf8().size();
            for (const QString &path : value.skipPaths)
                size += 64 + path.toUtf8().size();
        } else if constexpr (std::is_same_v<T, TrashRequest>
                             || std::is_same_v<T, RestoreTrashRequest>
                             || std::is_same_v<T, DeleteRequest>) {
            size += valuesSize(value.paths);
        } else if constexpr (std::is_same_v<T, ShredRequest>) {
            size += valuesSize(value.paths) + value.size.toUtf8().size()
                + value.randomSource.toUtf8().size() + value.removeMode.toUtf8().size();
        }
        return size;
    }, request);
}

QString statOperationCommand(const StatOperationRequest &request)
{
    if (std::holds_alternative<StatRequest>(request))
        return QStringLiteral("stat");
    if (std::holds_alternative<CapabilitiesRequest>(request))
        return QStringLiteral("capabilities");
    if (std::holds_alternative<UsageRequest>(request))
        return QStringLiteral("usage");
    if (const auto *create = std::get_if<CreateEntryRequest>(&request))
        return create->file ? QStringLiteral("newFile") : QStringLiteral("mkdir");
    if (std::holds_alternative<RenameEntryRequest>(request))
        return QStringLiteral("rename");
    if (std::holds_alternative<SetExecutableRequest>(request))
        return QStringLiteral("setExecutable");
    if (std::holds_alternative<ConflictsRequest>(request))
        return QStringLiteral("conflicts");
    if (const auto *transfer = std::get_if<TransferRequest>(&request))
        return transfer->moveCommand ? QStringLiteral("move") : QStringLiteral("copy");
    if (std::holds_alternative<TrashRequest>(request))
        return QStringLiteral("trash");
    if (std::holds_alternative<TrashListRequest>(request))
        return QStringLiteral("trashList");
    if (std::holds_alternative<RestoreTrashRequest>(request))
        return QStringLiteral("restoreTrash");
    if (std::holds_alternative<EmptyTrashRequest>(request))
        return QStringLiteral("emptyTrash");
    if (std::holds_alternative<ShredRequest>(request))
        return QStringLiteral("shred");
    return QStringLiteral("delete");
}

QString statOperationReplaceKey(const StatOperationRequest &request)
{
    return std::visit([](const auto &value) { return value.replaceKey; }, request);
}

bool statOperationInteractive(const StatOperationRequest &request)
{
    return std::visit([](const auto &value) { return value.interactive; }, request);
}

bool statOperationUsesAdminSession(const StatOperationRequest &request)
{
    if (const auto *stat = std::get_if<StatRequest>(&request))
        return DeviceService::isAdminPath(stat->path.requested);
    if (const auto *caps = std::get_if<CapabilitiesRequest>(&request))
        return DeviceService::isAdminPath(caps->path.requested);
    if (const auto *usage = std::get_if<UsageRequest>(&request))
        return DeviceService::isAdminPath(usage->path.requested);
    if (const auto *create = std::get_if<CreateEntryRequest>(&request))
        return DeviceService::isAdminPath(create->path.requested);
    if (const auto *rename = std::get_if<RenameEntryRequest>(&request))
        return DeviceService::isAdminPath(rename->path.requested);
    if (const auto *exec = std::get_if<SetExecutableRequest>(&request))
        return DeviceService::isAdminPath(exec->path.requested);
    if (const auto *transfer = std::get_if<TransferRequest>(&request)) {
        if (DeviceService::isAdminPath(transfer->destination.requested))
            return true;
        for (const OperationPathValue &source : transfer->sources) {
            if (DeviceService::isAdminPath(source.display))
                return true;
        }
        return false;
    }
    if (const auto *remove = std::get_if<DeleteRequest>(&request)) {
        for (const OperationPathValue &path : remove->paths) {
            if (DeviceService::isAdminPath(path.display))
                return true;
        }
    }
    if (const auto *shred = std::get_if<ShredRequest>(&request)) {
        for (const OperationPathValue &path : shred->paths) {
            if (DeviceService::isAdminPath(path.display))
                return true;
        }
    }
    return false;
}

bool statOperationTouchesRemote(const StatOperationRequest &request)
{
    const auto remoteField = [](const OperationPathField &path) {
        return RemoteService::isRemoteUri(path.requested);
    };
    const auto remoteValues = [](const QVector<OperationPathValue> &values) {
        for (const OperationPathValue &value : values) {
            if (RemoteService::isRemoteUri(value.display))
                return true;
        }
        return false;
    };
    if (const auto *stat = std::get_if<StatRequest>(&request))
        return remoteField(stat->path);
    if (const auto *caps = std::get_if<CapabilitiesRequest>(&request))
        return remoteField(caps->path);
    if (const auto *usage = std::get_if<UsageRequest>(&request))
        return remoteField(usage->path);
    if (const auto *create = std::get_if<CreateEntryRequest>(&request))
        return remoteField(create->path);
    if (const auto *rename = std::get_if<RenameEntryRequest>(&request))
        return remoteField(rename->path);
    if (const auto *exec = std::get_if<SetExecutableRequest>(&request))
        return remoteField(exec->path);
    if (const auto *conflicts = std::get_if<ConflictsRequest>(&request))
        return remoteField(conflicts->destination) || remoteValues(conflicts->sources);
    if (const auto *transfer = std::get_if<TransferRequest>(&request))
        return remoteField(transfer->destination) || remoteValues(transfer->sources);
    if (const auto *trash = std::get_if<TrashRequest>(&request))
        return remoteValues(trash->paths);
    if (const auto *restore = std::get_if<RestoreTrashRequest>(&request))
        return remoteValues(restore->paths);
    if (const auto *remove = std::get_if<DeleteRequest>(&request))
        return remoteValues(remove->paths);
    if (const auto *shred = std::get_if<ShredRequest>(&request))
        return remoteValues(shred->paths);
    return false;
}

QString statOperationPathFieldString(const StatOperationRequest &request)
{
    if (const auto *stat = std::get_if<StatRequest>(&request))
        return stat->path.fieldString;
    if (const auto *caps = std::get_if<CapabilitiesRequest>(&request))
        return caps->path.fieldString;
    if (const auto *usage = std::get_if<UsageRequest>(&request))
        return usage->path.fieldString;
    if (const auto *create = std::get_if<CreateEntryRequest>(&request))
        return create->path.fieldString;
    if (const auto *rename = std::get_if<RenameEntryRequest>(&request))
        return rename->path.fieldString;
    if (const auto *exec = std::get_if<SetExecutableRequest>(&request))
        return exec->path.fieldString;
    if (const auto *conflicts = std::get_if<ConflictsRequest>(&request))
        return conflicts->destination.fieldString;
    if (const auto *transfer = std::get_if<TransferRequest>(&request))
        return transfer->destination.fieldString;
    return QString();
}

QString operationScalarDisplay(const StatOperationRequest &request)
{
    if (const auto *stat = std::get_if<StatRequest>(&request))
        return stat->path.requested;
    if (const auto *caps = std::get_if<CapabilitiesRequest>(&request))
        return caps->path.requested;
    if (const auto *usage = std::get_if<UsageRequest>(&request))
        return usage->path.requested;
    if (const auto *create = std::get_if<CreateEntryRequest>(&request))
        return create->path.requested;
    if (const auto *rename = std::get_if<RenameEntryRequest>(&request))
        return rename->path.requested;
    if (const auto *exec = std::get_if<SetExecutableRequest>(&request))
        return exec->path.requested;
    if (const auto *conflicts = std::get_if<ConflictsRequest>(&request))
        return conflicts->destination.requested;
    if (const auto *transfer = std::get_if<TransferRequest>(&request))
        return transfer->destination.requested;
    return QString();
}

QStringList operationPathListDisplay(const StatOperationRequest &request)
{
    QStringList out;
    const QVector<OperationPathValue> *paths = nullptr;
    if (const auto *trash = std::get_if<TrashRequest>(&request))
        paths = &trash->paths;
    else if (const auto *restore = std::get_if<RestoreTrashRequest>(&request))
        paths = &restore->paths;
    else if (const auto *remove = std::get_if<DeleteRequest>(&request))
        paths = &remove->paths;
    else if (const auto *shred = std::get_if<ShredRequest>(&request))
        paths = &shred->paths;
    if (paths != nullptr) {
        for (const OperationPathValue &value : *paths)
            out.append(value.display);
    }
    return out;
}

QStringList operationSourceListDisplay(const StatOperationRequest &request)
{
    QStringList out;
    const QVector<OperationPathValue> *sources = nullptr;
    if (const auto *conflicts = std::get_if<ConflictsRequest>(&request))
        sources = &conflicts->sources;
    else if (const auto *transfer = std::get_if<TransferRequest>(&request))
        sources = &transfer->sources;
    if (sources != nullptr) {
        for (const OperationPathValue &value : *sources)
            out.append(value.display);
    }
    return out;
}

QString operationDestinationDisplay(const StatOperationRequest &request)
{
    if (const auto *conflicts = std::get_if<ConflictsRequest>(&request))
        return conflicts->destination.requested;
    if (const auto *transfer = std::get_if<TransferRequest>(&request))
        return transfer->destination.requested;
    return QString();
}

QJsonObject statOperationResultToJsonObject(const StatOperationResult &result)
{
    if (const auto *error = std::get_if<BackendError>(&result)) {
        return QJsonObject{{QStringLiteral("code"), error->code},
                           {QStringLiteral("message"), error->message}};
    }
    // The bridge builds the same objects as JS values, so a field added here
    // also belongs in its statOperationResultToJsValue.
    if (const auto *stat = std::get_if<StatResult>(&result)) {
        QJsonObject object = listingEntryToJsonObject(stat->entry);
        object.insert(QStringLiteral("parent"), stat->parent);
        if (stat->source == StatSource::Local) {
            object.insert(QStringLiteral("parentKey"), stat->parentKey);
            object.insert(QStringLiteral("inode"), double(stat->inode));
            object.insert(QStringLiteral("links"), double(stat->links));
            object.insert(QStringLiteral("canonical"), stat->canonical);
            object.insert(QStringLiteral("accessed"), double(stat->accessed));
        // Remote stats have no inode data. The zeros keep the shape the UI reads.
        } else if (stat->source == StatSource::Remote) {
            object.insert(QStringLiteral("canonical"), stat->canonical);
            object.insert(QStringLiteral("inode"), 0);
            object.insert(QStringLiteral("links"), 0);
            object.insert(QStringLiteral("accessed"), 0);
            object.insert(QStringLiteral("remote"), true);
        }
        if (stat->hasChildCount)
            object.insert(QStringLiteral("childCount"), double(stat->childCount));
        if (stat->hasGit)
            object.insert(QStringLiteral("git"), gitInfoToJsonObject(stat->git));
        return object;
    }
    if (const auto *caps = std::get_if<CapabilitiesResult>(&result)) {
        QJsonObject object;
        object.insert(QStringLiteral("path"), caps->path);
        object.insert(QStringLiteral("isDir"), caps->isDir);
        object.insert(QStringLiteral("readable"), caps->readable);
        if (caps->includeAccessReasons) {
            object.insert(QStringLiteral("readReason"), caps->readReason);
            object.insert(QStringLiteral("traversable"), caps->traversable);
            object.insert(QStringLiteral("traverseReason"), caps->traverseReason);
        } else {
            object.insert(QStringLiteral("traversable"), caps->traversable);
        }
        object.insert(QStringLiteral("create"), caps->create);
        object.insert(QStringLiteral("createState"), caps->createState);
        object.insert(QStringLiteral("createReason"), caps->createReason);
        object.insert(QStringLiteral("rename"), caps->rename);
        object.insert(QStringLiteral("renameState"), caps->renameState);
        object.insert(QStringLiteral("renameReason"), caps->renameReason);
        object.insert(QStringLiteral("remove"), caps->remove);
        object.insert(QStringLiteral("removeState"), caps->removeState);
        object.insert(QStringLiteral("removeReason"), caps->removeReason);
        object.insert(QStringLiteral("writable"), caps->writable);
        return object;
    }
    if (const auto *usage = std::get_if<UsageResult>(&result)) {
        QJsonObject object;
        object.insert(QStringLiteral("path"), usage->path);
        // Path keys and notices appear only when the backend set them.
        if (usage->hasPathKey)
            object.insert(QStringLiteral("pathKey"), usage->pathKey);
        object.insert(QStringLiteral("bytes"), double(usage->bytes));
        object.insert(QStringLiteral("files"), double(usage->files));
        object.insert(QStringLiteral("folders"), double(usage->folders));
        object.insert(QStringLiteral("truncated"), usage->truncated);
        return object;
    }
    if (const auto *created = std::get_if<EntryOperationResult>(&result))
        return entryResultObject(created->entry);
    if (const auto *exec = std::get_if<SetExecutableResult>(&result)) {
        QJsonObject object;
        object.insert(QStringLiteral("path"), exec->path);
        if (exec->hasPathKey)
            object.insert(QStringLiteral("pathKey"), exec->pathKey);
        object.insert(QStringLiteral("mode"), double(exec->mode));
        object.insert(QStringLiteral("octal"), exec->octal);
        object.insert(QStringLiteral("permissions"), exec->permissions);
        object.insert(QStringLiteral("executable"), exec->executable);
        return object;
    }
    if (const auto *conflicts = std::get_if<ConflictsResult>(&result)) {
        QJsonObject object;
        object.insert(QStringLiteral("destination"), conflicts->destination);
        if (conflicts->hasDestinationKey)
            object.insert(QStringLiteral("destinationKey"), conflicts->destinationKey);
        QJsonArray list;
        for (const ConflictItem &item : conflicts->conflicts) {
            QJsonObject row;
            row.insert(QStringLiteral("path"), item.path);
            if (item.hasPathKey)
                row.insert(QStringLiteral("pathKey"), item.pathKey);
            row.insert(QStringLiteral("name"), item.name);
            row.insert(QStringLiteral("target"), item.target);
            if (item.hasTargetKey)
                row.insert(QStringLiteral("targetKey"), item.targetKey);
            row.insert(QStringLiteral("isDir"), item.isDir);
            row.insert(QStringLiteral("size"), double(item.size));
            list.append(row);
        }
        object.insert(QStringLiteral("conflicts"), list);
        object.insert(QStringLiteral("cancelled"), conflicts->cancelled);
        return object;
    }
    if (const auto *transfer = std::get_if<TransferResult>(&result)) {
        QJsonObject object;
        appendList(&object, QStringLiteral("targets"), transfer->targets);
        if (transfer->hasTargetKeys)
            appendList(&object, QStringLiteral("targetKeys"), transfer->targetKeys);
        object.insert(QStringLiteral("failed"), failureArray(transfer->failed));
        appendList(&object, QStringLiteral("skipped"), transfer->skipped);
        if (transfer->hasMoved)
            object.insert(QStringLiteral("moved"), transfer->moved);
        object.insert(QStringLiteral("cancelled"), transfer->cancelled);
        if (transfer->hasBytes)
            object.insert(QStringLiteral("bytes"), double(transfer->bytes));
        if (transfer->hasSummary)
            object.insert(QStringLiteral("summary"), summaryObject(transfer->summary));
        if (transfer->hasNotice)
            object.insert(QStringLiteral("notice"), transfer->notice);
        return object;
    }
    if (const auto *trash = std::get_if<TrashResult>(&result)) {
        QJsonObject object;
        appendList(&object, QStringLiteral("trashed"), trash->trashed);
        object.insert(QStringLiteral("failed"), failureArray(trash->failed));
        object.insert(QStringLiteral("cancelled"), trash->cancelled);
        object.insert(QStringLiteral("summary"), summaryObject(trash->summary));
        if (trash->hasNotice)
            object.insert(QStringLiteral("notice"), trash->notice);
        return object;
    }
    // Trash rows are listing entries plus where they came from and when.
    if (const auto *list = std::get_if<TrashListResult>(&result)) {
        QJsonArray rows;
        for (const TrashEntry &entry : list->entries) {
            QJsonObject row = listingEntryToJsonObject(entry.entry);
            row.insert(QStringLiteral("trashPath"), entry.trashPath);
            row.insert(QStringLiteral("originalPath"), entry.originalPath);
            row.insert(QStringLiteral("originalPathKey"), entry.originalPathKey);
            row.insert(QStringLiteral("deleted"), double(entry.deleted));
            rows.append(row);
        }
        return QJsonObject{{QStringLiteral("entries"), rows},
                           {QStringLiteral("count"), double(list->count)}};
    }
    if (const auto *restore = std::get_if<RestoreTrashResult>(&result)) {
        QJsonObject object;
        appendList(&object, QStringLiteral("restored"), restore->restored);
        object.insert(QStringLiteral("failed"), failureArray(restore->failed));
        object.insert(QStringLiteral("cancelled"), restore->cancelled);
        object.insert(QStringLiteral("summary"), summaryObject(restore->summary));
        if (restore->hasNotice)
            object.insert(QStringLiteral("notice"), restore->notice);
        return object;
    }
    if (const auto *empty = std::get_if<EmptyTrashResult>(&result)) {
        QJsonObject object;
        object.insert(QStringLiteral("removed"), double(empty->removed));
        object.insert(QStringLiteral("failed"), failureArray(empty->failed));
        object.insert(QStringLiteral("failedFiles"), double(empty->failedFiles));
        object.insert(QStringLiteral("failedFolders"), double(empty->failedFolders));
        object.insert(QStringLiteral("cancelled"), empty->cancelled);
        object.insert(QStringLiteral("summary"), summaryObject(empty->summary));
        if (empty->hasNotice)
            object.insert(QStringLiteral("notice"), empty->notice);
        return object;
    }
    if (const auto *shred = std::get_if<ShredResult>(&result)) {
        QJsonObject object;
        appendList(&object, QStringLiteral("shredded"), shred->shredded);
        object.insert(QStringLiteral("failed"), failureArray(shred->failed));
        object.insert(QStringLiteral("cancelled"), shred->cancelled);
        object.insert(QStringLiteral("summary"), summaryObject(shred->summary));
        if (shred->hasNotice)
            object.insert(QStringLiteral("notice"), shred->notice);
        return object;
    }
    if (const auto *remove = std::get_if<DeleteResult>(&result)) {
        QJsonObject object;
        appendList(&object, QStringLiteral("deleted"), remove->deleted);
        object.insert(QStringLiteral("failed"), failureArray(remove->failed));
        object.insert(QStringLiteral("cancelled"), remove->cancelled);
        object.insert(QStringLiteral("summary"), summaryObject(remove->summary));
        if (remove->hasNotice)
            object.insert(QStringLiteral("notice"), remove->notice);
        return object;
    }
    return QJsonObject();
}

Reply statOperationResultToReply(const StatOperationResult &result)
{
    if (const auto *error = std::get_if<BackendError>(&result))
        return Reply::fail(error->code, error->message);
    return Reply::ok(statOperationResultToJsonObject(result));
}
