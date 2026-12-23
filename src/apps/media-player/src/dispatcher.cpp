#include "dispatcher.h"

#include "backendtypes.h"
#include "encode.h"
#include "imageworker.h"
#include "localworker.h"
#include "previewworker.h"

#include <vb/ipc/reply.h>
#include <vb/paths/paths.h>

#include <QCoreApplication>
#include <QDBusConnection>
#include <QDBusInterface>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QTemporaryFile>
#include <QVariantMap>

#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <unistd.h>

namespace {

constexpr qsizetype maxActiveJobs = 128;
constexpr qint64 maxAssemblyBytes = 32 * 1024 * 1024;
constexpr int maxChunkBytes = 256 * 1024;

QString mediaCacheRoot()
{
    return QDir(QString::fromStdString(vb::paths::vibraniumCache()))
        .filePath(QStringLiteral("media-player"));
}

QString cacheRoot()
{
    return mediaCacheRoot() + QStringLiteral("/previews-v1");
}

QString imageryRoot(const QString &name)
{
    return mediaCacheRoot() + QLatin1Char('/') + name;
}

// Owner-private runtime dir (the same resolution as the control
// socket): staging files created there by QTemporaryFile are O_EXCL
// with a random name and 0600, never a predictable /tmp name.
QString runtimeDir()
{
    const QString runtime = QString::fromStdString(vb::paths::vibraniumRuntime());
    if (runtime.isEmpty())
        return QString();
    QDir().mkpath(runtime);
    return runtime;
}

template <typename LaneT>
LaneT *makeLaneThreaded(Dispatcher *dispatcher, LaneT *lane, QList<QThread *> &threads)
{
    auto *thread = new QThread(dispatcher);
    lane->moveToThread(thread);
    QObject::connect(thread, &QThread::finished, lane, &QObject::deleteLater);
    thread->start();
    threads.append(thread);
    lane->setCompleter([dispatcher](JobPtr job, vb::ipc::Reply reply) {
        QMetaObject::invokeMethod(
            dispatcher,
            [dispatcher, job = std::move(job), reply = std::move(reply)]() mutable {
                dispatcher->finishJob(std::move(job), std::move(reply));
            },
            Qt::QueuedConnection);
    });
    return lane;
}

} // namespace

void DispatcherTransport::typedReply(const QJsonValue &id, const MetaResult &result)
{
    if (const auto *error = std::get_if<BackendError>(&result)) {
        reply(id, vb::ipc::Reply::fail(error->code, error->message));
        return;
    }
    reply(id, vb::ipc::Reply::ok(metaResultToJsonObject(result)));
}

void DispatcherTransport::typedReply(const QJsonValue &id, const ImageResult &result)
{
    if (const auto *error = std::get_if<BackendError>(&result)) {
        reply(id, vb::ipc::Reply::fail(error->code, error->message));
        return;
    }
    reply(id, vb::ipc::Reply::ok(imageResultToJsonObject(result)));
}

void DispatcherTransport::typedReply(const QJsonValue &id, const MprisResult &result)
{
    if (const auto *error = std::get_if<BackendError>(&result)) {
        reply(id, vb::ipc::Reply::fail(error->code, error->message));
        return;
    }
    reply(id, vb::ipc::Reply::ok(mprisResultToJsonObject(result)));
}

void DispatcherTransport::typedEvent(const MprisCommandEvent &event)
{
    this->event(mprisCommandEventToJsonObject(event));
}

Dispatcher::Dispatcher(DispatcherTransport *transport, QObject *parent)
    : QObject(parent)
    , _transport(transport)
    , _cache(cacheRoot())
    , _thumbsCache(imageryRoot(QStringLiteral("image-thumbs-v1")), QStringLiteral("jpg"))
    , _tilesCache(imageryRoot(QStringLiteral("image-tiles-v1")), QStringLiteral("png"))
    , _mpris(new MprisPublisher(this))
{
    // No lane and no native library here: laneFor() creates each lane on
    // its first admitted job, after initializing the library it needs on
    // this thread (FFmpeg/VAAPI for previews and artwork, libvips for
    // imagery and export), so the one-time setup never races a lane.
    _mpris->setCommandSink([this](const QString &action, double value) {
        _transport->typedEvent(MprisCommandEvent{action, value});
    });
}

