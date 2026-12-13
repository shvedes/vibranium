#include "thumbnails.h"
#include "pathkey.h"
#include "remoteservice.h"
#include "thumbnailwire.h"

#include <vb/worker/supervisedchild.h>

#include <QCryptographicHash>
#include <QDeadlineTimer>
#include <QDir>
#include <QHash>
#include <QSet>
#include <QDirIterator>
#include <QFileInfo>
#include <QJsonDocument>
#include <QProcess>
#include <QSaveFile>
#include <QStandardPaths>
#include <QTimer>
#include <QUuid>
#include <QtEndian>

#include <algorithm>
#include <sys/stat.h>

namespace {

using ThumbnailWire::Kind;
using Thumbnail = std::optional<QString>;
constexpr qint64 cacheLimit = 384 * 1024 * 1024;
constexpr qsizetype fileLimit = 12'000;
// The settings ceiling. A value above it is the user's unlimited choice, the
// same rule the remote budget uses.
constexpr qint64 localThumbnailCeilingBytes = 250 * 1024 * 1024;

QStringList decoderArguments(bool media, bool probe = false)
{
    QStringList args{QLatin1String(ThumbnailWire::workerOption),
                     media ? QStringLiteral("media") : QStringLiteral("image")};
    if (probe)
        args.append(QStringLiteral("--probe"));
    return args;
}

// The supervision itself (process start, deadline, cancellation kill,
// unavailable backoff, idle stop) is the shared vb::worker mechanism; this
// class only spells the thumbnail wire's request shape.
class Decoder {
public:
    explicit Decoder(bool media)
        : _media(media), _child(decoderArguments(media))
    {
    }

    bool isMedia() const { return _media; }

