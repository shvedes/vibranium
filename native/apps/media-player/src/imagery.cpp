#include "imagery.h"

#include <QCryptographicHash>
#include <QJsonDocument>
#include <QProcessEnvironment>

#include <sys/stat.h>

namespace {

QString fingerprintOf(const QString &path)
{
    struct stat st {};
    if (::stat(path.toUtf8().constData(), &st) != 0 || !S_ISREG(st.st_mode))
        return {};
    QCryptographicHash hash(QCryptographicHash::Sha256);
    hash.addData(path.toUtf8());
    for (const qint64 value : {qint64(st.st_dev), qint64(st.st_ino),
                               qint64(st.st_size), qint64(st.st_mtim.tv_sec),
                               qint64(st.st_mtim.tv_nsec), qint64(st.st_ctim.tv_sec),
                               qint64(st.st_ctim.tv_nsec)})
        hash.addData(QByteArrayView(reinterpret_cast<const char *>(&value),
                                     sizeof(value)));
    return QString::fromLatin1(hash.result().toHex());
}

QProcessEnvironment offscreenEnv()
{
    QProcessEnvironment env;
    env.insert(QStringLiteral("QT_QPA_PLATFORM"), QStringLiteral("offscreen"));
    // Background thumbnail/tile work caps libvips at 2 threads (the
    // export worker keeps the default 4): same total work, gentler
    // instantaneous CPU next to playback.
    env.insert(QStringLiteral("VB_IMAGE_CONCURRENCY"), QStringLiteral("2"));
    return env;
}

} // namespace

ImageryLane::ImageryLane(PreviewCache *thumbsCache, PreviewCache *tilesCache,
                         Mode mode, QObject *parent)
    : Lane(parent)
    , _thumbs(thumbsCache)
    , _tiles(tilesCache)
    , _mode(mode)
    , _childEnv(offscreenEnv())
{
}

