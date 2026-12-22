#pragma once

// Current-track lyrics: automatic lookup, on-demand lookup and saving.
//
// LyricsManager is the single owner of the current-track lyric state.
// It owns its LyricsWorker on a dedicated QThread (created and moved in
// the constructor, quit and waited in the destructor) and a QThreadPool
// for sidecar reads and saves. All public methods, signals and slot
// completions run on the QObject thread; pool and worker completions
// are posted back with queued connections, and the destructor drains
// the pool and stops the worker thread before members are destroyed.
//
// Lookup order for the current track:
// 1. local sidecar (<downloaded path>.lrc, then.txt) via the injected
// local-path function, read and classified on the pool;
// 2. the positive cache (QCache, bounded by entry count and bytes);
// 3. the negative cache (a definitive "none" for six hours);
// 4. LyricsWorker (lrclib).
//
// Every completion is fenced by a generation: a track change bumps the
// generation, and a late result for an older generation never overwrites
// the current-track state (it may still populate the caches and answer
// on-demand callers). Concurrent lookups for the same track key are
// coalesced onto one sidecar read / worker request.
//
// Track key: the track id when present, else
// lower(artist) + "|" + lower(title) + "|" + round(durationSec). The
// derived form is also kept as an alias key so an id-less on-demand
// query for the current track joins the same caches and inflight entry.
//
// Statuses: idle | loading | ready | none | error. "error" is a
// transport failure (ok == false) and is never cached as an absence.
//
// Result objects keep the vb::lyrics::toJson shape
// {source, synced, lines:[{t,x}], text}; a definitive absence is
// vb::lyrics::noneJson ("source":"none"). Sidecar hits use
// source "sidecar".

#include "domain.h"
#include "lyrics_worker.h"

#include <QCache>
#include <QHash>
#include <QJsonObject>
#include <QList>
#include <QObject>
#include <QString>
#include <QThread>
#include <QThreadPool>

#include <functional>
#include <optional>

namespace vb::ytmusic {

// Downloaded file path for a track id (sidecar lookup and save target),
// or nullopt when the track is not downloaded.
using LyricsLocalPathFn = std::function<std::optional<QString>(const QString &trackId)>;
// Fallback save path for a non-downloaded track (the integration
// supplies its download-layout path with the lyric extension appended).
using LyricsSavePathFn = std::function<QString(const Track &track)>;

// Lyrics sidecar naming for a local audio file: the audio path with its
// extension replaced ("Artist/Album/Song.opus" -> "Artist/Album/Song"),
// to which ".lrc" (synced) or ".txt" (plain) is appended. This is the
// convention music players look for (MPD clients, Strawberry, Kodi,
// foobar2000). Early builds wrote "Song.opus.lrc"; readers still accept
// that legacy name, writers never produce it.
QString lyricsSidecarBase(const QString &audioPath);

class LyricsManager : public QObject {
    Q_OBJECT
public:
    explicit LyricsManager(QObject *parent = nullptr);
    ~LyricsManager() override;

    void setAutoEnabled(bool on);
    void setFamilyProxy(const QNetworkProxy &proxy) { _familyProxy = proxy; }
    bool autoEnabled() const { return _autoEnabled; }

    void setLocalPathFn(LyricsLocalPathFn fn) { _localPathFn = std::move(fn); }
    void setSavePathFn(LyricsSavePathFn fn) { _savePathFn = std::move(fn); }

    // Records the new current track and bumps the generation. With auto
    // enabled it emits loading and starts the lookup chain above; with
    // auto disabled the status stays idle and nothing is fetched (the
    // current key is still tracked).
    void trackChanged(const Track &track);

    QString currentKey() const { return _currentKey; }

    // {trackId, status, lyrics?}; lyrics is present only when ready.
    QJsonObject currentState() const;
    int workerCount() const { return int(_workerThread.isRunning()) + _pool.activeThreadCount(); }

