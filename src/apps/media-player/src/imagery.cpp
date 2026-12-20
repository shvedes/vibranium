#include "imagery.h"

#include "imageworker.h"
#include "localworker.h"

#include <QByteArray>
#include <QCryptographicHash>
#include <QDir>
#include <QJsonValue>
#include <QProcessEnvironment>

#include <sys/stat.h>

#include <memory>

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

QString variantString(const QVariantMap &args, const QString &key)
{
    return QJsonValue::fromVariant(args.value(key)).toString();
}

} // namespace

std::optional<ImageRequest> imageFromJson(const QString &cmd, const QJsonObject &request)
{
    const QString path = request.value(QStringLiteral("path")).toString();
    if (cmd == QLatin1String("imageInfo"))
        return ImageRequest{ImageInfoRequest{path}};
    if (cmd == QLatin1String("imageThumb"))
        return ImageRequest{ImageThumbRequest{path,
                                               request.value(QStringLiteral("edge")).toInt(256)}};
    if (cmd == QLatin1String("imagePreview"))
        return ImageRequest{ImagePreviewRequest{
            path,
            request.value(QStringLiteral("maxW")).toInt(1280),
            request.value(QStringLiteral("maxH")).toInt(1280)}};
    if (cmd == QLatin1String("imageTile"))
        return ImageRequest{ImageTileRequest{
            path,
            request.value(QStringLiteral("scale")).toDouble(1.0),
            request.value(QStringLiteral("x")).toInt(),
            request.value(QStringLiteral("y")).toInt(),
            request.value(QStringLiteral("w")).toInt(),
            request.value(QStringLiteral("h")).toInt()}};
    return std::nullopt;
}

std::optional<ImageRequest> imageFromVariant(const QString &cmd, const QVariantMap &args)
{
    // Match the JSON boundary's type rules: read through QJsonValue so
    // non-numeric values fall back to the same defaults.
    const QString path = variantString(args, QStringLiteral("path"));
    const auto intValue = [&args](const char *key, int fallback) {
        return QJsonValue::fromVariant(args.value(QLatin1String(key))).toInt(fallback);
    };
    const auto doubleValue = [&args](const char *key, double fallback) {
        return QJsonValue::fromVariant(args.value(QLatin1String(key))).toDouble(fallback);
    };
    if (cmd == QLatin1String("imageInfo"))
        return ImageRequest{ImageInfoRequest{path}};
    if (cmd == QLatin1String("imageThumb"))
        return ImageRequest{ImageThumbRequest{path, intValue("edge", 256)}};
    if (cmd == QLatin1String("imagePreview"))
        return ImageRequest{ImagePreviewRequest{
            path, intValue("maxW", 1280), intValue("maxH", 1280)}};
    if (cmd == QLatin1String("imageTile"))
        return ImageRequest{ImageTileRequest{
            path, doubleValue("scale", 1.0), intValue("x", 0), intValue("y", 0),
            intValue("w", 0), intValue("h", 0)}};
    return std::nullopt;
}

QJsonObject imageResultToJsonObject(const ImageResult &result)
{
    if (const auto *info = std::get_if<ImageInfoResult>(&result)) {
        return QJsonObject{
            {QStringLiteral("width"), info->width},
            {QStringLiteral("height"), info->height},
            {QStringLiteral("bands"), info->bands},
            {QStringLiteral("pages"), info->pages},
            {QStringLiteral("format"), info->format},
            {QStringLiteral("interpretation"), info->interpretation},
            {QStringLiteral("hasAlpha"), info->hasAlpha},
            {QStringLiteral("needsStretch"), info->needsStretch},
            {QStringLiteral("displayLo"), info->displayLo},
            {QStringLiteral("displayHi"), info->displayHi},
            {QStringLiteral("path"), info->path}};
    }
    if (const auto *file = std::get_if<ImageFileResult>(&result)) {
        return QJsonObject{{QStringLiteral("path"), file->path},
                           {QStringLiteral("cached"), file->cached}};
    }
    return {};
}

