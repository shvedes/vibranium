#include "filemanagerbackendbridge.h"

#include "../src/dispatcher.h"
#include "../src/fsbackend.h"
#include "../src/gitservice.h"
#include "../src/pathkey.h"
#include "../src/thumbnailrunner.h"
#include "vb/host/allocator.h"

#include <QJsonArray>
#include <QJsonValue>
#include <QMetaObject>
#include <QQmlEngine>
#include <QSet>
#include <QStringList>
#include <QThread>
#include <QtGlobal>

#include <memory>
#include <unistd.h>

namespace vb::filemanagerapp {

namespace {

constexpr int kMaxPendingRequests = 128;
constexpr qint64 kMaxQueuedBytes = 16 * 1024 * 1024;
constexpr qint64 kMaxLineBytes = 8 * 1024 * 1024;
constexpr int kGuiStreamHighWater = 2;

QJSValue jsonToJsValue(QQmlEngine *engine, const QJsonValue &value)
{
    if (engine == nullptr)
        return QJSValue();
    switch (value.type()) {
    case QJsonValue::Null:
    case QJsonValue::Undefined:
        return QJSValue(QJSValue::NullValue);
    case QJsonValue::Bool:
        return QJSValue(value.toBool());
    case QJsonValue::Double:
        return QJSValue(value.toDouble());
    case QJsonValue::String:
        return QJSValue(value.toString());
    case QJsonValue::Array: {
        const QJsonArray array = value.toArray();
        QJSValue result = engine->newArray(static_cast<uint>(array.size()));
        for (qsizetype i = 0; i < array.size(); ++i)
            result.setProperty(static_cast<quint32>(i), jsonToJsValue(engine, array.at(i)));
        return result;
    }
    case QJsonValue::Object: {
        const QJsonObject object = value.toObject();
        QJSValue result = engine->newObject();
        for (auto it = object.constBegin(); it != object.constEnd(); ++it)
            result.setProperty(it.key(), jsonToJsValue(engine, it.value()));
        return result;
    }
    }
    return QJSValue(QJSValue::UndefinedValue);
}

QJSValue jsonObjectToJsValue(QQmlEngine *engine, const QJsonObject &object)
{
    return jsonToJsValue(engine, QJsonValue(object));
}

QJSValue variantMapToJsValue(QQmlEngine *engine, const QVariantMap &map)
{
    return jsonToJsValue(engine, QJsonObject::fromVariantMap(map));
}

QJSValue jsonResultToJsValue(QQmlEngine *engine, const QJsonValue &value)
{
    if (value.isUndefined() || value.isNull())
        return engine != nullptr ? engine->newObject() : QJSValue();
    return jsonToJsValue(engine, value);
}

qsizetype requestWireSize(const QJsonObject &object)
{
    const auto valueSize = [](const QJsonValue &value, auto &self) -> qsizetype {
        switch (value.type()) {
        case QJsonValue::Null:
        case QJsonValue::Undefined:
            return 4;
        case QJsonValue::Bool:
            return value.toBool() ? 4 : 5;
        case QJsonValue::Double:
            return 24;
        case QJsonValue::String: {
            const QByteArray utf8 = value.toString().toUtf8();
            qsizetype size = 2;
            for (char c : utf8)
                size += (c == '"' || c == '\\' || uchar(c) < 0x20) ? 6 : 1;
            return size;
        }
        case QJsonValue::Array: {
            qsizetype size = 2;
            const QJsonArray array = value.toArray();
            for (const QJsonValue &item : array)
                size += self(item, self) + 1;
            return size;
        }
        case QJsonValue::Object: {
            qsizetype size = 2;
            const QJsonObject child = value.toObject();
            for (auto it = child.constBegin(); it != child.constEnd(); ++it) {
                size += it.key().toUtf8().size() + 4
                    + self(it.value(), self) + 1;
            }
            return size;
        }
        }
        return 0;
    };
    qsizetype size = 2;
    for (auto it = object.constBegin(); it != object.constEnd(); ++it) {
        size += it.key().toUtf8().size() + 4
            + valueSize(it.value(), valueSize) + 1;
    }
    return size;
}

QJSValue listingEntryToJsValue(QQmlEngine *engine, const ListingEntry &entry)
{
    if (engine == nullptr)
        return QJSValue();
    const EntryFacts &facts = entry.facts;
    QJSValue object = engine->newObject();
    object.setProperty(QStringLiteral("name"), QJSValue(facts.name));
    object.setProperty(QStringLiteral("path"), QJSValue(facts.path));
    // Only local entries have raw path bytes. Remote entries keep their URI
    // path as identity instead of an empty path key shadowing it.
    if (entry.standard && !facts.pathBytes.isEmpty()) {
        object.setProperty(QStringLiteral("pathKey"),
                           QJSValue(QString::fromLatin1(pathKeyOf(facts.pathBytes))));
    }
    object.setProperty(QStringLiteral("isDir"), QJSValue(facts.isDir));
    object.setProperty(QStringLiteral("isSymlink"), QJSValue(facts.isSymlink));
    if (entry.standard)
        object.setProperty(QStringLiteral("isRegular"), QJSValue(facts.isRegular));
    object.setProperty(QStringLiteral("broken"), QJSValue(facts.broken));
    object.setProperty(QStringLiteral("size"), QJSValue(double(facts.size)));
    object.setProperty(QStringLiteral("modified"), QJSValue(double(facts.modified)));
    object.setProperty(QStringLiteral("created"), QJSValue(double(facts.created)));
    object.setProperty(QStringLiteral("hidden"), QJSValue(facts.hidden));
    object.setProperty(QStringLiteral("mime"), QJSValue(facts.mime));
    object.setProperty(QStringLiteral("kind"), QJSValue(facts.kind));
    object.setProperty(QStringLiteral("typeLabel"), QJSValue(facts.typeLabel));
    object.setProperty(QStringLiteral("permissions"), QJSValue(facts.permissions));
    object.setProperty(QStringLiteral("octal"), QJSValue(facts.octal));
    object.setProperty(QStringLiteral("owner"), QJSValue(facts.owner));
    object.setProperty(QStringLiteral("group"), QJSValue(facts.group));
    object.setProperty(QStringLiteral("uid"), QJSValue(double(facts.uid)));
    object.setProperty(QStringLiteral("gid"), QJSValue(double(facts.gid)));
    object.setProperty(QStringLiteral("mode"), QJSValue(double(facts.mode)));
    object.setProperty(QStringLiteral("readable"), QJSValue(facts.readable));
    object.setProperty(QStringLiteral("writable"), QJSValue(facts.writable));
    object.setProperty(QStringLiteral("executable"), QJSValue(facts.executable));
    object.setProperty(QStringLiteral("executableEditable"),
                       QJSValue(facts.executableEditable));
    object.setProperty(QStringLiteral("isGitRepo"), QJSValue(facts.isGitRepo));
    object.setProperty(QStringLiteral("gitStatus"), QJSValue(double(facts.gitStatus)));
    object.setProperty(QStringLiteral("gitStaged"), QJSValue(double(facts.gitStaged)));
    object.setProperty(QStringLiteral("gitUnstaged"), QJSValue(double(facts.gitUnstaged)));
    object.setProperty(QStringLiteral("gitCounts"), QJSValue(facts.gitCounts));
    object.setProperty(QStringLiteral("gitStagedCounts"), QJSValue(facts.gitStagedCounts));
    object.setProperty(QStringLiteral("gitUnstagedCounts"), QJSValue(facts.gitUnstagedCounts));
    object.setProperty(QStringLiteral("isEmpty"), QJSValue(facts.isEmpty));
    object.setProperty(QStringLiteral("target"), QJSValue(facts.target));
    if (entry.hasPending)
        object.setProperty(QStringLiteral("pending"), QJSValue(entry.pending));
    if (entry.hasRequestId)
        object.setProperty(QStringLiteral("requestId"), jsonToJsValue(engine, entry.requestId));
    if (entry.hasOutputPath)
        object.setProperty(QStringLiteral("outputPath"), QJSValue(entry.outputPath));
    return object;
}

QJSValue listingEntriesToJsValue(QQmlEngine *engine, const QVector<ListingEntry> &entries)
{
    if (engine == nullptr)
        return QJSValue();
    QJSValue array = engine->newArray(static_cast<uint>(entries.size()));
    for (qsizetype i = 0; i < entries.size(); ++i) {
        array.setProperty(static_cast<quint32>(i),
                          listingEntryToJsValue(engine, entries.at(i)));
    }
    return array;
}

QJSValue listingStatsToJsValue(QQmlEngine *engine, const ListingStats &stats)
{
    QJSValue object = engine->newObject();
    object.setProperty(QStringLiteral("folders"), QJSValue(double(stats.folders)));
    object.setProperty(QStringLiteral("files"), QJSValue(double(stats.files)));
    object.setProperty(QStringLiteral("bytes"), QJSValue(double(stats.bytes)));
    return object;
}

QJSValue listingResultToJsValue(QQmlEngine *engine, const ListingResult &result)
{
    if (engine == nullptr)
        return QJSValue();
    QJSValue object = engine->newObject();
    if (result.source == ListingSource::Admin) {
        object.setProperty(QStringLiteral("path"), QJSValue(result.path));
        object.setProperty(QStringLiteral("writable"), QJSValue(result.writable));
        object.setProperty(QStringLiteral("writableReason"), QJSValue(result.writableReason));
        object.setProperty(QStringLiteral("writableState"), QJSValue(result.writableState));
        object.setProperty(QStringLiteral("entries"),
                           listingEntriesToJsValue(engine, result.entries));
        object.setProperty(QStringLiteral("stats"),
                           listingStatsToJsValue(engine, result.stats));
        object.setProperty(QStringLiteral("freeBytes"), QJSValue(double(result.freeBytes)));
        object.setProperty(QStringLiteral("truncated"), QJSValue(result.truncated));
        object.setProperty(QStringLiteral("admin"), QJSValue(true));
        return object;
    }
    if (result.hasEntries) {
        object.setProperty(QStringLiteral("entries"),
                           listingEntriesToJsValue(engine, result.entries));
    }
    object.setProperty(QStringLiteral("path"), QJSValue(result.path));
    object.setProperty(QStringLiteral("name"), QJSValue(result.name));
    object.setProperty(QStringLiteral("parent"), QJSValue(result.parent));
    object.setProperty(QStringLiteral("owner"), QJSValue(result.owner));
    object.setProperty(QStringLiteral("group"), QJSValue(result.group));
    object.setProperty(QStringLiteral("streamed"), QJSValue(result.streamed));
    object.setProperty(QStringLiteral("truncated"), QJSValue(result.truncated));
    object.setProperty(QStringLiteral("showHidden"), QJSValue(result.showHidden));
    object.setProperty(QStringLiteral("writable"), QJSValue(result.writable));
    object.setProperty(QStringLiteral("writableReason"), QJSValue(result.writableReason));
    object.setProperty(QStringLiteral("writableState"), QJSValue(result.writableState));
    object.setProperty(QStringLiteral("inGitRepo"), QJSValue(result.inGitRepo));
    object.setProperty(QStringLiteral("freeBytes"), QJSValue(double(result.freeBytes)));
    object.setProperty(QStringLiteral("totalBytes"), QJSValue(double(result.totalBytes)));
    if (result.source == ListingSource::Local) {
        object.setProperty(QStringLiteral("pathKey"), QJSValue(result.pathKey));
        object.setProperty(QStringLiteral("parentKey"), QJSValue(result.parentKey));
        object.setProperty(QStringLiteral("rootKey"), QJSValue(result.rootKey));
        object.setProperty(QStringLiteral("hasMore"), QJSValue(result.hasMore));
        object.setProperty(QStringLiteral("snapshot"), QJSValue(result.snapshot));
        object.setProperty(QStringLiteral("cursor"), QJSValue(result.cursor));
        if (result.ordered) {
            object.setProperty(QStringLiteral("sorted"), QJSValue(true));
            object.setProperty(QStringLiteral("filtered"), QJSValue(result.filtered));
        }
    } else {
        object.setProperty(QStringLiteral("remote"), QJSValue(true));
    }
    object.setProperty(QStringLiteral("stats"),
                       listingStatsToJsValue(engine, result.stats));
    return object;
}

QJSValue stringListToJsValue(QQmlEngine *engine, const QStringList &values)
{
    if (engine == nullptr)
        return QJSValue();
    QJSValue array = engine->newArray(static_cast<uint>(values.size()));
    for (qsizetype i = 0; i < values.size(); ++i)
        array.setProperty(static_cast<quint32>(i), QJSValue(values.at(i)));
    return array;
}

QJSValue operationSummaryToJsValue(QQmlEngine *engine, const OperationSummary &summary)
{
    QJSValue object = engine->newObject();
    object.setProperty(QStringLiteral("files"), QJSValue(double(summary.files)));
    object.setProperty(QStringLiteral("folders"), QJSValue(double(summary.folders)));
    object.setProperty(QStringLiteral("bytes"), QJSValue(double(summary.bytes)));
    object.setProperty(QStringLiteral("exact"), QJSValue(summary.exact));
    object.setProperty(QStringLiteral("durationMs"), QJSValue(double(summary.durationMs)));
    object.setProperty(QStringLiteral("averageBytesPerSecond"),
                       QJSValue(summary.averageBytesPerSecond));
    return object;
}

QJSValue operationFailureToJsValue(QQmlEngine *engine, const OperationFailure &failure)
{
    QJSValue object = engine->newObject();
    object.setProperty(QStringLiteral("path"), QJSValue(failure.path));
    if (failure.hasPathKey)
        object.setProperty(QStringLiteral("pathKey"), QJSValue(failure.pathKey));
    object.setProperty(QStringLiteral("message"), QJSValue(failure.message));
    if (failure.hasRecoveryPathKey)
        object.setProperty(QStringLiteral("recoveryPathKey"), QJSValue(failure.recoveryPathKey));
    if (failure.hasCounts) {
        object.setProperty(QStringLiteral("files"), QJSValue(double(failure.files)));
        object.setProperty(QStringLiteral("folders"), QJSValue(double(failure.folders)));
    }
    return object;
}

QJSValue operationFailuresToJsValue(QQmlEngine *engine,
                                    const QVector<OperationFailure> &failures)
{
    QJSValue array = engine->newArray(static_cast<uint>(failures.size()));
    for (qsizetype i = 0; i < failures.size(); ++i)
        array.setProperty(static_cast<quint32>(i),
                          operationFailureToJsValue(engine, failures.at(i)));
    return array;
}

QJSValue statOperationResultToJsValue(QQmlEngine *engine, const StatOperationResult &result)
{
    if (engine == nullptr)
        return QJSValue();
    // This mirrors statOperationResultToJsonObject without building JSON first.
    // Keep the two in step.
    if (const auto *error = std::get_if<BackendError>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("code"), QJSValue(error->code));
        object.setProperty(QStringLiteral("message"), QJSValue(error->message));
        return object;
    }
    if (const auto *stat = std::get_if<StatResult>(&result)) {
        QJSValue object = listingEntryToJsValue(engine, stat->entry);
        object.setProperty(QStringLiteral("parent"), QJSValue(stat->parent));
        if (stat->source == StatSource::Local) {
            object.setProperty(QStringLiteral("parentKey"), QJSValue(stat->parentKey));
            object.setProperty(QStringLiteral("inode"), QJSValue(double(stat->inode)));
            object.setProperty(QStringLiteral("links"), QJSValue(double(stat->links)));
            object.setProperty(QStringLiteral("canonical"), QJSValue(stat->canonical));
            object.setProperty(QStringLiteral("accessed"), QJSValue(double(stat->accessed)));
        // Remote stats have no inode data. The zeros keep the shape the UI reads.
        } else if (stat->source == StatSource::Remote) {
            object.setProperty(QStringLiteral("canonical"), QJSValue(stat->canonical));
            object.setProperty(QStringLiteral("inode"), QJSValue(0));
            object.setProperty(QStringLiteral("links"), QJSValue(0));
            object.setProperty(QStringLiteral("accessed"), QJSValue(0));
            object.setProperty(QStringLiteral("remote"), QJSValue(true));
        }
        if (stat->hasChildCount)
            object.setProperty(QStringLiteral("childCount"), QJSValue(double(stat->childCount)));
        if (stat->hasGit)
            object.setProperty(QStringLiteral("git"),
                               jsonObjectToJsValue(engine, gitInfoToJsonObject(stat->git)));
        return object;
    }
    if (const auto *caps = std::get_if<CapabilitiesResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("path"), QJSValue(caps->path));
        object.setProperty(QStringLiteral("isDir"), QJSValue(caps->isDir));
        object.setProperty(QStringLiteral("readable"), QJSValue(caps->readable));
        if (caps->includeAccessReasons)
            object.setProperty(QStringLiteral("readReason"), QJSValue(caps->readReason));
        object.setProperty(QStringLiteral("traversable"), QJSValue(caps->traversable));
        if (caps->includeAccessReasons)
            object.setProperty(QStringLiteral("traverseReason"), QJSValue(caps->traverseReason));
        object.setProperty(QStringLiteral("create"), QJSValue(caps->create));
        object.setProperty(QStringLiteral("createState"), QJSValue(caps->createState));
        object.setProperty(QStringLiteral("createReason"), QJSValue(caps->createReason));
        object.setProperty(QStringLiteral("rename"), QJSValue(caps->rename));
        object.setProperty(QStringLiteral("renameState"), QJSValue(caps->renameState));
        object.setProperty(QStringLiteral("renameReason"), QJSValue(caps->renameReason));
        object.setProperty(QStringLiteral("remove"), QJSValue(caps->remove));
        object.setProperty(QStringLiteral("removeState"), QJSValue(caps->removeState));
        object.setProperty(QStringLiteral("removeReason"), QJSValue(caps->removeReason));
        object.setProperty(QStringLiteral("writable"), QJSValue(caps->writable));
        return object;
    }
    if (const auto *usage = std::get_if<UsageResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("path"), QJSValue(usage->path));
        // Path keys and notices are set only when the backend sent them.
        if (usage->hasPathKey)
            object.setProperty(QStringLiteral("pathKey"), QJSValue(usage->pathKey));
        object.setProperty(QStringLiteral("bytes"), QJSValue(double(usage->bytes)));
        object.setProperty(QStringLiteral("files"), QJSValue(double(usage->files)));
        object.setProperty(QStringLiteral("folders"), QJSValue(double(usage->folders)));
        object.setProperty(QStringLiteral("truncated"), QJSValue(usage->truncated));
        return object;
    }
    if (const auto *created = std::get_if<EntryOperationResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("entry"),
                           listingEntryToJsValue(engine, created->entry));
        return object;
    }
    if (const auto *exec = std::get_if<SetExecutableResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("path"), QJSValue(exec->path));
        if (exec->hasPathKey)
            object.setProperty(QStringLiteral("pathKey"), QJSValue(exec->pathKey));
        object.setProperty(QStringLiteral("mode"), QJSValue(double(exec->mode)));
        object.setProperty(QStringLiteral("octal"), QJSValue(exec->octal));
        object.setProperty(QStringLiteral("permissions"), QJSValue(exec->permissions));
        object.setProperty(QStringLiteral("executable"), QJSValue(exec->executable));
        return object;
    }
    // List results become plain JS arrays, one object per row.
    if (const auto *conflicts = std::get_if<ConflictsResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("destination"), QJSValue(conflicts->destination));
        if (conflicts->hasDestinationKey)
            object.setProperty(QStringLiteral("destinationKey"),
                               QJSValue(conflicts->destinationKey));
        QJSValue list = engine->newArray(static_cast<uint>(conflicts->conflicts.size()));
        for (qsizetype i = 0; i < conflicts->conflicts.size(); ++i) {
            const ConflictItem &item = conflicts->conflicts.at(i);
            QJSValue row = engine->newObject();
            row.setProperty(QStringLiteral("path"), QJSValue(item.path));
            if (item.hasPathKey)
                row.setProperty(QStringLiteral("pathKey"), QJSValue(item.pathKey));
            row.setProperty(QStringLiteral("name"), QJSValue(item.name));
            row.setProperty(QStringLiteral("target"), QJSValue(item.target));
            if (item.hasTargetKey)
                row.setProperty(QStringLiteral("targetKey"), QJSValue(item.targetKey));
            row.setProperty(QStringLiteral("isDir"), QJSValue(item.isDir));
            row.setProperty(QStringLiteral("size"), QJSValue(double(item.size)));
            list.setProperty(static_cast<quint32>(i), row);
        }
        object.setProperty(QStringLiteral("conflicts"), list);
        object.setProperty(QStringLiteral("cancelled"), QJSValue(conflicts->cancelled));
        return object;
    }
    if (const auto *transfer = std::get_if<TransferResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("targets"),
                           stringListToJsValue(engine, transfer->targets));
        if (transfer->hasTargetKeys)
            object.setProperty(QStringLiteral("targetKeys"),
                               stringListToJsValue(engine, transfer->targetKeys));
        object.setProperty(QStringLiteral("failed"),
                           operationFailuresToJsValue(engine, transfer->failed));
        object.setProperty(QStringLiteral("skipped"),
                           stringListToJsValue(engine, transfer->skipped));
        if (transfer->hasMoved)
            object.setProperty(QStringLiteral("moved"), QJSValue(transfer->moved));
        object.setProperty(QStringLiteral("cancelled"), QJSValue(transfer->cancelled));
        if (transfer->hasBytes)
            object.setProperty(QStringLiteral("bytes"), QJSValue(double(transfer->bytes)));
        if (transfer->hasSummary)
            object.setProperty(QStringLiteral("summary"),
                               operationSummaryToJsValue(engine, transfer->summary));
        if (transfer->hasNotice)
            object.setProperty(QStringLiteral("notice"), QJSValue(transfer->notice));
        return object;
    }
    if (const auto *trash = std::get_if<TrashResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("trashed"),
                           stringListToJsValue(engine, trash->trashed));
        object.setProperty(QStringLiteral("failed"),
                           operationFailuresToJsValue(engine, trash->failed));
        object.setProperty(QStringLiteral("cancelled"), QJSValue(trash->cancelled));
        object.setProperty(QStringLiteral("summary"),
                           operationSummaryToJsValue(engine, trash->summary));
        if (trash->hasNotice)
            object.setProperty(QStringLiteral("notice"), QJSValue(trash->notice));
        return object;
    }
    if (const auto *list = std::get_if<TrashListResult>(&result)) {
        QJSValue object = engine->newObject();
        QJSValue rows = engine->newArray(static_cast<uint>(list->entries.size()));
        for (qsizetype i = 0; i < list->entries.size(); ++i) {
            const TrashEntry &entry = list->entries.at(i);
            QJSValue row = listingEntryToJsValue(engine, entry.entry);
            row.setProperty(QStringLiteral("trashPath"), QJSValue(entry.trashPath));
            row.setProperty(QStringLiteral("originalPath"), QJSValue(entry.originalPath));
            row.setProperty(QStringLiteral("originalPathKey"),
                            QJSValue(entry.originalPathKey));
            row.setProperty(QStringLiteral("deleted"), QJSValue(double(entry.deleted)));
            rows.setProperty(static_cast<quint32>(i), row);
        }
        object.setProperty(QStringLiteral("entries"), rows);
        object.setProperty(QStringLiteral("count"), QJSValue(double(list->count)));
        return object;
    }
    if (const auto *restore = std::get_if<RestoreTrashResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("restored"),
                           stringListToJsValue(engine, restore->restored));
        object.setProperty(QStringLiteral("failed"),
                           operationFailuresToJsValue(engine, restore->failed));
        object.setProperty(QStringLiteral("cancelled"), QJSValue(restore->cancelled));
        object.setProperty(QStringLiteral("summary"),
                           operationSummaryToJsValue(engine, restore->summary));
        if (restore->hasNotice)
            object.setProperty(QStringLiteral("notice"), QJSValue(restore->notice));
        return object;
    }
    if (const auto *empty = std::get_if<EmptyTrashResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("removed"), QJSValue(double(empty->removed)));
        object.setProperty(QStringLiteral("failed"),
                           operationFailuresToJsValue(engine, empty->failed));
        object.setProperty(QStringLiteral("failedFiles"),
                           QJSValue(double(empty->failedFiles)));
        object.setProperty(QStringLiteral("failedFolders"),
                           QJSValue(double(empty->failedFolders)));
        object.setProperty(QStringLiteral("cancelled"), QJSValue(empty->cancelled));
        object.setProperty(QStringLiteral("summary"),
                           operationSummaryToJsValue(engine, empty->summary));
        if (empty->hasNotice)
            object.setProperty(QStringLiteral("notice"), QJSValue(empty->notice));
        return object;
    }
    if (const auto *shred = std::get_if<ShredResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("shredded"),
                           stringListToJsValue(engine, shred->shredded));
        object.setProperty(QStringLiteral("failed"),
                           operationFailuresToJsValue(engine, shred->failed));
        object.setProperty(QStringLiteral("cancelled"), QJSValue(shred->cancelled));
        object.setProperty(QStringLiteral("summary"),
                           operationSummaryToJsValue(engine, shred->summary));
        if (shred->hasNotice)
            object.setProperty(QStringLiteral("notice"), QJSValue(shred->notice));
        return object;
    }
    if (const auto *remove = std::get_if<DeleteResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("deleted"),
                           stringListToJsValue(engine, remove->deleted));
        object.setProperty(QStringLiteral("failed"),
                           operationFailuresToJsValue(engine, remove->failed));
        object.setProperty(QStringLiteral("cancelled"), QJSValue(remove->cancelled));
        object.setProperty(QStringLiteral("summary"),
                           operationSummaryToJsValue(engine, remove->summary));
        if (remove->hasNotice)
            object.setProperty(QStringLiteral("notice"), QJSValue(remove->notice));
        return object;
    }
    return QJSValue();
}

} // namespace

