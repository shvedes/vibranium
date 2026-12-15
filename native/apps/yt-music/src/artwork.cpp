#include <vips/vips.h>

#include "artwork.h"

#include "domain.h"

#include <vb/image/image.h>

#include <QCryptographicHash>
#include <QDateTime>
#include <QDirIterator>
#include <QFile>
#include <QFileInfo>
#include <QRegularExpression>
#include <QTemporaryFile>
#include <QUrl>

#include <algorithm>

namespace vb::ytmusic {
namespace {

// Concurrent artwork sources (downloading or processing). Kept below the
// HTTP scheduler's background queue (64 - 8 reserved) with room to spare,
// so a big grid never bounces off "queue-full" nor starves page loads;
// everything beyond waits in _waiting (WP-33).
constexpr int kMaxArtworkSources = 24;
constexpr int kMaxArtworkSubscribers = 160;
constexpr int kMaxWorkers = 2;
constexpr int kMaxArtworkFiles = 16384; // sized with the 256 MiB budget (thumbnails average 10-30 KB)
constexpr qsizetype kMaxArtworkWorkerBytes = 16 * 1024 * 1024;

QString hashKey(const QString &s)
{
    return QString::fromLatin1(
        QCryptographicHash::hash(s.toUtf8(), QCryptographicHash::Sha256).toHex().left(32));
}

int quantizeEdge(int edge)
{
    static constexpr int tiers[] = {80, 160, 320, 640, 1200};
    for (int tier : tiers) {
        if (edge <= tier)
            return tier;
    }
    return tiers[std::size(tiers) - 1];
}

bool validFile(const QFileInfo &info)
{
    return info.isFile() && !info.isSymLink() && info.size() > 0 && info.size() <= kMaxArtworkBytes;
}

bool validJpeg(const QString &path)
{
    const QFileInfo info(path);
    if (!validFile(info))
        return false;
    QFile file(path);
    return file.open(QIODevice::ReadOnly) && file.read(2) == QByteArrayLiteral("\xff\xd8")
        && file.seek(info.size() - 2) && file.read(2) == QByteArrayLiteral("\xff\xd9");
}

// Open only the artwork formats used by the provider. The lazy loader
// provides dimensions and sample layout without the general image
// probe's histogram sampling or loaders for documents and other media.
bool artworkHeader(const QString &path, vb::image::Info &info)
{
    QFile file(path);
    if (!validFile(QFileInfo(path)) || !file.open(QIODevice::ReadOnly) || !vb::image::available())
        return false;
    const QByteArray magic = file.read(12);
    file.close();

    const QByteArray name = QFile::encodeName(path);
    VipsImage *image = nullptr;
    int rc = -1;
    if (magic.startsWith(QByteArrayLiteral("\xff\xd8\xff")))
        rc = vips_jpegload(name.constData(), &image, "access", VIPS_ACCESS_SEQUENTIAL, nullptr);
    else if (magic.startsWith(QByteArrayLiteral("\x89PNG\r\n\x1a\n")))
        rc = vips_pngload(name.constData(), &image, "access", VIPS_ACCESS_SEQUENTIAL, nullptr);
    else if (magic.size() == 12 && magic.startsWith("RIFF")
             && magic.sliced(8) == QByteArrayLiteral("WEBP"))
        rc = vips_webpload(name.constData(), &image, "access", VIPS_ACCESS_SEQUENTIAL, nullptr);
    if (rc != 0 || !image) {
        vips_error_clear();
        return false;
    }

    info.width = vips_image_get_width(image);
    info.height = vips_image_get_height(image);
    info.bands = vips_image_get_bands(image);
    const bool eightBit = vips_image_get_format(image) == VIPS_FORMAT_UCHAR;
    g_object_unref(image);
    return eightBit && info.width > 0 && info.height > 0 && info.width <= 8000 && info.height <= 8000
        && info.bands > 0 && info.bands <= 4
        && qint64(info.width) * info.height * info.bands <= 64 * 1024 * 1024;
}

} // namespace

struct ArtworkCache::Processed {
    QString original;
    QHash<int, QString> thumbnails;
    QSet<int> attempted;
    bool invalid = false;