    std::optional<QByteArray> generate(const QByteArray &path, int edge, Kind kind,
                                       const CancelToken &cancel)
    {
        if (cancel.cancelled())
            return std::nullopt;
        // The worker opens the path it is given. Sending display text here
        // would decode invalid UTF-8 to U+FFFD and let two different names
        // share one request; the key carries the exact bytes instead.
        const QJsonObject request{{QStringLiteral("pathKey"),
                                    QString::fromLatin1(pathKeyOf(path))},
                                  {QStringLiteral("edge"), edge},
                                  {QStringLiteral("kind"), int(kind)}};
        const QByteArray message =
            QJsonDocument(request).toJson(QJsonDocument::Compact) + '\n';
        const auto result = _child.call(
            message, ThumbnailWire::maxImage, 6000,
            [&cancel] { return cancel.cancelled(); }, ThumbnailWire::maxMessage);
        using Status = vb::worker::SupervisedChild::Status;
        if (result.status == Status::Ok)
            return result.payload;
        if (result.status == Status::Unavailable)
            return QByteArray();
        return std::nullopt;
    }

private:
    bool _media;
    vb::worker::SupervisedChild _child;
};

QByteArray fingerprint(const QByteArray &path, int edge, Kind kind)
{
    struct stat source;
    if (::stat(path.constData(), &source) != 0 || !S_ISREG(source.st_mode))
        return {};
    QCryptographicHash hash(QCryptographicHash::Sha256);
    hash.addData(path);
    // The edge is already a resolution bucket, so this key is shared by every
    // zoom level that lands in the same bucket. The zoom index is deliberately
    // absent: it is a view preference, not part of the raster's identity.
    for (const qint64 value : {qint64(source.st_dev), qint64(source.st_ino), qint64(source.st_size),
             qint64(source.st_mtim.tv_sec), qint64(source.st_mtim.tv_nsec),
             qint64(source.st_ctim.tv_sec), qint64(source.st_ctim.tv_nsec),
             qint64(edge), qint64(kind)}) {
        hash.addData(QByteArrayView(reinterpret_cast<const char *>(&value), sizeof(value)));
    }
    return hash.result().toHex();
}

// The Media Player's cache location for this source under its own
// fingerprint formula (path bytes, params key, then stat fields —
// previewservice.cpp in media-player). Sharing is read-only
// cross-reference: each app keeps its own namespace and eviction,
// and a hit is a raster the Media Player already decoded at the
// same bucket for the same source version. The formula is
// duplicated in both binaries (no shared lib links them); the
// native suites pin both sides against planted files.
QString mediaPlayerCachePath(const QByteArray &path, const QByteArray &paramsKey,
                             const QString &subdirectory, const QString &suffix)
{
    struct stat source;
    if (::stat(path.constData(), &source) != 0 || !S_ISREG(source.st_mode))
        return {};
    QCryptographicHash hash(QCryptographicHash::Sha256);
    hash.addData(path);
    hash.addData(paramsKey);
    for (const qint64 value : {qint64(source.st_dev), qint64(source.st_ino),
             qint64(source.st_size), qint64(source.st_mtim.tv_sec),
             qint64(source.st_mtim.tv_nsec), qint64(source.st_ctim.tv_sec),
             qint64(source.st_ctim.tv_nsec)}) {
        hash.addData(QByteArrayView(reinterpret_cast<const char *>(&value),
                                     sizeof(value)));
    }
    const QString hex = QString::fromLatin1(hash.result().toHex());
    const QString configured = qEnvironmentVariable("VIBRANIUM_CACHE");
    const QString root = QDir::isAbsolutePath(configured)
        ? configured
        : QStandardPaths::writableLocation(QStandardPaths::GenericCacheLocation)
              + QStringLiteral("/vibranium");
    return QDir(root).filePath(QStringLiteral("media-player/%1/%2/%3%4")
                                    .arg(subdirectory, hex.left(2), hex, suffix));
}

Reply imageReply(const Thumbnail &thumbnail = QString())
{
    return Reply::ok({{QStringLiteral("path"), thumbnail.value_or(QString())},
                      {QStringLiteral("retry"), !thumbnail.has_value()}});
}

// Album art is looked up in the audio file's own directory using raw bytes.
// Building the candidate from a display string would fail for a folder whose
// name is not valid UTF-8, and could even name a different file after a lossy
// decode.
QByteArray albumCover(const QByteArray &path)
{
    const QByteArray folder = parentRawPath(path);
    for (const auto title : {"cover", "Cover", "folder", "Folder", "front", "Front"}) {
        for (const auto extension : {".jpg", ".jpeg", ".png", ".webp"}) {
            const QByteArray candidate = joinRawPath(
                folder, QByteArray(title) + QByteArray(extension));
            struct stat source;
            if (::stat(candidate.constData(), &source) == 0 && S_ISREG(source.st_mode))
                return candidate;
        }
    }
    return {};
}

Reply cacheReply(qint64 bytes)
{
    return Reply::ok({{QStringLiteral("bytes"), double(bytes)}});
}

} // namespace

// Downloads are bounded like decoded thumbnails: the newest copies stay, the
// oldest are retired once the directory outgrows its budget.
void ThumbnailService::trimRemote(const QString &root, quint64 generation)
{
    constexpr qint64 remoteLimit = 128 * 1024 * 1024;
    QDirIterator entries(root + QStringLiteral("/remote"), QDir::Files | QDir::NoSymLinks,
                         QDirIterator::Subdirectories);
    qint64 bytes = 0;
    QList<QFileInfo> files;
    while (entries.hasNext()) {
        entries.next();
        const QFileInfo file = entries.fileInfo();
        bytes += file.size();
        files.append(file);
    }
    if (bytes <= remoteLimit)
        return;
    std::sort(files.begin(), files.end(), [](const QFileInfo &a, const QFileInfo &b) {
        return a.lastModified() < b.lastModified();
    });
    for (const QFileInfo &file : files) {
        if (bytes <= remoteLimit / 2)
            break;
        const std::lock_guard lock(_mutex);
        if (generation != _generation)
            return;
        if (!_remoteReaders.contains(file.filePath()) && QFile::remove(file.filePath()))
            bytes -= file.size();
    }
}

bool ThumbnailService::available(bool video, const CancelToken &cancel)
{
    if (cancel.cancelled())
        return false;
    return vb::worker::SupervisedChild::probe(decoderArguments(video, true),
                                                {}, 1000);
}