// All members are touched only on the bridge's worker thread (or during
// initialize before the first queued call).
class FileManagerWorker : public QObject {
public:
    FileManagerWorker(QPointer<FileManagerBackendBridge> guard, quint64 generation)
        : _guard(std::move(guard))
        , _generation(generation)
    {
    }

    ~FileManagerWorker() override { destroy(); }

    void initialize()
    {
        if (_dispatcher != nullptr)
            return;
        _backend = std::make_unique<FsBackend>(
            [this](QJsonObject event) {
                QMetaObject::invokeMethod(this, [this, event = std::move(event)]() mutable {
                    if (!_destroying)
                        sendEvent(std::move(event));
                }, Qt::QueuedConnection);
            },
            [this](const ListingServiceEvent &event) {
                QMetaObject::invokeMethod(this, [this, event] {
                    if (!_destroying)
                        sendListingServiceEvent(event);
                }, Qt::QueuedConnection);
            });
        _dispatcher = new Dispatcher(*_backend,
            Dispatcher::Output{},
            [this] { finish(); },
            [this](const QJsonValue &id, const ListingCommandResult &result) {
                sendListingReply(id, result);
            },
            [this](const ListingBatchEvent &event) { sendListingBatch(event); },
            [this](const QJsonValue &id, const StatOperationResult &result) {
                sendStatReply(id, result);
            },
            [this](const QJsonValue &id, const vb::ipc::Reply &reply) {
                sendStructuredReply(id, reply);
            },
            [this](const SearchBatchEvent &event) { sendSearchBatch(event); });
        if (!_guard)
            return;
        const QJsonObject ready{
            {QStringLiteral("event"), QStringLiteral("ready")},
            {QStringLiteral("protocol"), 1},
            {QStringLiteral("version"), QStringLiteral("1.0")},
            {QStringLiteral("pid"), double(::getpid())},
            {QStringLiteral("operations"), Dispatcher::operations()},
            {QStringLiteral("batchCancel"), true},
            {QStringLiteral("thumbnailWorkers"), _dispatcher->thumbnailWorkers()},
        };
        QMetaObject::invokeMethod(_guard.data(), [guard = _guard, ready] {
            if (guard)
                guard->onBackendReady(ready);
        }, Qt::QueuedConnection);
    }