Dispatcher::~Dispatcher()
{
    for (Lane *lane : _lanes) {
        if (lane)
            lane->requestStop();
    }
    for (auto *encode : _encodes)
        encode->job->cancel.cancel();
    for (const JobPtr &job : _active)
        job->cancel.cancel();
    for (QThread *thread : _threads) {
        thread->quit();
        thread->wait();
        delete thread;
    }
    _threads.clear();
    for (auto *encode : _encodes) {
        if (!encode->tempPath.isEmpty())
            ::unlink(encode->tempPath.toUtf8().constData());
        delete encode;
    }
    _encodes.clear();
    for (const Assembly &assembly : _assemblies)
        QFile::remove(assembly.path);
    _assemblies.clear();
}

bool Dispatcher::busy() const
{
    // One definition of busy: encodes, an active export, or unsaved edits.
    // AppControl1.Status reports this flag beside its detail string, so the
    // two must never disagree (an export reported detail but idled here).
    return !busyDetail().isEmpty();
}

QString Dispatcher::busyDetail() const
{
    if (!_encodes.isEmpty())
        return QStringLiteral("encoding in progress");
    // An active export also counts; _active holds it under its jobKey.
    for (const JobPtr &job : _active) {
        if (job->cmd == QLatin1String("composeExport")
            || job->cmd == QLatin1String("exportCommit"))
            return QStringLiteral("export in progress");
    }
    if (_dirty.load())
        return QStringLiteral("unsaved edits");
    return {};
}

int Dispatcher::laneCount() const
{
    int count = 0;
    for (Lane *lane : _lanes) {
        if (lane != nullptr)
            ++count;
    }
    return count;
}

int Dispatcher::workerCount() const
{
    return LocalWorkerRunner::activeWorkerCount();
}

void Dispatcher::sendReply(const JobPtr &job, vb::ipc::Reply reply)
{
    const QJsonValue id(job->id);
    if (job->typedMeta()) {
        if (job->superseded.load()) {
            _transport->typedReply(id, MetaResult(BackendError{
                QStringLiteral("superseded"),
                QStringLiteral("Superseded by a newer request.")}));
        } else if (job->metaResult.has_value()) {
            _transport->typedReply(id, *job->metaResult);
        } else {
            _transport->typedReply(id, MetaResult(BackendError{
                QStringLiteral("failed"),
                QStringLiteral("The operation failed")}));
        }
        return;
    }
    if (job->typedImage()) {
        if (job->superseded.load()) {
            _transport->typedReply(id, ImageResult(BackendError{
                QStringLiteral("superseded"),
                QStringLiteral("Superseded by a newer request.")}));
        } else if (job->imageResult.has_value()) {
            _transport->typedReply(id, *job->imageResult);
        } else {
            _transport->typedReply(id, ImageResult(BackendError{
                QStringLiteral("failed"),
                QStringLiteral("The operation failed")}));
        }
        return;
    }
    if (job->superseded.load())
        reply = vb::ipc::Reply::fail(QStringLiteral("superseded"),
                                      QStringLiteral("Superseded by a newer request."));
    _transport->reply(id, reply);
}

void Dispatcher::finishJob(JobPtr job, vb::ipc::Reply reply)
{
    _active.remove(job->id);
    if (!job->replaceKey.isEmpty()
        && _byReplaceKey.value(job->replaceKey) == job)
        _byReplaceKey.remove(job->replaceKey);
    sendReply(job, std::move(reply));
    maybeQuitAfterRetained();
}

void Dispatcher::handleMeta(qint64 id, MetaRequest request, const QString &jobKey)
{
    auto job = std::make_shared<Job>();
    job->id = id;
    job->jobKey = jobKey;
    QString path;
    if (const auto *probe = std::get_if<ProbeRequest>(&request)) {
        path = probe->path;
        job->cmd = probe->full ? QStringLiteral("probeFull") : QStringLiteral("probe");
        job->replaceKey = probe->full ? QStringLiteral("probeFull:") + path
                                     : QStringLiteral("probe");
    } else {
        const auto &stat = std::get<StatRequest>(request);
        path = stat.path;
        job->cmd = QStringLiteral("statPath");
        job->replaceKey = QStringLiteral("stat:") + path;
    }
    job->metaRequest = std::move(request);
    submitComputational(job, LaneId::Metadata);
}

void Dispatcher::handleMpris(const QJsonValue &id, const MprisRequest &request)
{
    _mpris->publish(request.snapshot);
    _transport->typedReply(id, MprisResult(MprisPublishResult{}));
}

