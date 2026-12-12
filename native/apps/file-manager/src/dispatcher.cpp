#include "dispatcher.h"
#include "requestidentity.h"
#include "fsbackend.h"
#include "remoteservice.h"
#include "reply.h"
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
    {"trash", Files, true, "trash %1", Operation::Paths},
    {"restoreTrash", Files, true, "restoring items from the Trash"},
    {"emptyTrash", Files, true, "emptying the Trash"},
    {"mkdir", Files, false, "creating a folder", Operation::None},
    {"newFile", Files, false, "creating a file", Operation::None},
    {"rename", Files, false, "renaming %1", Operation::Path},
    {"bulkRename", Files, true, "bulk renaming selected items"},
    {"bulkRenameUndo", Files, true, "undoing a bulk rename"},
    {"setExecutable", Files, false, "changing permissions on %1", Operation::Path},
    {"archiveCompress", Archives, true, "compressing %1", Operation::Sources},
    {"archiveExtract", Archives, true, "extracting %1", Operation::Path},
    {"archiveResolve", Archives, true, "finishing an extraction"},
    {"mount", Devices, false, "mounting a device"},
    {"unlock", Devices, false, "unlocking a device"},
    {"unmount", Devices, false, "unmounting a device"},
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

Dispatcher::Dispatcher(FsBackend &backend, Output output, std::function<void()> idle)
    : _backend(backend), _output(std::move(output)), _idle(std::move(idle)),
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
    if (command == QLatin1String("deviceInfo"))
        return Devices;
    if (command == QLatin1String("search"))
        return Search;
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
    if (command == QLatin1String("open") || command == QLatin1String("openTerminal"))
        return Launch;
    // Discovery, association resolution and application launching share one
    // lane: they read the same catalog and its monitors are thread-affine.
    if (command == QLatin1String("applications") || command == QLatin1String("openWithCandidates")
        || command == QLatin1String("openWith"))
        return Applications;
    // Printing is its own lane: a CUPS socket that stops answering must not
    // hold up browse, launch or archive work.
    if (command == QLatin1String("printStatus")
        || command == QLatin1String("printCapabilities")
        || command == QLatin1String("printSubmit")
        || command == QLatin1String("printJobs")
        || command == QLatin1String("printCancel"))
        return Print;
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
        _output(supersededReply().frame(job->request.value(QStringLiteral("id"))));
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
    const bool targeted = !target.isUndefined();
    for (const Worker &worker : _workers) {
        const auto &job = worker.active;
        if (!job || (targeted && job->request.value(QStringLiteral("id")) != target))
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
            if (job->request.value(QStringLiteral("id")) != target
                || (job->lane == Archives && !includeArchives)
                || !job->operation || !job->operation->cancellable)
                continue;
            _output(Reply::fail(QStringLiteral("cancelled"),
                QStringLiteral("The operation was cancelled.")).frame(target));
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
        _output(Reply::ok().frame(id));
        beginShutdown();
        return;
    }
    if (_finishing) {
        _output(Reply::fail(QStringLiteral("backend-stopping"),
                            QStringLiteral("The File Manager is stopping.")).frame(id));
        return;
    }

    // Control requests must stay answerable while every lane is saturated.
    if (command == QLatin1String("ping")) {
        QJsonObject result = activity();
        result.insert(QStringLiteral("pong"), true);
        _output(Reply::ok(result).frame(id));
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
            _output(Reply::ok({{QStringLiteral("cancelledTargets"), cancelled}}).frame(id));
        } else {
            const bool cancelled = cancelMutation(request.value(QStringLiteral("target")), includeArchives);
            _output(Reply::ok({{QStringLiteral("cancelled"), cancelled}}).frame(id));
        }
        // Remove every cancelled admission before dispatch can refill a lane.
        schedule();
        return;
    }
    if (command == QLatin1String("cancelRead")) {
        const QString key = request.value(QStringLiteral("replaceKey")).toString();
        if (!key.isEmpty())
            supersede(key);
        _output(Reply::ok().frame(id));
        schedule();
        return;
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
                        || command == QLatin1String("trashList"))) {
        key = request.value(QStringLiteral("replaceKey")).toString();
        if (!key.isEmpty())
            supersede(key);
    }

    if (_pending.size() >= 128 || _pendingBytes + wireBytes > 16 * 1024 * 1024) {
        _output(Reply::fail(QStringLiteral("busy"),
                            QStringLiteral("The file manager request queue is full")).frame(id));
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
        _output(Reply::fail(QStringLiteral("busy"),
                            QStringLiteral("The archive queue is full.")).frame(id));
        return;
    }
    if (lane == Thumbnail
        && std::count_if(_pending.begin(), _pending.end(), [](const auto &job) {
            return job->lane == Thumbnail;
        }) >= 24) {
        _output(Reply::fail(QStringLiteral("busy"),
                            QStringLiteral("The thumbnail queue is full")).frame(id));
        return;
    }

    auto job = std::make_shared<Job>();
    job->request = std::move(request);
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

    QMetaObject::invokeMethod(worker.context, [this, job, workerIndex] {
        FsBackend::ChunkSink stream;
        // Search publishes its first matches while the walk is still running;
        // the same sink and backpressure path frames those batches.
        if ((job->lane == Browse || job->lane == Network || job->lane == Search)
            && job->request.value(QStringLiteral("stream")).toBool()) {
            const QByteArray id = vb::ipc::encodeId(job->request.value(QStringLiteral("id")));
            stream = [this, job, id](QByteArray body) {
                postEntries(job, id, std::move(body));
            };
        }

        Reply reply;
        if (!job->superseded.load(std::memory_order_relaxed))
            reply = _backend.handle(job->request, job->cancel, stream);
        if (job->superseded.load(std::memory_order_relaxed) || reply.isEmpty())
            reply = supersededReply();
        // Serialization happens here, on the worker, so a 20 000-entry
        // response never touches the event thread.
        QByteArray line = reply.frame(job->request.value(QStringLiteral("id")));
        QMetaObject::invokeMethod(this, [this, job, workerIndex, line = std::move(line)]() mutable {
            if (!_stopping) {
                if (job->superseded.load(std::memory_order_relaxed))
                    line = supersededReply().frame(job->request.value(QStringLiteral("id")));
                _output(std::move(line));
            }
            _workers[workerIndex].active.reset();
            schedule();
        }, Qt::QueuedConnection);
    }, Qt::QueuedConnection);
}

void Dispatcher::postEntries(const std::shared_ptr<Job> &job, const QByteArray &id,
                             QByteArray body)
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
    QMetaObject::invokeMethod(this, [this, job, line = frameEntries(id, body)]() mutable {
        if (!_stopping && !job->superseded.load(std::memory_order_relaxed))
            _output(std::move(line));
        {
            std::lock_guard lock(_streamMutex);
            --_streamFrames;
        }
        _streamReady.notify_one();
    }, Qt::QueuedConnection);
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
        _output(supersededReply().frame(job->request.value(QStringLiteral("id"))));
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