    void handle(const QJsonObject &request)
    {
        if (_dispatcher == nullptr || _destroying)
            return;
        const qsizetype wireBytes = requestWireSize(request);
        _dispatcher->submit(request, wireBytes);
    }

    void handleListing(double id, const ListingCommandRequest &request, qint64 wireBytes)
    {
        if (_dispatcher == nullptr || _destroying)
            return;
        _dispatcher->submitListing(QJsonValue(id), request, qsizetype(wireBytes));
    }

    void handleStatOperation(double id, const StatOperationRequest &request, qint64 wireBytes)
    {
        if (_dispatcher == nullptr || _destroying)
            return;
        _dispatcher->submitStatOperation(QJsonValue(id), request, qsizetype(wireBytes));
    }

    void acknowledgeStreamFrame(quint64 generation)
    {
        if (generation != _generation || _destroying || !_dispatcher)
            return;
        Q_ASSERT(_guiStreamFrames > 0);
        if (--_guiStreamFrames == kGuiStreamHighWater - 1)
            _dispatcher->setOutputBlocked(false);
    }

    QString busyDetail() const
    {
        if (_dispatcher == nullptr)
            return {};
        QStringList descriptions;
        const QJsonArray operations = _dispatcher->activity()
            .value(QStringLiteral("operations")).toArray();
        for (const QJsonValue &value : operations) {
            const QString description = value.toObject()
                .value(QStringLiteral("description")).toString();
            if (!description.isEmpty())
                descriptions.append(description);
        }
        return descriptions.join(QStringLiteral("; "));
    }