QString ThumbnailService::rootPath() const
{
    const QString configured = qEnvironmentVariable("VIBRANIUM_CACHE");
    const QString root = QDir::isAbsolutePath(configured) ? configured
        : QStandardPaths::writableLocation(QStandardPaths::GenericCacheLocation)
          + QStringLiteral("/vibranium");
    return QDir(root).filePath(QStringLiteral("file-manager/thumbs-v1"));
}

Reply ThumbnailService::thumbnail(const QJsonObject &request, const CancelToken &cancel)
{
    const QString family = request.value(QStringLiteral("kind")).toString();
    const QString path = request.value(QStringLiteral("path")).toString();
    const int zoom = request.value(QStringLiteral("zoom")).toInt();
    const int edge = request.value(QStringLiteral("edge")).toInt();
    const bool image = family == QLatin1String("image");
    const bool audio = family == QLatin1String("audio");
    const bool remote = RemoteService::isRemoteUri(path);
    // The scheduler resolves a local path once and hands the raw identity in
    // pathKey; the display string is never decoded back into a file name.
    QByteArray rawPath;
    if (!remote) {
        const QJsonValue key = request.value(QStringLiteral("pathKey"));
        if (key.isUndefined() || !decodePathKey(key.toString().toLatin1(), &rawPath))
            return imageReply();
    }
    // The suffix test runs on raw bytes: a valid SVG in a folder with an
    // undecodable name must still be refused, and a lossy display string must
    // not decide it.
    const QByteArray lowerName = remote ? QByteArray() : nameRawPath(rawPath).toLower();
    const bool unsupportedFamily = !image && !audio && family != QLatin1String("video");
    const bool invalidLocalPath = !remote
        && (rawPath.isEmpty() || !rawPath.startsWith('/') || rawPath.contains('\0'));
    const bool svgImage = image && (lowerName.endsWith(".svg") || lowerName.endsWith(".svgz"));
    const bool invalidRange = zoom < -3 || zoom > 6
        || edge < ThumbnailWire::minEdge || edge > ThumbnailWire::maxEdge;
    if (cancel.cancelled() || unsupportedFamily || invalidLocalPath || svgImage || invalidRange)
        return imageReply();

    // A local thumbnail is bounded by its own budget, checked before the cache
    // is consulted or a decoder is scheduled. Zero and negative both mean no
    // finite limit; a value above the stated ceiling is normalized to the same
    // unlimited choice the settings facade applies.
    qint64 localMaxBytes = request.value(QStringLiteral("localMaxBytes"))
                               .toVariant().toLongLong();
    if (localMaxBytes > localThumbnailCeilingBytes)
        localMaxBytes = -1;
    if (!remote && localMaxBytes > 0) {
        struct stat source;
        if (::stat(rawPath.constData(), &source) == 0
            && S_ISREG(source.st_mode) && source.st_size > localMaxBytes)
            return Reply::fail(QStringLiteral("too-large"),
                               QStringLiteral("This file is larger than the local thumbnail limit"));
    }

    quint64 generation;
    {
        const std::lock_guard lock(_mutex);
        generation = _generation;
    }
    // A remote thumbnail is a download: the window's budget is enforced here,
    // before a byte crosses the network, whatever the caller asked for.
    bool published = false;
    QString downloaded;
    QByteArray localPath = rawPath;
    if (remote) {
        qint64 maxBytes = request.value(QStringLiteral("remoteMaxBytes"))
                              .toVariant().toLongLong();
        // Above the stated ceiling the setting is unlimited, matching the
        // window's normalization; the service enforces the same rule again.
        if (maxBytes > RemoteService::remoteThumbnailCeilingBytes)
            maxBytes = -1;
        // Zero is the disabled budget the window sends for the off state.
        // A negative budget is an explicit "no limit" choice.
        if (maxBytes == 0)
            return Reply::fail(QStringLiteral("disabled"),
                               QStringLiteral("Remote thumbnails are turned off"));
        QString error;
        const QString root = rootPath();
        // Network I/O is outside the lock. Only commit into the generation
        // that authorized this download.
        const auto publish = [&](QSaveFile &file) {
            const std::lock_guard lock(_mutex);
            published = generation == _generation && !cancel.cancelled() && file.commit();
            return published;
        };
        downloaded = RemoteService::thumbnailSource(path, root, maxBytes, cancel, publish, &error);
        localPath = downloaded.toUtf8();
        if (downloaded.isEmpty())
            return Reply::fail(error.isEmpty() ? QStringLiteral("unavailable") : error,
                               error == QLatin1String("too-large")
                                   ? QStringLiteral("This file is larger than the remote thumbnail limit")
                                   : QStringLiteral("Could not read this remote file"));
        const std::lock_guard lock(_mutex);
        if (generation != _generation)
            return imageReply(std::nullopt);
        ++_remoteReaders[downloaded];
    }

    const int bucket = ThumbnailWire::bucketEdge(edge);
    const Kind kind = image ? Kind::Image : audio ? Kind::Audio : Kind::Video;
    const Thumbnail thumbnail = render(localPath, bucket, kind, generation, cancel);
    if (remote) {
        {
            const std::lock_guard lock(_mutex);
            if (generation != _generation)
                return imageReply(std::nullopt);
            if (--_remoteReaders[downloaded] == 0)
                _remoteReaders.remove(downloaded);
        }
        // A source larger than the cache can still be decoded once when
        // the user selected unlimited downloads. Never evict a live input.
        if (published)
            trimRemote(rootPath(), generation);
    }
    if (audio && !remote && thumbnail && thumbnail->isEmpty() && !cancel.cancelled()) {
        const QByteArray cover = albumCover(localPath);
        if (!cover.isEmpty())
            return imageReply(render(cover, bucket, Kind::Cover, generation, cancel));
    }
    return imageReply(thumbnail);
}

