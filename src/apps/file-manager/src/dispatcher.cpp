#include "dispatcher.h"
#include "requestidentity.h"
#include "fsbackend.h"
#include "remoteservice.h"
#include "reply.h"
#include "thumbnailrunner.h"
#include "thumbnailwire.h"

#include <QJsonArray>

#include <algorithm>
#include <limits>
#include <unistd.h>

namespace {

int thumbnailCapacity()
{
    const int cpuSlots = qMax(1, QThread::idealThreadCount() / 4);
    const long pages = sysconf(_SC_PHYS_PAGES);
    const long pageSize = sysconf(_SC_PAGESIZE);
    if (pages <= 0 || pageSize <= 0)
        return 1;
    // Budget one quarter of installed RAM using the larger decoder ceiling.
    // This is a startup limit, so thumbnail dispatch never polls memory.
    const qint64 memorySlots = qint64(pages) * pageSize / (4LL * ThumbnailWire::mediaAddressSpace);
    return int(std::clamp(memorySlots, qint64{1}, qint64{cpuSlots}));
}

bool isMediaThumbnail(const QJsonObject &request)
{
    return request.value(QStringLiteral("kind")).toString() != QLatin1String("image");
}

Reply supersededReply()
{
    return Reply::fail(QStringLiteral("superseded"),
                       QStringLiteral("A newer request replaced this read"));
}

QString itemList(const QJsonArray &items)
{
    if (items.size() == 1)
        return requestPathText(items.first());
    return QStringLiteral("%1 items").arg(items.size());
}

// {"id":<id>,"event":"entries",<body>} where body is "entries":[...].
QByteArray frameEntries(const QByteArray &id, const QByteArray &body)
{
    QByteArray line;
    line.reserve(body.size() + id.size() + 32);
    line += "{\"id\":";
    line += id;
    line += ",\"event\":\"entries\",";
    line += body;
    line += "}\n";
    return line;
}

} // namespace

const Dispatcher::Operation Dispatcher::_operations[] = {
    {"copy", Files, true, "copy %1 -> %2", Operation::Transfer},
    {"move", Files, true, "move %1 -> %2", Operation::Transfer},
    {"delete", Files, true, "delete %1", Operation::Paths},
    {"shred", Files, true, "shredding %1", Operation::Paths},
    {"trash", Files, true, "trash %1", Operation::Paths},
    {"restoreTrash", Files, true, "restoring items from the Trash"},
    {"emptyTrash", Files, true, "emptying the Trash"},
    {"mkdir", Files, false, "creating a folder", Operation::None},
    {"newFile", Files, false, "creating a file", Operation::None},
    {"newFromTemplate", Files, false, "creating a file from a template", Operation::None},
    {"rename", Files, false, "renaming %1", Operation::Path},
    {"bulkRename", Files, true, "bulk renaming selected items"},
    {"bulkRenameUndo", Files, true, "undoing a bulk rename"},
    {"setExecutable", Files, false, "changing permissions on %1", Operation::Path},
    {"archiveCompress", Archives, true, "compressing %1", Operation::Sources},
    {"archiveExtract", Archives, true, "extracting %1", Operation::Path},
    {"archiveResolve", Archives, true, "finishing an extraction"},
    {"mount", Devices, true, "mounting a device"},
    {"setMountPoint", Devices, true, "setting a mount point"},
    {"unlock", Devices, true, "unlocking a device"},
    {"unmount", Devices, true, "unmounting a device"},
    {"lock", Devices, true, "locking a device"},
    {"powerOff", Devices, true, "powering off a drive"},
};

const Dispatcher::Operation *Dispatcher::operationFor(const QString &command)
{
    const auto match = std::find_if(std::begin(_operations), std::end(_operations),
        [&](const Operation &operation) { return command == QLatin1String(operation.command); });
    return match == std::end(_operations) ? nullptr : match;
}

QJsonObject Dispatcher::operations()
{
    QJsonObject result;
    for (const auto &operation : _operations)
        result.insert(QLatin1String(operation.command), operation.cancellable);
    return result;
}