    int laneCount() const
    {
        return _dispatcher != nullptr ? _dispatcher->laneCount() : 0;
    }

    int workerCount() const
    {
        return ThumbnailRunner::activeWorkerCount();
    }

    void shutdown(const QString &shutdownCommand, bool wasReady)
    {
        if (_dispatcher == nullptr || _destroying) {
            finishNow();
            return;
        }
        if (wasReady && !shutdownCommand.isEmpty()) {
            const QJsonObject request{
                {QStringLiteral("id"), 0},
                {QStringLiteral("cmd"), shutdownCommand},
                {QStringLiteral("interactive"), true},
            };
            const qsizetype wireBytes = requestWireSize(request);
            _dispatcher->submit(request, wireBytes);
        } else {
            _dispatcher->finishInput();
        }
    }

    // Immediate teardown for bridge destruction: cancels in-flight jobs and
    // joins the lane threads without waiting for the deferred shutdown.
    void abort() { finishNow(); }

    void finish()
    {
        if (_finishScheduled || _destroying)
            return;
        _finishScheduled = true;
        QMetaObject::invokeMethod(this, [this] { finishNow(); }, Qt::QueuedConnection);
    }

    void sendStructuredReply(const QJsonValue &id, const vb::ipc::Reply &reply)
    {
        if (_destroying || !_guard)
            return;
        QMetaObject::invokeMethod(_guard.data(), [guard = _guard, id, reply] {
            if (guard)
                guard->deliverReply(id, reply);
        }, Qt::QueuedConnection);
    }