Thumbnail ThumbnailService::render(const QByteArray &path, int edge, Kind kind,
                                   quint64 generation, const CancelToken &cancel)
{
    const QByteArray &encodedPath = path;
    const QByteArray key = fingerprint(encodedPath, edge, kind);
    if (key.isEmpty())
        return QString();
    const QString root = rootPath();
    const QString relative = QStringLiteral("e%1/%2/%3%4").arg(edge)
        .arg(QString::fromLatin1(key.first(2))).arg(QString::fromLatin1(key))
        .arg(kind == Kind::Image ? QStringLiteral(".png") : QStringLiteral(".jpg"));
    const QString directory = root + QStringLiteral("/e%1/%2").arg(edge)
        .arg(QString::fromLatin1(key.first(2)));
    const QString target = root + QLatin1Char('/') + relative;

    {
        const std::lock_guard lock(_mutex);
        if (generation != _generation)
            return std::nullopt;
        const QFileInfo cached(target);
        if (cached.isFile() && !cached.isSymLink() && cached.size() > 0) {
            remember(path, relative);
            return target;
        }
        // Cross-app cache sharing (read-only, see
        // mediaPlayerCachePath): the Media Player may already hold
        // this raster — image thumbs at the same bucket (its
        // "thumb:e<edge>" key), or a 192px untimestamped-still poster
        // for video (both seek to ~10%) at buckets it covers.
        {
            QString foreign;
            if (kind == Kind::Image)
                foreign = mediaPlayerCachePath(
                    encodedPath,
                    QByteArray("thumb:e") + QByteArray::number(edge),
                    QStringLiteral("image-thumbs-v1"), QStringLiteral(".jpg"));
            else if (kind == Kind::Video && edge <= 192)
                foreign = mediaPlayerCachePath(
                    encodedPath, QByteArray("still:-1"),
                    QStringLiteral("previews-v1"), QStringLiteral(".jpg"));
            if (!foreign.isEmpty()) {
                const QFileInfo shared(foreign);
                if (shared.isFile() && !shared.isSymLink() && shared.size() > 0)
                    return foreign;
            }
        }
        const auto *failed = _failed.object(key);
        if (failed && !failed->hasExpired())
            return QString();
    }

    // One persistent subprocess per worker. Only bounded, encoded thumbnails
    // cross the pipe, and QML only receives the resulting cache path.
    const bool media = kind != Kind::Image;
    thread_local std::optional<Decoder> decoder;
    if (!decoder || decoder->isMedia() != media)
        decoder.emplace(media);
    const auto image = decoder->generate(path, edge, kind, cancel);
    if (!image || cancel.cancelled())
        return std::nullopt;
    // Re-fingerprinting also covers a permanent delete that happened during
    // the decode: stat now fails, the key no longer matches, and no cache
    // entry is written after forget() has already cleaned up.
    if (!image->isEmpty() && key != fingerprint(encodedPath, edge, kind))
        return std::nullopt;

    bool trimNeeded = false;
    {
        const std::lock_guard lock(_mutex);
        if (generation != _generation)
            return std::nullopt;
        if (image->isEmpty()) {
            _failed.insert(key, new QDeadlineTimer(60000));
            return QString();
        }
        const QFileInfo existing(target);
        if (existing.isFile() && !existing.isSymLink() && existing.size() > 0)
            return target;
        // Counting is deferred to the cache lane's info request or this
        // publication: a 12 000-file walk must not run under the mutex that
        // every decode waits on. A write that overlaps a scan marks the
        // snapshot dirty, so a count is never silently wrong.
        if (!QDir().mkpath(directory))
            return std::nullopt;

        QSaveFile file(target);
        if (!file.open(QIODevice::WriteOnly))
            return std::nullopt;
        if (!file.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner)
            || file.write(*image) != image->size() || !file.commit())
            return std::nullopt;

        _bytes += image->size();
        if (!existing.isFile() || existing.isSymLink())
            ++_files;
        if (_scanning)
            _countDirty = true;
        // Keep the provenance even if a trim retires the file: a missing
        // target costs one failed stat in forget(), not a wrong deletion.
        remember(path, relative);
        trimNeeded = (_bytes > cacheLimit || _files > fileLimit) && !_scanning;
        if (trimNeeded) {
            _scanning = true;
            _countDirty = false;
        }
    }
    if (trimNeeded)
        scanCache(root, generation, true);
    return target;
}

