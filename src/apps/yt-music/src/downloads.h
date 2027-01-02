#pragma once

// Download manager: owns download jobs, the on-disk index and
// the <downloadDir>/<Artist>/<Album> layout. The service owns IPC and
// settings; this module owns download state and is its only writer.
//
// Threading: all state lives on the main thread (the QObject thread).
// Blocking remux work runs on a QThreadPool; workers only post progress
// and completion back with queued invocation. Each completion is fenced
// by job id, so a late result for a cancelled or replaced job is dropped.
// Secrets: resolved source URLs stay inside the worker closure. Jobs,
// the index and errors carry typed codes only, never URLs.

#include "domain.h"
#include "innertube_player.h"
#include "provider.h"
#include "remux.h"

#include <QHash>
#include <QJsonArray>
#include <QJsonObject>
#include <QList>
#include <QMap>
#include <QObject>
#include <QStringList>
#include <QThreadPool>
#include <QTimer>

#include <atomic>
#include <deque>
#include <functional>
#include <memory>
#include <optional>

namespace vb::ytmusic {

// One filesystem component: path separators and control characters
// become '_', surrounding space and leading dots are removed, an empty
// result becomes `fallback`, and the result is capped at 120 chars.
QString sanitizePathComponent(QString s, const QString &fallback);

// <downloadDir>/<Artist>/<Album>/<Title>.<ext> with the design doc
// fallbacks ("Unknown Artist", "Singles"). Pure layout: no collision
// handling and no filesystem access.
QString downloadPath(const QString &downloadDir, const Track &track, const QString &extension);

// True when `path` canonicalizes strictly inside `rootDir`. Existing
// segments are canonicalized as the path is walked (so symlinked
// folders are resolved and defeated, also via a following ".."); a
// missing root never contains anything.
bool pathInsideDir(const QString &rootDir, const QString &path);

struct DownloadEntry {
    QString id; // track id (video id)
    QString path; // absolute local file path
    QString codec; // provider codec name, e.g. "opus"
    qint64 bytes = 0;
    double durationSec = 0;
    QString completedAt; // ISO 8601 UTC, seconds precision
    Track track;

    QJsonObject toJson() const;
    static std::optional<DownloadEntry> fromJson(const QJsonObject &o);
};

// In-memory download index persisted as {"version":1,"items":[...]}.
// `load` remembers the file path, so `save` needs no argument. Items
// are keyed by track id and reported in id order.
class DownloadIndex {
public:
    bool load(const QString &filePath);
    bool save() const; // atomic via QSaveFile

    void put(const DownloadEntry &entry);
    void remove(const QString &id);
    std::optional<DownloadEntry> find(const QString &id) const;
    bool contains(const QString &id) const;
    QList<DownloadEntry> items() const;

private:
    QString _filePath;
    QMap<QString, DownloadEntry> _entries;
};

// The service's provider resolve, with an explicit quality preference.
// Returns a cancellation token like Provider::resolveSource, or 0 when
// `done` already ran. A nullopt quality means the provider default.
using DownloadResolver = std::function<quint64(const Track &track, std::optional<innertube::QualityPolicy> quality, ResolveDone done)>;

// Embedded metadata gathered before a download is written: the
// front cover (JPEG) and the lyrics text (LRC when synced). The service
// supplies the fetcher (artwork cache + lyrics manager, time-bounded);
// `done` is called exactly once, possibly with empty fields.
struct DownloadMetadata {
    QByteArray coverJpeg;
    QString lyrics;
};
using DownloadMetadataFetch = std::function<void(const Track &track, std::function<void(DownloadMetadata)> done)>;

struct DownloadJob {
    quint64 id = 0; // unique, never reused
    Track track;
    bool metadataFetched = false; // gathered once per job (retries reuse it)
    DownloadMetadata metadata;
    enum class State { Queued, Resolving, Transferring, Finalizing, Done, Failed, Cancelled };
    State state = State::Queued;
    double progress = 0; // 0..1, main thread only
    std::shared_ptr<std::atomic<bool>> cancel = std::make_shared<std::atomic<bool>>(false);
    quint64 resolveToken = 0; // provider resolution token, when the resolver returned one
    // Retries used (max 1 total, shared across causes: a transport
    // retry or a open-denial retry consumes the whole budget).
    int attempts = 0;
    QTimer *retryTimer = nullptr; // pending delayed retry, if any
    ProviderError error;
    QString finalPath;
    // Internal bookkeeping for the in-flight transfer.
    QString partPath;
    QString codec;
};

class DownloadManager : public QObject {
    Q_OBJECT
public:
    DownloadManager(QString stateDir, DownloadResolver resolver, QObject *parent = nullptr);
    ~DownloadManager() override; // sets every cancel flag, drains workers, removes stray.part files