    void sendSearchBatch(const SearchBatchEvent &event)
    {
        queueStreamFrame(event, &FileManagerBackendBridge::deliverSearchBatch);
    }

    void sendEvent(const QJsonObject &event)
    {
        if (_destroying || !_guard)
            return;
        QMetaObject::invokeMethod(_guard.data(), [guard = _guard, event] {
            if (guard)
                guard->deliver(event);
        }, Qt::QueuedConnection);
    }

    void sendListingReply(const QJsonValue &id, const ListingCommandResult &result)
    {
        if (_destroying || !_guard)
            return;
        QMetaObject::invokeMethod(_guard.data(), [guard = _guard, id, result] {
            if (guard)
                guard->deliverListingReply(id, result);
        }, Qt::QueuedConnection);
    }

    void sendStatReply(const QJsonValue &id, const StatOperationResult &result)
    {
        if (_destroying || !_guard)
            return;
        QMetaObject::invokeMethod(_guard.data(), [guard = _guard, id, result] {
            if (guard)
                guard->deliverStatOperationReply(id, result);
        }, Qt::QueuedConnection);
    }

    void sendListingBatch(const ListingBatchEvent &event)
    {
        queueStreamFrame(event, &FileManagerBackendBridge::deliverListingBatch);
    }

    void sendListingServiceEvent(const ListingServiceEvent &event)
    {
        if (_destroying || !_guard)
            return;
        QMetaObject::invokeMethod(_guard.data(), [guard = _guard, event] {
            if (guard)
                guard->deliverListingServiceEvent(event);
        }, Qt::QueuedConnection);
    }

private:
    template<typename Batch>
    void queueStreamFrame(const Batch &frame, void (FileManagerBackendBridge::*deliver)(const Batch &))
    {
        if (_destroying || !_guard)
            return;
        const bool queued = QMetaObject::invokeMethod(_guard.data(),
            [guard = _guard, frame, deliver, generation = _generation] {
                if (!guard)
                    return;
                (guard.data()->*deliver)(frame);
                if (guard)
                    emit guard->streamFrameDelivered(generation);
            }, Qt::QueuedConnection);
        // The dispatcher already bounds its incoming stream queue. Extend
        // that backpressure through the GUI hop, without blocking replies
        // or cancellation on the dispatcher thread.
        if (queued && ++_guiStreamFrames == kGuiStreamHighWater)
            _dispatcher->setOutputBlocked(true);
    }

    void destroy()
    {
        if (_destroying)
            return;
        _destroying = true;
        if (_dispatcher != nullptr) {
            delete _dispatcher;
            _dispatcher = nullptr;
        }
        _backend.reset();
    }

    void finishNow()
    {
        destroy();
        if (QThread *thread = QThread::currentThread())
            thread->quit();
    }

    QPointer<FileManagerBackendBridge> _guard;
    const quint64 _generation;
    int _guiStreamFrames = 0;
    std::unique_ptr<FsBackend> _backend;
    Dispatcher *_dispatcher = nullptr;
    bool _finishScheduled = false;
    bool _destroying = false;
};

FileManagerBackendBridge::FileManagerBackendBridge(QObject *parent)
    : QObject(parent)
{
}

QString FileManagerBackendBridge::busyDetail() const
{
    if (_thread == nullptr || !_thread->isRunning() || _worker == nullptr)
        return {};
    auto *worker = static_cast<FileManagerWorker *>(_worker);
    if (QThread::currentThread() == _thread)
        return worker->busyDetail();
    QString detail;
    QMetaObject::invokeMethod(worker, [worker, &detail] {
        detail = worker->busyDetail();
    }, Qt::BlockingQueuedConnection);
    return detail;
}

int FileManagerBackendBridge::laneCount() const
{
    if (_thread == nullptr || !_thread->isRunning() || _worker == nullptr)
        return 0;
    auto *worker = static_cast<FileManagerWorker *>(_worker);
    if (QThread::currentThread() == _thread)
        return worker->laneCount();
    int count = 0;
    QMetaObject::invokeMethod(worker, [worker, &count] {
        count = worker->laneCount();
    }, Qt::BlockingQueuedConnection);
    return count;
}

