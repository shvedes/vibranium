#include "lyrics_manager.h"

#include "remux.h" // readEmbeddedLyrics

#include <vb/lyrics/lyrics.h>

#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QSaveFile>
#include <QSemaphore>

#include <cmath>
#include <memory>
#include <utility>

namespace vb::ytmusic {

QString lyricsSidecarBase(const QString &audioPath)
{
    const QFileInfo info(audioPath);
    // completeBaseName strips only the last suffix ("Vol. 2.opus" ->
    // "Vol. 2"); a name without a suffix is kept whole.
    if (info.suffix().isEmpty())
        return audioPath;
    return info.dir().filePath(info.completeBaseName());
}

namespace {

constexpr int kCacheMaxEntries = 128;
constexpr int kCacheMaxCost = 8 * 1024 * 1024; // bytes, approximated per entry
constexpr int kPoolThreads = 2;
constexpr qint64 kNegativeTtlMs = 6LL * 60 * 60 * 1000; // six hours
constexpr qint64 kMaxSidecarBytes = 4 * 1024 * 1024;

struct SaveOutcome {
    bool ok = false;
    QString error;
};

// Reads <base>.lrc, <base>.txt, then the legacy <localPath>.lrc/.txt
// (see lyricsSidecarBase), and classifies the first usable file. Runs on
// the pool; returns nullopt on any miss.
std::optional<QJsonObject> readSidecar(const QString &localPath)
{
    const QString base = lyricsSidecarBase(localPath);
    const QStringList candidates{base + QStringLiteral(".lrc"), base + QStringLiteral(".txt"),
                                 localPath + QStringLiteral(".lrc"), localPath + QStringLiteral(".txt")};
    for (const QString &path : candidates) {
        const QFileInfo info(path);
        if (!info.isFile() || info.size() > kMaxSidecarBytes)
            continue;
        QFile file(path);
        if (!file.open(QIODevice::ReadOnly))
            continue;
        const QByteArray data = file.readAll();
        if (file.error() != QFile::NoError)
            continue;
        const auto candidate = vb::lyrics::classify(QString::fromUtf8(data));
        if (candidate && !candidate->lines.isEmpty())
            return vb::lyrics::toJson(*candidate, QStringLiteral("sidecar"));
    }
    // Then lyrics embedded in the audio file itself (downloads embed them
    // by default): works offline with no separate file.
    const QString embedded = readEmbeddedLyrics(localPath);
    if (!embedded.trimmed().isEmpty()) {
        const auto candidate = vb::lyrics::classify(embedded);
        if (candidate && !candidate->lines.isEmpty())
            return vb::lyrics::toJson(*candidate, QStringLiteral("embedded"));
    }
    return std::nullopt;
}

// Points a save path at the lyric extension: keeps the desired
// extension, swaps the other lyric extension, else appends.
QString withLyricExtension(QString path, const QString &extension)
{
    const QString other = extension == QLatin1String(".lrc")
        ? QStringLiteral(".txt")
        : QStringLiteral(".lrc");
    if (path.endsWith(extension, Qt::CaseInsensitive))
        return path;
    if (path.endsWith(other, Qt::CaseInsensitive))
        return path.left(path.size() - other.size()) + extension;
    return path + extension;
}

SaveOutcome writeLyricsFile(const QString &path, const QString &content, bool force)
{
    const QByteArray bytes = content.toUtf8();
    const QFileInfo info(path);
    if (info.exists()) {
        if (!info.isFile())
            return {false, QStringLiteral("io-error")};
        if (info.size() == bytes.size()) {
            QFile existing(path);
            if (!existing.open(QIODevice::ReadOnly))
                return {false, QStringLiteral("io-error")};
            const QByteArray old = existing.readAll();
            if (existing.error() != QFile::NoError)
                return {false, QStringLiteral("io-error")};
            if (old == bytes)
                return {true, {}};
        }
        if (!force)
            return {false, QStringLiteral("exists")};
    }
    const QString parent = info.absolutePath();
    if (!parent.isEmpty() && !QFileInfo::exists(parent) && !QDir().mkpath(parent))
        return {false, QStringLiteral("io-error")};
    QSaveFile out(path);
    if (!out.open(QIODevice::WriteOnly))
        return {false, QStringLiteral("io-error")};
    if (out.write(bytes) != bytes.size()) {
        out.cancelWriting();
        return {false, QStringLiteral("io-error")};
    }
    if (!out.commit())
        return {false, QStringLiteral("io-error")};
    return {true, {}};
}

} // namespace

LyricsManager::LyricsManager(QObject *parent) : QObject(parent)
{
    _cache.setMaxCost(kCacheMaxCost);
    _pool.setMaxThreadCount(kPoolThreads);

    _worker = new LyricsWorker;
    _worker->moveToThread(&_workerThread);
    connect(&_workerThread, &QThread::finished, _worker, &QObject::deleteLater);
    connect(_worker, &LyricsWorker::finished, this,
            [this](quint64 requestId, const QJsonObject &result, bool ok) {
                onWorkerFinished(requestId, result, ok);
            },
            Qt::QueuedConnection);
    _workerThread.setObjectName(QStringLiteral("yt-lyrics"));
    _workerThread.start();
}

LyricsManager::~LyricsManager()
{
    if (_worker)
        disconnect(_worker, &LyricsWorker::finished, this, nullptr);
    // Pool tasks post back to this thread; drain them while this object
    // is still alive so no task can touch a half-destroyed manager.
    // Their queued completions are discarded with the receiver.
    _pool.waitForDone();
    _pool.clear();
    if (_workerThread.isRunning()) {
        _workerThread.quit();
        _workerThread.wait();
    }
}

void LyricsManager::setAutoEnabled(bool on)
{
    _autoEnabled = on;
    if (!on && _status == QLatin1String("loading"))
        _status = QStringLiteral("idle");
}

QString LyricsManager::derivedKey(const QString &artist, const QString &title, double durationSec)
{
    const qint64 seconds = std::llround(qMax(0.0, durationSec));
    return artist.trimmed().toLower() + QLatin1Char('|') + title.trimmed().toLower()
        + QLatin1Char('|') + QString::number(seconds);
}

QString LyricsManager::keyForTrack(const Track &track)
{
    if (!track.id.isEmpty())
        return track.id;
    return derivedKey(track.artist, track.title, track.durationSec);
}

bool LyricsManager::isNoneResult(const QJsonObject &result)
{
    return result.isEmpty() || result.value(QStringLiteral("source")).toString() == QLatin1String("none");
}

int LyricsManager::cacheCost(const QJsonObject &result)
{
    const qsizetype bytes = QJsonDocument(result).toJson(QJsonDocument::Compact).size();
    return qMax(1, int(bytes));
}

QString LyricsManager::reportedTrackId() const
{
    return !_currentTrack.id.isEmpty() ? _currentTrack.id : _currentKey;
}

LyricsManager::Callback LyricsManager::automationCallback(quint64 generation, QString key)
{
    return [this, generation, key](const QJsonObject &result, bool ok) {
        if (!_autoEnabled)
            return;
        if (generation != _generation || key != _currentKey)
            return;
        const QString trackId = reportedTrackId();
        if (!ok) {
            _status = QStringLiteral("error");
            _currentLyrics = {};
            emit lyricsChanged(trackId, _status, {});
        } else if (isNoneResult(result)) {
            _status = QStringLiteral("none");
            _currentLyrics = {};
            emit lyricsChanged(trackId, _status, {});
        } else {
            _status = QStringLiteral("ready");
            _currentLyrics = result;
            emit lyricsChanged(trackId, _status, result);
        }
    };
}

void LyricsManager::trackChanged(const Track &track)
{
    ++_generation;
    _currentTrack = track;
    _currentKey = keyForTrack(track);
    _currentAliasKey = derivedKey(track.artist, track.title, track.durationSec);
    _currentLyrics = {};
    if (!_autoEnabled) {
        _status = QStringLiteral("idle");
        return;
    }
    _status = QStringLiteral("loading");
    emit lyricsChanged(reportedTrackId(), _status, {});

    const QString key = _currentKey;
    Callback done = automationCallback(_generation, key);

    QString existing = findInflightPrimary(key);
    if (existing.isEmpty())
        existing = findInflightPrimary(_currentAliasKey);
    if (!existing.isEmpty()) {
        _inflight[existing].callbacks.append(std::move(done));
        if (existing != key)
            _inflightAlias.insert(key, existing);
        if (existing != _currentAliasKey)
            _inflightAlias.insert(_currentAliasKey, existing);
        return;
    }

    Inflight entry;
    entry.key = key;
    entry.aliasKey = _currentAliasKey;
    entry.query = LyricsQuery{track.title, track.artist, track.album, track.durationSec};
    entry.callbacks.append(std::move(done));
    _inflight.insert(key, std::move(entry));
    if (_currentAliasKey != key)
        _inflightAlias.insert(_currentAliasKey, key);

    std::optional<QString> local;
    if (_localPathFn) {
        try {
            local = _localPathFn(track.id);
        } catch (...) {
            local = std::nullopt;
        }
    }
    if (local && !local->isEmpty())
        startSidecarRead(key, *local);
    else
        proceedAfterSidecar(key);
}

QJsonObject LyricsManager::currentState() const
{
    QJsonObject state;
    state.insert(QStringLiteral("trackId"), reportedTrackId());
    state.insert(QStringLiteral("status"), _status);
    if (_status == QLatin1String("ready"))
        state.insert(QStringLiteral("lyrics"), _currentLyrics);
    return state;
}

void LyricsManager::fetchOnDemand(const LyricsQuery &q, Callback done)
{
    if (!done)
        return;
    const QString derived = derivedKey(q.artist, q.title, q.durationSec);
    const bool matchesCurrent = !_currentKey.isEmpty() && derived == _currentAliasKey;
    QStringList effective{derived};
    if (matchesCurrent && _currentKey != derived)
        effective.append(_currentKey);

    for (const QString &key : effective) {
        const QString primary = findInflightPrimary(key);
        if (!primary.isEmpty()) {
            _inflight[primary].callbacks.append(std::move(done));
            return;
        }
    }
    for (const QString &key : effective) {
        if (const auto hit = cacheLookup(key)) {
            done(*hit, true);
            return;
        }
    }
    for (const QString &key : effective) {
        if (negativeLookup(key)) {
            done(vb::lyrics::noneJson(QStringLiteral("lrclib")), true);
            return;
        }
    }

    Inflight entry;
    entry.key = derived;
    entry.aliasKey = derived;
    entry.query = q;
    entry.callbacks.append(std::move(done));
    _inflight.insert(derived, std::move(entry));

    std::optional<QString> local;
    if (matchesCurrent) {
        if (_currentKey != derived)
            _inflightAlias.insert(_currentKey, derived);
        if (_autoEnabled)
            _inflight[derived].callbacks.append(automationCallback(_generation, _currentKey));
        if (_localPathFn && !_currentTrack.id.isEmpty()) {
            try {
                local = _localPathFn(_currentTrack.id);
            } catch (...) {
                local = std::nullopt;
            }
        }
    }
    if (local && !local->isEmpty())
        startSidecarRead(derived, *local);
    else
        startWorkerFetch(derived);
}

std::optional<QString> LyricsManager::saveCurrent(bool force, QString *errorCode)
{
    const auto fail = [errorCode](const QString &code) {
        if (errorCode)
            *errorCode = code;
        return std::nullopt;
    };
    if (_status != QLatin1String("ready") || isNoneResult(_currentLyrics))
        return fail(QStringLiteral("not-ready"));

    vb::lyrics::Candidate candidate;
    const QJsonArray lines = _currentLyrics.value(QStringLiteral("lines")).toArray();
    for (const QJsonValue &value : lines) {
        if (!value.isObject())
            continue;
        const QJsonObject line = value.toObject();
        candidate.lines.append(vb::lyrics::Line{line.value(QStringLiteral("t")).toDouble(),
                                                 line.value(QStringLiteral("x")).toString()});
    }
    if (!candidate.lines.isEmpty()) {
        candidate.synced = _currentLyrics.value(QStringLiteral("synced")).toBool();
    } else {
        // Defensive fallback for a result carrying only plain text.
        const QString text = _currentLyrics.value(QStringLiteral("text")).toString();
        for (const QString &row : text.split(QLatin1Char('\n'))) {
            const QString trimmed = row.trimmed();
            if (!trimmed.isEmpty())
                candidate.lines.append(vb::lyrics::Line{0, trimmed});
        }
        candidate.synced = false;
    }
    if (candidate.lines.isEmpty())
        return fail(QStringLiteral("not-ready"));

    const QString content = candidate.synced
        ? vb::lyrics::toLrc(candidate, _currentTrack.title, _currentTrack.artist,
                            _currentTrack.album, _currentTrack.durationSec)
        : vb::lyrics::toLrc(candidate);
    const QString extension = candidate.synced ? QStringLiteral(".lrc") : QStringLiteral(".txt");

    std::optional<QString> local;
    if (_localPathFn) {
        try {
            local = _localPathFn(_currentTrack.id);
        } catch (...) {
            local = std::nullopt;
        }
    }
    QString target;
    if (local && !local->isEmpty()) {
        target = lyricsSidecarBase(*local) + extension;
    } else if (_savePathFn) {
        QString path;
        try {
            path = _savePathFn(_currentTrack);
        } catch (...) {
            path = {};
        }
        if (path.isEmpty())
            return fail(QStringLiteral("no-path"));
        target = withLyricExtension(std::move(path), extension);
    } else {
        return fail(QStringLiteral("no-path"));
    }
    if (target.isEmpty())
        return fail(QStringLiteral("no-path"));

    SaveOutcome outcome;
    if (QThread::currentThread() == thread()) {
        // The synchronous return contract needs the result now; run the
        // write on the pool and wait for that one task to finish.
        auto outcomePtr = std::make_shared<SaveOutcome>();
        auto semaphore = std::make_shared<QSemaphore>(0);
        _pool.start([target, content, force, outcomePtr, semaphore] {
            *outcomePtr = writeLyricsFile(target, content, force);
            semaphore->release();
        });
        semaphore->acquire();
        outcome = *outcomePtr;
    } else {
        outcome = writeLyricsFile(target, content, force);
    }

    if (!outcome.ok)
        return fail(outcome.error.isEmpty() ? QStringLiteral("io-error") : outcome.error);
    if (errorCode)
        *errorCode = {};
    return target;
}

void LyricsManager::startSidecarRead(const QString &primaryKey, const QString &localPath)
{
    _pool.start([this, primaryKey, localPath] {
        std::optional<QJsonObject> result = readSidecar(localPath);
        QMetaObject::invokeMethod(
            this,
            [this, primaryKey, result] { onSidecarDone(primaryKey, result); },
            Qt::QueuedConnection);
    });
}

void LyricsManager::onSidecarDone(const QString &primaryKey, std::optional<QJsonObject> result)
{
    const auto it = _inflight.find(primaryKey);
    if (it == _inflight.end())
        return;
    if (result) {
        const QString aliasKey = it->aliasKey;
        cachePositive(primaryKey, aliasKey, *result);
        Inflight taken;
        if (takeInflight(primaryKey, &taken))
            finishInflight(std::move(taken), *result, true);
        return;
    }
    proceedAfterSidecar(primaryKey);
}

void LyricsManager::proceedAfterSidecar(const QString &primaryKey)
{
    const auto it = _inflight.find(primaryKey);
    if (it == _inflight.end())
        return;
    const QString aliasKey = it->aliasKey;

    const auto finishWith = [this, primaryKey](const QJsonObject &result) {
        Inflight taken;
        if (takeInflight(primaryKey, &taken))
            finishInflight(std::move(taken), result, true);
    };

    if (const auto hit = cacheLookup(primaryKey)) {
        finishWith(*hit);
        return;
    }
    if (aliasKey != primaryKey) {
        if (const auto hit = cacheLookup(aliasKey)) {
            finishWith(*hit);
            return;
        }
    }
    if (negativeLookup(primaryKey)
        || (aliasKey != primaryKey && negativeLookup(aliasKey))) {
        finishWith(vb::lyrics::noneJson(QStringLiteral("lrclib")));
        return;
    }
    startWorkerFetch(primaryKey);
}

void LyricsManager::startWorkerFetch(const QString &primaryKey)
{
    auto it = _inflight.find(primaryKey);
    if (it == _inflight.end() || it->workerStarted)
        return;
    it->workerStarted = true;
    const quint64 requestId = _nextRequestId++;
    it->requestId = requestId;
    _pendingByRequest.insert(requestId, primaryKey);
    const LyricsQuery query = it->query;

    LyricsWorker *worker = _worker;
    if (!worker || !_workerThread.isRunning()) {
        _pendingByRequest.remove(requestId);
        Inflight taken;
        if (takeInflight(primaryKey, &taken))
            finishInflight(std::move(taken), {}, false);
        return;
    }
    QMetaObject::invokeMethod(
        worker,
        [worker, requestId, query, proxy = _familyProxy] {
            worker->fetch(requestId, query.title, query.artist, query.album, query.durationSec, proxy);
        },
        Qt::QueuedConnection);
}

void LyricsManager::onWorkerFinished(quint64 requestId, const QJsonObject &result, bool ok)
{
    const auto pending = _pendingByRequest.find(requestId);
    if (pending == _pendingByRequest.end())
        return;
    const QString primaryKey = pending.value();
    _pendingByRequest.erase(pending);

    const auto it = _inflight.find(primaryKey);
    if (it == _inflight.end())
        return;
    const QString aliasKey = it->aliasKey;

    Inflight taken;
    if (!takeInflight(primaryKey, &taken))
        return;
    if (ok && !isNoneResult(result)) {
        cachePositive(primaryKey, aliasKey, result);
    } else if (ok) {
        cacheNegative(primaryKey, aliasKey);
        _cache.remove(primaryKey);
        if (aliasKey != primaryKey)
            _cache.remove(aliasKey);
        _cacheOrder.removeAll(primaryKey);
        _cacheOrder.removeAll(aliasKey);
    }
    // Transport failure (ok == false) is never cached as an absence.
    finishInflight(std::move(taken), result, ok);
}

bool LyricsManager::takeInflight(const QString &primaryKey, Inflight *out)
{
    const auto it = _inflight.find(primaryKey);
    if (it == _inflight.end())
        return false;
    *out = std::move(it.value());
    const QString takenKey = out->key;
    _inflight.erase(it);
    _inflightAlias.remove(takenKey);
    _inflightAlias.remove(out->aliasKey);
    QList<QString> stale;
    for (auto alias = _inflightAlias.begin(); alias != _inflightAlias.end(); ++alias) {
        if (alias.value() == takenKey)
            stale.append(alias.key());
    }
    for (const QString &key : stale)
        _inflightAlias.remove(key);
    return true;
}

void LyricsManager::finishInflight(Inflight &&inflight, const QJsonObject &result, bool ok)
{
    const QList<Callback> callbacks = std::move(inflight.callbacks);
    for (const Callback &callback : callbacks) {
        if (callback)
            callback(result, ok);
    }
}

void LyricsManager::cachePositive(const QString &primaryKey, const QString &aliasKey,
                                  const QJsonObject &result)
{
    const auto insertOne = [this, &result](const QString &key) {
        if (key.isEmpty())
            return;
        _cache.insert(key, new QJsonObject(result), cacheCost(result));
        _cacheOrder.removeAll(key);
        _cacheOrder.append(key);
        _negative.remove(key);
    };
    insertOne(primaryKey);
    if (aliasKey != primaryKey)
        insertOne(aliasKey);
    for (int i = _cacheOrder.size() - 1; i >= 0; --i) {
        if (!_cache.contains(_cacheOrder.at(i)))
            _cacheOrder.removeAt(i);
    }
    while (_cache.size() > kCacheMaxEntries && !_cacheOrder.isEmpty())
        _cache.remove(_cacheOrder.takeFirst());
}

void LyricsManager::cacheNegative(const QString &primaryKey, const QString &aliasKey)
{
    const qint64 deadline = QDateTime::currentMSecsSinceEpoch() + kNegativeTtlMs;
    if (!primaryKey.isEmpty())
        _negative.insert(primaryKey, deadline);
    if (!aliasKey.isEmpty() && aliasKey != primaryKey)
        _negative.insert(aliasKey, deadline);
    const qint64 now = QDateTime::currentMSecsSinceEpoch();
    for (auto it = _negative.begin(); it != _negative.end();) {
        if (it.value() <= now)
            it = _negative.erase(it);
        else
            ++it;
    }
}

std::optional<QJsonObject> LyricsManager::cacheLookup(const QString &key)
{
    const QJsonObject *hit = _cache.object(key);
    if (!hit)
        return std::nullopt;
    _cacheOrder.removeAll(key);
    _cacheOrder.append(key);
    return *hit;
}

bool LyricsManager::negativeLookup(const QString &key)
{
    const auto it = _negative.find(key);
    if (it == _negative.end())
        return false;
    if (it.value() > QDateTime::currentMSecsSinceEpoch())
        return true;
    _negative.erase(it);
    return false;
}

QString LyricsManager::findInflightPrimary(const QString &key) const
{
    if (key.isEmpty())
        return {};
    if (_inflight.contains(key))
        return key;
    const auto it = _inflightAlias.find(key);
    if (it != _inflightAlias.end() && _inflight.contains(it.value()))
        return it.value();
    return {};
}

} // namespace vb::ytmusic