QString Dispatcher::describeOperation(const Job &job)
{
    if (job.statOperation) {
        const auto typedList = [](const QStringList &items) {
            if (items.size() == 1)
                return items.first();
            return QStringLiteral("%1 items").arg(items.size());
        };
        const StatOperationRequest &request = *job.statOperation;
        QString description = QString::fromLatin1(job.operation->description);
        switch (job.operation->detail) {
        case Operation::None:
            break;
        case Operation::Path:
            description = description.arg(operationScalarDisplay(request));
            break;
        case Operation::Paths:
            description = description.arg(typedList(operationPathListDisplay(request)));
            break;
        case Operation::Sources:
            description = description.arg(typedList(operationSourceListDisplay(request)));
            break;
        case Operation::Transfer:
            description = description.arg(typedList(operationSourceListDisplay(request)),
                                          operationDestinationDisplay(request));
            break;
        }
        description.replace(QLatin1Char('\n'), QLatin1Char(' '));
        description.replace(QLatin1Char('\r'), QLatin1Char(' '));
        return description;
    }
    const auto &request = job.request;
    QString description = QString::fromLatin1(job.operation->description);
    switch (job.operation->detail) {
    case Operation::None:
        break;
    case Operation::Path:
        description = description.arg(requestPathText(request.value(QStringLiteral("path"))));
        break;
    case Operation::Paths:
        description = description.arg(itemList(request.value(QStringLiteral("paths")).toArray()));
        break;
    case Operation::Sources:
        description = description.arg(itemList(request.value(QStringLiteral("sources")).toArray()));
        break;
    case Operation::Transfer:
        description = description.arg(itemList(request.value(QStringLiteral("sources")).toArray()),
                                      requestPathText(request.value(QStringLiteral("destination"))));
        break;
    }
    // The control CLI uses one line per operation, including filenames.
    description.replace(QLatin1Char('\n'), QLatin1Char(' '));
    description.replace(QLatin1Char('\r'), QLatin1Char(' '));
    return description;
}

Dispatcher::Dispatcher(FsBackend &backend, Output output, std::function<void()> idle,
                       ListingReplySink listingReply, ListingBatchSink listingBatch,
                       StatOperationReplySink statReply, RawReplySink rawReply,
                       SearchBatchSink searchBatch)
    : _backend(backend), _output(std::move(output)), _idle(std::move(idle)),
      _listingReply(std::move(listingReply)), _listingBatch(std::move(listingBatch)),
      _statReply(std::move(statReply)), _rawReply(std::move(rawReply)),
      _searchBatch(std::move(searchBatch)),
      _workers(Thumbnail + thumbnailCapacity())
{
    const char *names[] = {
        "fm-browse", "fm-search", "fm-usage", "fm-metadata", "fm-files",
        "fm-archives", "fm-archive-check", "fm-launch",
        "fm-inventory", "fm-devices", "fm-network", "fm-applications", "fm-print",
        "fm-thumb-cache",
    };
    static_assert(std::size(names) == Thumbnail, "lane name table must match the fixed lanes");
    for (int i = 0; i < Thumbnail; ++i) {
        auto &worker = _workers[i];
        worker.thread.setObjectName(QString::fromLatin1(names[i]));
        if (i != ThumbnailCache && i != Archives && i != ArchiveChecks && i != Launch
            && i != Applications)
            startWorker(worker);
    }
    for (int i = 0; i < thumbnailWorkers(); ++i)
        _workers[Thumbnail + i].thread.setObjectName(QStringLiteral("fm-thumbnail-%1").arg(i + 1));
    _backend.attachWatcher(_workers[Browse].thread);
}

int Dispatcher::thumbnailWorkers() const
{
    return int(_workers.size()) - Thumbnail;
}

int Dispatcher::laneCount() const
{
    int count = 0;
    for (const Worker &worker : _workers) {
        if (worker.thread.isRunning())
            ++count;
    }
    return count;
}

int Dispatcher::workerCount() const
{
    return ThumbnailRunner::activeWorkerCount();
}

Dispatcher::~Dispatcher()
{
    stop();
    // Cancel I/O and wake blocked stream producers before joining workers.
    for (auto &worker : _workers)
        worker.thread.wait();
}

void Dispatcher::startWorker(Worker &worker)
{
    worker.context = new QObject;
    worker.context->moveToThread(&worker.thread);
    connect(&worker.thread, &QThread::finished, worker.context, &QObject::deleteLater);
    worker.thread.start();
}

