#pragma once

#include "bulkrename.h"
#include "cancel.h"
#include "archiveservice.h"
#include "cupservice.h"
#include "deviceservice.h"
#include "fileentry.h"
#include "reply.h"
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
//   * Local listings and their watcher belong to Browse. Other local
//     filesystem operations keep their state on the job's stack.
//   * DeviceService confines the admin session to Devices. Inventory reads
//     device snapshots through the monitor's owning thread.
//
// The backend never touches the event thread, never mutates a shared counter,
// and never cancels globally: the CancelToken a job carries is the only
// cancellation signal a handler sees.
class FsBackend {
public:
    using Emitter = std::function<void(const QJsonObject &)>;
    // A partial listing body, `"entries":[...]` without the enclosing braces.
    // The scheduler adds the request id and the `entries` event name, then
    // queues the line on the event thread. A sink is only passed for a list
    // that explicitly asked to stream; it is empty otherwise.
    using ChunkSink = std::function<void(QByteArray)>;

    explicit FsBackend(Emitter emitter);
    ~FsBackend();

    FsBackend(const FsBackend &) = delete;
    FsBackend &operator=(const FsBackend &) = delete;

    Reply handle(const QJsonObject &request, const CancelToken &cancel,
                 const ChunkSink &stream = {});

    // Routes admin-backed reads to the lane that owns the GIO admin mount.
    static bool usesAdminSession(const QString &command, const QJsonObject &request);

    // Called once, before any job is accepted, to hand the watcher to Browse.
    void attachWatcher(QThread &thread);

private:
    Emitter _emitter;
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

    Reply _list(const QJsonObject &request, const CancelToken &cancel,
                const ChunkSink &stream);
    Reply _stat(const QJsonObject &request, const CancelToken &cancel);
    // Operation-specific capabilities of one local, remote or admin
    // location: creating inside it (directories) and renaming/removing it
    // (entries, judged by the parent). The window caches directory answers
    // from listings and asks here only for entry-level menu patches.
    Reply _capabilities(const QJsonObject &request, const CancelToken &cancel);
    Reply _usage(const QJsonObject &request, const CancelToken &cancel);
    Reply _mediaInfo(const QJsonObject &request, const CancelToken &cancel);
    Reply _search(const QJsonObject &request, const CancelToken &cancel,
                  const ChunkSink &stream);
    Reply _mkdir(const QJsonObject &request);
    Reply _newFile(const QJsonObject &request);
    Reply _rename(const QJsonObject &request);
    Reply _setExecutable(const QJsonObject &request);
    Reply _conflicts(const QJsonObject &request, const CancelToken &cancel);
    Reply _copy(const QJsonObject &request, const CancelToken &cancel);
    Reply _trash(const QJsonObject &request, const CancelToken &cancel);
    Reply _trashList(const CancelToken &cancel);
    Reply _restoreTrash(const QJsonObject &request, const CancelToken &cancel);
    Reply _emptyTrash(const QJsonObject &request, const CancelToken &cancel);
    Reply _remove(const QJsonObject &request, const CancelToken &cancel);
    Reply _open(const QJsonObject &request, const CancelToken &cancel);
    Reply _openTerminal(const QJsonObject &request);
    Reply _openWith(const QJsonObject &request);
};