int FileManagerBackendBridge::workerCount() const
{
    if (_thread == nullptr || !_thread->isRunning() || _worker == nullptr)
        return 0;
    auto *worker = static_cast<FileManagerWorker *>(_worker);
    if (QThread::currentThread() == _thread)
        return worker->workerCount();
    int count = 0;
    QMetaObject::invokeMethod(worker, [worker, &count] {
        count = worker->workerCount();
    }, Qt::BlockingQueuedConnection);
    return count;
}

FileManagerBackendBridge::~FileManagerBackendBridge()
{
    _restartRequested = false;
    if (_thread != nullptr && _thread->isRunning()) {
        if (_worker != nullptr) {
            auto *worker = static_cast<FileManagerWorker *>(_worker);
            QMetaObject::invokeMethod(worker, [worker] { worker->abort(); },
                                      Qt::QueuedConnection);
        }
        if (!_thread->wait(5000)) {
            _thread->quit();
            _thread->wait(2000);
        }
    }
}

QString FileManagerBackendBridge::idKey(const QJsonValue &id)
{
    if (id.isString())
        return id.toString();
    if (id.isDouble())
        return QString::number(qint64(id.toDouble()));
    return QString();
}

QString FileManagerBackendBridge::idKey(double id)
{
    return QString::number(qint64(id));
}

void FileManagerBackendBridge::start()
{
    if (!_acceptingRequests)
        return;
    if (_stopping) {
        _restartRequested = true;
        return;
    }
    if (_thread != nullptr && _thread->isRunning())
        return;
    if (_starting)
        return;
    _starting = true;
    _failed = false;
    _failure.clear();
    _lastError.clear();
    emit stateChanged();

    _thread = new QThread(this);
    auto *worker = new FileManagerWorker(QPointer<FileManagerBackendBridge>(this),
                                         ++_workerGeneration);
    _worker = worker;
    worker->moveToThread(_thread);
    connect(this, &FileManagerBackendBridge::streamFrameDelivered,
            worker, &FileManagerWorker::acknowledgeStreamFrame, Qt::QueuedConnection);
    connect(_thread, &QThread::finished, _worker, &QObject::deleteLater);
    connect(_thread, &QThread::finished, this,
            &FileManagerBackendBridge::onThreadFinished, Qt::QueuedConnection);
    _thread->start();

    QMetaObject::invokeMethod(worker, [worker] { worker->initialize(); },
                              Qt::QueuedConnection);
}

void FileManagerBackendBridge::onBackendReady(const QJsonObject &ready)
{
    if (!_starting || _stopping)
        return;
    _starting = false;
    _ready = true;
    _failed = false;
    _failure.clear();
    emit stateChanged();

    const std::deque<Queued> queued = std::move(_queue);
    _queue.clear();
    _queuedBytes = 0;
    for (const Queued &entry : queued) {
        if (!_pending.contains(idKey(entry.id)))
            continue;
        if (entry.listing)
            dispatchListing(entry.id, *entry.listing, entry.bytes);
        else if (entry.statOperation)
            dispatchStatOperation(entry.id, *entry.statOperation, entry.bytes);
        else
            dispatch(entry.request);
    }
    deliver(ready);
}

void FileManagerBackendBridge::stop(const QString &shutdownCommand)
{
    _restartRequested = false;
    if (_stopping)
        return;
    if (_thread == nullptr || !_thread->isRunning()) {
        _ready = false;
        _starting = false;
        _failed = false;
        _failure.clear();
        emit stateChanged();
        failAll(QStringLiteral("backend-stopping"), QStringLiteral("The native backend is closing."));
        return;
    }
    _stopping = true;
    const bool wasReady = _ready;
    _ready = false;
    _starting = false;
    _failed = false;
    _failure.clear();
    emit stateChanged();
    failAll(QStringLiteral("backend-stopping"), QStringLiteral("The native backend is closing."));

    if (_worker != nullptr) {
        auto *worker = static_cast<FileManagerWorker *>(_worker);
        QMetaObject::invokeMethod(worker, [worker, wasReady, shutdownCommand] {
            worker->shutdown(shutdownCommand, wasReady);
        }, Qt::QueuedConnection);
    }
}

void FileManagerBackendBridge::onThreadFinished()
{
    _worker = nullptr;
    if (_thread != nullptr) {
        _thread->deleteLater();
        _thread = nullptr;
    }
    const bool wasStopping = _stopping;
    _stopping = false;
    if (wasStopping) {
        _ready = false;
        _starting = false;
    } else {
        const bool wasReady = _ready;
        _ready = false;
        _starting = false;
        _failed = true;
        _failure = !_lastError.isEmpty()
            ? _lastError
            : (wasReady ? QStringLiteral("The File Manager backend stopped.")
                        : QStringLiteral("The native File Manager backend is missing or incompatible. Run vb-update to install it."));
        failAll(QStringLiteral("backend-unavailable"), _failure);
    }
    emit stateChanged();
    if (_restartRequested) {
        _restartRequested = false;
        start();
    }
}