    ~Processed()
    {
        if (!original.isEmpty())
            QFile::remove(original);
        for (const QString &file : std::as_const(thumbnails))
            QFile::remove(file);
    }
};

ArtworkCache::ArtworkCache(HttpScheduler *http, QString cacheDir, QObject *parent)
    : QObject(parent), _http(http), _dir(std::move(cacheDir))
{
    _pool.setMaxThreadCount(kMaxWorkers);
    _clock.start();
    _waitTimer.setInterval(1000);
    connect(&_waitTimer, &QTimer::timeout, this, &ArtworkCache::pumpWaiting);
}

ArtworkCache::~ArtworkCache()
{
    const auto keys = _works.keys();
    for (const QString &key : keys)
        takeWork(key);
    _pool.waitForDone();
}

QString ArtworkCache::cachePathFor(const QString &url, int edge) const
{
    return QDir(_dir).filePath(hashKey(url + QLatin1Char('|') + QString::number(edge))
                               + QStringLiteral(".jpg"));
}

QString ArtworkCache::originalPathFor(const QString &url) const
{
    return QDir(_dir).filePath(hashKey(url) + QStringLiteral(".src"));
}

void ArtworkCache::indexFiles()
{
    if (_indexed)
        return;
    if (!QDir().mkpath(_dir) || QFileInfo(_dir).isSymLink())
        return;
    _indexed = true;

    static const QRegularExpression names(QStringLiteral("^[a-f0-9]{32}\\.(jpg|src)$"));
    QDirIterator entries(_dir, QDir::Files | QDir::NoSymLinks);
    while (entries.hasNext()) {
        entries.next();
        const QFileInfo info = entries.fileInfo();
        const bool cacheFile = names.match(info.fileName()).hasMatch();
        if (info.fileName().startsWith(QLatin1String("yt-source-"))
            || info.fileName().startsWith(QLatin1String("yt-thumb-"))) {
            QFile::remove(info.absoluteFilePath());
        } else if (cacheFile && validFile(info)) {
            _files.insert(info.absoluteFilePath(), {info.size(), info.lastModified().toMSecsSinceEpoch()});
            _diskBytes += info.size();
        } else if (cacheFile) {
            QFile::remove(info.absoluteFilePath());
        }
    }
    makeRoom(0, false);
}

bool ArtworkCache::removeFile(const QString &path)
{
    if (!QFile::remove(path) && QFileInfo::exists(path))
        return false;
    const auto it = _files.find(path);
    if (it != _files.end()) {
        _diskBytes -= it->bytes;
        _files.erase(it);
    }
    return true;
}

bool ArtworkCache::makeRoom(qint64 bytes, bool addingFile, const QSet<QString> &pinned)
{
    const auto fits = [this, bytes, addingFile] {
        return _diskBytes + bytes <= kMaxArtworkDiskBytes
            && _files.size() + int(addingFile) <= kMaxArtworkFiles;
    };
    if (fits())
        return true;
    QList<QString> candidates;
    for (auto it = _files.cbegin(); it != _files.cend(); ++it) {
        if (!pinned.contains(it.key()) && !_works.contains(it.key()))
            candidates.append(it.key());
    }
    std::sort(candidates.begin(), candidates.end(), [this](const QString &left, const QString &right) {
        const qint64 l = _files.value(left).touched;
        const qint64 r = _files.value(right).touched;
        return l != r ? l < r : left < right;
    });
    for (const QString &victim : candidates) {
        removeFile(victim);
        if (fits())
            return true;
    }
    return false;
}

bool ArtworkCache::publish(const QString &temp, const QString &path, const QSet<QString> &pinned)
{
    if (temp.isEmpty())
        return false;
    const QFileInfo source(temp);
    if (!validFile(source) || !removeFile(path) || !makeRoom(source.size(), true, pinned)
        || !QFile::rename(temp, path))
        return false;
    _files.insert(path, {source.size(), QDateTime::currentMSecsSinceEpoch()});
    _diskBytes += source.size();
    return true;
}

quint64 ArtworkCache::fetch(const QString &url, int edge, Callback done)
{
    return fetchWithToken(url, edge, 0, std::move(done));
}

quint64 ArtworkCache::enqueueWaiting(const QString &url, int edge, quint64 token, Callback done)
{
    constexpr int kMaxWaiting = 2048;
    if (_waiting.size() >= kMaxWaiting) {
        done({});
        return 0;
    }
    const quint64 t = token ? token : _nextToken++;
    _waiting.append({url, edge, t, std::move(done)});
    if (!_waitTimer.isActive())
        _waitTimer.start();
    return t;
}

// Starts waiting requests while capacity allows (called whenever a work
// ends, and every second while anything waits: cooldowns expire too).
void ArtworkCache::pumpWaiting()
{
    const qsizetype rounds = _waiting.size();
    for (qsizetype i = 0; i < rounds && !_waiting.isEmpty(); ++i) {
        if (_works.size() >= kMaxArtworkSources || _subscriptions.size() >= kMaxArtworkSubscribers)
            break;
        Waiting w = _waiting.takeFirst();
        fetchWithToken(w.url, w.edge, w.token, std::move(w.done)); // may re-wait (cooldown)
    }
    if (_waiting.isEmpty())
        _waitTimer.stop();
}

quint64 ArtworkCache::fetchWithToken(const QString &url, int edge, quint64 presetToken, Callback done)
{
    const QUrl networkUrl(url, QUrl::StrictMode);
    if (edge <= 0 || url.size() > 4096 || !networkUrl.isValid()
        || !networkUrl.userInfo().isEmpty() || networkUrl.host().isEmpty()
        || (networkUrl.scheme() != QLatin1String("http") && networkUrl.scheme() != QLatin1String("https"))) {
        done({});
        return 0;
    }
    indexFiles();
    if (!_indexed) {
        done({});
        return 0;
    }

    const int tier = quantizeEdge(edge);
    ArtworkSource source = artworkSource(url, tier);
    if (!source.large) {
        // A small request is served from the large original when that is
        // already here: thumbnails are derived locally, never re-downloaded.
        const ArtworkSource large = artworkSource(url, 1200);
        if (large.identity != source.identity
            && (_files.contains(originalPathFor(large.identity)) || _files.contains(cachePathFor(large.identity, tier))))
            source = large;
    }
    const QString thumb = cachePathFor(source.identity, tier);
    if (_files.contains(thumb)) {
        if (validJpeg(thumb)) {
            _files[thumb].touched = QDateTime::currentMSecsSinceEpoch();
            done(thumb);
            return 0;
        }
        removeFile(thumb);
    }

    const QString key = originalPathFor(source.identity);
    const qint64 retryAt = _retryAt.value(key, 0);
    if (retryAt > _clock.elapsed() && retryAt - _clock.elapsed() > 60000) {
        done({}); // a long cooldown marks an image that does not exist (404/invalid)
        return 0;
    }
    if (_subscriptions.size() >= kMaxArtworkSubscribers || retryAt > _clock.elapsed())
        return enqueueWaiting(url, edge, presetToken, std::move(done)); // capacity or short cooldown: wait
    const quint64 token = presetToken ? presetToken : _nextToken++;
    if (auto work = _works.find(key); work != _works.end()) {
        work->subscribers.append({token, tier, std::move(done)});
        _subscriptions.insert(token, key);
        return token;
    }
    if (_works.size() >= kMaxArtworkSources) {
        _subscriptions.remove(token);
        return enqueueWaiting(url, edge, token, std::move(done));
    }

    Work work{
        .url = source.fetchUrl, .identity = source.identity, .requestUrl = url,
        .serial = _nextSerial++, .subscribers = {}, .body = {},
        .cancelled = std::make_shared<std::atomic_bool>(false)};
    work.subscribers.append({token, tier, std::move(done)});
    work.triedOriginal = _files.contains(key);
    const bool existing = work.triedOriginal;
    _works.insert(key, std::move(work));
    _subscriptions.insert(token, key);
    if (existing) {
        _files[key].touched = QDateTime::currentMSecsSinceEpoch();
        _works[key].phase = Work::Ready;
        _ready.append(key);
        pump();
    } else {
        download(key);
    }
    return token;
}

void ArtworkCache::download(const QString &key)
{
    auto work = _works.find(key);
    work->phase = Work::Downloading;
    const quint64 serial = work->serial;
    QNetworkRequest request(QUrl(work->url));
    request.setMaximumRedirectsAllowed(5);
    request.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::NoLessSafeRedirectPolicy);
    request.setHeader(QNetworkRequest::UserAgentHeader, QStringLiteral("VibraniumYtMusic/1.0"));
    const quint64 token = _http->submit(HttpPriority::Artwork, key, request, {}, true,
        [this, key, serial](const HttpResult &reply) {
            auto current = _works.find(key);
            if (current == _works.end() || current->serial != serial)
                return;
            current->httpToken = 0;
            if (!reply.ok || reply.body.isEmpty()) {
                const bool invalid = reply.httpStatus == 404 || reply.error == QLatin1String("too-large")
                    || (reply.ok && reply.body.isEmpty());
                fail(key, invalid ? 300 : (reply.error == QLatin1String("queue-full") ? 1 : 5)); // transient: retried by waiting subscribers (WP-33)
                return;
            }
            if (reply.body.size() > kMaxArtworkWorkerBytes - _workerBytes) {
                fail(key, 0);
                return;
            }
            _workerBytes += reply.body.size();
            current->body = reply.body;
            current->phase = Work::Ready;
            _ready.append(key);
            pump();
        },
        kMaxArtworkBytes);
    work = _works.find(key);
    if (work != _works.end() && work->serial == serial)
        work->httpToken = token;
}