    // On-demand lookup for an explicit query. Coalesced with any
    // inflight lookup for the same track and served from the caches
    // when possible; bypasses the auto setting. done receives the
    // result object and ok == false on transport failure.
    void fetchOnDemand(const LyricsQuery &q,
                       std::function<void(QJsonObject result, bool ok)> done);

    // Writes the current ready lyrics and returns the written path.
    // Synced lyrics become an LRC body (ti/ar/al/length tags) in a.lrc
    // file; plain lyrics become text lines in a.txt file. The target
    // is beside the downloaded file when there is one, else the save
    // path function result with the lyric extension. The write is
    // atomic (QSaveFile) and runs on the pool. An existing file with
    // different content is kept unless force is set (an identical file
    // is a success without rewriting). On failure returns nullopt and
    // sets *errorCode to one of: not-ready, exists, io-error, no-path.
    std::optional<QString> saveCurrent(bool force, QString *errorCode = nullptr);

signals:
    // lyrics is an empty object unless status is "ready", so the event
    // stays bounded. trackId is the current track id, or the derived
    // key for an id-less track.
    void lyricsChanged(QString trackId, QString status, QJsonObject lyrics);

private:
    using Callback = std::function<void(QJsonObject result, bool ok)>;

    struct Inflight {
        QString key;      // primary key in _inflight
        QString aliasKey; // derived artist|title|duration key (may equal key)
        LyricsQuery query;
        QList<Callback> callbacks;
        quint64 requestId = 0; // worker serial, 0 until the worker starts
        bool workerStarted = false;
    };

    static QString derivedKey(const QString &artist, const QString &title, double durationSec);
    static QString keyForTrack(const Track &track);
    static bool isNoneResult(const QJsonObject &result);
    static int cacheCost(const QJsonObject &result);

    QString reportedTrackId() const;
    Callback automationCallback(quint64 generation, QString key);

    // Sidecar and cache steps, then the worker. proceedAfterSidecar
    // runs on the current thread after a sidecar miss.
    void startSidecarRead(const QString &primaryKey, const QString &localPath);
    void onSidecarDone(const QString &primaryKey, std::optional<QJsonObject> result);
    void proceedAfterSidecar(const QString &primaryKey);
    void startWorkerFetch(const QString &primaryKey);
    void onWorkerFinished(quint64 requestId, const QJsonObject &result, bool ok);

    // Takes the inflight entry out of the maps (if present). Cache
    // updates are the caller's job (done before finishing, so a
    // re-entrant lookup from a callback hits the cache); finishing
    // invokes the coalesced callbacks exactly once.
    bool takeInflight(const QString &primaryKey, Inflight *out);
    void finishInflight(Inflight &&inflight, const QJsonObject &result, bool ok);
    void cachePositive(const QString &primaryKey, const QString &aliasKey,
                       const QJsonObject &result);
    void cacheNegative(const QString &primaryKey, const QString &aliasKey);
    std::optional<QJsonObject> cacheLookup(const QString &key);
    bool negativeLookup(const QString &key);

    QString findInflightPrimary(const QString &key) const;

    bool _autoEnabled = true;
    LyricsLocalPathFn _localPathFn;
    LyricsSavePathFn _savePathFn;

    QThread _workerThread;
    LyricsWorker *_worker = nullptr;
    QNetworkProxy _familyProxy;
    QThreadPool _pool;

    QCache<QString, QJsonObject> _cache;
    QList<QString> _cacheOrder; // LRU order for the entry-count bound
    QHash<QString, qint64> _negative; // key -> expiry, ms since epoch

    QHash<QString, Inflight> _inflight; // primary key -> entry
    QHash<QString, QString> _inflightAlias; // alias key -> primary key
    QHash<quint64, QString> _pendingByRequest; // worker serial -> primary key

    Track _currentTrack;
    QString _currentKey;
    QString _currentAliasKey;
    QString _status = QStringLiteral("idle");
    QJsonObject _currentLyrics;
    quint64 _generation = 0;
    quint64 _nextRequestId = 1;
};

} // namespace vb::ytmusic