Dispatcher::Lane Dispatcher::laneFor(const QString &command, const QJsonObject &request)
{
    if (command == QLatin1String("thumbnail"))
        return Thumbnail;
    if (command == QLatin1String("thumbnailCacheInfo") || command == QLatin1String("clearThumbnailCache"))
        return ThumbnailCache;
    if (command == QLatin1String("archiveDiscard"))
        return Archives;
    if (command == QLatin1String("archiveAccess") || command == QLatin1String("archiveCapabilities"))
        return ArchiveChecks;
    // places stays independent of mount: a 180 s polkit prompt must not stop
    // the three-second device poll.
    if (command == QLatin1String("places") || command == QLatin1String("locations")
        || command == QLatin1String("networks")
        || command == QLatin1String("diagnostics"))
        return Inventory;
    if (command == QLatin1String("deviceInfo") ||
        command == QLatin1String("deviceHealth") ||
        command == QLatin1String("deviceHealthAttributes") ||
        command == QLatin1String("deviceHealthRefresh") ||
        command == QLatin1String("deviceHealthSample"))
        return Devices;
    if (command == QLatin1String("search"))
        return Search;
    if (command == QLatin1String("gitSigns"))
        return Metadata;
    if (command == QLatin1String("usage"))
        return Usage;
    if (command == QLatin1String("mediaInfo"))
        return Metadata;
    // Capacity probes go through GIO on the network lane, next to the remote
    // reads they describe, so a slow server cannot stall local browsing.
    if (command == QLatin1String("networkUsage"))
        return Network;
    if ((command == QLatin1String("list") || command == QLatin1String("stat")
         || command == QLatin1String("capabilities") || command == QLatin1String("open"))
        && RemoteService::isRemoteUri(request.value(QStringLiteral("path")).toString()))
        return Network;
    if (command == QLatin1String("open") || command == QLatin1String("openTerminal")
        || command == QLatin1String("execute"))
        return Launch;
    // Discovery, association resolution and application launching share one
    // lane: they read the same catalog and its monitors are thread-affine.
    if (command == QLatin1String("applications") || command == QLatin1String("openWithCandidates")
        || command == QLatin1String("openWith") || command == QLatin1String("templates"))
        return Applications;
    // Printing is its own lane: a CUPS socket that stops answering must not
    // hold up browse, launch or archive work.
    if (command == QLatin1String("printStatus")
        || command == QLatin1String("printCapabilities")
        || command == QLatin1String("printSubmit")
        || command == QLatin1String("printJobs")
        || command == QLatin1String("printCancel"))
        return Print;
    // Per-folder `.directory` reads and writes are small metadata work.
    // Keep them off the Files lane so a long copy or archive operation does
    // not hold up a folder's remembered view; sharing Browse also preserves
    // their order with each other.
    if (command == QLatin1String("readFolderView")
        || command == QLatin1String("writeFolderView"))
        return Browse;
    if (command == QLatin1String("list") || command == QLatin1String("stat")
        || command == QLatin1String("capabilities")
        || command == QLatin1String("trashList") || command == QLatin1String("unwatch"))
        return Browse;
    return Files;
}

void Dispatcher::supersede(const QString &key)
{
    for (auto &worker : _workers) {
        if (worker.active && worker.active->replaceKey == key) {
            worker.active->superseded.store(true, std::memory_order_relaxed);
            worker.active->cancel.cancel();
        }
    }
    wakeStreams();
    for (auto it = _pending.begin(); it != _pending.end();) {
        const auto &job = *it;
        if (job->replaceKey != key) {
            ++it;
            continue;
        }
        _pendingBytes -= job->wireBytes;
        if (job->listing)
            sendListingError(job->id, QStringLiteral("superseded"),
                             QStringLiteral("A newer request replaced this read"));
        else if (job->statOperation)
            sendStatError(job->id, QStringLiteral("superseded"),
                          QStringLiteral("A newer request replaced this read"));
        else
            sendRawReply(job->request.value(QStringLiteral("id")), supersededReply());
        it = _pending.erase(it);
    }
}

void Dispatcher::wakeStreams()
{
    // Synchronize with the wait predicate after cancelling jobs outside the
    // mutex. A GIO cancellation can invoke callbacks on this thread.
    const std::lock_guard lock(_streamMutex);
    _streamReady.notify_all();
}

bool Dispatcher::cancelMutation(const QJsonValue &target, bool includeArchives)
{
    const auto jobId = [](const Job &job) {
        if (job.statOperation || job.listing)
            return job.id;
        return job.request.value(QStringLiteral("id"));
    };
    const bool targeted = !target.isUndefined();
    for (const Worker &worker : _workers) {
        const auto &job = worker.active;
        if (!job || (targeted && jobId(*job) != target))
            continue;
        if (job->operation && job->operation->cancellable
            && (includeArchives || job->lane != Archives)) {
            job->cancel.cancel();
            return true;
        }
    }
    if (targeted) {
        for (auto it = _pending.begin(); it != _pending.end(); ++it) {
            const auto &job = *it;
            if (jobId(*job) != target
                || (job->lane == Archives && !includeArchives)
                || !job->operation || !job->operation->cancellable)
                continue;
            if (job->statOperation)
                sendStatError(target, QStringLiteral("cancelled"),
                              QStringLiteral("The operation was cancelled."));
            else
                sendRawReply(target, Reply::fail(QStringLiteral("cancelled"),
                    QStringLiteral("The operation was cancelled.")));
            _pendingBytes -= job->wireBytes;
            _pending.erase(it);
            return true;
        }
    }
    return false;
}

