#include "previewservice.h"

#include "localworker.h"
#include "previewworker.h"

#include <vb/paths/paths.h>

#include <QCryptographicHash>
#include <QDateTime>
#include <QDir>
#include <QDirIterator>
#include <QFileInfo>
#include <QJsonDocument>
#include <QSaveFile>

#include <algorithm>
#include <sys/stat.h>

#if defined(__GLIBC__)
#include <malloc.h>
#endif

namespace {

constexpr qint64 cacheLimitBytes = 256 * 1024 * 1024;
constexpr qsizetype cacheLimitFiles = 20'000;
constexpr quint32 maxJpegBytes = 4 * 1024 * 1024;

QString fingerprintOf(const QString &path, const QString &paramsKey)
{
    struct stat st {};
    if (::stat(path.toUtf8().constData(), &st) != 0 || !S_ISREG(st.st_mode))
        return {};
    QCryptographicHash hash(QCryptographicHash::Sha256);
    hash.addData(path.toUtf8());
    hash.addData(paramsKey.toUtf8());
    for (const qint64 value : {qint64(st.st_dev), qint64(st.st_ino),
                               qint64(st.st_size), qint64(st.st_mtim.tv_sec),
                               qint64(st.st_mtim.tv_nsec), qint64(st.st_ctim.tv_sec),
                               qint64(st.st_ctim.tv_nsec)})
        hash.addData(QByteArrayView(reinterpret_cast<const char *>(&value),
                                     sizeof(value)));
    return QString::fromLatin1(hash.result().toHex());
}

} // namespace

QString fmThumbCachePath(const QString &path, int bucket, int kind,
                         const QString &suffix)
{
    struct stat st {};
    if (::stat(path.toUtf8().constData(), &st) != 0 || !S_ISREG(st.st_mode))
        return {};
    QCryptographicHash hash(QCryptographicHash::Sha256);
    hash.addData(path.toUtf8());
    for (const qint64 value : {qint64(st.st_dev), qint64(st.st_ino), qint64(st.st_size),
             qint64(st.st_mtim.tv_sec), qint64(st.st_mtim.tv_nsec),
             qint64(st.st_ctim.tv_sec), qint64(st.st_ctim.tv_nsec),
             qint64(bucket), qint64(kind)}) {
        hash.addData(QByteArrayView(reinterpret_cast<const char *>(&value),
                                     sizeof(value)));
    }
    const QString hex = QString::fromLatin1(hash.result().toHex());
    const QString root = QString::fromStdString(vb::paths::vibraniumCache());
    return QDir(root).filePath(QStringLiteral("file-manager/thumbs-v1/e%1/%2/%3%4")
                                    .arg(bucket).arg(hex.left(2), hex, suffix));
}

bool fmCacheFileUsable(const QString &path)
{
    const QFileInfo info(path);
    return info.isFile() && !info.isSymLink() && info.size() > 0;
}

namespace {

int deadlineFor(const QString &kind)
{
    // Mirrors the old pipelines' timeouts (poster 6 s, strip 8 s,
    // overview 15 s) with headroom for slow disks. On expiry the result
    // is abandoned; the pool thread may linger until the decode returns.
    if (kind == QLatin1String("overview"))
        return 20000;
    if (kind == QLatin1String("strip"))
        return 10000;
    return 8000;
}

} // namespace

PreviewCache::PreviewCache(QString root, QString suffix)
    : _root(std::move(root)), _suffix(std::move(suffix))
{
}

void PreviewCache::scan()
{
    qint64 bytes = 0;
    qsizetype files = 0;
    QDirIterator entries(_root, {QStringLiteral("*.") + _suffix}, QDir::Files | QDir::NoSymLinks,
                         QDirIterator::Subdirectories);
    while (entries.hasNext()) {
        entries.next();
        bytes += entries.fileInfo().size();
        ++files;
    }
    _bytes.store(bytes);
    _files.store(files);
    _scanned = true;
}

void PreviewCache::trimLocked()
{
    QList<QFileInfo> candidates;
    qint64 bytes = _bytes.load();
    qsizetype files = _files.load();
    QDirIterator entries(_root, {QStringLiteral("*.") + _suffix}, QDir::Files | QDir::NoSymLinks,
                         QDirIterator::Subdirectories);
    while (entries.hasNext()) {
        entries.next();
        candidates.append(entries.fileInfo());
    }
    std::sort(candidates.begin(), candidates.end(),
              [](const QFileInfo &a, const QFileInfo &b) {
                  return a.lastModified() < b.lastModified();
              });
    for (const QFileInfo &file : candidates) {
        if (bytes <= cacheLimitBytes * 3 / 4 && files <= cacheLimitFiles * 3 / 4)
            break;
        if (QFile::remove(file.filePath())) {
            bytes -= file.size();
            --files;
        }
    }
    _bytes.store(qMax<qint64>(0, bytes));
    _files.store(qMax<qsizetype>(0, files));
}