void ArtworkCache::pump()
{
    while (_running < kMaxWorkers && !_ready.isEmpty()) {
        const QString key = _ready.takeFirst();
        auto &work = _works[key];
        work.phase = Work::Running;
        QSet<int> edges;
        for (const auto &sub : std::as_const(work.subscribers))
            edges.insert(sub.edge);

        const auto cancelled = work.cancelled;
        const quint64 serial = work.serial;
        const QString dir = _dir;
        ++_running;
        _pool.start([this, body = std::exchange(work.body, {}), cancelled, key, serial, dir, edges] {
            auto result = std::make_shared<Processed>();
            result->attempted = edges;
            QTemporaryFile input(QDir(dir).filePath(QStringLiteral("yt-source-XXXXXX")));
            QString original = key;
            if (!body.isEmpty()) {
                if (input.open() && input.write(body) == body.size() && input.flush()) {
                    original = input.fileName();
                    input.close();
                } else {
                    original.clear();
                }
            }

            vb::image::Info info;
            if (!cancelled->load(std::memory_order_relaxed) && !original.isEmpty()) {
                if (artworkHeader(original, info)) {
                    for (int edge : edges) {
                        if (cancelled->load(std::memory_order_relaxed))
                            break;
                        QTemporaryFile thumb(QDir(dir).filePath(QStringLiteral("yt-thumb-XXXXXX.jpg")));
                        if (!thumb.open())
                            continue;
                        const QString path = thumb.fileName();
                        thumb.close();
                        if (vb::image::thumbnail(original, edge, path, 82, nullptr, &info)) {
                            result->thumbnails.insert(edge, path);
                            thumb.setAutoRemove(false);
                        }
                    }
                    if (!body.isEmpty() && !result->thumbnails.isEmpty()) {
                        result->original = original;
                        input.setAutoRemove(false);
                    }
                } else {
                    result->invalid = true;
                }
            }

            QMetaObject::invokeMethod(this, [this, key, serial, bytes = body.size(), result] {
                complete(key, serial, bytes, result);
            }, Qt::QueuedConnection);
        });
    }
}