QJsonObject Dispatcher::activity() const
{
    QJsonArray operations;

    const auto append = [&](const std::shared_ptr<Job> &job) {
        if (!job || !job->operation)
            return;
        operations.append(QJsonObject{
            {QStringLiteral("command"), QLatin1String(job->operation->command)},
            {QStringLiteral("description"), describeOperation(*job)},
        });
    };

    for (const auto &worker : _workers)
        append(worker.active);
    for (const auto &job : _pending)
        append(job);

    return {
        {QStringLiteral("busy"), !operations.isEmpty()},
        {QStringLiteral("operations"), operations},
    };
}

void Dispatcher::submit(QJsonObject request, qsizetype wireBytes)
{
    if (_stopping)
        return;
    const QString command = request.value(QStringLiteral("cmd")).toString();
    const QJsonValue id = request.value(QStringLiteral("id"));
    const bool interactive = request.value(QStringLiteral("interactive")).toBool();

    if (command == QLatin1String("shutdown")) {
        sendRawReply(id, Reply::ok());
        beginShutdown();
        return;
    }
    if (_finishing) {
        sendRawReply(id, Reply::fail(QStringLiteral("backend-stopping"),
                            QStringLiteral("The File Manager is stopping.")));
        return;
    }

    // Control requests must stay answerable while every lane is saturated.
    if (command == QLatin1String("ping")) {
        QJsonObject result = activity();
        result.insert(QStringLiteral("pong"), true);
        sendRawReply(id, Reply::ok(result));
        return;
    }
    if (command == QLatin1String("cancel")) {
        const bool includeArchives = !request.value(QStringLiteral("foreground")).toBool();
        const auto targets = request.value(QStringLiteral("targets"));
        if (targets.isArray()) {
            QJsonArray cancelled;
            for (const auto &target : targets.toArray()) {
                if (cancelMutation(target, includeArchives))
                    cancelled.append(target);
            }
            sendRawReply(id, Reply::ok({{QStringLiteral("cancelledTargets"), cancelled}}));
        } else {
            const bool cancelled = cancelMutation(request.value(QStringLiteral("target")), includeArchives);
            sendRawReply(id, Reply::ok({{QStringLiteral("cancelled"), cancelled}}));
        }
        // Remove every cancelled admission before dispatch can refill a lane.
        schedule();
        return;
    }
    if (command == QLatin1String("cancelRead")) {
        const QString key = request.value(QStringLiteral("replaceKey")).toString();
        if (!key.isEmpty())
            supersede(key);
        sendRawReply(id, Reply::ok());
        schedule();
        return;
    }

    if (const auto parsed = statOperationCommandFromJson(request)) {
        submitStatOperation(id, std::move(*parsed), wireBytes);
        return;
    }

    if (command == QLatin1String("list") || command == QLatin1String("unwatch")) {
        auto typed = listingCommandFromJson(request);
        if (typed) {
            submitListing(id, std::move(*typed), wireBytes);
            return;
        }
    }

    QString key;
    // A thumbnail shares its request key with the viewport entry that wants
    // it. Cancelling the key now reaches queued and running decodes, so an
    // obsolete row releases its worker instead of finishing a result no
    // subscriber will read.
    if (interactive && (command == QLatin1String("list") || command == QLatin1String("search")
                        || command == QLatin1String("stat") || command == QLatin1String("usage")
                        || command == QLatin1String("mediaInfo")
                        || command == QLatin1String("archiveAccess")
                        || command == QLatin1String("thumbnail")
                        || command == QLatin1String("bulkRenamePreview")
                        || command == QLatin1String("gitSigns")
                        || command == QLatin1String("trashList"))) {
        key = request.value(QStringLiteral("replaceKey")).toString();
        if (!key.isEmpty())
            supersede(key);
    }

    if (_pending.size() >= 128 || _pendingBytes + wireBytes > 16 * 1024 * 1024) {
        sendRawReply(id, Reply::fail(QStringLiteral("busy"),
                            QStringLiteral("The file manager request queue is full")));
        return;
    }
    const Operation *operation = operationFor(command);
    // The operation descriptor owns mutation policy. AdminSession is
    // thread-affine even when the descriptor normally uses Files.
    const Lane lane = FsBackend::usesAdminSession(command, request) ? Devices
        : operation ? operation->lane : laneFor(command, request);
    if (lane == Archives && std::count_if(_pending.begin(), _pending.end(), [](const auto &job) {
            return job->lane == Archives;
        }) >= 4) {
        sendRawReply(id, Reply::fail(QStringLiteral("busy"),
                            QStringLiteral("The archive queue is full.")));
        return;
    }
    if (lane == Thumbnail
        && std::count_if(_pending.begin(), _pending.end(), [](const auto &job) {
            return job->lane == Thumbnail;
        }) >= 24) {
        sendRawReply(id, Reply::fail(QStringLiteral("busy"),
                            QStringLiteral("The thumbnail queue is full")));
        return;
    }

    auto job = std::make_shared<Job>();
    job->request = std::move(request);
    job->id = id;
    job->lane = lane;
    job->operation = operation;
    job->sequence = _nextSequence++;
    job->ordered = !interactive;
    job->replaceKey = std::move(key);
    job->wireBytes = wireBytes;
    _pendingBytes += wireBytes;
    _pending.push_back(std::move(job));
    schedule();
}