PreviewCache::Lookup PreviewCache::lookup(const QString &source,
                                          const QString &paramsKey)
{
    Lookup result;
    result.fingerprint = fingerprintOf(source, paramsKey);
    if (result.fingerprint.isEmpty())
        return result;
    const QString relative = result.fingerprint.left(2) + QLatin1Char('/')
        + result.fingerprint + QLatin1Char('.') + _suffix;
    result.path = _root + QLatin1Char('/') + relative;
    const QMutexLocker locker(&_mutex);
    if (!_scanned)
        scan();
    const QFileInfo cached(result.path);
    result.hit = cached.isFile() && !cached.isSymLink() && cached.size() > 0;
    return result;
}

QString PreviewCache::publish(const Lookup &lookup, const QByteArray &jpeg)
{
    if (lookup.fingerprint.isEmpty() || jpeg.isEmpty())
        return {};
    const QDir directory = QFileInfo(lookup.path).absolutePath();
    if (!QDir().mkpath(directory.absolutePath()))
        return {};
    QString published;
    bool trim = false;
    {
        const QMutexLocker locker(&_mutex);
        const bool existed = QFileInfo::exists(lookup.path);
        QSaveFile file(lookup.path);
        if (!file.open(QIODevice::WriteOnly))
            return {};
        file.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner);
        if (file.write(jpeg) != jpeg.size() || !file.commit())
            return {};
        _bytes.fetch_add(jpeg.size());
        if (!existed)
            _files.fetch_add(1);
        published = lookup.path;
        trim = _bytes.load() > cacheLimitBytes || _files.load() > cacheLimitFiles;
    }
    if (trim) {
        const QMutexLocker locker(&_mutex);
        trimLocked();
    }
    return published;
}

void PreviewCache::clear()
{
    const QMutexLocker locker(&_mutex);
    QDir(_root).removeRecursively();
    _bytes.store(0);
    _files.store(0);
    _scanned = true;
}

// --- PreviewLane ---

PreviewLane::PreviewLane(PreviewCache *cache, bool background, QObject *parent)
    : Lane(parent)
    , _cache(cache)
    , _background(background)
    , _releaseWorker(new QTimer(this))
{
    (void)PreviewWorker::available();
    // Keep the interactive decoder and seek position across a scrub burst.
    // An overview is a one-shot job, so reclaim its heap on the next lane
    // event-loop turn, after handing off the reply.
    _releaseWorker->setSingleShot(true);
    _releaseWorker->setInterval(background ? 0 : 3000);
    connect(_releaseWorker, &QTimer::timeout, this, [this] {
        _worker.reset();
#if defined(__GLIBC__)
        // Frame pools can leave large runs of free pages resident in arenas.
        // Return those pages once per idle period, outside the scrub path.
        malloc_trim(0);
#endif
    });
}

void PreviewLane::clearCache()
{
    _cache->clear();
}