void ArtworkCache::complete(const QString &key, quint64 serial, qsizetype bytes,
                            const std::shared_ptr<Processed> &result)
{
    _workerBytes -= bytes;
    --_running;

    auto it = _works.find(key);
    if (it == _works.end() || it->serial != serial) {
        pump();
        return;
    }
    if (it->triedOriginal && result->thumbnails.isEmpty()) {
        it->triedOriginal = false;
        removeFile(key);
        download(key);
        pump();
        return;
    }
    if (result->thumbnails.isEmpty()) {
        fail(key, result->invalid ? 300 : 30);
        pump();
        return;
    }

    const QString url = it->requestUrl;
    const QString identity = it->identity;
    QSet<QString> pinned;
    if (publish(result->original, key, {}))
        pinned.insert(key);

    QHash<int, QString> paths;
    for (auto thumb = result->thumbnails.cbegin(); thumb != result->thumbnails.cend(); ++thumb) {
        const QString path = cachePathFor(identity, thumb.key());
        if (publish(thumb.value(), path, pinned)) {
            paths.insert(thumb.key(), path);
            pinned.insert(path);
        }
    }

    QList<Subscriber> settled;
    QList<Subscriber> waiting;
    for (Subscriber &sub : it->subscribers) {
        if (result->attempted.contains(sub.edge)) {
            _subscriptions.remove(sub.token);
            settled.append(std::move(sub));
        } else {
            waiting.append(std::move(sub));
        }
    }
    it->subscribers = std::move(waiting);
    if (it->subscribers.isEmpty()) {
        takeWork(key);
    } else if (_files.contains(key)) {
        it->triedOriginal = true;
        it->phase = Work::Ready;
        _ready.append(key);
    } else {
        it->triedOriginal = false;
        download(key);
    }

    for (const Subscriber &sub : std::as_const(settled))
        sub.done(paths.value(sub.edge));
    for (auto path = paths.cbegin(); path != paths.cend(); ++path)
        emit artworkReady(url, path.key(), path.value());
    pump();
}