double FileManagerBackendBridge::request(const QString &command, const QVariantMap &args,
                                         const QJSValue &onOk, const QJSValue &onFail,
                                         const QJSValue &onEvent, const QJSValue &owner)
{
    if (!_acceptingRequests)
        return 0;
    if (_stopping && !_restartRequested) {
        if (onFail.isCallable() && _engine != nullptr) {
            const QVariantMap error{
                {QStringLiteral("code"), QStringLiteral("backend-stopping")},
                {QStringLiteral("message"), QStringLiteral("The native backend is closing.")},
            };
            onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
        }
        return 0;
    }
    const double id = _nextId++;
    const QString key = idKey(id);
    // Listing and file operations use typed requests. Everything else is sent
    // as a JSON object.
    const bool listingCommand = command == QLatin1String("list")
        || command == QLatin1String("unwatch");
    std::optional<ListingCommandRequest> listing;
    std::optional<StatOperationRequest> statOperation;
    QJsonObject request;
    qint64 bytes = 0;
    if (listingCommand) {
        listing = listingCommandFromVariant(command, args);
        if (!listing) {
            if (onFail.isCallable() && _engine != nullptr) {
                const QVariantMap error{
                    {QStringLiteral("code"), QStringLiteral("invalid-argument")},
                    {QStringLiteral("message"), QStringLiteral("The native request is invalid.")},
                };
                onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
            }
            return 0;
        }
        bytes = qint64(listingRequestWireSize(*listing));
    } else if (auto typedStat = statOperationCommandFromVariant(command, args)) {
        statOperation = std::move(typedStat);
        bytes = qint64(statOperationRequestWireSize(*statOperation));
    } else {
        for (auto it = args.constBegin(); it != args.constEnd(); ++it) {
            if (!it.value().isValid())
                continue;
            request.insert(it.key(), QJsonValue::fromVariant(it.value()));
        }
        request.insert(QStringLiteral("id"), id);
        request.insert(QStringLiteral("cmd"), command);
        request.insert(QStringLiteral("interactive"), true);
        bytes = qint64(requestWireSize(request));
    }
    if (bytes > kMaxLineBytes) {
        if (onFail.isCallable() && _engine != nullptr) {
            const QVariantMap error{
                {QStringLiteral("code"), QStringLiteral("too-large")},
                {QStringLiteral("message"), QStringLiteral("The native request exceeds the 8 MiB limit.")},
            };
            onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
        }
        return 0;
    }

    const bool cancelRead = !command.isEmpty() && command == _cancelReadCommand;
    const bool cancelOperation = !command.isEmpty() && command == _cancelOperationCommand;
    // Cancel commands get extra room so that a full queue can still be
    // cancelled.
    const int reserve = !_ready ? 0 : cancelOperation ? 2 : cancelRead ? 1 : 0;
    const int limit = kMaxPendingRequests * (1 + reserve);
    if (_pending.size() >= limit
        || (!_ready && _queuedBytes + bytes > kMaxQueuedBytes)) {
        if (onFail.isCallable() && _engine != nullptr) {
            const QVariantMap error{
                {QStringLiteral("code"), QStringLiteral("busy")},
                {QStringLiteral("message"), QStringLiteral("The native request queue is full")},
            };
            onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
        }
        return 0;
    }

    Pending pending;
    pending.onOk = onOk;
    pending.onFail = onFail;
    pending.onEvent = onEvent;
    pending.owner = owner;
    if (!cancelRead)
        pending.replaceKey = args.value(QStringLiteral("replaceKey")).toString();
    _pending.insert(key, pending);

    if (_ready && _worker != nullptr) {
        if (listing)
            dispatchListing(id, *listing, bytes);
        else if (statOperation)
            dispatchStatOperation(id, *statOperation, bytes);
        else
            dispatch(request);
        return id;
    }
    // Not ready yet: start the worker and hold the request until it is.
    if (!_starting && !_stopping && (_thread == nullptr || !_thread->isRunning()))
        start();
    _queue.push_back(Queued{id, request, bytes, std::move(listing),
                            std::move(statOperation)});
    _queuedBytes += bytes;
    return id;
}

void FileManagerBackendBridge::dispatch(const QJsonObject &request)
{
    if (_worker == nullptr)
        return;
    auto *worker = static_cast<FileManagerWorker *>(_worker);
    QMetaObject::invokeMethod(worker, [worker, request] {
        worker->handle(request);
    }, Qt::QueuedConnection);
}

void FileManagerBackendBridge::dispatchListing(double id, const ListingCommandRequest &request,
                                               qint64 wireBytes)
{
    if (_worker == nullptr)
        return;
    auto *worker = static_cast<FileManagerWorker *>(_worker);
    QMetaObject::invokeMethod(worker, [worker, id, request, wireBytes] {
        worker->handleListing(id, request, wireBytes);
    }, Qt::QueuedConnection);
}

void FileManagerBackendBridge::dispatchStatOperation(double id,
                                                     const StatOperationRequest &request,
                                                     qint64 wireBytes)
{
    if (_worker == nullptr)
        return;
    auto *worker = static_cast<FileManagerWorker *>(_worker);
    QMetaObject::invokeMethod(worker, [worker, id, request, wireBytes] {
        worker->handleStatOperation(id, request, wireBytes);
    }, Qt::QueuedConnection);
}

void FileManagerBackendBridge::deliver(const QJsonObject &payload)
{
    if (_stopping)
        return;
    const QJsonValue eventValue = payload.value(QStringLiteral("event"));
    if (eventValue.isString()) {
        const QString kind = eventValue.toString();
        if (kind == QLatin1String("error")) {
            _lastError = payload.value(QStringLiteral("message")).toString();
            emit stateChanged();
            emit event(jsonObjectToJsValue(_engine, payload));
            return;
        }
        if (!payload.contains(QStringLiteral("id"))) {
            emit event(jsonObjectToJsValue(_engine, payload));
            return;
        }
        const QString key = idKey(payload.value(QStringLiteral("id")));
        auto it = _pending.find(key);
        if (it != _pending.end() && it->onEvent.isCallable() && _engine != nullptr) {
            it->onEvent.call(QJSValueList{jsonObjectToJsValue(_engine, payload)});
        }
        return;
    }

    const QString key = idKey(payload.value(QStringLiteral("id")));
    auto it = _pending.find(key);
    if (it == _pending.end())
        return;
    const Pending pending = it.value();
    _pending.erase(it);
    if (payload.value(QStringLiteral("ok")).toBool()) {
        if (pending.onOk.isCallable() && _engine != nullptr) {
            const QJsonValue result = payload.value(QStringLiteral("result"));
            pending.onOk.call(QJSValueList{jsonResultToJsValue(_engine, result)});
        }
        return;
    }
    if (pending.onFail.isCallable() && _engine != nullptr) {
        QVariantMap error;
        const QJsonValue err = payload.value(QStringLiteral("error"));
        if (err.isObject())
            error = err.toObject().toVariantMap();
        if (error.isEmpty()) {
            error.insert(QStringLiteral("code"), QStringLiteral("failed"));
            error.insert(QStringLiteral("message"), QStringLiteral("The operation failed"));
        }
        pending.onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
    }
}

void FileManagerBackendBridge::deliverReply(const QJsonValue &id, const vb::ipc::Reply &reply)
{
    if (_stopping)
        return;
    const QString key = idKey(id);
    auto it = _pending.find(key);
    if (it == _pending.end())
        return;
    const Pending pending = it.value();
    _pending.erase(it);
    if (reply.isOk()) {
        if (pending.onOk.isCallable() && _engine != nullptr)
            pending.onOk.call(QJSValueList{jsonObjectToJsValue(_engine, reply.resultObject())});
        return;
    }
    if (pending.onFail.isCallable() && _engine != nullptr) {
        QVariantMap error;
        error.insert(QStringLiteral("code"),
                     reply.errorCode().isEmpty() ? QStringLiteral("failed") : reply.errorCode());
        error.insert(QStringLiteral("message"),
                     reply.errorMessage().isEmpty() ? QStringLiteral("The operation failed")
                                                    : reply.errorMessage());
        pending.onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
    }
}

void FileManagerBackendBridge::deliverSearchBatch(const SearchBatchEvent &event)
{
    if (_stopping || _engine == nullptr)
        return;
    const QString key = idKey(event.id);
    auto it = _pending.find(key);
    if (it == _pending.end() || !it->onEvent.isCallable())
        return;
    QVector<ListingEntry> entries;
    entries.reserve(event.entries.size());
    for (const EntryFacts &facts : event.entries) {
        ListingEntry entry;
        entry.facts = facts;
        entry.standard = true;
        entries.append(entry);
    }
    QJSValue payload = _engine->newObject();
    payload.setProperty(QStringLiteral("id"), jsonToJsValue(_engine, event.id));
    payload.setProperty(QStringLiteral("event"), QJSValue(QStringLiteral("entries")));
    payload.setProperty(QStringLiteral("entries"), listingEntriesToJsValue(_engine, entries));
    it->onEvent.call(QJSValueList{payload});
}