vb::worker::SupervisedChild &ImageryLane::child()
{
    if (!_child)
        _child = std::make_unique<vb::worker::SupervisedChild>(
            QStringList{QStringLiteral("--image-worker")}, _childEnv, 30'000);
    return *_child;
}

void ImageryLane::clearCaches()
{
    // Each lane clears only its own cache namespace (the dispatcher
    // calls this on every lane for a cacheClear): lanes run
    // concurrently, so a shared cache must never be cleared by two.
    if (_mode == Mode::Thumbs)
        _thumbs->clear();
    else if (_mode == Mode::Tiles)
        _tiles->clear();
    _infoCache.clear();
}

QJsonObject ImageryLane::probeInfo(const QString &path, const JobPtr &job)
{
    const QString fingerprint = fingerprintOf(path);
    if (fingerprint.isEmpty())
        return {};
    const auto cached = _infoCache.find(path);
    if (cached != _infoCache.end() && cached->fingerprint == fingerprint)
        return cached->info;

    const QJsonObject request{{QStringLiteral("kind"), QStringLiteral("info")},
                              {QStringLiteral("path"), path}};
    const QByteArray message =
        QJsonDocument(request).toJson(QJsonDocument::Compact) + '\n';
    const auto result = child().call(message, 64 * 1024, 15000,
                                    [this, &job] { return job->cancelled(); });
    using Status = vb::worker::SupervisedChild::Status;
    if (result.status != Status::Ok || result.payload.isEmpty())
        return {};
    const QJsonDocument document = QJsonDocument::fromJson(result.payload);
    if (!document.isObject())
        return {};
    QJsonObject info = document.object();
    if (_infoCache.size() >= 32)
        _infoCache.clear();
    _infoCache.insert(path, {fingerprint, info});
    return info;
}

vb::ipc::Reply ImageryLane::serveFromWorker(const JobPtr &job, const QString &kind,
                                            PreviewCache *cache,
                                            const QString &paramsKey,
                                            const QJsonObject &extra, int deadlineMs,
                                            bool allowEmpty)
{
    const QString path = job->request.value(QStringLiteral("path")).toString();
    const PreviewCache::Lookup lookup = cache->lookup(path, kind + QLatin1Char(':') + paramsKey);
    if (lookup.fingerprint.isEmpty())
        return vb::ipc::Reply::fail(QStringLiteral("unavailable"),
                                     QStringLiteral("The file cannot be read."));
    if (lookup.hit)
        return vb::ipc::Reply::ok({{QStringLiteral("path"), lookup.path},
                                    {QStringLiteral("cached"), true}});
    QJsonObject workerRequest = extra;
    workerRequest.insert(QStringLiteral("kind"), kind);
    workerRequest.insert(QStringLiteral("path"), path);
    const QByteArray message =
        QJsonDocument(workerRequest).toJson(QJsonDocument::Compact) + '\n';
    // 64 MiB reply ceiling: a 4096 px preview of incompressible photo
    // content legitimately exceeds 16 MiB as JPEG bytes, and failing
    // it on size alone burned the caller's retries on a healthy file.
    const auto result = child().call(message, 64 * 1024 * 1024, deadlineMs,
                                    [this, &job] { return job->cancelled(); });
    using Status = vb::worker::SupervisedChild::Status;
    if (result.status == Status::Cancelled)
        return vb::ipc::Reply::fail(QStringLiteral("cancelled"),
                                     QStringLiteral("The image request was cancelled."));
    if (result.status == Status::Unavailable)
        return vb::ipc::Reply::fail(QStringLiteral("unavailable"),
                                     QStringLiteral("Native image decoding is unavailable."));
    if (result.status != Status::Ok)
        return vb::ipc::Reply::fail(QStringLiteral("failed"),
                                     QStringLiteral("Could not decode the image."));
    if (result.payload.isEmpty()) {
        if (allowEmpty)
            return vb::ipc::Reply::ok({{QStringLiteral("path"), QString()}});
        return vb::ipc::Reply::fail(QStringLiteral("unavailable"),
                                     QStringLiteral("The image could not be decoded."));
    }
    if (result.payload.startsWith("ERR:")) {
        const QString detail = QString::fromUtf8(result.payload.mid(4));
        return vb::ipc::Reply::fail(
            detail.startsWith(QStringLiteral("unsupported")) ? QStringLiteral("unsupported")
                                                              : QStringLiteral("failed"),
            detail);
    }
    const QString published = cache->publish(lookup, result.payload);
    if (published.isEmpty())
        return vb::ipc::Reply::fail(QStringLiteral("failed"),
                                     QStringLiteral("Could not store the image result."));
    return vb::ipc::Reply::ok({{QStringLiteral("path"), published},
                                {QStringLiteral("cached"), false}});
}

vb::ipc::Reply ImageryLane::execute(const JobPtr &job)
{
    const QJsonObject &request = job->request;
    const QString path = request.value(QStringLiteral("path")).toString();
    if (path.isEmpty() || !path.startsWith(QLatin1Char('/')))
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A local absolute path is required."));
    if (job->cancelled())
        return vb::ipc::Reply::fail(QStringLiteral("cancelled"),
                                     QStringLiteral("The image request was cancelled."));

    // Lane discipline (see imagery.h): each lane takes only its own
    // commands. The dispatcher routes by command; this guards a
    // routing slip from silently running speculative work on the
    // interactive lane (or preview work behind thumbnail floods).
    const bool routed = (_mode == Mode::Interactive
                             && (job->cmd == QLatin1String("imageInfo")
                                 || job->cmd == QLatin1String("imagePreview")))
        || (_mode == Mode::Thumbs && job->cmd == QLatin1String("imageThumb"))
        || (_mode == Mode::Tiles && job->cmd == QLatin1String("imageTile"));
    if (!routed)
        return vb::ipc::Reply::fail(QStringLiteral("unavailable"),
                                     QStringLiteral("The image request was misrouted."));

    if (job->cmd == QLatin1String("imageInfo")) {
        QJsonObject info = probeInfo(path, job);
        if (info.isEmpty())
            return vb::ipc::Reply::fail(
                QStringLiteral("unavailable"),
                QStringLiteral("The image could not be inspected."));
        info.insert(QStringLiteral("path"), path);
        return vb::ipc::Reply::ok(info);
    }

    const QJsonObject info = probeInfo(path, job);
    if (info.isEmpty())
        return vb::ipc::Reply::fail(QStringLiteral("unavailable"),
                                     QStringLiteral("The image could not be inspected."));

    // The lane's probe is the single probe: width/height/display range
    // ride along so the worker never re-probes per thumbnail/tile
    // (the stretch band sample is not cheap on huge sources).
    QJsonObject extra{{QStringLiteral("needsStretch"),
                       info.value(QStringLiteral("needsStretch")).toBool()},
                      {QStringLiteral("displayLo"),
                       info.value(QStringLiteral("displayLo")).toDouble()},
                      {QStringLiteral("displayHi"),
                       info.value(QStringLiteral("displayHi")).toDouble()},
                      {QStringLiteral("width"), info.value(QStringLiteral("width")).toInt()},
                      {QStringLiteral("height"), info.value(QStringLiteral("height")).toInt()}};

    if (job->cmd == QLatin1String("imageThumb")) {
        int edge = request.value(QStringLiteral("edge")).toInt(256);
        edge = qBound(32, edge, 2048);
        // Bucket like the File Manager thumbnail edges so repeated
        // visits at nearby sizes share one raster.
        const int buckets[] = {32, 48, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048};
        int bucket = 2048;
        for (int b : buckets)
            if (edge <= b) { bucket = b; break; }
        extra.insert(QStringLiteral("edge"), bucket);
        // Cross-app cache sharing (read-only): the File Manager may
        // already hold this exact bucket raster in its own namespace.
        if (bucket <= 512) {
            const QString foreign = fmThumbCachePath(path, bucket, 0, QStringLiteral(".png"));
            if (!foreign.isEmpty() && fmCacheFileUsable(foreign))
                return vb::ipc::Reply::ok({{QStringLiteral("path"), foreign},
                                           {QStringLiteral("cached"), true}});
        }
        return serveFromWorker(job, QStringLiteral("thumb"), _thumbs,
                               QStringLiteral("e%1").arg(bucket), extra, 15000, false);
    }
    if (job->cmd == QLatin1String("imagePreview")) {
        const int boxW = qBound(16, request.value(QStringLiteral("maxW")).toInt(1280), 4096);
        const int boxH = qBound(16, request.value(QStringLiteral("maxH")).toInt(1280), 4096);
        extra.insert(QStringLiteral("boxW"), boxW);
        extra.insert(QStringLiteral("boxH"), boxH);
        return serveFromWorker(job, QStringLiteral("preview"), _tiles,
                               QStringLiteral("preview:%1x%2").arg(boxW).arg(boxH),
                               extra, 20000, false);
    }
    if (job->cmd == QLatin1String("imageTile")) {
        const double scale = request.value(QStringLiteral("scale")).toDouble(1.0);
        const int x = request.value(QStringLiteral("x")).toInt();
        const int y = request.value(QStringLiteral("y")).toInt();
        const int w = qBound(1, request.value(QStringLiteral("w")).toInt(), 4096);
        const int h = qBound(1, request.value(QStringLiteral("h")).toInt(), 4096);
        extra.insert(QStringLiteral("scale"), scale);
        extra.insert(QStringLiteral("x"), x);
        extra.insert(QStringLiteral("y"), y);
        extra.insert(QStringLiteral("w"), w);
        extra.insert(QStringLiteral("h"), h);
        const QString key = QStringLiteral("tile:%1:%2,%3,%4x%5")
                                .arg(scale, 0, 'g', 6).arg(x).arg(y).arg(w).arg(h);
        return serveFromWorker(job, QStringLiteral("tile"), _tiles, key, extra, 20000, false);
    }
    return vb::ipc::Reply::fail(QStringLiteral("unknown-command"),
                                 QStringLiteral("Unknown command: %1").arg(job->cmd));
}