void Dispatcher::submitListing(QJsonValue id, ListingCommandRequest request, qsizetype wireBytes)
{
    if (_stopping)
        return;
    if (_finishing) {
        sendListingError(id, QStringLiteral("backend-stopping"),
                         QStringLiteral("The File Manager is stopping."));
        return;
    }
    QString command;
    QString replaceKey;
    bool interactive = true;
    bool stream = false;
    Lane lane = Browse;
    if (auto *list = std::get_if<ListingRequest>(&request)) {
        command = QStringLiteral("list");
        replaceKey = list->replaceKey;
        interactive = list->interactive;
        stream = list->stream;
        if (DeviceService::isAdminPath(list->path.requested))
            lane = Devices;
        else if (RemoteService::isRemoteUri(list->path.pathFieldString))
            lane = Network;
    } else {
        const UnwatchRequest &unwatch = std::get<UnwatchRequest>(request);
        command = QStringLiteral("unwatch");
        replaceKey = unwatch.replaceKey;
        interactive = unwatch.interactive;
        lane = Browse;
    }
    if (interactive && command == QLatin1String("list") && !replaceKey.isEmpty())
        supersede(replaceKey);
    if (_pending.size() >= 128 || _pendingBytes + wireBytes > 16 * 1024 * 1024) {
        sendListingError(id, QStringLiteral("busy"),
                         QStringLiteral("The file manager request queue is full"));
        return;
    }
    auto job = std::make_shared<Job>();
    job->id = std::move(id);
    job->command = std::move(command);
    job->stream = stream;
    job->listing = std::move(request);
    job->lane = lane;
    job->sequence = _nextSequence++;
    job->ordered = !interactive;
    job->replaceKey = std::move(replaceKey);
    job->wireBytes = wireBytes;
    _pendingBytes += wireBytes;
    _pending.push_back(std::move(job));
    schedule();
}

void Dispatcher::submitStatOperation(QJsonValue id, StatOperationRequest request,
                                     qsizetype wireBytes)
{
    if (_stopping)
        return;
    if (_finishing) {
        sendStatError(id, QStringLiteral("backend-stopping"),
                      QStringLiteral("The File Manager is stopping."));
        return;
    }
    const QString command = statOperationCommand(request);
    const QString replaceKey = statOperationReplaceKey(request);
    const bool interactive = statOperationInteractive(request);
    if (interactive
        && (command == QLatin1String("stat") || command == QLatin1String("usage")
            || command == QLatin1String("trashList"))
        && !replaceKey.isEmpty())
        supersede(replaceKey);
    if (_pending.size() >= 128 || _pendingBytes + wireBytes > 16 * 1024 * 1024) {
        sendStatError(id, QStringLiteral("busy"),
                      QStringLiteral("The file manager request queue is full"));
        return;
    }
    Lane lane = Files;
    if (statOperationUsesAdminSession(request)) {
        lane = Devices;
    } else if (command == QLatin1String("usage")) {
        lane = Usage;
    } else if (command == QLatin1String("stat") || command == QLatin1String("capabilities")) {
        lane = RemoteService::isRemoteUri(statOperationPathFieldString(request))
            ? Network : Browse;
    } else if (command == QLatin1String("trashList")) {
        lane = Browse;
    }
    auto job = std::make_shared<Job>();
    job->id = std::move(id);
    job->command = command;
    job->statOperation = std::move(request);
    job->operation = operationFor(command);
    job->lane = lane;
    job->sequence = _nextSequence++;
    job->ordered = !interactive;
    job->replaceKey = replaceKey;
    job->wireBytes = wireBytes;
    _pendingBytes += wireBytes;
    _pending.push_back(std::move(job));
    schedule();
}