    void setDownloadDir(QString dir);
    QString downloadDir() const;
    void setQuality(std::optional<innertube::QualityPolicy> q); // nullopt = provider default
    void setConcurrency(int n); // clamped to 1..4
    void setMetadataFetch(DownloadMetadataFetch fetch) { _metadataFetch = std::move(fetch); }

    struct EnqueueResult {
        int queued = 0;
        QJsonArray skipped; // [{id, reason}] with reason already-downloaded | queue-full | invalid-track
    };
    EnqueueResult enqueue(const QList<Track> &tracks); // queue cap 5000 total jobs
    void cancel(const QString &trackId = {}); // empty = all
    bool remove(const QString &trackId, bool deleteFile);
    // Downloads tab management: re-queue failed jobs (one track, or all when
    // empty) and clear finished rows from the session list (files stay).
    int retryFailed(const QString &trackId = {});
    int clearFinished(bool includeFailed);
    // Per-collection progress, keyed by the album/playlist/artist
    // browse id that downloadCollection was called with. begin: the track
    // list is being gathered ("preparing"); setTracks: the collection's
    // songs are known (already-downloaded ones count as finished); end:
    // gathering failed. Counts are computed live from jobs + the index.
    void beginCollection(const QString &key);
    void setCollectionTracks(const QString &key, const QList<Track> &tracks);
    void endCollection(const QString &key);
    QJsonObject collectionsJson() const;
    // Every completed download (the local library joins on these).
    QList<DownloadEntry> entries() const { return _index.items(); }
    // {counts:{queued,active,done,failed}, active:[...], queued:[...],
    // failed:[...], done:{total, items:[window]}}; offset/limit page the
    // done window only.
    QJsonObject state(int offset = 0, int limit = 100) const;
    bool isDownloaded(const QString &trackId) const;
    // Index hit + file exists + inside downloadDir. Missing files are
    // dropped from the in-memory index lazily.
    std::optional<QString> localFilePath(const QString &trackId) const;
    std::optional<SourceDesc> localSource(const QString &trackId) const; // file://, trustedLocal, seekable
    int workerCount() const { return activeCount(); }

signals:
    void downloadsChanged(QJsonArray changed); // [{trackId,state,progress}], coalesced over 250 ms
    // The media server refused a download (HTTP 4xx). The service resets
    // the anonymous session before this job's delayed retry
    // resolves again, so a soured session cannot fail every download.
    void mediaRefused();

private:
    // Shared with async callbacks so a completion arriving after this
    // manager started destruction is dropped instead of dereferencing it.
    struct Lifetime {
        std::atomic<bool> alive{true};
    };

    void pump();
    void startResolve(quint64 id);
    void onResolveDone(quint64 id, std::optional<SourceDesc> source, ProviderError error);
    void onProgress(quint64 id, double progress);
    void onTransferDone(quint64 id, const RemuxResult &result);
    void failJob(quint64 id, ProviderError error, bool pumpAfter);
    bool cancelJob(quint64 id);
    bool eraseJob(quint64 id);
    void removeFromQueue(quint64 id);
    bool pathCollides(const QString &candidate, const QString &trackId) const;
    QString collisionPathFor(const Track &track, const QString &extension) const;
    bool hasActiveJob(const QString &trackId) const;
    std::optional<DownloadEntry> prunedEntry(const QString &trackId) const;
    int activeCount() const;
    int countState(DownloadJob::State state) const;
    void notifyJob(const DownloadJob &job);
    void notifyChanged(const QString &trackId, const QString &state, double progress);
    void flushChanged();

    QString _stateDir;
    QString _indexFilePath;
    QString _downloadDir;
    DownloadResolver _resolver;
    std::optional<innertube::QualityPolicy> _quality;
    int _concurrency = 2;
    mutable DownloadIndex _index; // mutable for lazy pruning from const lookups
    QHash<quint64, DownloadJob> _jobs;
    QHash<QString, quint64> _byTrack;
    std::deque<quint64> _queue;
    quint64 _nextJobId = 1;
    // First job id of the current batch: downloads queued while nothing
    // else was queued or running start a new batch (state.batch).
    quint64 _batchStartId = 1;
    DownloadMetadataFetch _metadataFetch;
    struct CollectionProgress {
        QStringList trackIds;
        bool preparing = false;
        quint64 order = 0; // for eviction of the oldest finished
    };
    QHash<QString, CollectionProgress> _collections;
    quint64 _collectionOrder = 0;
    QThreadPool _workers;
    QTimer _changeTimer;
    QHash<QString, QJsonObject> _pendingChanged;
    QStringList _pendingOrder;
    std::shared_ptr<Lifetime> _lifetime = std::make_shared<Lifetime>();
};

} // namespace vb::ytmusic