void FileManagerBackendBridge::deliverListingReply(const QJsonValue &id,
                                                   const ListingCommandResult &result)
{
    if (_stopping)
        return;
    const QString key = idKey(id);
    auto it = _pending.find(key);
    if (it == _pending.end())
        return;
    const Pending pending = it.value();
    _pending.erase(it);
    if (const auto *error = std::get_if<BackendError>(&result)) {
        if (pending.onFail.isCallable() && _engine != nullptr) {
            QJSValue object = _engine->newObject();
            object.setProperty(QStringLiteral("code"), QJSValue(error->code));
            object.setProperty(QStringLiteral("message"), QJSValue(error->message));
            pending.onFail.call(QJSValueList{object});
        }
        return;
    }
    if (!pending.onOk.isCallable() || _engine == nullptr)
        return;
    if (std::holds_alternative<UnwatchResult>(result)) {
        pending.onOk.call(QJSValueList{_engine->newObject()});
        return;
    }
    pending.onOk.call(QJSValueList{
        listingResultToJsValue(_engine, std::get<ListingResult>(result))});
}

void FileManagerBackendBridge::deliverStatOperationReply(const QJsonValue &id,
                                                         const StatOperationResult &result)
{
    if (_stopping)
        return;
    const QString key = idKey(id);
    auto it = _pending.find(key);
    if (it == _pending.end())
        return;
    const Pending pending = it.value();
    _pending.erase(it);
    if (const auto *error = std::get_if<BackendError>(&result)) {
        if (pending.onFail.isCallable() && _engine != nullptr) {
            QJSValue object = _engine->newObject();
            object.setProperty(QStringLiteral("code"), QJSValue(error->code));
            object.setProperty(QStringLiteral("message"), QJSValue(error->message));
            pending.onFail.call(QJSValueList{object});
        }
        return;
    }
    if (!pending.onOk.isCallable() || _engine == nullptr)
        return;
    pending.onOk.call(QJSValueList{statOperationResultToJsValue(_engine, result)});
}

void FileManagerBackendBridge::deliverListingBatch(const ListingBatchEvent &event)
{
    if (_stopping || _engine == nullptr)
        return;
    const QString key = idKey(event.id);
    auto it = _pending.find(key);
    if (it == _pending.end() || !it->onEvent.isCallable())
        return;
    QJSValue payload = _engine->newObject();
    payload.setProperty(QStringLiteral("id"), jsonToJsValue(_engine, event.id));
    payload.setProperty(QStringLiteral("event"), QJSValue(QStringLiteral("entries")));
    payload.setProperty(QStringLiteral("entries"),
                        listingEntriesToJsValue(_engine, event.entries));
    it->onEvent.call(QJSValueList{payload});
}

void FileManagerBackendBridge::deliverListingServiceEvent(const ListingServiceEvent &serviceEvent)
{
    if (_stopping || _engine == nullptr)
        return;
    if (const auto *changed = std::get_if<ListingChangedEvent>(&serviceEvent)) {
        QJSValue payload = _engine->newObject();
        payload.setProperty(QStringLiteral("event"), QJSValue(QStringLiteral("changed")));
        payload.setProperty(QStringLiteral("path"), QJSValue(changed->path));
        payload.setProperty(QStringLiteral("pathKey"), QJSValue(changed->pathKey));
        if (changed->hasUpdate) {
            payload.setProperty(QStringLiteral("entries"),
                                listingEntriesToJsValue(_engine, changed->entries));
            QJSValue removed = _engine->newArray(static_cast<uint>(changed->removed.size()));
            for (qsizetype i = 0; i < changed->removed.size(); ++i) {
                removed.setProperty(static_cast<quint32>(i),
                                    QJSValue(changed->removed.at(i)));
            }
            payload.setProperty(QStringLiteral("removed"), removed);
            if (changed->hasFreeBytes)
                payload.setProperty(QStringLiteral("freeBytes"), QJSValue(double(changed->freeBytes)));
        }
        emit event(payload);
        return;
    }
    const ListingStagedOutputsEvent &outputs =
        std::get<ListingStagedOutputsEvent>(serviceEvent);
    QJSValue payload = _engine->newObject();
    payload.setProperty(QStringLiteral("event"), QJSValue(QStringLiteral("stagedOutputs")));
    payload.setProperty(QStringLiteral("path"), QJSValue(outputs.path));
    payload.setProperty(QStringLiteral("pathKey"), QJSValue(outputs.pathKey));
    payload.setProperty(QStringLiteral("entries"),
                        listingEntriesToJsValue(_engine, outputs.entries));
    emit event(payload);
}

void FileManagerBackendBridge::reclaimMemory()
{
    if (_engine != nullptr)
        _engine->collectGarbage();
    vb::host::trimAllocator();
}

void FileManagerBackendBridge::release(const QJSValue &owner)
{
    QSet<QString> cancelKeys;
    for (auto it = _pending.begin(); it != _pending.end();) {
        if (it->owner.strictlyEquals(owner)) {
            if (!it->replaceKey.isEmpty())
                cancelKeys.insert(it->replaceKey);
            it = _pending.erase(it);
        } else {
            ++it;
        }
    }
    for (auto it = _queue.begin(); it != _queue.end();) {
        if (!_pending.contains(idKey(it->id))) {
            _queuedBytes = qMax<qint64>(0, _queuedBytes - it->bytes);
            it = _queue.erase(it);
        } else {
            ++it;
        }
    }
    if (!_ready || _cancelReadCommand.isEmpty())
        return;
    for (const Pending &pending : _pending) {
        if (!pending.replaceKey.isEmpty())
            cancelKeys.remove(pending.replaceKey);
    }
    const QJSValue none;
    for (const QString &key : cancelKeys)
        request(_cancelReadCommand, QVariantMap{{QStringLiteral("replaceKey"), key}},
                none, none, none, none);
}

bool FileManagerBackendBridge::withdraw(double id)
{
    const QString key = idKey(id);
    for (auto it = _queue.begin(); it != _queue.end(); ++it) {
        if (idKey(it->id) != key)
            continue;
        _queuedBytes = qMax<qint64>(0, _queuedBytes - it->bytes);
        _queue.erase(it);
        auto pending = _pending.find(key);
        if (pending != _pending.end()) {
            const Pending entry = pending.value();
            _pending.erase(pending);
            if (entry.onFail.isCallable() && _engine != nullptr) {
                const QVariantMap error{
                    {QStringLiteral("code"), QStringLiteral("cancelled")},
                    {QStringLiteral("message"), QStringLiteral("The operation was cancelled.")},
                };
                entry.onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
            }
        }
        return true;
    }
    return false;
}

void FileManagerBackendBridge::failAll(const QString &code, const QString &message)
{
    const QHash<QString, Pending> pending = _pending;
    _pending.clear();
    _queue.clear();
    _queuedBytes = 0;
    for (const Pending &entry : pending) {
        if (entry.onFail.isCallable() && _engine != nullptr) {
            const QVariantMap error{
                {QStringLiteral("code"), code},
                {QStringLiteral("message"), message},
            };
            entry.onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
        }
    }
}

} // namespace vb::filemanagerapp