int Dispatcher::idleWorkerFor(const Job &job) const
{
    if (job.lane != Thumbnail)
        return _workers[job.lane].active ? -1 : job.lane;

    // Prefer a warm decoder of the right kind. Every thumbnail worker can
    // switch codecs when the queue has work for only one kind.
    const bool media = isMediaThumbnail(job.request);
    int available = -1;
    const int end = Thumbnail + thumbnailWorkers();
    for (int i = Thumbnail; i < end; ++i) {
        const auto &worker = _workers[i];
        if (worker.active)
            continue;
        if (worker.thumbnailMedia == media)
            return i;
        if (available < 0 || !worker.thumbnailMedia.has_value())
            available = i;
    }
    return available;
}

void Dispatcher::schedule()
{
    if (_stopping)
        return;

    constexpr auto none = std::numeric_limits<quint64>::max();
    quint64 oldestActive = none;
    quint64 activeFence = none;
    for (const Worker &worker : _workers) {
        if (!worker.active)
            continue;
        oldestActive = std::min(oldestActive, worker.active->sequence);
        if (worker.active->ordered)
            activeFence = std::min(activeFence, worker.active->sequence);
    }
    if (_pending.empty() && oldestActive == none) {
        if (_finishing && !_idleSent) {
            _idleSent = true;
            _idle();
        }
        return;
    }
    if (_outputBlocked)
        return;

    // The deque is in submission order. A fence blocks the rest of the
    // deque, so one pass can fill the free lanes without rechecking all jobs
    // that precede each candidate.
    // An elevated file job uses Devices for execution and reserves the
    // ordinary Files slot for ordering. Do not let a later transfer pass an
    // earlier one waiting on either lane.
    const auto &deviceJob = _workers[Devices].active;
    bool devicesReserved = deviceJob != nullptr;
    bool filesReserved = _workers[Files].active
        || (deviceJob && deviceJob->operation && deviceJob->operation->lane == Files);
    for (auto it = _pending.begin(); it != _pending.end();) {
        const auto job = *it;
        if (job->sequence > activeFence
            || (job->ordered && (it != _pending.begin() || oldestActive < job->sequence)))
            break;
        const bool devices = job->lane == Devices;
        const bool files = job->lane == Files || (job->operation && job->operation->lane == Files);
        const bool waiting = (devices && devicesReserved) || (files && filesReserved);
        devicesReserved |= devices;
        filesReserved |= files;
        if (waiting) {
            ++it;
            continue;
        }
        const int workerIndex = idleWorkerFor(*job);
        if (workerIndex < 0) {
            ++it;
            continue;
        }
        _pendingBytes -= job->wireBytes;
        it = _pending.erase(it);
        start(job, workerIndex);
        oldestActive = std::min(oldestActive, job->sequence);
        if (job->ordered)
            break;
    }
}

