#include "track_cache.h"

#include <QDateTime>
#include <QDir>
#include <QDirIterator>
#include <QFile>
#include <QFileInfo>
#include <QPointer>
#include <QRegularExpression>
#include <QUrl>

#include <algorithm>

namespace vb::ytmusic {
namespace {

qint64 nowMs() { return QDateTime::currentMSecsSinceEpoch(); }

// Track ids become file names: accept only filename-safe ids (YouTube
// video ids, fixture ids), never separators or dots.
bool cacheableId(const QString &id)
{
    static const QRegularExpression pattern(QStringLiteral("^[A-Za-z0-9_-]{1,64}$"));
    return pattern.match(id).hasMatch();
}

const QStringList kExtensions{QStringLiteral("opus"), QStringLiteral("m4a"), QStringLiteral("mka"),
                              QStringLiteral("ogg"), QStringLiteral("mp3")};

} // namespace

TrackCache::TrackCache(QString dir, Resolver resolver, QObject *parent)
    : QObject(parent), _dir(std::move(dir)), _resolver(std::move(resolver))
{
    _pool.setMaxThreadCount(1);
    indexDir();
}

TrackCache::~TrackCache()
{
    dropJob(true);
    _pool.waitForDone();
}

void TrackCache::indexDir()
{
    if (!QDir().mkpath(_dir) || QFileInfo(_dir).isSymLink())
        return;
    // Leftover partial files from an interrupted run are never valid.
    QDirIterator it(_dir, QDir::Files | QDir::NoSymLinks);
    while (it.hasNext()) {
        const QFileInfo info = it.nextFileInfo();
        if (info.fileName().endsWith(QLatin1String(".part"))) {
            QFile::remove(info.filePath());
            continue;
        }
        const QString id = info.completeBaseName();
        if (!cacheableId(id) || !kExtensions.contains(info.suffix()) || info.size() <= 0)
            continue;
        _index.insert(id, {info.filePath(), info.size(), info.lastModified().toMSecsSinceEpoch()});
        _bytes += info.size();
    }
    evict(0);
}

void TrackCache::setBudgetBytes(qint64 bytes)
{
    _budget = qMax<qint64>(0, bytes);
    if (_budget == 0)
        dropJob(true);
    evict(0);
}

std::optional<SourceDesc> TrackCache::localSource(const QString &trackId)
{
    const auto it = _index.find(trackId);
    if (it == _index.end())
        return std::nullopt;
    if (!QFileInfo::exists(it->path)) {
        _bytes -= it->bytes;
        _index.erase(it);
        return std::nullopt;
    }
    it->usedMs = nowMs();
    ++_hits;
    SourceDesc s;
    s.url = QUrl::fromLocalFile(it->path).toString();
    s.trustedLocal = true;
    s.seekable = true;
    s.codec = QFileInfo(it->path).suffix() == QLatin1String("opus") ? QStringLiteral("opus") : QString();
    return s;
}

void TrackCache::want(const QList<Track> &tracks)
{
    _wanted.clear();
    QSet<QString> ids;
    for (const Track &t : tracks) {
        if (cacheableId(t.id) && !ids.contains(t.id)) {
            _wanted.append(t);
            ids.insert(t.id);
        }
    }
    // Refusals are remembered only while the track stays wanted.
    for (auto it = _refused.begin(); it != _refused.end();)
        it = ids.contains(*it) ? std::next(it) : _refused.erase(it);
    if (_job && !ids.contains(_job->track.id))
        dropJob(true);
    pump();
}

void TrackCache::pump()
{
    if (_job || _budget == 0)
        return;
    for (const Track &t : std::as_const(_wanted)) {
        if (_index.contains(t.id) || _refused.contains(t.id))
            continue;
        _job = Job{t, _nextSerial++, std::make_shared<std::atomic<bool>>(false), {}, false};
        startJob();
        return;
    }
}

void TrackCache::startJob()
{
    const quint64 serial = _job->serial;
    const QPointer<TrackCache> self(this);
    _job->cancelResolve = _resolver(_job->track, [self, serial](std::optional<SourceDesc> source, const ProviderError &) {
        if (!self || !self->_job || self->_job->serial != serial)
            return;
        TrackCache *cache = self.data();
        cache->_job->cancelResolve = {};
        if (!source || source->trustedLocal) {
            cache->_refused.insert(cache->_job->track.id);
            ++cache->_failures;
            cache->_job.reset();
            cache->pump();
            return;
        }
        const RemuxContainer container = containerForCodec(source->codec);
        const QString finalPath = QDir(cache->_dir).filePath(cache->_job->track.id + QLatin1Char('.')
                                                             + QString::fromLatin1(container.extension));
        // Unique per fetch: a cancelled worker cleaning up must never touch
        // the partial file of a newer fetch of the same track.
        const QString partPath = finalPath + QLatin1Char('.') + QString::number(serial) + QStringLiteral(".part");
        const Track track = cache->_job->track;
        RemuxTags tags;
        tags.title = track.title;
        tags.artist = track.artist;
        tags.album = track.album;
        auto cancel = cache->_job->cancel;
        cache->_job->running = true;
        cache->_pool.start([cache, serial, source = *source, container, tags, partPath, finalPath, cancel,
                            duration = track.durationSec]() {
            const RemuxResult result = remuxToFile(source, partPath, container, tags, duration, *cancel, {});
            QMetaObject::invokeMethod(cache, [cache, serial, result, partPath, finalPath]() {
                cache->finish(serial, result, partPath, finalPath);
            }, Qt::QueuedConnection);
        });
    });
}

void TrackCache::finish(quint64 serial, const RemuxResult &result, const QString &partPath, const QString &finalPath)
{
    if (!_job || _job->serial != serial) {
        QFile::remove(partPath); // cancelled or superseded
        return;
    }
    const Track track = _job->track;
    _job.reset();
    if (!result.ok) {
        QFile::remove(partPath);
        ++_failures;
        // A refusal is final for this track while it stays wanted;
        // cancellation is not a failure.
        if (result.code != QLatin1String("download-cancelled"))
            _refused.insert(track.id);
        if (result.code == QLatin1String("source-access-denied"))
            emit refused(track.id);
        pump();
        return;
    }
    evict(result.bytes);
    QFile::remove(finalPath);
    if (_budget == 0 || !QFile::rename(partPath, finalPath)) {
        QFile::remove(partPath);
        pump();
        return;
    }
    _index.insert(track.id, {finalPath, result.bytes, nowMs()});
    _bytes += result.bytes;
    ++_fetched;
    emit cached(track.id);
    pump();
}

void TrackCache::evict(qint64 incomingBytes)
{
    if (_bytes + incomingBytes <= _budget)
        return;
    // Least recently used first; wanted tracks are evicted last.
    QSet<QString> wanted;
    for (const Track &t : std::as_const(_wanted))
        wanted.insert(t.id);
    QList<QString> order = _index.keys();
    std::sort(order.begin(), order.end(), [&](const QString &a, const QString &b) {
        const bool wa = wanted.contains(a), wb = wanted.contains(b);
        if (wa != wb)
            return !wa;
        return _index.value(a).usedMs < _index.value(b).usedMs;
    });
    for (const QString &id : order) {
        if (_bytes + incomingBytes <= _budget)
            break;
        const Entry e = _index.take(id);
        QFile::remove(e.path);
        _bytes -= e.bytes;
        ++_evictions;
    }
}

void TrackCache::dropJob(bool cancelRunning)
{
    if (!_job)
        return;
    if (_job->cancelResolve)
        _job->cancelResolve();
    if (cancelRunning)
        _job->cancel->store(true);
    _job.reset(); // a running worker's completion is fenced by serial
}

void TrackCache::sessionReset()
{
    _refused.clear();
    dropJob(true);
    pump();
}

QJsonObject TrackCache::diagnostics() const
{
    return {{QStringLiteral("tracks"), _index.size()},
            {QStringLiteral("bytes"), double(_bytes)},
            {QStringLiteral("budgetBytes"), double(_budget)},
            {QStringLiteral("fetching"), _job.has_value()},
            {QStringLiteral("fetched"), double(_fetched)},
            {QStringLiteral("hits"), double(_hits)},
            {QStringLiteral("failures"), double(_failures)},
            {QStringLiteral("evictions"), double(_evictions)}};
}

} // namespace vb::ytmusic