void Dispatcher::handleImage(qint64 id, ImageRequest request)
{
    auto job = std::make_shared<Job>();
    job->id = id;
    if (const auto *info = std::get_if<ImageInfoRequest>(&request)) {
        const QString path = info->path;
        job->cmd = QStringLiteral("imageInfo");
        job->replaceKey = QStringLiteral("info:") + path;
        job->imageRequest = std::move(request);
        submitComputational(job, LaneId::Imagery);
        return;
    }
    if (const auto *thumb = std::get_if<ImageThumbRequest>(&request)) {
        const QString path = thumb->path;
        job->cmd = QStringLiteral("imageThumb");
        job->replaceKey = QStringLiteral("thumb:") + path;
        job->imageRequest = std::move(request);
        submitComputational(job, LaneId::ImageryBg);
        return;
    }
    if (const auto *preview = std::get_if<ImagePreviewRequest>(&request)) {
        const QString path = preview->path;
        job->cmd = QStringLiteral("imagePreview");
        job->replaceKey = QStringLiteral("preview:") + path;
        job->imageRequest = std::move(request);
        submitComputational(job, LaneId::Imagery);
        return;
    }
    const ImageTileRequest &tile = std::get<ImageTileRequest>(request);
    const QString path = tile.path;
    job->cmd = QStringLiteral("imageTile");
    job->replaceKey = QStringLiteral("tile:") + path
        + QLatin1Char(':')
        + QString::number(tile.scale, 'g', 6)
        + QLatin1Char(':') + QString::number(tile.x)
        + QLatin1Char(':') + QString::number(tile.y);
    job->imageRequest = std::move(request);
    _tileLaneFlip = !_tileLaneFlip;
    submitComputational(job, _tileLaneFlip ? LaneId::ImageryTileA : LaneId::ImageryTileB);
}

Lane *Dispatcher::laneFor(LaneId id)
{
    if (_quitting)
        return nullptr;
    Lane *&slot = _lanes[size_t(id)];
    if (slot != nullptr)
        return slot;
    const auto ffmpeg = [this] {
        if (!_ffmpegReady) {
            (void)PreviewWorker::available();
            _ffmpegReady = true;
        }
    };
    const auto vips = [this] {
        if (!_vipsReady) {
            (void)imageWorkerAvailable();
            _vipsReady = true;
        }
    };
    switch (id) {
    case LaneId::Metadata:
        // avformat probing and libmediainfo need no global setup; the
        // VAAPI device probe stays off the file-open path until the first
        // preview decode asks for it.
        slot = makeLaneThreaded(this, new MetadataLane, _threads);
        break;
    case LaneId::PreviewInteractive:
        ffmpeg();
        slot = makeLaneThreaded(this, new PreviewLane(&_cache, false), _threads);
        break;
    case LaneId::PreviewBackground:
        ffmpeg();
        slot = makeLaneThreaded(this, new PreviewLane(&_cache, true), _threads);
        break;
    case LaneId::Export:
        vips();
        slot = makeLaneThreaded(this, new ExportLane, _threads);
        break;
    case LaneId::Imagery:
        vips();
        slot = makeLaneThreaded(
            this, new ImageryLane(&_thumbsCache, &_tilesCache, ImageryLane::Mode::Interactive),
            _threads);
        break;
    case LaneId::ImageryBg:
        vips();
        slot = makeLaneThreaded(
            this, new ImageryLane(&_thumbsCache, &_tilesCache, ImageryLane::Mode::Thumbs),
            _threads);
        break;
    case LaneId::ImageryTileA:
    case LaneId::ImageryTileB:
        // Both tile lanes start together: a viewport's tiles alternate
        // between them, so the second is needed on the second tile.
        vips();
        _lanes[size_t(LaneId::ImageryTileA)] = makeLaneThreaded(
            this, new ImageryLane(&_thumbsCache, &_tilesCache, ImageryLane::Mode::Tiles),
            _threads);
        _lanes[size_t(LaneId::ImageryTileB)] = makeLaneThreaded(
            this, new ImageryLane(&_thumbsCache, &_tilesCache, ImageryLane::Mode::Tiles),
            _threads);
        break;
    case LaneId::Encode: {
        auto *lane = new EncodeLane([this](const JobPtr &job, double percent) {
            if (_quitting)
                return;
            const QString jobKey = job->jobKey;
            QMetaObject::invokeMethod(this, [this, jobKey, percent] {
                if (_quitting)
                    return;
                _transport->event(
                    QJsonObject{{QStringLiteral("event"), QStringLiteral("jobProgress")},
                                {QStringLiteral("jobKey"), jobKey},
                                {QStringLiteral("percent"), percent}});
            }, Qt::QueuedConnection);
        });
        auto *thread = new QThread(this);
        lane->moveToThread(thread);
        QObject::connect(thread, &QThread::finished, lane, &QObject::deleteLater);
        thread->start();
        _threads.append(thread);
        lane->setCompleter([this](JobPtr job, vb::ipc::Reply reply) {
            QMetaObject::invokeMethod(
                this,
                [this, job = std::move(job), reply = std::move(reply)]() {
                    finishEncodeJob(job, reply);
                },
                Qt::QueuedConnection);
        });
        slot = lane;
        break;
    }
    case LaneId::Count:
        return nullptr;
    }
    return _lanes[size_t(id)];
}