void ThumbnailService::remember(const QByteArray &path, const QString &relative)
{
    // Caller holds _mutex.
    QSet<QString> &files = _cacheFilesByPath[path];
    if (files.size() >= 64)
        files.clear();
    files.insert(relative);
    // The index exists only to retire a deleted source's cached variants;
    // every forget() scans it under the mutex. Keeping it session-bounded
    // caps that scan at a fraction of a millisecond even after tens of
    // thousands of rendered files, and a cleared index costs cleanup, never a
    // wrong cache hit (the fingerprint still keys the file).
    if (_cacheFilesByPath.size() > 16'384)
        _cacheFilesByPath.clear();
}

void ThumbnailService::forget(const QByteArray &path)
{
    if (path.isEmpty())
        return;
    QSet<QString> relatives;
    quint64 generation;
    {
        const std::lock_guard lock(_mutex);
        generation = _generation;
        const QByteArray prefix = path.endsWith('/') ? path : path + '/';
        for (auto it = _cacheFilesByPath.begin(); it != _cacheFilesByPath.end();) {
            if (it.key() != path && !it.key().startsWith(prefix)) {
                ++it;
                continue;
            }
            relatives.unite(it.value());
            it = _cacheFilesByPath.erase(it);
        }
    }
    if (relatives.isEmpty())
        return;

    const QString root = rootPath();
    for (const QString &relative : relatives) {
        // The index is written by this process, but never let a malformed
        // entry escape the cache root.
        if (relative.isEmpty() || relative.startsWith(QLatin1Char('/'))
            || relative.contains(QLatin1String("..")))
            continue;
        const std::lock_guard lock(_mutex);
        if (generation != _generation)
            return;
        const QFileInfo info(root + QLatin1Char('/') + relative);
        if (!info.isFile() || info.isSymLink())
            continue;
        const qint64 size = info.size();
        if (!QFile::remove(info.filePath()))
            continue;
        if (_scanning)
            _countDirty = true;
        if (_counted) {
            _bytes = std::max<qint64>(0, _bytes - size);
            _files = std::max<qsizetype>(0, _files - 1);
        }
    }
}

void ThumbnailService::scanCache(const QString &root, quint64 generation, bool trim)
{
    qint64 bytes = 0;
    qsizetype files = 0;
    QList<QFileInfo> candidates;
    // Downloads have an independent budget, even when their suffix also
    // matches the decoder output format.
    const QString remote = root + QStringLiteral("/remote/");
    QDirIterator entries(root, {QStringLiteral("*.png"), QStringLiteral("*.jpg")},
                         QDir::Files | QDir::NoSymLinks, QDirIterator::Subdirectories);
    while (entries.hasNext()) {
        if (entries.next().startsWith(remote))
            continue;
        const QFileInfo file = entries.fileInfo();
        bytes += file.size();
        ++files;
        if (trim)
            candidates.append(file);
    }
    if (trim) {
        std::sort(candidates.begin(), candidates.end(), [](const QFileInfo &a, const QFileInfo &b) {
            return a.lastModified() < b.lastModified();
        });
        for (const QFileInfo &file : candidates) {
            if (bytes <= cacheLimit * 3 / 4 && files <= fileLimit * 3 / 4)
                break;
            const std::lock_guard lock(_mutex);
            if (generation != _generation)
                return;
            if (QFile::remove(file.filePath())) {
                bytes -= file.size();
                --files;
            }
        }
    }
    const std::lock_guard lock(_mutex);
    if (generation != _generation)
        return;
    if (!_countDirty) {
        _bytes = bytes;
        _files = files;
    }
    _counted = !_countDirty;
    _scanning = false;
}

Reply ThumbnailService::info()
{
    quint64 generation;
    {
        const std::lock_guard lock(_mutex);
        if (_counted)
            return cacheReply(_bytes);
        if (_scanning) {
            // A concurrent read gets the last adopted value rather than a
            // second whole-cache walk.
            return Reply::ok({{QStringLiteral("bytes"), double(_bytes)},
                              {QStringLiteral("pending"), true}});
        }
        _scanning = true;
        _countDirty = false;
        generation = _generation;
    }
    const QString root = rootPath();
    // Reporting the cache must not evict: trimming belongs to publication,
    // where the cache actually grows. A second walk here made the first
    // thumbnailCacheInfo sort and delete thousands of files.
    scanCache(root, generation, false);
    const std::lock_guard lock(_mutex);
    if (!_counted)
        return Reply::ok({{QStringLiteral("bytes"), double(_bytes)},
                          {QStringLiteral("pending"), true}});
    return cacheReply(_bytes);
}

Reply ThumbnailService::clear()
{
    QString retired;
    {
        const std::lock_guard lock(_mutex);
        const QString root = rootPath();
        const QFileInfo current(root);
        if (current.isSymLink())
            return Reply::fail(QStringLiteral("failed"),
                               QStringLiteral("The thumbnail cache directory is a symbolic link"));
        if (current.exists()) {
            retired = root + QStringLiteral(".retired-")
                + QUuid::createUuid().toString(QUuid::WithoutBraces);
            if (!QDir().rename(root, retired))
                return Reply::fail(QStringLiteral("failed"),
                                   QStringLiteral("Could not clear the thumbnail cache"));
        }
        // In-flight thumbnails belong to the directory that was just retired.
        // Every index that describes that generation is dropped with it; a
        // surviving path index would let forget() target files of a cache the
        // user believes is empty.
        ++_generation;
        _bytes = 0;
        _files = 0;
        _counted = true;
        _countDirty = false;
        _scanning = false;
        _failed.clear();
        _remoteReaders.clear();
        _cacheFilesByPath.clear();
    }
    if (!retired.isEmpty() && !QDir(retired).removeRecursively())
        return Reply::fail(QStringLiteral("failed"),
                           QStringLiteral("Could not remove all cached thumbnails"));
    return cacheReply(0);
}