ImageryLane::ImageryLane(PreviewCache *thumbsCache, PreviewCache *tilesCache,
                         Mode mode, QObject *parent)
    : Lane(parent)
    , _thumbs(thumbsCache)
    , _tiles(tilesCache)
    , _mode(mode)
{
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

std::optional<ImageInfoResult> ImageryLane::probeInfo(const QString &path, const JobPtr &job)
{
    const QString fingerprint = fingerprintOf(path);
    if (fingerprint.isEmpty())
        return std::nullopt;
    const auto cached = _infoCache.find(path);
    if (cached != _infoCache.end() && cached->fingerprint == fingerprint) {
        ImageInfoResult info = cached->info;
        info.path = path;
        return info;
    }

    struct ProbeOutput {
        bool ok = false;
        vb::image::Info info;
        QString error;
    };
    auto output = std::make_shared<ProbeOutput>();
    LocalWorkerResult result;
    if (!imageWorkerAvailable()) {
        result.status = LocalWorkerResult::Status::Unavailable;
    } else {
        result = LocalWorkerRunner::call(
            qint64(path.toUtf8().size()), 32 * 1024,
            [path, output] {
                output->ok = imageWorkerProbe(path, &output->info, &output->error);
                return QByteArray();
            },
            64 * 1024, 15000,
            [&job] { return job->cancelled(); });
    }
    using Status = LocalWorkerResult::Status;
    if (result.status != Status::Ok || !output->ok)
        return std::nullopt;

    ImageInfoResult info;
    info.path = path;
    info.width = output->info.width;
    info.height = output->info.height;
    info.bands = output->info.bands;
    info.pages = output->info.pages;
    info.format = output->info.format;
    info.interpretation = output->info.interpretation;
    info.hasAlpha = output->info.hasAlpha;
    info.needsStretch = output->info.needsHistogramStretch;
    info.displayLo = output->info.displayLo;
    info.displayHi = output->info.displayHi;
    if (_infoCache.size() >= 32)
        _infoCache.clear();
    _infoCache.insert(path, {fingerprint, info});
    return info;
}

vb::Result<ImageFileResult> ImageryLane::serveFromWorker(const JobPtr &job,
                                                        PreviewCache *cache,
                                                        const QString &paramsKey,
                                                        const ImageWorkerImageRequest &request,
                                                        int deadlineMs)
{
    const QString kind = request.kind;
    const QString path = request.path;
    const PreviewCache::Lookup lookup =
        cache->lookup(path, kind + QLatin1Char(':') + paramsKey);
    if (lookup.fingerprint.isEmpty())
        return vb::Result<ImageFileResult>::fail(QStringLiteral("unavailable"),
                                                 QStringLiteral("The file cannot be read."));
    if (lookup.hit)
        return ImageFileResult{lookup.path, true};

    struct RenderOutput {
        QString error;
    };
    auto output = std::make_shared<RenderOutput>();
    // 64 MiB reply ceiling: a 4096 px preview of incompressible photo
    // content legitimately exceeds 16 MiB as JPEG bytes, and failing
    // it on size alone burned the caller's retries on a healthy file.
    LocalWorkerResult result;
    if (!imageWorkerAvailable()) {
        result.status = LocalWorkerResult::Status::Unavailable;
    } else {
        result = LocalWorkerRunner::call(
            qint64(path.toUtf8().size() + 64), 32 * 1024,
            [request, output] {
                return imageWorkerRender(request, &output->error);
            },
            64 * 1024 * 1024, deadlineMs,
            [&job] { return job->cancelled(); });
    }
    using Status = LocalWorkerResult::Status;
    if (result.status == Status::Cancelled)
        return vb::Result<ImageFileResult>::fail(QStringLiteral("cancelled"),
                                                 QStringLiteral("The image request was cancelled."));
    if (result.status == Status::Unavailable)
        return vb::Result<ImageFileResult>::fail(
            QStringLiteral("unavailable"),
            QStringLiteral("Native image decoding is unavailable."));
    if (result.status != Status::Ok)
        return vb::Result<ImageFileResult>::fail(QStringLiteral("failed"),
                                                 QStringLiteral("Could not decode the image."));
    if (!output->error.isEmpty()) {
        const QString detail = output->error;
        return vb::Result<ImageFileResult>::fail(
            detail.startsWith(QStringLiteral("unsupported")) ? QStringLiteral("unsupported")
                                                              : QStringLiteral("failed"),
            detail);
    }
    if (result.payload.isEmpty())
        return vb::Result<ImageFileResult>::fail(QStringLiteral("unavailable"),
                                                 QStringLiteral("The image could not be decoded."));
    const QString published = cache->publish(lookup, result.payload);
    if (published.isEmpty())
        return vb::Result<ImageFileResult>::fail(QStringLiteral("failed"),
                                                 QStringLiteral("Could not store the image result."));
    return ImageFileResult{published, false};
}

vb::ipc::Reply ImageryLane::execute(const JobPtr &job)
{
    const auto fail = [&job](const QString &code, const QString &message) {
        job->imageResult = ImageResult(BackendError{code, message});
        return vb::ipc::Reply{};
    };
    if (!job->imageRequest.has_value())
        return fail(QStringLiteral("invalid-argument"),
                    QStringLiteral("A local absolute path is required."));
    const ImageRequest &imageRequest = *job->imageRequest;
    QString path;
    if (const auto *info = std::get_if<ImageInfoRequest>(&imageRequest))
        path = info->path;
    else if (const auto *thumb = std::get_if<ImageThumbRequest>(&imageRequest))
        path = thumb->path;
    else if (const auto *preview = std::get_if<ImagePreviewRequest>(&imageRequest))
        path = preview->path;
    else if (const auto *tile = std::get_if<ImageTileRequest>(&imageRequest))
        path = tile->path;
    if (path.isEmpty() || !path.startsWith(QLatin1Char('/')))
        return fail(QStringLiteral("invalid-argument"),
                    QStringLiteral("A local absolute path is required."));
    if (job->cancelled())
        return fail(QStringLiteral("cancelled"),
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
        return fail(QStringLiteral("unavailable"),
                    QStringLiteral("The image request was misrouted."));

    if (std::holds_alternative<ImageInfoRequest>(imageRequest)) {
        const std::optional<ImageInfoResult> info = probeInfo(path, job);
        if (!info.has_value())
            return fail(QStringLiteral("unavailable"),
                        QStringLiteral("The image could not be inspected."));
        job->imageResult = ImageResult(*info);
        return {};
    }

    const std::optional<ImageInfoResult> probed = probeInfo(path, job);
    if (!probed.has_value())
        return fail(QStringLiteral("unavailable"),
                    QStringLiteral("The image could not be inspected."));
    const ImageInfoResult &info = *probed;
    const auto makeRequest = [&info, &path](const QString &kind) {
        ImageWorkerImageRequest request;
        request.kind = kind;
        request.path = path;
        request.needsStretch = info.needsStretch;
        request.displayLo = info.displayLo;
        request.displayHi = info.displayHi;
        request.width = info.width;
        request.height = info.height;
        return request;
    };
    const auto store = [&job](const vb::Result<ImageFileResult> &result) {
        if (result.ok())
            job->imageResult = ImageResult(result.value());
        else
            job->imageResult = ImageResult(BackendError{result.errorCode(),
                                                        result.errorMessage()});
        return vb::ipc::Reply{};
    };

    if (const auto *thumb = std::get_if<ImageThumbRequest>(&imageRequest)) {
        int edge = qBound(32, thumb->edge, 2048);
        // Bucket like the File Manager thumbnail edges so repeated
        // visits at nearby sizes share one raster.
        const int buckets[] = {32, 48, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048};
        int bucket = 2048;
        for (int b : buckets)
            if (edge <= b) { bucket = b; break; }
        ImageWorkerImageRequest request = makeRequest(QStringLiteral("thumb"));
        request.edge = bucket;
        // Cross-app cache sharing (read-only): the File Manager may
        // already hold this exact bucket raster in its own namespace.
        if (bucket <= 512) {
            const QString foreign = fmThumbCachePath(path, bucket, 0, QStringLiteral(".png"));
            if (!foreign.isEmpty() && fmCacheFileUsable(foreign)) {
                job->imageResult = ImageResult(ImageFileResult{foreign, true});
                return {};
            }
        }
        return store(serveFromWorker(job, _thumbs, QStringLiteral("e%1").arg(bucket),
                                     request, 15000));
    }
    if (const auto *preview = std::get_if<ImagePreviewRequest>(&imageRequest)) {
        const int boxW = qBound(16, preview->maxW, 4096);
        const int boxH = qBound(16, preview->maxH, 4096);
        ImageWorkerImageRequest request = makeRequest(QStringLiteral("preview"));
        request.boxW = boxW;
        request.boxH = boxH;
        return store(serveFromWorker(job, _tiles,
                                     QStringLiteral("preview:%1x%2").arg(boxW).arg(boxH),
                                     request, 20000));
    }
    if (const auto *tile = std::get_if<ImageTileRequest>(&imageRequest)) {
        const double scale = tile->scale;
        const int x = tile->x;
        const int y = tile->y;
        const int w = qBound(1, tile->w, 4096);
        const int h = qBound(1, tile->h, 4096);
        ImageWorkerImageRequest request = makeRequest(QStringLiteral("tile"));
        request.scale = scale;
        request.x = x;
        request.y = y;
        request.w = w;
        request.h = h;
        const QString key = QStringLiteral("tile:%1:%2,%3,%4x%5")
                                .arg(scale, 0, 'g', 6).arg(x).arg(y).arg(w).arg(h);
        return store(serveFromWorker(job, _tiles, key, request, 20000));
    }
    return fail(QStringLiteral("unknown-command"),
                QStringLiteral("Unknown command: %1").arg(job->cmd));
}