void Dispatcher::start(const std::shared_ptr<Job> &job, int workerIndex)
{
    Worker &worker = _workers[workerIndex];
    if (!worker.context) {
        startWorker(worker);
        if (job->lane == Archives) {
            // Codec threads inherit this nice value on Linux.
            QMetaObject::invokeMethod(worker.context, [] {
                const int adjusted = ::nice(5);
                Q_UNUSED(adjusted);
            }, Qt::QueuedConnection);
        }
    }
    worker.active = job;
    if (job->lane == Thumbnail)
        worker.thumbnailMedia = isMediaThumbnail(job->request);

    if (job->listing) {
        QMetaObject::invokeMethod(worker.context, [this, job, workerIndex] {
            ListingCommandResult result;
            if (job->superseded.load(std::memory_order_relaxed)) {
                result = BackendError{QStringLiteral("superseded"),
                                      QStringLiteral("A newer request replaced this read")};
            } else if (const auto *list = std::get_if<ListingRequest>(&*job->listing)) {
                ListingChunkSink listingStream;
                if ((job->lane == Browse || job->lane == Network) && job->stream) {
                    const QJsonValue id = job->id;
                    listingStream = [this, job, id](ListingBatch batch) {
                        postListingBatch(job, id, std::move(batch));
                    };
                }
                auto outcome = _backend.handleListing(*list, job->cancel, listingStream);
                if (job->superseded.load(std::memory_order_relaxed)) {
                    result = BackendError{QStringLiteral("superseded"),
                                          QStringLiteral("A newer request replaced this read")};
                } else if (outcome.ok()) {
                    result = outcome.take();
                } else {
                    result = BackendError{outcome.errorCode(), outcome.errorMessage()};
                }
            } else {
                auto outcome =
                    _backend.handleUnwatch(std::get<UnwatchRequest>(*job->listing));
                if (job->superseded.load(std::memory_order_relaxed)) {
                    result = BackendError{QStringLiteral("superseded"),
                                          QStringLiteral("A newer request replaced this read")};
                } else if (outcome.ok()) {
                    result = outcome.take();
                } else {
                    result = BackendError{outcome.errorCode(), outcome.errorMessage()};
                }
            }
            QMetaObject::invokeMethod(this, [this, job, workerIndex,
                                             result = std::move(result)]() mutable {
                if (!_stopping) {
                    if (job->superseded.load(std::memory_order_relaxed)) {
                        result = BackendError{QStringLiteral("superseded"),
                                              QStringLiteral("A newer request replaced this read")};
                    }
                    sendListingReply(job->id, result);
                }
                _workers[workerIndex].active.reset();
                schedule();
            }, Qt::QueuedConnection);
        }, Qt::QueuedConnection);
        return;
    }

    if (job->statOperation) {
        QMetaObject::invokeMethod(worker.context, [this, job, workerIndex] {
            StatOperationResult result;
            if (job->superseded.load(std::memory_order_relaxed)) {
                result = BackendError{QStringLiteral("superseded"),
                                      QStringLiteral("A newer request replaced this read")};
            } else {
                result = _backend.handleStatOperation(*job->statOperation, job->id,
                                                      job->cancel);
                if (job->superseded.load(std::memory_order_relaxed)) {
                    result = BackendError{QStringLiteral("superseded"),
                                          QStringLiteral("A newer request replaced this read")};
                }
            }
            QMetaObject::invokeMethod(this, [this, job, workerIndex,
                                             result = std::move(result)]() mutable {
                if (!_stopping) {
                    if (job->superseded.load(std::memory_order_relaxed)) {
                        result = BackendError{QStringLiteral("superseded"),
                                              QStringLiteral("A newer request replaced this read")};
                    }
                    sendStatReply(job->id, result);
                }
                _workers[workerIndex].active.reset();
                schedule();
            }, Qt::QueuedConnection);
        }, Qt::QueuedConnection);
        return;
    }

    QMetaObject::invokeMethod(worker.context, [this, job, workerIndex] {
        FsBackend::ChunkSink stream;
        // Search publishes its first matches while the walk is still running;
        // the same sink and backpressure path frames those batches.
        if ((job->lane == Browse || job->lane == Network || job->lane == Search)
            && job->request.value(QStringLiteral("stream")).toBool()) {
            const QJsonValue id = job->request.value(QStringLiteral("id"));
            stream = [this, job, id](QVector<EntryFacts> entries) {
                postEntries(job, id, std::move(entries));
            };
        }

        Reply reply;
        if (!job->superseded.load(std::memory_order_relaxed))
            reply = _backend.handle(job->request, job->cancel, stream);
        if (job->superseded.load(std::memory_order_relaxed) || reply.isEmpty())
            reply = supersededReply();
        const QJsonValue id = job->request.value(QStringLiteral("id"));
        QMetaObject::invokeMethod(this, [this, job, workerIndex, id,
                                         reply = std::move(reply)]() mutable {
            if (!_stopping) {
                if (job->superseded.load(std::memory_order_relaxed))
                    reply = supersededReply();
                sendRawReply(id, reply);
            }
            _workers[workerIndex].active.reset();
            schedule();
        }, Qt::QueuedConnection);
    }, Qt::QueuedConnection);
}

void Dispatcher::sendRawReply(const QJsonValue &id, const Reply &reply)
{
    if (_rawReply) {
        _rawReply(id, reply);
        return;
    }
    if (_output)
        _output(reply.frame(id));
}