void Dispatcher::submitComputational(JobPtr job, LaneId id)
{
    const auto fail = [this, &job](const QString &code, const QString &message) {
        if (job->typedMeta())
            _transport->typedReply(QJsonValue(job->id), MetaResult(BackendError{code, message}));
        else if (job->typedImage())
            _transport->typedReply(QJsonValue(job->id), ImageResult(BackendError{code, message}));
        else
            _transport->reply(QJsonValue(job->id), vb::ipc::Reply::fail(code, message));
    };
    if (stopping()) {
        fail(QStringLiteral("backend-stopping"),
             QStringLiteral("The native backend is closing."));
        return;
    }
    if (!_active.isEmpty() && _active.size() >= maxActiveJobs) {
        fail(QStringLiteral("busy"),
             QStringLiteral("The native request queue is full"));
        return;
    }
    if (!job->replaceKey.isEmpty()) {
        if (auto previous = _byReplaceKey.value(job->replaceKey)) {
            previous->superseded.store(true);
            previous->cancel.cancel();
        }
        _byReplaceKey.insert(job->replaceKey, job);
    }
    Lane *lane = laneFor(id);
    if (lane == nullptr) {
        fail(QStringLiteral("backend-stopping"),
             QStringLiteral("The native backend is closing."));
        return;
    }
    _active.insert(job->id, job);
    lane->submit(job);
}

void Dispatcher::maybeQuitAfterRetained()
{
    if (!_quitting && (_shutdownRequested || _eof) && _encodes.isEmpty())
        beginQuit();
}

void Dispatcher::beginQuit()
{
    if (_quitting)
        return;
    _quitting = true;
    for (Lane *lane : _lanes) {
        if (lane)
            lane->requestStop();
    }
    for (const JobPtr &job : _active)
        job->cancel.cancel();
    for (const Assembly &assembly : _assemblies)
        QFile::remove(assembly.path);
    _assemblies.clear();
    // finish drains queued replies/events before the channel reports
    // drained, which is what quits the app — quitting here would drop
    // the shutdown reply that was just queued.
    _transport->finish();
}

void Dispatcher::requestEof()
{
    _eof = true;
    // Exports and previews die with the frontend; encodes are retained
    // jobs and finish first (maybeQuitAfterRetained runs on completion).
    for (const JobPtr &job : _active) {
        if (job->cmd == QLatin1String("composeExport")
            || job->cmd == QLatin1String("exportCommit")
            || job->cmd.startsWith(QStringLiteral("preview"))
            || job->cmd.startsWith(QStringLiteral("image"))
            || job->cmd == QLatin1String("artwork") || job->cmd.startsWith(QStringLiteral("probe")))
            job->cancel.cancel();
    }
    maybeQuitAfterRetained();
}