ArtworkCache::Work ArtworkCache::takeWork(const QString &key)
{
    Work work = _works.take(key);
    work.cancelled->store(true, std::memory_order_relaxed);
    _ready.removeAll(key);
    _workerBytes -= work.body.size();
    for (const Subscriber &sub : std::as_const(work.subscribers))
        _subscriptions.remove(sub.token);
    if (work.httpToken)
        _http->cancel(work.httpToken);
    // A slot freed: start waiting requests on the next turn (never
    // re-entrantly from inside a completion).
    if (!_waiting.isEmpty())
        QMetaObject::invokeMethod(this, &ArtworkCache::pumpWaiting, Qt::QueuedConnection);
    return work;
}

void ArtworkCache::fail(const QString &key, int cooldownSeconds)
{
    auto work = takeWork(key);
    if (cooldownSeconds) {
        const qint64 now = _clock.elapsed();
        if (_retryAt.size() >= 1024) {
            _retryAt.removeIf([now](QHash<QString, qint64>::iterator entry) {
                return entry.value() <= now;
            });
            if (_retryAt.size() >= 1024)
                _retryAt.erase(_retryAt.begin());
        }
        _retryAt.insert(key, now + cooldownSeconds * 1000);
    }
    // A transient failure (short cooldown) re-queues its subscribers to be
    // tried again once the cooldown ends, up to 3 attempts per request; a
    // missing image (long cooldown) or the last attempt answers empty.
    for (const Subscriber &sub : std::as_const(work.subscribers)) {
        // Our own congestion (queue-full, cooldown 1 s) is not an attempt.
        const int attempts = _tokenAttempts.value(sub.token, 0) + (cooldownSeconds == 1 ? 0 : 1);
        if (cooldownSeconds > 0 && cooldownSeconds <= 60 && attempts < 3 && !work.requestUrl.isEmpty()) {
            _tokenAttempts.insert(sub.token, attempts);
            enqueueWaiting(work.requestUrl, sub.edge, sub.token, sub.done);
        } else {
            _tokenAttempts.remove(sub.token);
            sub.done({});
        }
    }
}

void ArtworkCache::cancel(quint64 token)
{
    _tokenAttempts.remove(token);
    // A waiting request is simply dropped (its callback never runs).
    if (_waiting.removeIf([token](const Waiting &w) { return w.token == token; }) > 0)
        return;
    const QString key = _subscriptions.take(token);
    auto work = _works.find(key);
    if (work == _works.end())
        return;
    work->subscribers.removeIf([token](const Subscriber &sub) { return sub.token == token; });
    if (work->subscribers.isEmpty())
        takeWork(key);
}

void ArtworkCache::clear()
{
    indexFiles();
    const auto keys = _works.keys();
    for (const QString &key : keys)
        fail(key, 0);
    const auto files = _files.keys();
    for (const QString &file : files)
        removeFile(file);
    _retryAt.clear();
}

} // namespace vb::ytmusic