vb::ipc::Reply PreviewLane::execute(const JobPtr &job)
{
    if (job->cmd == QLatin1String("cacheClearInternal")) {
        _cache->clear();
        return vb::ipc::Reply::ok({{QStringLiteral("bytes"), 0.0}});
    }
    const QJsonObject &request = job->request;
    const QString path = request.value(QStringLiteral("path")).toString();
    const QString kind = _background ? QStringLiteral("overview")
                                     : request.value(QStringLiteral("cmdKind")).toString();
    if (path.isEmpty() || !path.startsWith(QLatin1Char('/')))
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("A local absolute path is required."));

    int boxW = 192, boxH = 192, tiles = 1, quality = 5, threads = 2;
    QString paramsKey;
    QJsonObject workerRequest{{QStringLiteral("path"), path}};
    if (kind == QLatin1String("exact")) {
        const qint64 tMs = request.value(QStringLiteral("tMs")).toInt(-1);
        boxW = qBound(16, request.value(QStringLiteral("w")).toInt(192), 512);
        boxH = qBound(16, request.value(QStringLiteral("h")).toInt(192), 512);
        workerRequest.insert(QStringLiteral("kind"), QStringLiteral("exact"));
        workerRequest.insert(QStringLiteral("tSec"), tMs >= 0 ? tMs / 1000.0 : -1);
        quality = 4;
        threads = 2;
        paramsKey = QStringLiteral("exact:%1:%2x%3").arg(tMs).arg(boxW).arg(boxH);
    } else if (kind == QLatin1String("still")) {
        const qint64 tMs = request.value(QStringLiteral("tMs")).toInt(-1);
        workerRequest.insert(QStringLiteral("kind"), QStringLiteral("still"));
        workerRequest.insert(QStringLiteral("tSec"), tMs >= 0 ? tMs / 1000.0 : -1);
        workerRequest.insert(QStringLiteral("durationSec"),
                             request.value(QStringLiteral("durationMs")).toDouble() / 1000.0);
        quality = 5;
        paramsKey = QStringLiteral("still:%1").arg(tMs);
    } else if (kind == QLatin1String("strip")) {
        boxW = 112; boxH = 64; tiles = 4; quality = 8; threads = 4;
        const qint64 startMs = request.value(QStringLiteral("startMs")).toInt(0);
        workerRequest.insert(QStringLiteral("kind"), QStringLiteral("strip"));
        workerRequest.insert(QStringLiteral("tSec"), startMs / 1000.0);
        workerRequest.insert(QStringLiteral("tiles"), tiles);
        paramsKey = QStringLiteral("strip:%1").arg(startMs);
    } else if (kind == QLatin1String("overview")) {
        boxW = 112; boxH = 64; tiles = 64; quality = 14; threads = 2;
        workerRequest.insert(QStringLiteral("kind"), QStringLiteral("overview"));
        workerRequest.insert(QStringLiteral("tiles"), tiles);
        workerRequest.insert(QStringLiteral("durationSec"),
                             request.value(QStringLiteral("durationMs")).toDouble() / 1000.0);
        paramsKey = QStringLiteral("overview:%1")
                        .arg(request.value(QStringLiteral("durationMs")).toInt());
    } else if (kind == QLatin1String("artwork")) {
        boxW = 768; boxH = 768; quality = 4;
        workerRequest.insert(QStringLiteral("kind"), QStringLiteral("artwork"));
        paramsKey = QStringLiteral("artwork");
    } else {
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("Unknown preview kind."));
    }
    workerRequest.insert(QStringLiteral("w"), boxW);
    workerRequest.insert(QStringLiteral("h"), boxH);
    workerRequest.insert(QStringLiteral("quality"), quality);
    workerRequest.insert(QStringLiteral("threads"), threads);

    const PreviewCache::Lookup cached = _cache->lookup(path, paramsKey);
    if (cached.fingerprint.isEmpty())
        return vb::ipc::Reply::fail(QStringLiteral("unavailable"),
                                     QStringLiteral("The file cannot be read."));
    if (cached.hit) {
        return vb::ipc::Reply::ok({{QStringLiteral("path"), cached.path},
                                    {QStringLiteral("cached"), true}});
    }

    // Poster cross-read (read-only): an untimestamped still may already
    // exist in the File Manager's thumbnail cache at the matching
    // 192px bucket (both thumbnailers seek to ~10% of the stream, so the
    // frames agree). Timestamped stills never cross-read.
    if (kind == QLatin1String("still")
        && request.value(QStringLiteral("tMs")).toInt(-1) < 0) {
        const QString foreign = fmThumbCachePath(path, 192, 1, QStringLiteral(".jpg"));
        if (!foreign.isEmpty() && fmCacheFileUsable(foreign))
            return vb::ipc::Reply::ok({{QStringLiteral("path"), foreign},
                                       {QStringLiteral("cached"), true}});
    }

    workerRequest.insert(QStringLiteral("fp"), cached.fingerprint);
    const QByteArray message =
        QJsonDocument(workerRequest).toJson(QJsonDocument::Compact) + '\n';
    LocalWorkerResult result;
    if (!PreviewWorker::available()) {
        result.status = LocalWorkerResult::Status::Unavailable;
    } else {
        _releaseWorker->stop();
        if (!_worker)
            _worker = std::make_shared<PreviewWorker>();
        const auto worker = _worker;
        result = LocalWorkerRunner::call(
            message.size(), 32 * 1024,
            [worker, message] { return worker->handle(message); },
            maxJpegBytes, deadlineFor(kind),
            [this, &job] { return job->cancelled(); });
        if (result.status == LocalWorkerResult::Status::Ok)
            _releaseWorker->start();
        if (_background || result.status != LocalWorkerResult::Status::Ok)
            _worker.reset();
    }
    using Status = LocalWorkerResult::Status;
    if (result.status == Status::Cancelled)
        return vb::ipc::Reply::fail(QStringLiteral("cancelled"),
                                     QStringLiteral("The preview was cancelled."));
    if (result.status == Status::Unavailable)
        return vb::ipc::Reply::fail(QStringLiteral("unavailable"),
                                     QStringLiteral("Video preview decoding is unavailable."));
    if (result.status != Status::Ok)
        return vb::ipc::Reply::fail(QStringLiteral("failed"),
                                     QStringLiteral("Could not decode a preview."));
    if (result.payload.isEmpty()) {
        // Successfully decoded nothing (audio without a picture, corrupt
        // stream): artwork reports this as "no art", the sheets as a
        // failed decode the frontend may retry — the same split the old
        // pipelines had.
        if (kind == QLatin1String("artwork"))
            return vb::ipc::Reply::ok({{QStringLiteral("path"), QString()}});
        return vb::ipc::Reply::fail(QStringLiteral("unavailable"),
                                     QStringLiteral("No preview frame could be decoded."));
    }
    const QString published = _cache->publish(cached, result.payload);
    if (published.isEmpty())
        return vb::ipc::Reply::fail(QStringLiteral("failed"),
                                     QStringLiteral("Could not store the preview."));
    return vb::ipc::Reply::ok({{QStringLiteral("path"), published},
                                {QStringLiteral("cached"), false}});
}