void Dispatcher::handle(QJsonObject request)
{
    const QJsonValue idValue = request.value(QStringLiteral("id"));
    const QString cmd = request.value(QStringLiteral("cmd")).toString();
    const auto answer = [this, idValue](const vb::ipc::Reply &reply) {
        _transport->reply(idValue, reply);
    };

    if (cmd == QLatin1String("ping")) {
        // Active export counts as busy work through _active (see detail).
        bool exportActive = false;
        for (const JobPtr &job : _active)
            if (job->cmd == QLatin1String("composeExport")
                || job->cmd == QLatin1String("exportCommit"))
                exportActive = true;
        answer(vb::ipc::Reply::ok(
            {{QStringLiteral("busy"), busy() || exportActive},
             {QStringLiteral("detail"), busyDetail()},
             {QStringLiteral("pong"), true}}));
        return;
    }
    if (cmd == QLatin1String("setState")) {
        _dirty.store(request.value(QStringLiteral("dirty")).toBool());
        answer(vb::ipc::Reply::ok());
        return;
    }
    if (cmd == QLatin1String("shutdown")) {
        _shutdownRequested = true;
        const bool deferred = !_encodes.isEmpty();
        answer(vb::ipc::Reply::ok(
            {{QStringLiteral("deferred"), deferred}}));
        maybeQuitAfterRetained();
        return;
    }
    if (cmd == QLatin1String("cancel")) {
        const QString jobKey = request.value(QStringLiteral("jobKey")).toString();
        const QString replaceKey = request.value(QStringLiteral("replaceKey")).toString();
        bool found = false;
        if (!jobKey.isEmpty()) {
            if (auto *encode = _encodes.value(jobKey)) {
                encode->job->cancel.cancel();
                found = true;
            }
            for (const JobPtr &job : _active) {
                if (job->jobKey == jobKey) {
                    job->cancel.cancel();
                    found = true;
                }
            }
            auto assembly = _assemblies.find(jobKey);
            if (assembly != _assemblies.end()) {
                QFile::remove(assembly->path);
                _assemblies.erase(assembly);
                found = true;
            }
        }
        if (!replaceKey.isEmpty()) {
            if (auto job = _byReplaceKey.value(replaceKey)) {
                job->cancel.cancel();
                found = true;
            }
        }
        answer(vb::ipc::Reply::ok({{QStringLiteral("cancelled"), found}}));
        return;
    }
    if (cmd == QLatin1String("mprisPublish")) {
        handleMpris(idValue, mprisFromJson(request));
        return;
    }
    if (cmd == QLatin1String("cacheInfo")) {
        answer(vb::ipc::Reply::ok(
            {{QStringLiteral("bytes"), double(_cache.bytes() + _thumbsCache.bytes() + _tilesCache.bytes())},
             {QStringLiteral("files"), double(_cache.files() + _thumbsCache.files() + _tilesCache.files())},
             {QStringLiteral("limitBytes"), double(256 * 1024 * 1024)}}));
        return;
    }
    if (cmd == QLatin1String("cacheClear")) {
        // Clearing never starts a lane. A live lane clears its own cache
        // namespace in its queue order (so a preview it is publishing is
        // serialized with the clear); a cache no live lane owns is
        // cleared here (PreviewCache::clear holds its own mutex).
        if (auto *imagery = static_cast<ImageryLane *>(existingLane(LaneId::Imagery)))
            QMetaObject::invokeMethod(imagery, [imagery] { imagery->clearCaches(); },
                                      Qt::QueuedConnection);
        if (auto *thumbs = static_cast<ImageryLane *>(existingLane(LaneId::ImageryBg)))
            QMetaObject::invokeMethod(thumbs, [thumbs] { thumbs->clearCaches(); },
                                      Qt::QueuedConnection);
        else
            _thumbsCache.clear();
        auto *tileA = static_cast<ImageryLane *>(existingLane(LaneId::ImageryTileA));
        auto *tileB = static_cast<ImageryLane *>(existingLane(LaneId::ImageryTileB));
        if (tileA != nullptr && tileB != nullptr) {
            QMetaObject::invokeMethod(tileA, [tileA] { tileA->clearCaches(); },
                                      Qt::QueuedConnection);
            QMetaObject::invokeMethod(tileB, [tileB] { tileB->clearCaches(); },
                                      Qt::QueuedConnection);
        } else {
            _tilesCache.clear();
        }
        if (Lane *preview = existingLane(LaneId::PreviewInteractive)) {
            auto job = std::make_shared<Job>();
            job->id = idValue.toVariant().toLongLong();
            job->cmd = QStringLiteral("cacheClearInternal");
            job->request = request;
            _active.insert(job->id, job);
            preview->submit(job);
        } else {
            _cache.clear();
            answer(vb::ipc::Reply::ok({{QStringLiteral("bytes"), 0.0}}));
        }
        return;
    }

    // Export document assembly (chunked transport).
    if (cmd == QLatin1String("exportBegin")) {
        const QString jobKey = request.value(QStringLiteral("jobKey")).toString();
        const qint64 total = request.value(QStringLiteral("totalBytes")).toVariant().toLongLong();
        if (jobKey.isEmpty() || total <= 0 || total > maxAssemblyBytes) {
            answer(vb::ipc::Reply::fail(
                QStringLiteral("invalid-argument"),
                QStringLiteral("The export document is too large to stage.")));
            return;
        }
        const QString runtime = runtimeDir();
        if (runtime.isEmpty()) {
            answer(vb::ipc::Reply::fail(QStringLiteral("failed"),
                                         QStringLiteral("Runtime directory is unavailable.")));
            return;
        }
        QTemporaryFile staged(QDir(runtime).filePath(
            QStringLiteral("vb-media-export-XXXXXX.json")));
        if (!staged.open()) {
            answer(vb::ipc::Reply::fail(
                QStringLiteral("failed"),
                QStringLiteral("Could not stage the export document.")));
            return;
        }
        // The assembly outlives this object; its path-based cleanup
        // (abort/commit/cancel/shutdown) owns removal from here on.
        staged.setAutoRemove(false);
        const QString path = staged.fileName();
        staged.close();
        if (auto existing = _assemblies.take(jobKey); !existing.path.isEmpty())
            QFile::remove(existing.path);
        _assemblies.insert(jobKey, {path, total, 0, 0});
        answer(vb::ipc::Reply::ok());
        return;
    }
    if (cmd == QLatin1String("exportChunk")) {
        const QString jobKey = request.value(QStringLiteral("jobKey")).toString();
        auto assembly = _assemblies.find(jobKey);
        const int index = request.value(QStringLiteral("index")).toInt(-1);
        // Chunk payloads are document text slices (the frontend slices on
        // surrogate boundaries); the staged file is their UTF-8 join.
        const QByteArray data =
            request.value(QStringLiteral("data")).toString().toUtf8();
        if (assembly == _assemblies.end() || index != assembly->nextIndex
            || data.isEmpty() || data.size() > maxChunkBytes
            || assembly->received + data.size() > assembly->totalBytes) {
            answer(vb::ipc::Reply::fail(
                QStringLiteral("invalid-argument"),
                QStringLiteral("Export document chunk is out of order.")));
            return;
        }
        QFile file(assembly->path);
        if (!file.open(QIODevice::WriteOnly | QIODevice::Append)) {
            answer(vb::ipc::Reply::fail(QStringLiteral("failed"),
                                         QStringLiteral("Could not stage the export document.")));
            return;
        }
        if (file.write(data) != data.size()) {
            answer(vb::ipc::Reply::fail(QStringLiteral("failed"),
                                         QStringLiteral("Could not stage the export document.")));
            return;
        }
        assembly->received += data.size();
        assembly->nextIndex += 1;
        answer(vb::ipc::Reply::ok());
        return;
    }
    if (cmd == QLatin1String("exportAbort")) {
        const QString jobKey = request.value(QStringLiteral("jobKey")).toString();
        if (auto assembly = _assemblies.take(jobKey); !assembly.path.isEmpty())
            QFile::remove(assembly.path);
        for (const JobPtr &job : _active)
            if (job->jobKey == jobKey)
                job->cancel.cancel();
        answer(vb::ipc::Reply::ok());
        return;
    }

    if (cmd == QLatin1String("probe") || cmd == QLatin1String("probeFull")
        || cmd == QLatin1String("statPath")) {
        auto meta = fromJson(cmd, request);
        if (!meta) {
            answer(vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                         QStringLiteral("A local absolute path is required.")));
            return;
        }
        handleMeta(idValue.toVariant().toLongLong(), std::move(*meta),
                   request.value(QStringLiteral("jobKey")).toString());
        return;
    }
    if (cmd == QLatin1String("imageInfo") || cmd == QLatin1String("imageThumb")
        || cmd == QLatin1String("imagePreview") || cmd == QLatin1String("imageTile")) {
        auto image = imageFromJson(cmd, request);
        if (!image) {
            answer(vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                         QStringLiteral("A local absolute path is required.")));
            return;
        }
        handleImage(idValue.toVariant().toLongLong(), std::move(*image));
        return;
    }

    // Computational jobs.
    auto job = std::make_shared<Job>();
    job->id = idValue.toVariant().toLongLong();
    job->cmd = cmd;
    job->request = request;
    job->jobKey = request.value(QStringLiteral("jobKey")).toString();

    if (cmd == QLatin1String("previewStill")) {
        job->request.insert(QStringLiteral("cmdKind"), QStringLiteral("still"));
        job->replaceKey = QStringLiteral("still:")
            + request.value(QStringLiteral("path")).toString() + QLatin1Char(':')
            + QString::number(request.value(QStringLiteral("tMs")).toInt(-1));
        submitComputational(job, LaneId::PreviewInteractive);
        return;
    }
    if (cmd == QLatin1String("previewExact")) {
        job->request.insert(QStringLiteral("cmdKind"), QStringLiteral("exact"));
        // Single-flight: the settled hover target supersedes any exact
        // decode still in flight (rapid pointer movement collapses).
        job->replaceKey = QStringLiteral("exact");
        submitComputational(job, LaneId::PreviewInteractive);
        return;
    }
    if (cmd == QLatin1String("previewStrip")) {
        job->request.insert(QStringLiteral("cmdKind"), QStringLiteral("strip"));
        job->replaceKey = QStringLiteral("strip");
        submitComputational(job, LaneId::PreviewInteractive);
        return;
    }
    if (cmd == QLatin1String("previewOverview")) {
        job->request.insert(QStringLiteral("cmdKind"), QStringLiteral("overview"));
        job->replaceKey = QStringLiteral("overview");
        submitComputational(job, LaneId::PreviewBackground);
        return;
    }
    if (cmd == QLatin1String("artwork")) {
        job->request.insert(QStringLiteral("cmdKind"), QStringLiteral("artwork"));
        job->replaceKey = QStringLiteral("artwork:")
            + request.value(QStringLiteral("path")).toString();
        submitComputational(job, LaneId::PreviewInteractive);
        return;
    }
    if (cmd == QLatin1String("composeExport") || cmd == QLatin1String("exportCommit")) {
        if (cmd == QLatin1String("exportCommit")) {
            const QString jobKey = job->jobKey;
            auto assembly = _assemblies.take(jobKey);
            if (assembly.path.isEmpty() || assembly.received != assembly.totalBytes) {
                answer(vb::ipc::Reply::fail(
                    QStringLiteral("invalid-argument"),
                    QStringLiteral("The export document is incomplete.")));
                return;
            }
            QFile file(assembly.path);
            if (!file.open(QIODevice::ReadOnly)) {
                answer(vb::ipc::Reply::fail(QStringLiteral("failed"),
                                             QStringLiteral("Could not read the export document.")));
                return;
            }
            const QJsonDocument document = QJsonDocument::fromJson(file.readAll());
            file.close();
            QFile::remove(assembly.path);
            if (!document.isObject()) {
                answer(vb::ipc::Reply::fail(
                    QStringLiteral("invalid-argument"),
                    QStringLiteral("The export document is not valid.")));
                return;
            }
            job->request.insert(QStringLiteral("doc"), document.object());
        }
        if (job->jobKey.isEmpty())
            job->jobKey = QStringLiteral("export-%1").arg(job->id);
        job->replaceKey = QStringLiteral("compose:") + job->jobKey;
        submitComputational(job, LaneId::Export);
        return;
    }
    if (cmd == QLatin1String("encodeTrim")) {
        if (job->jobKey.isEmpty())
            job->jobKey = QStringLiteral("encode-%1").arg(job->id);
        startEncode(job);
        return;
    }

    answer(vb::ipc::Reply::fail(QStringLiteral("unknown-command"),
                                 QStringLiteral("Unknown command: %1").arg(cmd)));
}

