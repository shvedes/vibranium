#include "downloads.h"

#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonDocument>
#include <QSaveFile>
#include <QUrl>

#include <algorithm>
#include <utility>

namespace vb::ytmusic {
namespace {

constexpr int kMaxTotalJobs = 5000;
constexpr int kChangeCoalesceMs = 250;

QString stateName(DownloadJob::State state)
{
    switch (state) {
    case DownloadJob::State::Queued:
        return QStringLiteral("queued");
    case DownloadJob::State::Resolving:
        return QStringLiteral("resolving");
    case DownloadJob::State::Transferring:
        return QStringLiteral("transferring");
    case DownloadJob::State::Finalizing:
        return QStringLiteral("finalizing");
    case DownloadJob::State::Done:
        return QStringLiteral("done");
    case DownloadJob::State::Failed:
        return QStringLiteral("failed");
    case DownloadJob::State::Cancelled:
        return QStringLiteral("cancelled");
    }
    return QStringLiteral("queued");
}

bool isActiveState(DownloadJob::State state)
{
    return state == DownloadJob::State::Resolving || state == DownloadJob::State::Transferring
        || state == DownloadJob::State::Finalizing;
}

QJsonObject jobToJson(const DownloadJob &job)
{
    QJsonObject o;
    o.insert(QStringLiteral("id"), QJsonValue(static_cast<qint64>(job.id)));
    o.insert(QStringLiteral("trackId"), job.track.id);
    o.insert(QStringLiteral("title"), job.track.title);
    o.insert(QStringLiteral("artist"), job.track.artist);
    o.insert(QStringLiteral("state"), stateName(job.state));
    o.insert(QStringLiteral("progress"), qBound(0.0, job.progress, 1.0));
    // Full track facts (album/year/artwork/credits) for the
    // downloads track list; the flat fields above stay for the
    // job-row projections that read them directly.
    o.insert(QStringLiteral("track"), job.track.toJson());
    if (job.state == DownloadJob::State::Failed) {
        QJsonObject error;
        error.insert(QStringLiteral("code"), job.error.code);
        error.insert(QStringLiteral("message"), job.error.message);
        error.insert(QStringLiteral("scope"), job.error.scope);
        error.insert(QStringLiteral("retryable"), job.error.retryable);
        o.insert(QStringLiteral("error"), error);
    }
    if (job.state == DownloadJob::State::Done)
        o.insert(QStringLiteral("path"), job.finalPath);
    return o;
}

// Remux codes are the download error vocabulary. Only the documented
// transport codes are retryable; a source denial is final (boundary),
// except the WP-20 open-denial retry in onTransferDone, which spends
// the job's single retry before this mapping ever fails the job.
ProviderError remuxError(const RemuxResult &result)
{
    const QString code = result.code.isEmpty() ? QStringLiteral("remux-failed") : result.code;
    const QString message = result.message.isEmpty() ? QStringLiteral("The download failed.") : result.message;
    if (code == QLatin1String("source-access-denied"))
        return ProviderError::make(code, message, QStringLiteral("track"), false);
    if (code == QLatin1String("transport-interrupted") || code == QLatin1String("verify-failed"))
        return ProviderError::make(code, message, QStringLiteral("request"), true);
    if (code == QLatin1String("download-cancelled"))
        return ProviderError::make(code, message, QStringLiteral("request"), false);
    return ProviderError::make(code, message, QStringLiteral("request"), false);
}

// 11 chars of [A-Za-z0-9_-]: only then is a watch URL honest provenance.
bool looksLikeVideoId(const QString &id)
{
    if (id.size() != 11)
        return false;
    for (const QChar c : id) {
        if (!c.isLetterOrNumber() && c != QLatin1Char('-') && c != QLatin1Char('_'))
            return false;
    }
    return true;
}

QString normalizedExtension(const QString &extension)
{
    QString ext = extension.trimmed();
    while (ext.startsWith(QLatin1Char('.')))
        ext.remove(0, 1);
    ext = sanitizePathComponent(ext, QString());
    ext = ext.trimmed();
    while (ext.startsWith(QLatin1Char('.')))
        ext.remove(0, 1);
    return ext;
}

QString joinPath(const QString &downloadDir, const QString &artist, const QString &album, const QString &fileName)
{
    if (downloadDir.isEmpty())
        return QDir::cleanPath(artist + QLatin1Char('/') + album + QLatin1Char('/') + fileName);
    const QString inArtist = QDir(QDir::cleanPath(downloadDir)).filePath(artist);
    const QString inAlbum = QDir(inArtist).filePath(album);
    return QDir(inAlbum).filePath(fileName);
}

// Fallback when same-directory rename fails (the spec case is EXDEV):
// stream-copy through QSaveFile, then remove the .part source.
bool movePartIntoPlace(const QString &partPath, const QString &finalPath)
{
    if (QFile::rename(partPath, finalPath))
        return true;
    QFile input(partPath);
    if (!input.open(QIODevice::ReadOnly))
        return false;
    QSaveFile output(finalPath);
    if (!output.open(QIODevice::WriteOnly)) {
        input.close();
        return false;
    }
    QByteArray buffer(64 * 1024, '\0');
    while (true) {
        const qint64 read = input.read(buffer.data(), buffer.size());
        if (read < 0) {
            output.cancelWriting();
            return false;
        }
        if (read == 0)
            break;
        if (output.write(buffer.constData(), read) != read) {
            output.cancelWriting();
            return false;
        }
    }
    input.close();
    if (!output.commit())
        return false;
    QFile::remove(partPath);
    return true;
}

} // namespace

QString sanitizePathComponent(QString s, const QString &fallback)
{
    for (int i = 0; i < s.size(); ++i) {
        const QChar c = s.at(i);
        const char16_t u = c.unicode();
        if (c == QLatin1Char('/') || c == QLatin1Char('\\') || u < 0x20 || u == 0x7f)
            s[i] = QLatin1Char('_');
    }
    s = s.trimmed();
    while (s.startsWith(QLatin1Char('.')))
        s.remove(0, 1);
    if (s.isEmpty())
        s = fallback;
    return s.left(120);
}

QString downloadPath(const QString &downloadDir, const Track &track, const QString &extension)
{
    const QString artist = sanitizePathComponent(track.artist, QStringLiteral("Unknown Artist"));
    const QString album = sanitizePathComponent(track.album, QStringLiteral("Singles"));
    const QString title = sanitizePathComponent(track.title, QStringLiteral("Unknown Title"));
    const QString ext = normalizedExtension(extension);
    const QString fileName = ext.isEmpty() ? title : title + QLatin1Char('.') + ext;
    return joinPath(downloadDir, artist, album, fileName);
}

bool pathInsideDir(const QString &rootDir, const QString &path)
{
    if (rootDir.isEmpty() || path.isEmpty())
        return false;
    const QFileInfo rootInfo(rootDir);
    if (!rootInfo.exists())
        return false;
    const QString canonicalRoot = rootInfo.canonicalFilePath();
    if (canonicalRoot.isEmpty())
        return false;

    // Resolve segment by segment against the filesystem: "." and ".."
    // apply to the already-resolved prefix, and every existing segment
    // is canonicalized, so a symlinked folder (also via a following
    // "..") cannot smuggle the candidate outside the root. Segments
    // that do not exist yet keep their lexical name.
    QString candidate = QStringLiteral("/");
    // Build the absolute path by hand: QFileInfo::absoluteFilePath
    // would collapse ".." lexically before symlinks are resolved.
    const QString absolute = path.startsWith(QLatin1Char('/')) ? path : QDir::currentPath() + QLatin1Char('/') + path;
    const QStringList segments = absolute.split(QLatin1Char('/'), Qt::KeepEmptyParts);
    for (const QString &segment : segments) {
        if (segment.isEmpty() || segment == QLatin1String("."))
            continue;
        if (segment == QLatin1String("..")) {
            if (candidate != QLatin1String("/")) {
                const QString parent = QFileInfo(candidate).absolutePath();
                candidate = parent.isEmpty() ? QStringLiteral("/") : QDir::cleanPath(parent);
            }
            continue;
        }
        candidate = candidate == QLatin1String("/") ? QLatin1Char('/') + segment : candidate + QLatin1Char('/') + segment;
        const QFileInfo info(candidate);
        if (info.exists() || info.isSymLink()) {
            const QString resolved = info.canonicalFilePath();
            if (!resolved.isEmpty())
                candidate = resolved;
        }
    }
    candidate = QDir::cleanPath(candidate);

    const QString prefix = canonicalRoot.endsWith(QLatin1Char('/')) ? canonicalRoot : canonicalRoot + QLatin1Char('/');
    return candidate.startsWith(prefix);
}

QJsonObject DownloadEntry::toJson() const
{
    QJsonObject o;
    o.insert(QStringLiteral("id"), id);
    o.insert(QStringLiteral("path"), path);
    o.insert(QStringLiteral("codec"), codec);
    o.insert(QStringLiteral("bytes"), QJsonValue(static_cast<double>(bytes)));
    o.insert(QStringLiteral("durationSec"), durationSec);
    o.insert(QStringLiteral("completedAt"), completedAt);
    o.insert(QStringLiteral("track"), track.toJson());
    return o;
}

std::optional<DownloadEntry> DownloadEntry::fromJson(const QJsonObject &o)
{
    DownloadEntry entry;
    entry.id = o.value(QStringLiteral("id")).toString();
    entry.path = o.value(QStringLiteral("path")).toString();
    if (entry.id.isEmpty() || entry.path.isEmpty())
        return std::nullopt;
    entry.codec = o.value(QStringLiteral("codec")).toString();
    entry.bytes = static_cast<qint64>(o.value(QStringLiteral("bytes")).toDouble());
    entry.durationSec = o.value(QStringLiteral("durationSec")).toDouble();
    entry.completedAt = o.value(QStringLiteral("completedAt")).toString();
    const QJsonValue trackValue = o.value(QStringLiteral("track"));
    if (trackValue.isObject())
        entry.track = Track::fromJson(trackValue.toObject());
    return entry;
}

bool DownloadIndex::load(const QString &filePath)
{
    _filePath = filePath;
    _entries.clear();
    if (filePath.isEmpty())
        return false;
    QFile file(filePath);
    if (!file.open(QIODevice::ReadOnly))
        return false;
    QJsonParseError parseError;
    const QJsonDocument doc = QJsonDocument::fromJson(file.readAll(), &parseError);
    if (parseError.error != QJsonParseError::NoError || !doc.isObject())
        return false;
    const QJsonObject root = doc.object();
    const QJsonValue version = root.value(QStringLiteral("version"));
    if (!version.isUndefined() && version.toInt(-1) != 1)
        return false;
    const QJsonArray items = root.value(QStringLiteral("items")).toArray();
    for (const QJsonValue &value : items) {
        if (!value.isObject())
            continue;
        if (auto entry = DownloadEntry::fromJson(value.toObject()))
            _entries.insert(entry->id, *entry);
    }
    return true;
}

bool DownloadIndex::save() const
{
    if (_filePath.isEmpty())
        return false;
    const QString parent = QFileInfo(_filePath).absolutePath();
    if (!parent.isEmpty())
        QDir().mkpath(parent);
    QJsonArray items;
    for (auto it = _entries.begin(); it != _entries.end(); ++it)
        items.append(it.value().toJson());
    QJsonObject root;
    root.insert(QStringLiteral("version"), 1);
    root.insert(QStringLiteral("items"), items);
    const QByteArray data = QJsonDocument(root).toJson(QJsonDocument::Indented);
    QSaveFile file(_filePath);
    if (!file.open(QIODevice::WriteOnly))
        return false;
    if (file.write(data) != data.size()) {
        file.cancelWriting();
        return false;
    }
    return file.commit();
}

void DownloadIndex::put(const DownloadEntry &entry)
{
    if (!entry.id.isEmpty())
        _entries.insert(entry.id, entry);
}

void DownloadIndex::remove(const QString &id)
{
    _entries.remove(id);
}

std::optional<DownloadEntry> DownloadIndex::find(const QString &id) const
{
    const auto it = _entries.find(id);
    if (it == _entries.end())
        return std::nullopt;
    return it.value();
}

bool DownloadIndex::contains(const QString &id) const
{
    return _entries.contains(id);
}

QList<DownloadEntry> DownloadIndex::items() const
{
    QList<DownloadEntry> result;
    for (auto it = _entries.begin(); it != _entries.end(); ++it)
        result.append(it.value());
    return result;
}

DownloadManager::DownloadManager(QString stateDir, DownloadResolver resolver, QObject *parent)
    : QObject(parent)
    , _stateDir(std::move(stateDir))
    , _resolver(std::move(resolver))
{
    if (_stateDir.isEmpty()) {
        _indexFilePath = QStringLiteral("downloads.json");
        _downloadDir = QStringLiteral("downloads");
    } else {
        QDir().mkpath(_stateDir);
        _indexFilePath = QDir(_stateDir).filePath(QStringLiteral("downloads.json"));
        _downloadDir = QDir(_stateDir).filePath(QStringLiteral("downloads"));
    }
    _index.load(_indexFilePath);
    _workers.setMaxThreadCount(_concurrency);
    _changeTimer.setParent(this);
    _changeTimer.setInterval(kChangeCoalesceMs);
    _changeTimer.setSingleShot(true);
    connect(&_changeTimer, &QTimer::timeout, this, [this] { flushChanged(); });
}

DownloadManager::~DownloadManager()
{
    if (_lifetime)
        _lifetime->alive.store(false, std::memory_order_relaxed);
    _changeTimer.stop();
    for (auto it = _jobs.begin(); it != _jobs.end(); ++it) {
        if (it.value().retryTimer)
            it.value().retryTimer->stop();
        if (it.value().cancel)
            it.value().cancel->store(true, std::memory_order_relaxed);
    }
    _workers.waitForDone();
    for (auto it = _jobs.begin(); it != _jobs.end(); ++it) {
        const DownloadJob &job = it.value();
        if (!job.partPath.isEmpty())
            QFile::remove(job.partPath);
        else if (!job.finalPath.isEmpty())
            QFile::remove(job.finalPath + QLatin1String(".part"));
    }
}

void DownloadManager::setDownloadDir(QString dir)
{
    _downloadDir = dir.isEmpty() ? QString() : QDir::cleanPath(dir);
}

QString DownloadManager::downloadDir() const
{
    return _downloadDir;
}

void DownloadManager::setQuality(std::optional<innertube::QualityPolicy> q)
{
    _quality = q;
}

void DownloadManager::setConcurrency(int n)
{
    _concurrency = qBound(1, n, 4);
    _workers.setMaxThreadCount(_concurrency);
    pump();
}

DownloadManager::EnqueueResult DownloadManager::enqueue(const QList<Track> &tracks)
{
    EnqueueResult result;
    for (const Track &track : tracks) {
        QString reason;
        if (!track.isValid())
            reason = QStringLiteral("invalid-track");
        else if (isDownloaded(track.id) || hasActiveJob(track.id))
            reason = QStringLiteral("already-downloaded");
        else if (_jobs.size() >= kMaxTotalJobs)
            reason = QStringLiteral("queue-full");

        if (!reason.isEmpty()) {
            QJsonObject skipped;
            skipped.insert(QStringLiteral("id"), track.id);
            skipped.insert(QStringLiteral("reason"), reason);
            result.skipped.append(skipped);
            continue;
        }

        DownloadJob job;
        if (countState(DownloadJob::State::Queued) == 0
            && countState(DownloadJob::State::Resolving) + countState(DownloadJob::State::Transferring)
                   + countState(DownloadJob::State::Finalizing) == 0)
            _batchStartId = _nextJobId; // idle: this enqueue starts a new batch
        job.id = _nextJobId;
        _nextJobId += 1;
        if (_nextJobId == 0)
            _nextJobId = 1;
        job.track = track;
        job.state = DownloadJob::State::Queued;
        const quint64 id = job.id;
        _jobs.insert(id, job);
        _byTrack.insert(track.id, id);
        _queue.push_back(id);
        notifyJob(_jobs.value(id));
        result.queued += 1;
    }
    pump();
    return result;
}

void DownloadManager::cancel(const QString &trackId)
{
    QList<quint64> ids;
    for (auto it = _jobs.begin(); it != _jobs.end(); ++it) {
        const DownloadJob &job = it.value();
        if (!trackId.isEmpty() && job.track.id != trackId)
            continue;
        if (job.state == DownloadJob::State::Queued || isActiveState(job.state))
            ids.append(it.key());
    }
    for (const quint64 id : ids)
        cancelJob(id);
    pump();
}

bool DownloadManager::cancelJob(quint64 id)
{
    auto it = _jobs.find(id);
    if (it == _jobs.end())
        return false;
    DownloadJob &job = it.value();
    if (job.state == DownloadJob::State::Done || job.state == DownloadJob::State::Failed
        || job.state == DownloadJob::State::Cancelled)
        return false;
    if (job.cancel)
        job.cancel->store(true, std::memory_order_relaxed);
    const QString trackId = job.track.id;
    const double progress = job.progress;

    if (job.state == DownloadJob::State::Transferring || job.state == DownloadJob::State::Finalizing) {
        // Keep the job until the worker posts its completion, so the
        // .part file is removed by onTransferDone. It no longer holds a
        // queue slot and no longer blocks a fresh enqueue of this track.
        job.state = DownloadJob::State::Cancelled;
        const auto byTrack = _byTrack.find(trackId);
        if (byTrack != _byTrack.end() && byTrack.value() == id)
            _byTrack.erase(byTrack);
        notifyChanged(trackId, stateName(job.state), progress);
        return true;
    }

    job.state = DownloadJob::State::Cancelled;
    notifyChanged(trackId, stateName(job.state), progress);
    eraseJob(id);
    return true;
}

bool DownloadManager::remove(const QString &trackId, bool deleteFile)
{
    bool found = false;
    bool notified = false;

    if (auto entry = _index.find(trackId)) {
        found = true;
        _index.remove(trackId);
        if (deleteFile && pathInsideDir(_downloadDir, entry->path)) {
            QFile::remove(entry->path);
            // The lyrics sidecars belong to the file (lyricsSidecarBase in
            // lyrics_manager.h): "<base>.lrc|.txt" and the legacy
            // "<file>.lrc|.txt". Same directory, so still inside the root.
            const QFileInfo audio(entry->path);
            const QString base = audio.dir().filePath(audio.completeBaseName());
            for (const QString &sidecar : {base + QStringLiteral(".lrc"), base + QStringLiteral(".txt"),
                                           entry->path + QStringLiteral(".lrc"), entry->path + QStringLiteral(".txt")})
                QFile::remove(sidecar);
        }
        _index.save();
    }

    QList<quint64> ids;
    for (auto it = _jobs.begin(); it != _jobs.end(); ++it) {
        if (it.value().track.id == trackId)
            ids.append(it.key());
    }
    for (const quint64 id : ids) {
        auto it = _jobs.find(id);
        if (it == _jobs.end())
            continue;
        found = true;
        const DownloadJob::State jobState = it.value().state;
        if (jobState == DownloadJob::State::Queued || isActiveState(jobState)) {
            notified = cancelJob(id);
            // A transferring job is retained until its completion posts;
            // queued/resolving jobs are already erased by cancelJob.
        } else if (jobState == DownloadJob::State::Cancelled) {
            // Retained only so the worker completion can remove .part.
            if (it.value().cancel)
                it.value().cancel->store(true, std::memory_order_relaxed);
            notified = true;
        } else {
            notifyJob(it.value());
            notified = true;
            eraseJob(id);
        }
    }
    if (found && !notified)
        notifyChanged(trackId, QStringLiteral("done"), 1.0);
    if (found)
        pump();
    return found;
}

QJsonObject DownloadManager::state(int offset, int limit) const
{
    QList<quint64> ids = _jobs.keys();
    std::sort(ids.begin(), ids.end());

    QJsonArray active;
    QJsonArray queued;
    QJsonArray failed;
    QList<QJsonObject> doneJobs;
    for (const quint64 id : ids) {
        const DownloadJob &job = _jobs.value(id);
        switch (job.state) {
        case DownloadJob::State::Queued:
            queued.append(jobToJson(job));
            break;
        case DownloadJob::State::Resolving:
        case DownloadJob::State::Transferring:
        case DownloadJob::State::Finalizing:
            active.append(jobToJson(job));
            break;
        case DownloadJob::State::Done:
            doneJobs.append(jobToJson(job));
            break;
        case DownloadJob::State::Failed:
            failed.append(jobToJson(job));
            break;
        case DownloadJob::State::Cancelled:
            break;
        }
    }

    const int start = qBound(0, offset, doneJobs.size());
    const int count = qBound(0, limit, doneJobs.size() - start);
    QJsonArray doneWindow;
    for (int i = start; i < start + count; ++i)
        doneWindow.append(doneJobs.at(i));

    QJsonObject counts;
    counts.insert(QStringLiteral("queued"), countState(DownloadJob::State::Queued));
    counts.insert(QStringLiteral("active"), active.size());
    counts.insert(QStringLiteral("done"), doneJobs.size());
    counts.insert(QStringLiteral("failed"), failed.size());
    QJsonObject done;
    done.insert(QStringLiteral("total"), doneJobs.size());
    done.insert(QStringLiteral("items"), doneWindow);

    // Overall progress of the current batch (an album or playlist
    // download): finished + failed + the partial progress of active jobs,
    // over every non-cancelled job since the batch started.
    int batchTotal = 0, batchFinished = 0, batchFailed = 0;
    double batchUnits = 0;
    for (const DownloadJob &job : _jobs) {
        if (job.id < _batchStartId || job.state == DownloadJob::State::Cancelled)
            continue;
        ++batchTotal;
        if (job.state == DownloadJob::State::Done) {
            ++batchFinished;
            batchUnits += 1;
        } else if (job.state == DownloadJob::State::Failed) {
            ++batchFailed;
            batchUnits += 1;
        } else {
            batchUnits += qBound(0.0, job.progress, 1.0);
        }
    }
    const bool batchRunning = batchFinished + batchFailed < batchTotal;

    QJsonObject result;
    result.insert(QStringLiteral("collections"), collectionsJson());
    result.insert(QStringLiteral("batch"), QJsonObject{{QStringLiteral("total"), batchTotal},
                                                       {QStringLiteral("finished"), batchFinished},
                                                       {QStringLiteral("failed"), batchFailed},
                                                       {QStringLiteral("running"), batchRunning},
                                                       {QStringLiteral("progress"),
                                                        batchTotal > 0 ? batchUnits / batchTotal : 0.0}});
    result.insert(QStringLiteral("counts"), counts);
    result.insert(QStringLiteral("active"), active);
    result.insert(QStringLiteral("queued"), queued);
    result.insert(QStringLiteral("failed"), failed);
    result.insert(QStringLiteral("done"), done);
    return result;
}

void DownloadManager::beginCollection(const QString &key)
{
    if (key.isEmpty())
        return;
    CollectionProgress &c = _collections[key];
    c.preparing = true;
    c.order = ++_collectionOrder;
    // Bounded: drop the oldest collections that are no longer active.
    while (_collections.size() > 64) {
        QString oldest;
        quint64 best = ~0ULL;
        for (auto it = _collections.cbegin(); it != _collections.cend(); ++it) {
            if (it.key() != key && it.value().order < best) {
                best = it.value().order;
                oldest = it.key();
            }
        }
        if (oldest.isEmpty())
            break;
        _collections.remove(oldest);
    }
    emit downloadsChanged({});
}

void DownloadManager::setCollectionTracks(const QString &key, const QList<Track> &tracks)
{
    if (key.isEmpty())
        return;
    CollectionProgress &c = _collections[key];
    c.preparing = false;
    c.trackIds.clear();
    QSet<QString> seen;
    for (const Track &t : tracks) {
        if (t.isValid() && !seen.contains(t.id)) {
            seen.insert(t.id);
            c.trackIds.append(t.id);
        }
    }
    emit downloadsChanged({});
}

void DownloadManager::endCollection(const QString &key)
{
    if (_collections.remove(key) > 0)
        emit downloadsChanged({});
}

QJsonObject DownloadManager::collectionsJson() const
{
    QJsonObject out;
    for (auto it = _collections.cbegin(); it != _collections.cend(); ++it) {
        const CollectionProgress &c = it.value();
        int finished = 0, failed = 0, active = 0;
        double units = 0;
        for (const QString &id : c.trackIds) {
            if (isDownloaded(id)) {
                ++finished;
                units += 1;
                continue;
            }
            const auto job = _byTrack.constFind(id);
            const auto j = job == _byTrack.cend() ? _jobs.cend() : _jobs.constFind(job.value());
            if (j == _jobs.cend())
                continue; // skipped (e.g. invalid) or cancelled: neither done nor running
            switch (j.value().state) {
            case DownloadJob::State::Failed:
                ++failed;
                units += 1;
                break;
            case DownloadJob::State::Done:
                ++finished;
                units += 1;
                break;
            case DownloadJob::State::Cancelled:
                break;
            default:
                ++active;
                units += qBound(0.0, j.value().progress, 1.0);
                break;
            }
        }
        const int total = int(c.trackIds.size());
        out.insert(it.key(), QJsonObject{{QStringLiteral("total"), total},
                                         {QStringLiteral("finished"), finished},
                                         {QStringLiteral("failed"), failed},
                                         {QStringLiteral("preparing"), c.preparing},
                                         {QStringLiteral("running"), c.preparing || active > 0},
                                         {QStringLiteral("progress"), total > 0 ? units / total : 0.0}});
    }
    return out;
}

int DownloadManager::retryFailed(const QString &trackId)
{
    QList<Track> tracks;
    QList<quint64> ids;
    for (auto it = _jobs.cbegin(); it != _jobs.cend(); ++it) {
        if (it.value().state == DownloadJob::State::Failed
            && (trackId.isEmpty() || it.value().track.id == trackId)) {
            tracks.append(it.value().track);
            ids.append(it.key());
        }
    }
    for (const quint64 id : std::as_const(ids))
        eraseJob(id);
    return tracks.isEmpty() ? 0 : enqueue(tracks).queued;
}

int DownloadManager::clearFinished(bool includeFailed)
{
    QList<quint64> ids;
    for (auto it = _jobs.cbegin(); it != _jobs.cend(); ++it) {
        const auto state = it.value().state;
        if (state == DownloadJob::State::Done || state == DownloadJob::State::Cancelled
            || (includeFailed && state == DownloadJob::State::Failed))
            ids.append(it.key());
    }
    for (const quint64 id : std::as_const(ids))
        eraseJob(id);
    if (!ids.isEmpty())
        emit downloadsChanged({});
    return int(ids.size());
}

bool DownloadManager::isDownloaded(const QString &trackId) const
{
    return prunedEntry(trackId).has_value();
}

std::optional<QString> DownloadManager::localFilePath(const QString &trackId) const
{
    const auto entry = prunedEntry(trackId);
    if (!entry)
        return std::nullopt;
    if (!pathInsideDir(_downloadDir, entry->path))
        return std::nullopt;
    return entry->path;
}

std::optional<SourceDesc> DownloadManager::localSource(const QString &trackId) const
{
    const auto path = localFilePath(trackId);
    if (!path)
        return std::nullopt;
    const auto entry = _index.find(trackId);
    if (!entry)
        return std::nullopt;
    SourceDesc source;
    source.url = QUrl::fromLocalFile(*path).toString();
    source.trustedLocal = true;
    source.seekable = true;
    source.durationSec = entry->durationSec > 0 ? entry->durationSec : entry->track.durationSec;
    source.codec = entry->codec;
    return source;
}

std::optional<DownloadEntry> DownloadManager::prunedEntry(const QString &trackId) const
{
    const auto entry = _index.find(trackId);
    if (!entry)
        return std::nullopt;
    if (!QFileInfo(entry->path).isFile()) {
        _index.remove(trackId); // lazy pruning; persisted on the next save
        return std::nullopt;
    }
    return entry;
}

bool DownloadManager::hasActiveJob(const QString &trackId) const
{
    for (auto it = _jobs.begin(); it != _jobs.end(); ++it) {
        const DownloadJob &job = it.value();
        if (job.track.id == trackId
            && (job.state == DownloadJob::State::Queued || isActiveState(job.state)))
            return true;
    }
    return false;
}

int DownloadManager::activeCount() const
{
    int count = 0;
    for (auto it = _jobs.begin(); it != _jobs.end(); ++it) {
        if (isActiveState(it.value().state))
            count += 1;
    }
    return count;
}

int DownloadManager::countState(DownloadJob::State wanted) const
{
    int count = 0;
    for (auto it = _jobs.begin(); it != _jobs.end(); ++it) {
        if (it.value().state == wanted)
            count += 1;
    }
    return count;
}

bool DownloadManager::pathCollides(const QString &candidate, const QString &trackId) const
{
    for (const DownloadEntry &entry : _index.items()) {
        if (entry.path == candidate && entry.id != trackId)
            return true;
    }
    for (auto it = _jobs.begin(); it != _jobs.end(); ++it) {
        const DownloadJob &job = it.value();
        if (job.state != DownloadJob::State::Cancelled && !job.finalPath.isEmpty()
            && job.finalPath == candidate && job.track.id != trackId)
            return true;
    }
    if (QFileInfo::exists(candidate)) {
        if (const auto own = _index.find(trackId); own && own->path == candidate)
            return false;
        return true;
    }
    return false;
}

QString DownloadManager::collisionPathFor(const Track &track, const QString &extension) const
{
    const QString artist = sanitizePathComponent(track.artist, QStringLiteral("Unknown Artist"));
    const QString album = sanitizePathComponent(track.album, QStringLiteral("Singles"));
    const QString title = sanitizePathComponent(track.title, QStringLiteral("Unknown Title"));
    const QString mediaId = sanitizePathComponent(track.id, QStringLiteral("unknown"));
    QString fileName = title + QStringLiteral(" [") + mediaId + QLatin1Char(']');
    const QString ext = normalizedExtension(extension);
    if (!ext.isEmpty())
        fileName += QLatin1Char('.') + ext;
    return joinPath(_downloadDir, artist, album, fileName);
}

void DownloadManager::pump()
{
    while (!_queue.empty() && activeCount() < _concurrency) {
        const quint64 id = _queue.front();
        _queue.pop_front();
        const auto it = _jobs.find(id);
        if (it == _jobs.end() || it.value().state != DownloadJob::State::Queued)
            continue;
        startResolve(id); // a missing resolver fails the job here and frees the slot
    }
}

void DownloadManager::startResolve(quint64 id)
{
    auto it = _jobs.find(id);
    if (it == _jobs.end())
        return;
    if (it.value().state != DownloadJob::State::Queued && it.value().state != DownloadJob::State::Resolving)
        return;
    const Track track = it.value().track;
    it.value().state = DownloadJob::State::Resolving;
    it.value().resolveToken = 0;
    it.value().error = ProviderError{};
    notifyJob(it.value());

    // Metadata first (cover + lyrics, time-bounded by the fetcher), then the
    // media resolution: the URL is fresher, and the file is written once,
    // complete. Retries reuse what was gathered.
    if (_metadataFetch && !it.value().metadataFetched) {
        it.value().metadataFetched = true;
        const std::weak_ptr<Lifetime> weak = _lifetime;
        _metadataFetch(track, [this, id, weak](DownloadMetadata metadata) {
            const auto alive = weak.lock();
            if (!alive || !alive->alive.load(std::memory_order_relaxed))
                return;
            const auto job = _jobs.find(id);
            if (job == _jobs.end() || job.value().state != DownloadJob::State::Resolving)
                return; // cancelled while gathering
            job.value().metadata = std::move(metadata);
            startResolve(id);
        });
        return;
    }

    if (!_resolver) {
        failJob(id,
                ProviderError::make(QStringLiteral("resolve-failed"),
                                    QStringLiteral("No download resolver is available."),
                                    QStringLiteral("track"), false),
                false);
        return;
    }

    const std::weak_ptr<Lifetime> weak = _lifetime;
    ResolveDone done = [this, id, weak](std::optional<SourceDesc> source, ProviderError error) mutable {
        const auto alive = weak.lock();
        if (!alive || !alive->alive.load(std::memory_order_relaxed))
            return;
        QMetaObject::invokeMethod(
            this,
            [this, id, weak, source = std::move(source), error = std::move(error)]() mutable {
                const auto postedAlive = weak.lock();
                if (!postedAlive || !postedAlive->alive.load(std::memory_order_relaxed))
                    return;
                onResolveDone(id, std::move(source), std::move(error));
            },
            Qt::QueuedConnection);
    };

    quint64 token = 0;
    try {
        token = _resolver(track, _quality, std::move(done));
    } catch (...) {
        failJob(id,
                ProviderError::make(QStringLiteral("resolve-failed"),
                                    QStringLiteral("The resolver failed without a typed reason."),
                                    QStringLiteral("track"), false),
                false);
        return;
    }
    // The resolver may have completed synchronously (queued above) or the
    // job may have been cancelled reentrantly. There is no cancel hook in
    // the resolver shape, so a token for a gone job is simply dropped and
    // the late completion is fenced by job id and state.
    const auto recheck = _jobs.find(id);
    if (recheck != _jobs.end() && recheck.value().state == DownloadJob::State::Resolving)
        recheck.value().resolveToken = token;
}

void DownloadManager::onResolveDone(quint64 id, std::optional<SourceDesc> source, ProviderError error)
{
    const auto it = _jobs.find(id);
    if (it == _jobs.end() || it.value().state != DownloadJob::State::Resolving)
        return; // fenced: gone, cancelled, or superseded
    if (it.value().cancel && it.value().cancel->load(std::memory_order_relaxed)) {
        notifyChanged(it.value().track.id, QStringLiteral("cancelled"), it.value().progress);
        eraseJob(id);
        pump();
        return;
    }
    if (!error.isEmpty() || !source) {
        ProviderError failure = !error.isEmpty()
            ? std::move(error)
            : ProviderError::make(QStringLiteral("resolve-failed"),
                                  QStringLiteral("The resolver returned no media source."),
                                  QStringLiteral("track"), false);
        failJob(id, std::move(failure), true);
        return;
    }

    const SourceDesc media = *source;
    const Track track = it.value().track;
    const RemuxContainer container = containerForCodec(media.codec);
    const QString extension = container.extension ? QString::fromLatin1(container.extension) : QString();
    QString finalPath = downloadPath(_downloadDir, track, extension);
    if (pathCollides(finalPath, track.id))
        finalPath = collisionPathFor(track, extension);

    if (_downloadDir.isEmpty()) {
        failJob(id,
                ProviderError::make(QStringLiteral("remux-failed"),
                                    QStringLiteral("No download directory is set."),
                                    QStringLiteral("request"), false),
                true);
        return;
    }
    QDir().mkpath(_downloadDir);
    if (!QFileInfo(_downloadDir).isDir() || !pathInsideDir(_downloadDir, finalPath)) {
        failJob(id,
                ProviderError::make(QStringLiteral("remux-failed"),
                                    QStringLiteral("The download path is outside the download directory."),
                                    QStringLiteral("request"), false),
                true);
        return;
    }
    QDir().mkpath(QFileInfo(finalPath).absolutePath());
    if (!pathInsideDir(_downloadDir, finalPath)) {
        failJob(id,
                ProviderError::make(QStringLiteral("remux-failed"),
                                    QStringLiteral("The download path is outside the download directory."),
                                    QStringLiteral("request"), false),
                true);
        return;
    }

    const auto current = _jobs.find(id);
    if (current == _jobs.end() || current.value().state != DownloadJob::State::Resolving)
        return;
    const QString partPath = finalPath + QLatin1String(".part");
    const auto cancel = current.value().cancel;
    current.value().finalPath = finalPath;
    current.value().partPath = partPath;
    current.value().codec = media.codec;
    current.value().progress = 0;
    current.value().state = DownloadJob::State::Transferring;
    notifyJob(current.value());

    RemuxTags tags;
    tags.title = track.title;
    tags.artist = track.artist;
    tags.album = track.album;
    // Album artist: the primary credit when known (a feat. track's album
    // belongs to its first artist), else the display artist.
    tags.albumArtist = track.artists.isEmpty()
        ? track.artist
        : track.artists.first().toObject().value(QStringLiteral("name")).toString();
    if (track.year > 0)
        tags.date = QString::number(track.year);
    if (track.trackNumber > 0)
        tags.trackNumber = QString::number(track.trackNumber);
    if (track.discNumber > 0)
        tags.discNumber = QString::number(track.discNumber);
    tags.lyrics = current.value().metadata.lyrics;
    tags.coverJpeg = current.value().metadata.coverJpeg;
    if (looksLikeVideoId(track.id))
        tags.comment = QStringLiteral("https://music.youtube.com/watch?v=") + track.id;
    const double expectedDuration = media.durationSec > 0 ? media.durationSec : track.durationSec;

    const std::weak_ptr<Lifetime> weak = _lifetime;
    _workers.start(
        [this, id, weak, media, partPath, container, tags, expectedDuration, cancel] {
            auto progress = [this, id, weak](double p) {
                const auto alive = weak.lock();
                if (!alive || !alive->alive.load(std::memory_order_relaxed))
                    return;
                QMetaObject::invokeMethod(
                    this,
                    [this, id, weak, p] {
                        const auto postedAlive = weak.lock();
                        if (!postedAlive || !postedAlive->alive.load(std::memory_order_relaxed))
                            return;
                        onProgress(id, p);
                    },
                    Qt::QueuedConnection);
            };
            const RemuxResult result = remuxToFile(media, partPath, container, tags, expectedDuration, *cancel, progress);
            const auto alive = weak.lock();
            if (!alive || !alive->alive.load(std::memory_order_relaxed))
                return;
            QMetaObject::invokeMethod(
                this,
                [this, id, weak, result] {
                    const auto postedAlive = weak.lock();
                    if (!postedAlive || !postedAlive->alive.load(std::memory_order_relaxed))
                        return;
                    onTransferDone(id, result);
                },
                Qt::QueuedConnection);
        });
}

void DownloadManager::onProgress(quint64 id, double progress)
{
    const auto it = _jobs.find(id);
    if (it == _jobs.end() || it.value().state != DownloadJob::State::Transferring)
        return;
    const double value = qBound(0.0, progress, 1.0);
    if (value <= it.value().progress)
        return;
    it.value().progress = value;
    notifyJob(it.value());
}

void DownloadManager::onTransferDone(quint64 id, const RemuxResult &result)
{
    const auto it = _jobs.find(id);
    if (it == _jobs.end())
        return;
    DownloadJob &job = it.value();
    const QString partPath = job.partPath.isEmpty() ? job.finalPath + QLatin1String(".part") : job.partPath;

    if (job.state == DownloadJob::State::Cancelled) {
        QFile::remove(partPath);
        eraseJob(id);
        pump();
        return;
    }
    if (job.state != DownloadJob::State::Transferring)
        return; // fenced: stale completion

    const bool cancelled = (job.cancel && job.cancel->load(std::memory_order_relaxed))
        || result.code == QLatin1String("download-cancelled");
    if (cancelled && !result.ok) {
        QFile::remove(partPath);
        notifyChanged(job.track.id, QStringLiteral("cancelled"), job.progress);
        eraseJob(id);
        pump();
        return;
    }

    if (!result.ok) {
        QFile::remove(partPath);
        if (result.code == QLatin1String("source-access-denied"))
            emit mediaRefused(); // synchronous: the reset lands before the retry below
        // One shared retry budget per job (attempts): transport and
        // verify failures retry immediately; a WP-20 open denial
        // (403 before the first byte, nothing transferred) retries
        // once after a delay with a fresh resolution. Whichever
        // cause spends the budget, no later cause retries again.
        const bool retryableCode = result.code == QLatin1String("transport-interrupted")
            || result.code == QLatin1String("verify-failed");
        if (retryableCode && job.attempts == 0) {
            job.attempts = 1;
            job.progress = 0;
            job.finalPath.clear();
            job.partPath.clear();
            job.state = DownloadJob::State::Resolving;
            startResolve(id);
            pump(); // no-op while resolving; frees the slot if it failed sync
            return;
        }
        const bool openDenied = result.code == QLatin1String("source-access-denied")
            && result.bytes == 0;
        if (openDenied && job.attempts == 0) {
            job.attempts = 1;
            job.progress = 0;
            job.finalPath.clear();
            job.partPath.clear();
            job.state = DownloadJob::State::Resolving;
            auto *timer = new QTimer(this);
            timer->setSingleShot(true);
            job.retryTimer = timer;
            connect(timer, &QTimer::timeout, this, [this, id, timer] {
                timer->deleteLater();
                const auto pending = _jobs.find(id);
                if (pending == _jobs.end())
                    return; // cancelled/removed while waiting
                if (pending.value().retryTimer == timer)
                    pending.value().retryTimer = nullptr;
                if (pending.value().state != DownloadJob::State::Resolving
                    || pending.value().attempts != 1)
                    return;
                if (pending.value().cancel
                    && pending.value().cancel->load(std::memory_order_relaxed))
                    return;
                startResolve(id);
            });
            timer->start(1500);
            pump(); // slot held in Resolving while the retry waits
            return;
        }
        failJob(id, remuxError(result), true);
        return;
    }

    job.state = DownloadJob::State::Finalizing;
    notifyJob(job);
    const QString finalPath = job.finalPath;
    if (finalPath.isEmpty() || !pathInsideDir(_downloadDir, finalPath)
        || !movePartIntoPlace(partPath, finalPath)) {
        QFile::remove(partPath);
        failJob(id,
                ProviderError::make(QStringLiteral("remux-failed"),
                                    QStringLiteral("Finishing the download failed."),
                                    QStringLiteral("request"), true),
                true);
        return;
    }

    const auto done = _jobs.find(id);
    if (done == _jobs.end())
        return;
    DownloadEntry entry;
    entry.id = done.value().track.id;
    entry.path = finalPath;
    entry.codec = done.value().codec;
    entry.bytes = result.bytes > 0 ? result.bytes : QFileInfo(finalPath).size();
    entry.durationSec = result.durationSec > 0 ? result.durationSec : done.value().track.durationSec;
    entry.completedAt = QDateTime::currentDateTimeUtc().toString(QStringLiteral("yyyy-MM-ddTHH:mm:ssZ"));
    entry.track = done.value().track;
    _index.put(entry);
    _index.save();
    done.value().state = DownloadJob::State::Done;
    done.value().progress = 1.0;
    done.value().error = ProviderError{};
    notifyJob(done.value());
    pump();
}

void DownloadManager::failJob(quint64 id, ProviderError error, bool pumpAfter)
{
    const auto it = _jobs.find(id);
    if (it == _jobs.end())
        return;
    if (it.value().retryTimer) {
        it.value().retryTimer->stop();
        delete it.value().retryTimer;
        it.value().retryTimer = nullptr;
    }
    it.value().state = DownloadJob::State::Failed;
    it.value().error = std::move(error);
    removeFromQueue(id);
    notifyJob(it.value());
    if (pumpAfter)
        pump();
}

bool DownloadManager::eraseJob(quint64 id)
{
    const auto it = _jobs.find(id);
    if (it == _jobs.end())
        return false;
    if (it.value().retryTimer) {
        it.value().retryTimer->stop();
        delete it.value().retryTimer;
        it.value().retryTimer = nullptr;
    }
    const QString trackId = it.value().track.id;
    _jobs.erase(it);
    removeFromQueue(id);
    const auto byTrack = _byTrack.find(trackId);
    if (byTrack != _byTrack.end() && byTrack.value() == id)
        _byTrack.erase(byTrack);
    return true;
}

void DownloadManager::removeFromQueue(quint64 id)
{
    const auto it = std::find(_queue.begin(), _queue.end(), id);
    if (it != _queue.end())
        _queue.erase(it);
}

void DownloadManager::notifyJob(const DownloadJob &job)
{
    notifyChanged(job.track.id, stateName(job.state), job.progress);
}

void DownloadManager::notifyChanged(const QString &trackId, const QString &state, double progress)
{
    if (trackId.isEmpty())
        return;
    QJsonObject entry;
    entry.insert(QStringLiteral("trackId"), trackId);
    entry.insert(QStringLiteral("state"), state);
    entry.insert(QStringLiteral("progress"), qBound(0.0, progress, 1.0));
    if (!_pendingChanged.contains(trackId))
        _pendingOrder.append(trackId);
    _pendingChanged.insert(trackId, entry);
    if (!_changeTimer.isActive())
        _changeTimer.start();
}

void DownloadManager::flushChanged()
{
    if (_pendingChanged.isEmpty()) {
        _pendingOrder.clear();
        return;
    }
    QJsonArray changed;
    for (const QString &trackId : std::as_const(_pendingOrder)) {
        const auto it = _pendingChanged.constFind(trackId);
        if (it != _pendingChanged.constEnd())
            changed.append(it.value());
    }
    _pendingChanged.clear();
    _pendingOrder.clear();
    emit downloadsChanged(changed);
}

} // namespace vb::ytmusic