void Dispatcher::postEntries(const std::shared_ptr<Job> &job, const QJsonValue &id,
                             QVector<EntryFacts> entries)
{
    {
        std::unique_lock lock(_streamMutex);
        _streamReady.wait(lock, [&] {
            return job->cancel.cancelled() || (!_outputBlocked && _streamFrames < 2);
        });
        if (job->cancel.cancelled())
            return;
        ++_streamFrames;
    }
    QMetaObject::invokeMethod(this, [this, job, id, entries = std::move(entries)]() mutable {
        if (!_stopping && !job->superseded.load(std::memory_order_relaxed)) {
            if (_searchBatch) {
                SearchBatchEvent event;
                event.id = id;
                event.entries = std::move(entries);
                _searchBatch(event);
            } else if (_output) {
                QByteArray body = "\"entries\":[";
                for (qsizetype i = 0; i < entries.size(); ++i) {
                    if (i > 0)
                        body += ',';
                    appendEntry(body, entries.at(i));
                }
                body += ']';
                _output(frameEntries(vb::ipc::encodeId(id), body));
            }
        }
        {
            std::lock_guard lock(_streamMutex);
            --_streamFrames;
        }
        _streamReady.notify_one();
    }, Qt::QueuedConnection);
}

void Dispatcher::postListingBatch(const std::shared_ptr<Job> &job, const QJsonValue &id,
                                  ListingBatch batch)
{
    {
        std::unique_lock lock(_streamMutex);
        _streamReady.wait(lock, [&] {
            return job->cancel.cancelled() || (!_outputBlocked && _streamFrames < 2);
        });
        if (job->cancel.cancelled())
            return;
        ++_streamFrames;
    }
    QMetaObject::invokeMethod(this, [this, job, id, batch = std::move(batch)]() mutable {
        if (!_stopping && !job->superseded.load(std::memory_order_relaxed)) {
            ListingBatchEvent event;
            event.id = id;
            event.entries = std::move(batch.entries);
            if (_listingBatch)
                _listingBatch(event);
            else if (_output)
                _output(listingBatchEventJsonLine(event));
        }
        {
            std::lock_guard lock(_streamMutex);
            --_streamFrames;
        }
        _streamReady.notify_one();
    }, Qt::QueuedConnection);
}

void Dispatcher::sendListingReply(const QJsonValue &id, const ListingCommandResult &result)
{
    if (_listingReply) {
        _listingReply(id, result);
        return;
    }
    if (_output)
        _output(listingCommandResultToReply(result).frame(id));
}

void Dispatcher::sendListingError(const QJsonValue &id, const QString &code,
                                  const QString &message)
{
    sendListingReply(id, BackendError{code, message});
}

void Dispatcher::sendStatReply(const QJsonValue &id, const StatOperationResult &result)
{
    if (_statReply) {
        _statReply(id, result);
        return;
    }
    if (_output)
        _output(statOperationResultToReply(result).frame(id));
}

void Dispatcher::sendStatError(const QJsonValue &id, const QString &code,
                               const QString &message)
{
    sendStatReply(id, BackendError{code, message});
}

void Dispatcher::beginShutdown()
{
    _finishing = true;
    for (auto &worker : _workers) {
        if (worker.active && !worker.active->operation) {
            worker.active->superseded.store(true, std::memory_order_relaxed);
            worker.active->cancel.cancel();
        }
    }
    wakeStreams();
    for (auto it = _pending.begin(); it != _pending.end();) {
        const auto &job = *it;
        if (job->operation) {
            ++it;
            continue;
        }
        _pendingBytes -= job->wireBytes;
        if (job->listing)
            sendListingError(job->id, QStringLiteral("superseded"),
                             QStringLiteral("A newer request replaced this read"));
        else if (job->statOperation)
            sendStatError(job->id, QStringLiteral("superseded"),
                          QStringLiteral("A newer request replaced this read"));
        else
            sendRawReply(job->request.value(QStringLiteral("id")), supersededReply());
        it = _pending.erase(it);
    }
    schedule();
}

void Dispatcher::finishInput()
{
    _finishing = true;
    schedule();
}

void Dispatcher::stop()
{
    if (_stopping)
        return;
    _stopping = true;
    for (auto &worker : _workers) {
        if (worker.active)
            worker.active->cancel.cancel();
        worker.thread.requestInterruption();
    }
    wakeStreams();
    _pending.clear();
    _pendingBytes = 0;
    for (auto &worker : _workers)
        worker.thread.quit();
}

void Dispatcher::setOutputBlocked(bool blocked)
{
    {
        std::lock_guard lock(_streamMutex);
        _outputBlocked = blocked;
    }
    if (!blocked) {
        _streamReady.notify_all();
        schedule();
    }
}