void Dispatcher::startEncode(const JobPtr &job)
{
    const QJsonObject &request = job->request;
    const QString sourcePath = request.value(QStringLiteral("srcPath")).toString();
    const QString destPath = request.value(QStringLiteral("destPath")).toString();
    const qint64 startMs = request.value(QStringLiteral("startMs")).toVariant().toLongLong();
    const qint64 endMs = request.value(QStringLiteral("endMs")).toVariant().toLongLong();
    const auto fail = [this, &job](const QString &code, const QString &message) {
        _transport->reply(QJsonValue(job->id), vb::ipc::Reply::fail(code, message));
    };
    if (!sourcePath.startsWith(QLatin1Char('/')) || !QFileInfo(sourcePath).isFile()
        || !destPath.startsWith(QLatin1Char('/')) || startMs < 0 || endMs <= startMs) {
        fail(QStringLiteral("invalid-argument"),
             QStringLiteral("The trim source, destination or range is invalid."));
        return;
    }
    const QString destDir = QFileInfo(destPath).absolutePath();
    if (!QDir(destDir).exists()) {
        fail(QStringLiteral("invalid-destination"),
             QStringLiteral("The destination folder does not exist."));
        return;
    }
    if (_active.size() >= maxActiveJobs) {
        fail(QStringLiteral("busy"), QStringLiteral("The native request queue is full"));
        return;
    }
    // Temp beside the destination, published with link (no-clobber) on
    // success — the same contract the old shell script implemented with
    // mktemp + ln -T.
    QByteArray pattern = QFile::encodeName(destDir + QStringLiteral("/.vb-media-trim-XXXXXX"));
    const int fd = ::mkstemp(pattern.data());
    if (fd < 0) {
        fail(QStringLiteral("failed"), QStringLiteral("Could not create the trim temporary file."));
        return;
    }
    ::close(fd);
    const QString tempPath = QString::fromUtf8(pattern);

    auto *encode = new EncodeJob;
    encode->job = job;
    encode->tempPath = tempPath;
    encode->destPath = destPath;
    encode->durationSec = double(endMs - startMs) / 1000.0;
    job->request.insert(QStringLiteral("tempPath"), tempPath);
    Lane *lane = laneFor(LaneId::Encode);
    if (lane == nullptr) {
        ::unlink(tempPath.toUtf8().constData());
        delete encode;
        fail(QStringLiteral("backend-stopping"),
             QStringLiteral("The native backend is closing."));
        return;
    }
    _active.insert(job->id, job);
    _encodes.insert(job->jobKey, encode);
    lane->submit(job);
}

