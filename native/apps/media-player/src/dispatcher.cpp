#include "dispatcher.h"

#include <vb/ipc/jsonchannel.h>
#include <vb/ipc/reply.h>

#include <QCoreApplication>
#include <QDBusConnection>
#include <QDBusInterface>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QStandardPaths>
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
    const QString configured = qEnvironmentVariable("VIBRANIUM_CACHE");
    const QString root = QDir::isAbsolutePath(configured)
        ? configured
        : QStandardPaths::writableLocation(QStandardPaths::GenericCacheLocation)
            + QStringLiteral("/vibranium");
    return QDir(root).filePath(QStringLiteral("media-player"));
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
    QString runtime = qEnvironmentVariable("VIBRANIUM_RUNTIME");
    if (runtime.isEmpty()) {
        const QString base = qEnvironmentVariable("XDG_RUNTIME_DIR");
        runtime = base.isEmpty() ? QDir::tempPath()
                                 : base + QStringLiteral("/vibranium");
    }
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

Dispatcher::Dispatcher(vb::ipc::JsonChannel *channel, QObject *parent)
    : QObject(parent)
    , _channel(channel)
    , _cache(cacheRoot())
    , _thumbsCache(imageryRoot(QStringLiteral("image-thumbs-v1")), QStringLiteral("jpg"))
    , _tilesCache(imageryRoot(QStringLiteral("image-tiles-v1")), QStringLiteral("png"))
    , _mpris(new MprisPublisher(this))
{
    _metadata = makeLaneThreaded(this, new MetadataLane, _threads);
    _previewInteractive =
        makeLaneThreaded(this, new PreviewLane(&_cache, false), _threads);
    _previewBackground =
        makeLaneThreaded(this, new PreviewLane(&_cache, true), _threads);
    _export = makeLaneThreaded(this, new ExportLane, _threads);
    _imagery = makeLaneThreaded(
        this, new ImageryLane(&_thumbsCache, &_tilesCache, ImageryLane::Mode::Interactive),
        _threads);
    _imageryBg = makeLaneThreaded(
        this, new ImageryLane(&_thumbsCache, &_tilesCache, ImageryLane::Mode::Thumbs),
        _threads);
    // Two tile lanes: a viewport's tiles (and a zoom refinement) decode
    // in parallel workers instead of strictly serially behind the
    // preview on the interactive lane.
    _imageryTileA = makeLaneThreaded(
        this, new ImageryLane(&_thumbsCache, &_tilesCache, ImageryLane::Mode::Tiles),
        _threads);
    _imageryTileB = makeLaneThreaded(
        this, new ImageryLane(&_thumbsCache, &_tilesCache, ImageryLane::Mode::Tiles),
        _threads);

    _mpris->setCommandSink([this](const QString &action, double value) {
        _channel->sendEvent(
            QJsonObject{{QStringLiteral("event"), QStringLiteral("mprisCommand")},
                        {QStringLiteral("action"), action},
                        {QStringLiteral("value"), value}});
    });
}

Dispatcher::~Dispatcher()
{
    for (Lane *lane : QList<Lane *>{_metadata, _previewInteractive, _previewBackground, _export, _imagery, _imageryBg, _imageryTileA, _imageryTileB}) {
        if (lane)
            lane->requestStop();
    }
    for (auto *encode : _encodes) {
        if (encode->process && encode->process->state() != QProcess::NotRunning)
            encode->process->kill();
        if (!encode->tempPath.isEmpty())
            ::unlink(encode->tempPath.toUtf8().constData());
        delete encode;
    }
    _encodes.clear();
    for (const Assembly &assembly : _assemblies)
        QFile::remove(assembly.path);
    _assemblies.clear();
    for (QThread *thread : _threads) {
        thread->quit();
        thread->wait();
        delete thread;
    }
    _threads.clear();
}

