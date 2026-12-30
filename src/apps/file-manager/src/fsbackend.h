#pragma once

#include "backendtypes.h"
#include "bulkrename.h"
#include "cancel.h"
#include "archiveservice.h"
#include "cupservice.h"
#include "deviceservice.h"
#include "fileentry.h"
#include "reply.h"
#include "templateservice.h"
#include "thumbnails.h"

#include <QJsonObject>
#include <QString>
#include <QVector>

#include <functional>
#include <memory>
#include <optional>

class DirectoryWatcher;
class StagedOutputs;
class QThread;

// File operations divided by thread-confinement rule.
//
// * Local listings and their watcher belong to Browse. Other local
// filesystem operations keep their state on the job's stack.
// * DeviceService confines the admin session to Devices. Inventory reads
// device snapshots through the monitor's owning thread.
//
// The backend never touches the event thread, never mutates a shared counter,
// and never cancels globally: the CancelToken a job carries is the only
// cancellation signal a handler sees.
class FsBackend {
public:
    using Emitter = std::function<void(const QJsonObject &)>;
    using ListingEventSink = std::function<void(const ListingServiceEvent &)>;
    // A partial search body, `"entries":[...]` without the enclosing braces.
    // The scheduler adds the request id and the `entries` event name, then
    // queues the line on the event thread. Listings have their own typed
    // batch sink; search remains JSON until its family is converted.
    using ChunkSink = std::function<void(QVector<EntryFacts>)>;

    explicit FsBackend(Emitter emitter, ListingEventSink listingEvents);
    ~FsBackend();

    FsBackend(const FsBackend &) = delete;
    FsBackend &operator=(const FsBackend &) = delete;

    Reply handle(const QJsonObject &request, const CancelToken &cancel,
                 const ChunkSink &stream = {});
    vb::Result<ListingResult> handleListing(const ListingRequest &request,
                                            const CancelToken &cancel,
                                            const ListingChunkSink &stream);
    vb::Result<UnwatchResult> handleUnwatch(const UnwatchRequest &request);
    StatOperationResult handleStatOperation(const StatOperationRequest &request,
                                            const QJsonValue &id,
                                            const CancelToken &cancel);

    // Routes admin-backed reads to the lane that owns the GIO admin mount.
    static bool usesAdminSession(const QString &command, const QJsonObject &request);

    // Called once, before any job is accepted, to hand the watcher to Browse.
    void attachWatcher(QThread &thread);

private:
    Emitter _emitter;
    ListingEventSink _listingEvents;
    TemplateService _templates;
    DeviceService _devices;
    CupsService _cups;
    ThumbnailService _thumbnails;
    BulkRenameService _bulkRename;
    ArchiveService::ExtractionSession _extraction;
    // One-entry cache for server-ordered listings (see _list): keyed by
    // the directory snapshot + sort/filter stamp, so any directory change
    // invalidates it via the same fingerprint continuations already
    // validate against. Only the Browse lane touches it.
    struct OrderedCache {
        QByteArray path;
        QString key;
        QVector<EntryFacts> facts;
        bool truncated = false;
    };
    std::optional<OrderedCache> _orderedCache;
    std::unique_ptr<StagedOutputs> _stagedOutputs;
    DirectoryWatcher *_watcher = nullptr;
    bool _watcherAttached = false;

    vb::Result<StatResult> _stat(const StatRequest &request, const CancelToken &cancel);
    // Operation-specific capabilities of one local, remote or admin
    // location: creating inside it (directories) and renaming/removing it
    // (entries, judged by the parent). The window caches directory answers
    // from listings and asks here only for entry-level menu patches.
    vb::Result<CapabilitiesResult> _capabilities(const CapabilitiesRequest &request,
                                                 const CancelToken &cancel);
    vb::Result<UsageResult> _usage(const UsageRequest &request, const CancelToken &cancel);
    Reply _mediaInfo(const QJsonObject &request, const CancelToken &cancel);
    Reply _newFromTemplate(const QJsonObject &request);
    Reply _search(const QJsonObject &request, const CancelToken &cancel,
                  const ChunkSink &stream);
    vb::Result<EntryOperationResult> _mkdir(const CreateEntryRequest &request);
    vb::Result<EntryOperationResult> _newFile(const CreateEntryRequest &request);
    vb::Result<EntryOperationResult> _rename(const RenameEntryRequest &request);
    vb::Result<SetExecutableResult> _setExecutable(const SetExecutableRequest &request);
    vb::Result<ConflictsResult> _conflicts(const ConflictsRequest &request,
                                           const CancelToken &cancel);
    vb::Result<TransferResult> _copy(const TransferRequest &request, const QJsonValue &id,
                                     const CancelToken &cancel);
    vb::Result<TrashResult> _trash(const TrashRequest &request, const QJsonValue &id,
                                   const CancelToken &cancel);
    Reply _trashExtractedArchive(const Reply &reply, const CancelToken &cancel);
    vb::Result<TrashListResult> _trashList(const CancelToken &cancel);
    vb::Result<RestoreTrashResult> _restoreTrash(const RestoreTrashRequest &request,
                                                 const QJsonValue &id,
                                                 const CancelToken &cancel);
    vb::Result<EmptyTrashResult> _emptyTrash(const EmptyTrashRequest &request,
                                             const QJsonValue &id,
                                             const CancelToken &cancel);
    vb::Result<DeleteResult> _remove(const DeleteRequest &request, const QJsonValue &id,
                                     const CancelToken &cancel);
    vb::Result<ShredResult> _shred(const ShredRequest &request, const QJsonValue &id,
                                   const CancelToken &cancel);
    Reply _open(const QJsonObject &request, const CancelToken &cancel);
    Reply _execute(const QJsonObject &request);
    Reply _openTerminal(const QJsonObject &request);
    Reply _openWith(const QJsonObject &request);
};
