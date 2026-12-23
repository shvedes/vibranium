#pragma once

#include "backendtypes.h"
#include "cancel.h"

#include <QByteArray>
#include <QJsonObject>
#include <QObject>
#include <QThread>
#include <QtGlobal>

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>

class FsBackend;

// Request admission and execution policy.
//
// Every job owns a CancelToken and runs on one single-consumer lane.
// The lanes are split by failure domain rather than by CPU count:
//
// Browse list/stat/trashList and the directory watcher; newest wins by
// replaceKey, so a stale multi-second walk stops at its next check.
// Search recursive find; never waits behind a folder-size walk.
// Usage recursive size; never delays a search.
// Metadata MediaInfo probes; a slow container header cannot delay browsing.
// Files ordinary mutations, serialized to preserve transfer ordering.
// Archives compression and extraction, serialized for CPU and I/O budget.
// ArchiveChecks codec discovery and destination checks off the browse lane.
// Launch local launch requests independent of filesystem mutations.
// Applications desktop entry discovery, MIME association resolution and
// launching with a chosen application. Its own lane keeps a
// directory walk for a newly installed application away from
// browse reads and from launch requests.
// Print CUPS discovery, capability reads, job submission and job
// control. CUPS calls block, so they stay off the UI thread and
// away from browsing lanes even when cupsd is unreachable.
// Inventory places/polling; a polkit prompt or a slow phone cannot freeze
// the device list.
// Devices mount/unlock/unmount plus admin-backed reads, which share the
// process's single GIO admin mount and must stay on one thread.
// Network GIO list/stat/open independently of local browsing.
// Thumbnail shared pool of image, video and audio decoders.
// Cache thumbnail cache accounting and clearing.
//
// Interactive requests (the window sets `interactive`) run concurrently and
// may overtake each other; replies are correlated by id. Requests without it
// are "ordered" and act as fences: they wait for every earlier request to
// finish, and later requests wait for them. That keeps a scripted client's
// read-after-write semantics without penalizing the UI.
//
// Only the event thread touches queue state. A worker receives one job at a
// time and reports completion by posting back to it, so no lock protects the
// pending deque or the per-lane active slot.
class Dispatcher : public QObject {
public:
    using Output = std::function<void(QByteArray)>;
    using ListingReplySink = std::function<void(const QJsonValue &id,
                                                const ListingCommandResult &result)>;
    using ListingBatchSink = std::function<void(const ListingBatchEvent &event)>;
    using StatOperationReplySink = std::function<void(const QJsonValue &id,
                                                      const StatOperationResult &result)>;
    using RawReplySink = std::function<void(const QJsonValue &id, const Reply &reply)>;

    Dispatcher(FsBackend &backend, Output output, std::function<void()> idle,
               ListingReplySink listingReply = {}, ListingBatchSink listingBatch = {},
               StatOperationReplySink statReply = {}, RawReplySink rawReply = {},
               SearchBatchSink searchBatch = {});
    ~Dispatcher() override;

    Dispatcher(const Dispatcher &) = delete;
    Dispatcher &operator=(const Dispatcher &) = delete;

    void submit(QJsonObject request, qsizetype wireBytes);
    void submitListing(QJsonValue id, ListingCommandRequest request, qsizetype wireBytes);
    void submitStatOperation(QJsonValue id, StatOperationRequest request, qsizetype wireBytes);
    // Snapshot of mutations that a restart would discard. Called on the event
    // thread, the same thread that owns the queue and active slots.
    QJsonObject activity() const;
    static QJsonObject operations();
    void finishInput();
    void stop();
    void setOutputBlocked(bool blocked);
    int thumbnailWorkers() const;
    int laneCount() const;
    int workerCount() const;

private:
    enum Lane { Browse, Search, Usage, Metadata, Files, Archives, ArchiveChecks, Launch,
                Inventory, Devices, Network, Applications, Print,
                ThumbnailCache, Thumbnail };

    struct Operation {
        const char *command;
        Lane lane;
        bool cancellable;
        const char *description;
        enum Detail { None, Path, Paths, Sources, Transfer } detail = None;
    };

    struct Job {
        QJsonObject request;
        QJsonValue id;
        QString command;
        bool stream = false;
        std::optional<ListingCommandRequest> listing;
        std::optional<StatOperationRequest> statOperation;
        const Operation *operation = nullptr;
        Lane lane = Files;
        quint64 sequence = 0;
        bool ordered = false;
        QString replaceKey;
        qsizetype wireBytes = 0;
        CancelToken cancel;
        std::atomic_bool superseded{false};
    };

    struct Worker {
        QThread thread;
        QObject *context = nullptr;
        std::shared_ptr<Job> active;
        std::optional<bool> thumbnailMedia;
    };

    FsBackend &_backend;
    Output _output;
    std::function<void()> _idle;
    ListingReplySink _listingReply;
    ListingBatchSink _listingBatch;
    StatOperationReplySink _statReply;
    RawReplySink _rawReply;
    SearchBatchSink _searchBatch;
    std::deque<Worker> _workers;
    std::deque<std::shared_ptr<Job>> _pending;
    qsizetype _pendingBytes = 0;
    quint64 _nextSequence = 1;
    bool _finishing = false;
    bool _stopping = false;
    bool _outputBlocked = false;
    bool _idleSent = false;

    // Bound payloads waiting in Qt's event queue as well as in JsonChannel.
    std::mutex _streamMutex;
    std::condition_variable _streamReady;
    int _streamFrames = 0;

    static Lane laneFor(const QString &command, const QJsonObject &request);
    static const Operation *operationFor(const QString &command);
    static QString describeOperation(const Job &job);
    static const Operation _operations[];
    int idleWorkerFor(const Job &job) const;
    void startWorker(Worker &worker);
    void supersede(const QString &key);
    void wakeStreams();
    bool cancelMutation(const QJsonValue &target, bool includeArchives);
    void beginShutdown();
    void schedule();
    void start(const std::shared_ptr<Job> &job, int workerIndex);
    void sendRawReply(const QJsonValue &id, const Reply &reply);
    void postEntries(const std::shared_ptr<Job> &job, const QJsonValue &id,
                     QVector<EntryFacts> entries);
    void sendListingReply(const QJsonValue &id, const ListingCommandResult &result);
    void sendListingError(const QJsonValue &id, const QString &code, const QString &message);
    void sendStatReply(const QJsonValue &id, const StatOperationResult &result);
    void sendStatError(const QJsonValue &id, const QString &code, const QString &message);
    void postListingBatch(const std::shared_ptr<Job> &job, const QJsonValue &id,
                          ListingBatch batch);
};