bool Dispatcher::busy() const
{
    // One definition of busy: encodes, an active export, or unsaved edits.
    // The control socket reports this flag beside its detail string, so the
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

void Dispatcher::sendReply(const JobPtr &job, vb::ipc::Reply reply)
{
    if (job->superseded.load())
        reply = vb::ipc::Reply::fail(QStringLiteral("superseded"),
                                      QStringLiteral("Superseded by a newer request."));
    _channel->send(reply.frame(QJsonValue(job->id)));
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

void Dispatcher::submitComputational(JobPtr job, Lane *lane)
{
    if (!_active.isEmpty() && _active.size() >= maxActiveJobs) {
        _channel->send(vb::ipc::Reply::fail(QStringLiteral("busy"),
                                             QStringLiteral("The native request queue is full"))
                           .frame(QJsonValue(job->id)));
        return;
    }
    if (!job->replaceKey.isEmpty()) {
        if (auto previous = _byReplaceKey.value(job->replaceKey)) {
            previous->superseded.store(true);
            previous->cancel.cancel();
        }
        _byReplaceKey.insert(job->replaceKey, job);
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
    for (Lane *lane : QList<Lane *>{_metadata, _previewInteractive, _previewBackground, _export, _imagery, _imageryBg, _imageryTileA, _imageryTileB}) {
        if (lane)
            lane->requestStop();
    }
    for (const JobPtr &job : _active)
        job->cancel.cancel();
    for (const Assembly &assembly : _assemblies)
        QFile::remove(assembly.path);
    _assemblies.clear();
    // finish() drains queued replies/events before the channel reports
    // drained, which is what quits the app — quitting here would drop
    // the shutdown reply that was just queued.
    _channel->finish();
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
    const auto answer = [this, idValue](vb::ipc::Reply reply) {
        _channel->send(reply.frame(idValue));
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
                if (encode->process
                    && encode->process->state() != QProcess::NotRunning)
                    encode->process->kill();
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
        _mpris->publish(request.value(QStringLiteral("snapshot")).toObject().toVariantMap());
        answer(vb::ipc::Reply::ok());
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
        auto job = std::make_shared<Job>();
        job->id = idValue.toVariant().toLongLong();
        job->cmd = QStringLiteral("cacheClearInternal");
        job->request = request;
        _active.insert(job->id, job);
        QMetaObject::invokeMethod(_imagery, [this] { _imagery->clearCaches(); },
                                  Qt::QueuedConnection);
        QMetaObject::invokeMethod(_imageryBg, [this] { _imageryBg->clearCaches(); },
                                  Qt::QueuedConnection);
        QMetaObject::invokeMethod(_imageryTileA, [this] { _imageryTileA->clearCaches(); },
                                  Qt::QueuedConnection);
        QMetaObject::invokeMethod(_imageryTileB, [this] { _imageryTileB->clearCaches(); },
                                  Qt::QueuedConnection);
        _previewInteractive->submit(job);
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
        QTemporaryFile staged(QDir(runtimeDir()).filePath(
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

    // Computational jobs.
    auto job = std::make_shared<Job>();
    job->id = idValue.toVariant().toLongLong();
    job->cmd = cmd;
    job->request = request;
    job->jobKey = request.value(QStringLiteral("jobKey")).toString();

    if (cmd == QLatin1String("probe")) {
        job->replaceKey = QStringLiteral("probe");
        submitComputational(job, _metadata);
        return;
    }
    if (cmd == QLatin1String("statPath")) {
        job->replaceKey = QStringLiteral("stat:")
            + request.value(QStringLiteral("path")).toString();
        submitComputational(job, _metadata);
        return;
    }
    if (cmd == QLatin1String("probeFull")) {
        job->replaceKey = QStringLiteral("probeFull:")
            + request.value(QStringLiteral("path")).toString();
        submitComputational(job, _metadata);
        return;
    }
    if (cmd == QLatin1String("previewStill")) {
        job->request.insert(QStringLiteral("cmdKind"), QStringLiteral("still"));
        job->replaceKey = QStringLiteral("still:")
            + request.value(QStringLiteral("path")).toString() + QLatin1Char(':')
            + QString::number(request.value(QStringLiteral("tMs")).toInt(-1));
        submitComputational(job, _previewInteractive);
        return;
    }
    if (cmd == QLatin1String("previewExact")) {
        job->request.insert(QStringLiteral("cmdKind"), QStringLiteral("exact"));
        // Single-flight: the settled hover target supersedes any exact
        // decode still in flight (rapid pointer movement collapses).
        job->replaceKey = QStringLiteral("exact");
        submitComputational(job, _previewInteractive);
        return;
    }
    if (cmd == QLatin1String("previewStrip")) {
        job->request.insert(QStringLiteral("cmdKind"), QStringLiteral("strip"));
        job->replaceKey = QStringLiteral("strip");
        submitComputational(job, _previewInteractive);
        return;
    }
    if (cmd == QLatin1String("previewOverview")) {
        job->request.insert(QStringLiteral("cmdKind"), QStringLiteral("overview"));
        job->replaceKey = QStringLiteral("overview");
        submitComputational(job, _previewBackground);
        return;
    }
    if (cmd == QLatin1String("artwork")) {
        job->request.insert(QStringLiteral("cmdKind"), QStringLiteral("artwork"));
        job->replaceKey = QStringLiteral("artwork:")
            + request.value(QStringLiteral("path")).toString();
        submitComputational(job, _previewInteractive);
        return;
    }
    if (cmd == QLatin1String("imageInfo")) {
        job->replaceKey = QStringLiteral("info:") + request.value(QStringLiteral("path")).toString();
        submitComputational(job, _imagery);
        return;
    }
    if (cmd == QLatin1String("imageThumb")) {
        job->replaceKey = QStringLiteral("thumb:") + request.value(QStringLiteral("path")).toString();
        // Speculative rasters ride the background imagery lane; the
        // open picture's probe/preview/tiles never queue behind them.
        submitComputational(job, _imageryBg);
        return;
    }
    if (cmd == QLatin1String("imagePreview")) {
        job->replaceKey = QStringLiteral("preview:") + request.value(QStringLiteral("path")).toString();
        submitComputational(job, _imagery);
        return;
    }
    if (cmd == QLatin1String("imageTile")) {
        // Per-tile key, mirroring MediaPlayerBackend.imageTile's
        // replaceKey format (the frontend's cancel-by-key lookup must
        // match this string). The numeric fields must be formatted
        // from their numeric values: QJsonValue::toString() on a JSON
        // number is empty, which collapsed every tile of a file onto
        // one key — each new tile superseded (cancelled) all in-flight
        // siblings, so only the last tile of a batch could ever land.
        job->replaceKey = QStringLiteral("tile:") + request.value(QStringLiteral("path")).toString()
            + QLatin1Char(':')
            + QString::number(request.value(QStringLiteral("scale")).toDouble(1.0), 'g', 6)
            + QLatin1Char(':') + QString::number(request.value(QStringLiteral("x")).toInt())
            + QLatin1Char(':') + QString::number(request.value(QStringLiteral("y")).toInt());
        _tileLaneFlip = !_tileLaneFlip;
        submitComputational(job, _tileLaneFlip ? _imageryTileA : _imageryTileB);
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
        submitComputational(job, _export);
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
        _channel->send(vb::ipc::Reply::fail(code, message).frame(QJsonValue(job->id)));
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
    // Temp beside the destination, published with link() (no-clobber) on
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

    const int decodeThreads = qMin(QThread::idealThreadCount(), 8);
    auto *process = new QProcess(this);
    encode->process = process;
    process->setProgram(QStringLiteral("ffmpeg"));
    process->setArguments(
        {QStringLiteral("-nostdin"), QStringLiteral("-loglevel"), QStringLiteral("info"),
         QStringLiteral("-abort_on"), QStringLiteral("empty_output"),
         QStringLiteral("-y"), QStringLiteral("-filter_threads"), QStringLiteral("1"),
         QStringLiteral("-threads:v"), QString::number(qMax(1, decodeThreads)),
         QStringLiteral("-ss"), QString::number(startMs / 1000.0, 'f', 3),
         QStringLiteral("-i"), sourcePath,
         QStringLiteral("-t"), QString::number((endMs - startMs) / 1000.0, 'f', 3),
         QStringLiteral("-map"), QStringLiteral("0:V:0"),
         QStringLiteral("-map"), QStringLiteral("0:a:0?"),
         QStringLiteral("-c:v"), QStringLiteral("libx264"),
         QStringLiteral("-preset"), QStringLiteral("superfast"),
         QStringLiteral("-crf"), QStringLiteral("18"),
         QStringLiteral("-vf"), QStringLiteral("pad=ceil(iw/2)*2:ceil(ih/2)*2"),
         QStringLiteral("-pix_fmt"), QStringLiteral("yuv420p"),
         QStringLiteral("-c:a"), QStringLiteral("aac"),
         QStringLiteral("-movflags"), QStringLiteral("+faststart"),
         QStringLiteral("-f"), QStringLiteral("mp4"), tempPath});
    process->setProcessChannelMode(QProcess::MergedChannels);

    _active.insert(job->id, job);
    _encodes.insert(job->jobKey, encode);

    connect(process, &QProcess::readyReadStandardOutput, this, [this, encode] {
        encode->stderrTail += encode->process->readAllStandardOutput();
        if (encode->stderrTail.size() > 65536)
            encode->stderrTail = encode->stderrTail.right(65536);
        // Progress from ffmpeg's periodic time= reports.
        const QString text = QString::fromUtf8(encode->stderrTail);
        int at = text.lastIndexOf(QStringLiteral("time="));
        if (encode->durationSec > 0 && at >= 0) {
            const QString stamp = text.mid(at + 5, 12);
            const QStringList parts = stamp.split(QLatin1Char(':'));
            if (parts.size() == 3) {
                const double t = parts.at(0).toDouble() * 3600
                    + parts.at(1).toDouble() * 60 + parts.at(2).toDouble();
                _channel->sendEvent(
                    QJsonObject{{QStringLiteral("event"), QStringLiteral("jobProgress")},
                                {QStringLiteral("jobKey"), encode->job->jobKey},
                                {QStringLiteral("percent"),
                                 qBound(0.0, t / encode->durationSec * 100.0, 100.0)}});
            }
        }
    });
    connect(process, &QProcess::finished, this,
            [this, encode](int exitCode, QProcess::ExitStatus) {
                finishEncode(encode, exitCode);
            });
    process->start();
    if (!process->waitForStarted(5000)) {
        finishEncode(encode, 127);
    }
}

void Dispatcher::finishEncode(EncodeJob *encode, int exitCode)
{
    const JobPtr job = encode->job;
    _encodes.remove(job->jobKey);
    _active.remove(job->id);
    if (encode->process) {
        encode->process->deleteLater();
        encode->process = nullptr;
    }
    QString code;
    QString message;
    if (exitCode == 0 && !job->cancelled()) {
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
        const QString tail = QString::fromUtf8(encode->stderrTail).trimmed();
        const int nl = tail.lastIndexOf(QLatin1Char('\n'));
        message = nl >= 0 ? tail.mid(nl + 1).left(300)
                          : QStringLiteral("FFmpeg could not encode the clip.");
        if (message.isEmpty())
            message = QStringLiteral("FFmpeg could not encode the clip.");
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
    _channel->sendEvent(
        QJsonObject{{QStringLiteral("event"), QStringLiteral("jobFinished")},
                    {QStringLiteral("jobKey"), job->jobKey},
                    {QStringLiteral("ok"), code == QLatin1String("ok")},
                    {QStringLiteral("code"), code},
                    {QStringLiteral("message"), message}});
    sendReply(job, std::move(reply));
    delete encode;
    maybeQuitAfterRetained();
}