void Dispatcher::finishEncodeJob(const JobPtr &job, const vb::ipc::Reply &laneReply)
{
    EncodeJob *encode = _encodes.take(job->jobKey);
    if (encode == nullptr) {
        _active.remove(job->id);
        return;
    }
    _active.remove(job->id);
    const bool laneOk = !laneReply.isEmpty() && laneReply.isOk();
    const QString laneMessage = laneReply.isEmpty() ? QString() : laneReply.errorMessage();
    QString code;
    QString message;
    if (laneOk && !job->cancelled()) {
        if (::link(encode->tempPath.toUtf8().constData(),
                   encode->destPath.toUtf8().constData()) == 0) {
            code = QStringLiteral("ok");
        } else if (errno == EEXIST) {
            code = QStringLiteral("exists");
            message = QStringLiteral("The destination already exists.");
        } else {
            code = QStringLiteral("failed");
            message = QStringLiteral("Could not publish the clip.");
        }
    } else if (job->cancelled()) {
        code = QStringLiteral("cancelled");
        message = QStringLiteral("The encode was cancelled.");
    } else {
        code = QStringLiteral("failed");
        message = laneMessage.isEmpty() ? QStringLiteral("Could not encode the clip.")
                                        : laneMessage;
    }
    if (!encode->tempPath.isEmpty())
        ::unlink(encode->tempPath.toUtf8().constData());

    vb::ipc::Reply reply = code == QLatin1String("ok")
        ? vb::ipc::Reply::ok({{QStringLiteral("path"), encode->destPath}})
        : vb::ipc::Reply::fail(code,
                                message.isEmpty() ? QStringLiteral("The encode failed.")
                                                  : message);
    // Retained jobs outlive the frontend connection: when the window is
    // already gone, tell the user directly (desktop notification);
    // while attached, the reply + jobFinished event drive the QML
    // notification exactly once.
    if ((_eof || _shutdownRequested) && QDBusConnection::sessionBus().isConnected()) {
        QDBusInterface notifications(QStringLiteral("org.freedesktop.Notifications"),
                                     QStringLiteral("/org/freedesktop/Notifications"),
                                     QStringLiteral("org.freedesktop.Notifications"),
                                     QDBusConnection::sessionBus());
        notifications.call(QStringLiteral("Notify"),
                           QStringLiteral("Media Player"), uint(0),
                           QStringLiteral("media-player"),
                           code == QLatin1String("ok") ? QStringLiteral("Clip saved")
                                                       : QStringLiteral("Could not save clip"),
                           code == QLatin1String("ok") ? encode->destPath : message,
                           QStringList{}, QVariantMap{}, -1);
    }
    _transport->event(
        QJsonObject{{QStringLiteral("event"), QStringLiteral("jobFinished")},
                    {QStringLiteral("jobKey"), job->jobKey},
                    {QStringLiteral("ok"), code == QLatin1String("ok")},
                    {QStringLiteral("code"), code},
                    {QStringLiteral("message"), message}});
    sendReply(job, std::move(reply));
    delete encode;
    maybeQuitAfterRetained();
}
