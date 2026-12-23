#pragma once

#include "library.h"
#include "mpdclient.h"

#include <QJsonObject>
#include <QNetworkAccessManager>
#include <QObject>
#include <QPointer>
#include <QThreadPool>
#include <QTimer>
#include <vb/ipc/reply.h>
#include <vb/lyrics/lyrics.h>

#include <atomic>
#include <chrono>
#include <functional>
#include <optional>

namespace vb::mpd {

// The MPD player service: JSON-lines IPC dispatch over the four-lane MPD
// client (Control/Query/Idle/Artwork aggregation in Client).
//
// Responsibilities:
// - single-flight, subsystem-aware snapshot coordination with fragment
// revisions (complete snapshot publication, no polling);
// - command routing to lanes per the architecture document;
// - artwork: URI resolution, chunked binary fetch (explicit transfer
// state, no ownership cycles), atomic cache publication, worker-side
// thumbnails, bounded negative/album-resolver caches;
// - lyrics: sole acquisition owner — embedded candidates gathered off
// the event thread, LRCLIB with bounded streaming reads, in-flight
// deduplication and a bounded positive/negative cache;
// - two bounded worker pools (interactive/background); protocol and
// authoritative state stay on this (event) thread.
class Service : public QObject {
public:
    explicit Service(QObject *parent = nullptr);
    ~Service() override;

    void setResponder(std::function<void(QJsonValue id, vb::ipc::Reply reply)> responder)
    {
        _responder = std::move(responder);
    }
    using QueueLibraryResponder = std::function<void(QJsonValue id, QueueLibraryReply reply)>;
    void setQueueLibraryResponder(QueueLibraryResponder responder)
    {
        _qlResponder = std::move(responder);
    }
    void setEventSink(std::function<void(const QJsonObject &)> sink) { _eventSink = std::move(sink); }
    void setLibraryEventSink(std::function<void(const MpdLibraryStatus &)> sink)
    {
        _libraryEventSink = std::move(sink);
    }
    void setDrained(std::function<void()> drained) { _drained = std::move(drained); }

    vb::ipc::Reply handle(const QJsonObject &request);
    QueueLibraryReply handleQueueLibrary(const QueueLibraryRequest &request, const QJsonValue &id);
    void requestEof();
    bool shutdownRequested() const { return _shutdown; }
    int laneCount() const;
    int workerCount() const;

    // Test seam: artwork cache and parsed mpd.conf directory live here.
    void setCacheDir(const QString &path) { _cacheDirOverride = path; }
    // Test seam: live artwork transfer states (ownership regression).
    int debugLiveArtStates();
    // Test seam: shrink cache budgets + maintenance trigger for tests.
    void debugSetCacheBudgets(qint64 maxBytes, int maxFiles, int triggerFiles);

private:
    // Queue and library commands with more than a few steps (queue_library.cpp).
    using QueueLibraryDone = std::function<void(const QueueLibraryReply &)>;
    QueueLibraryReply recentTracks(const QueueLibraryRequest &request, const QueueLibraryDone &finish);
    QueueLibraryReply recentlyPlayed(const QueueLibraryRequest &request, const QueueLibraryDone &finish);
    void runRecord(const QString &verb, const QStringList &args, Client::Lane lane,
                   const QString &replaceKey, const QueueLibraryDone &done);
    QueueLibraryReply insertAfterId(const QueueLibraryRequest &request, const QueueLibraryDone &finish);
    QueueLibraryReply addMany(const QueueLibraryRequest &request, const QueueLibraryDone &finish);
    QueueLibraryReply searchAdd(const QueueLibraryRequest &request, const QueueLibraryDone &finish);
    QueueLibraryReply librarySearch(const QueueLibraryRequest &request, const QueueLibraryDone &finish);
    QueueLibraryReply libraryAlbums(const QueueLibraryRequest &request, const QueueLibraryDone &finish);
    QueueLibraryReply libraryNames(const QueueLibraryRequest &request, const QueueLibraryDone &finish);
    QueueLibraryReply collection(const QueueLibraryRequest &request, const QueueLibraryDone &finish);
    QueueLibraryReply loadPlaylist(const QueueLibraryRequest &request, const QueueLibraryDone &finish);
    QueueLibraryReply clearAroundCurrent(const QueueLibraryDone &finish);

    using Done = std::function<void(bool ok, const QJsonObject &result,
                                     const QString &code, const QString &message)>;
    using ArtworkDone = std::function<void(bool ok, const QJsonObject &result, const Error &)>;
    using ThumbDone = std::function<void(bool ok, const QString &thumbPath, const QString &fatalReason)>;

    // Snapshot fragments (invalidation mask bits).
    enum Frag : quint32 {
        FragStatus = 1 << 0,
        FragCurrentSong = 1 << 1,
        FragNextSong = 1 << 2,
        FragQueueVer = 1 << 3,
        FragOutputs = 1 << 4,
        FragStats = 1 << 5,
        FragPlaylists = 1 << 6,
        FragPartition = 1 << 7,
    };
    static constexpr quint32 FragFull = FragStatus | FragCurrentSong | FragNextSong
        | FragQueueVer | FragOutputs | FragStats | FragPlaylists | FragPartition;
    static constexpr quint32 FragMutationBasic = FragStatus | FragCurrentSong | FragNextSong
        | FragQueueVer;

    Done doneFor(const QJsonValue &id) const;
    void emitEvent(const QJsonObject &event);
    void emitChanged(const QStringList &subsystems);
    void publishSnapshot(QJsonObject snapshot, const QStringList &subsystems);

    struct SnapshotCmd {
        QStringList argv;
        quint32 frag = 0;
        QString fragName;
    };

    // Recently played: backend-tracked play starts (MPD has no history
    // API), persisted bounded on disk, served via the recentlyPlayed IPC.
    struct PlayRecord {
        QString file;
        QString title;
        QString artist;
        QString album;
        QString albumArtist;
        double duration = 0;
        qint64 playedAtMs = 0;
    };
    void notePlayStart(const QJsonObject &snapshot);
    void ensureRecentPlaysLoaded();
    void persistRecentPlays();
    QString recentPlaysPath() const;
    QList<PlayRecord> _recentPlays;
    bool _recentPlaysLoaded = false;
    QString _lastPlayKey;
    QTimer _recentSaveTimer;

    // Library index (see library.h): built from paged Query-lane reads on
    // connect and on `database` idle, swapped in whole on commit. While
    // no index is committed every library command falls back to MPD.
    void scheduleIndexBuild(int delayMs);
    void startIndexBuild();
    void fetchIndexPage(int generation, int offset);
    void commitIndex(int generation);
    void failIndexBuild(int generation, const QString &reason);
    void emitLibraryEvent();
    MpdLibraryStatus libraryStatus() const;
    std::shared_ptr<const LibraryIndex> _index;
    std::unique_ptr<LibraryIndex> _indexStaging;
    int _indexGen = 0;
    bool _indexBuilding = false;
    QString _indexEndpoint;
    QString _indexError;
    qint64 _indexBuiltMs = 0;
    qint64 _indexBuildStartMs = 0;
    double _indexBuildMs = 0;
    int _indexRetries = 0;
    QTimer _indexTimer;
    static constexpr int kIndexPageSongs = 1000;
    static constexpr int kIndexMaxSongs = 250000;

    // Snapshot coordinator.
    void requestRefresh(quint32 mask);
    void launchRefresh(quint32 mask);
    void scheduleSnapTimer();
    void onSnapTimer();
    void finishRefresh(quint32 mask, bool ok, const QList<Response> &results,
                       const QList<SnapshotCmd> &cmds, const Error &error,
                       const QStringList &subsystems);
    void fetchMessages();

    // Generic runners: one MPD command -> Done with a transformed result.
    void runObject(const QString &verb, const QStringList &args, Done done,
                   Client::Lane lane = Client::Lane::Control, const QString &replaceKey = {});
    void runSongs(const QString &verb, const QStringList &args, Done done,
                  Client::Lane lane = Client::Lane::Control,
                  const QStringList &startKeys = {QStringLiteral("file")},
                  const QString &replaceKey = {});
    void runOk(const QString &verb, const QStringList &args, Done done,
               Client::Lane lane = Client::Lane::Control);
    void runThenRefresh(const QString &verb, const QStringList &args, Done done,
                        quint32 mask = FragMutationBasic);
    QString replaceKeyOf(const QJsonObject &request) const;

    // Artwork. Explicit transfer state: the struct is held by the chunk
    // callback chain but never holds a callback that captures it back, so
    // finishing a transfer always destroys the buffer (no cycle).
    struct ArtState {
        QByteArray buffer;
        QString mime;
        QString verb;
        bool finished = false;
        bool cancelled = false;
        std::chrono::steady_clock::time_point started = std::chrono::steady_clock::now();
    };
    using ArtBodyDone = std::function<void(bool ok, const QByteArray &data,
                                           const QString &mime, const QString &source,
                                           const Error &)>;
    struct ArtSubscriber {
        ArtworkDone done;
        int edge = 0;
        bool priority = false;
        QString requestKey; // frontend key (cancelRead routing)
    };
    struct ArtFlight {
        QString fetchKey; // endpointKey + uri identity
        QString uri;
        QList<ArtSubscriber> subs;
        std::shared_ptr<ArtState> state;
        bool resolved = false; // original path known (cache/local)
        QString path;
        QString source;
        QString mime;
        double size = 0;
        bool publishing = false;
    };
    void requestArtwork(const QString &uri, int edge, bool priority, bool fresh,
                        const QString &requestKey, ArtworkDone done);
    // Test seam: live ArtState count (ownership-cycle regression).
    void fetchViaMpd(const QString &uri, std::shared_ptr<ArtState> state, ArtBodyDone bodyDone);
    void stepArtwork(const QString &uri, std::shared_ptr<ArtState> state, ArtBodyDone bodyDone);
    void completeFlight(ArtFlight *flight, bool ok, const Error &error);
    void failFlight(ArtFlight *flight, const Error &error, bool definitiveAbsence);
    void cancelArtFlight(const QString &requestKey);
    bool tryLocalAfterFetch(ArtFlight *flight);
    void ensureThumbnail(const QString &srcPath, const QString &identityKey, int edge,
                         bool priority, ThumbDone callback);
    std::optional<QString> localArtworkPath(const QString &uri) const;

    // Artist banners (fanart.tv): distinct artwork category with its own
    // HTTP gate, identity rules and cache namespace (v2/banners/).
    struct BannerFlight {
        QString identity; // <provider>|mbid:<id> or <provider>|name:<normalized>
        QString provider; // "fanart.tv" (user key) or "theaudiodb" (public test key)
        QString artist;
        QString mbid;
        QList<ArtSubscriber> subs;
        bool cancelled = false;
        QNetworkReply *httpReply = nullptr;
        int retries429 = 0;
    };
    using BannerDone = ArtworkDone;
    void requestArtistBanner(const QString &artist, const QString &mbidHint, int edge,
                             bool priority, const QString &requestKey, BannerDone done);
    void completeBannerFlight(const std::shared_ptr<BannerFlight> &flight, bool ok,
                              const QJsonObject &result, const Error &error);
    void failBannerFlight(const std::shared_ptr<BannerFlight> &flight, const Error &error,
                          bool definitiveAbsence);
    void cancelBannerFlight(const QString &requestKey);
    void bannerStageMusicBrainz(const std::shared_ptr<BannerFlight> &flight);
    void bannerStageAudioDb(const std::shared_ptr<BannerFlight> &flight, bool byMbid);
    void bannerStageFanart(const std::shared_ptr<BannerFlight> &flight);
    void bannerStageDownload(const std::shared_ptr<BannerFlight> &flight, const QString &url);
    void acquireBannerSlot(std::function<void()> task, bool musicBrainz);
    void bannerHttpGet(const std::shared_ptr<BannerFlight> &flight, const QUrl &url,
                       const QList<QPair<QString, QString>> &headers, qint64 capBytes,
                       std::function<void(bool transportOk, int httpStatus,
                                          const QByteArray &body, int retryAfterSec)> done);
    void pumpBannerHttpQueue();
    void releaseBannerSlot();
    QString bannerCacheProbe(const QString &identity) const;
    QString bannersDirPath() const;
    QString artworkCacheProbe(const QString &identityKey) const;
    QString artworkIdentity(const QString &uri) const;
    bool artworkNegativeHit(const QString &fetchKey);
    void artworkNegativeStore(const QString &fetchKey);
    void cacheMaintenance();
    QString cacheDirPath() const;
    QString cacheDirV2() const;

    // Lyrics.
    void resolveLyrics(const QJsonObject &request, Done done);
    void lyricsSettle(const QString &key, bool ok, const QJsonObject &result,
                      const QString &code, const QString &message);
    void fetchLrcLib(const QString &title, const QString &artist, const QString &album,
                     double durationSec,
                     std::function<void(std::optional<vb::lyrics::Candidate>, bool transportOk)> callback,
                     const QString &replyKey = {});
    QString localPathFor(const QString &uri) const;
    QString configuredMusicDirectory() const;
    QList<vb::lyrics::Candidate> embeddedLocalCandidates(const QString &localPath) const;
    QList<vb::lyrics::Candidate> sidecarCandidates(const QString &localPath) const;
    std::optional<vb::lyrics::Candidate> mediaInfoCandidate(const QString &localPath) const;
    void lyricsCachePut(const QString &key, const QJsonObject &result);
    struct LyricsLocalState {
        QString key;
        int generation = 0;
        QString mode;
        QString uri;
        QString title;
        QString artist;
        QString album;
        double durationSec = 0;
        QString tagText;
        QString findText;
        bool apiTransportFailed = false;
        std::shared_ptr<std::atomic<bool>> cancel;
    };
    void onLyricsLocalDone(int generation, QList<vb::lyrics::Candidate> candidates);
    QHash<int, std::shared_ptr<LyricsLocalState>> _lyricsJobs;
    QString _lyricsCurrentKey;
    QHash<QString, QNetworkReply *> _lyricsReplies;

    // Worker pools are declared first so they destruct last (members
    // destruct in reverse declaration order); shutdownWorkers also
    // drains them explicitly before that can matter.
    QThreadPool _interactivePool;
    QThreadPool _bgPool;
    std::atomic<bool> _workersAlive{true};
    QHash<QString, std::shared_ptr<std::atomic<bool>>> _jobCancels;

    Client _client;
    QNetworkAccessManager _net;
    std::function<void(QJsonValue id, vb::ipc::Reply)> _responder;
    std::function<void(QJsonValue id, QueueLibraryReply)> _qlResponder;
    std::function<void(const QJsonObject &)> _eventSink;
    std::function<void(const MpdLibraryStatus &)> _libraryEventSink;
    std::function<void()> _drained;
    bool _shutdown = false;
    bool _eof = false;

    QString _musicDirectory; // explicit setting, expanded; "" = parse mpd.conf

    struct MpdConf {
        QString musicDirectory;
        QString bindAddress;
        QString socketPath;
        QString password;
        QString configPath;
        int port = 0;
    };
    mutable MpdConf _conf;
    mutable bool _confRead = false;
    const MpdConf &mpdConf() const;
    Config resolvedConfig(const Config &base) const;

    QString _lyricsSource = QStringLiteral("embedded-first");
    QString _artworkMode = QStringLiteral("mpd-first");
    QString _cacheDirOverride;
    QString _lyricsEndpointKey;
    bool _cacheSwept = false;

    // Snapshot coordinator state.
    QJsonObject _lastSnapshot;
    QHash<QString, int> _revs;
    QStringList _degradedFrags;
    bool _snapInFlight = false;
    quint32 _snapDirty = 0;
    quint32 _snapInFlightMask = 0;
    QStringList _pendingSubsystems;
    QTimer _snapTimer;
    QTimer _snapRetryTimer;
    quint32 _snapRetryMask = 0;
    int _snapSeq = 0;

    // Artwork state.
    struct PubRequest {
        QRunnable *job = nullptr;
        QString fetchKey;
        qint64 bytes = 0;
        bool priority = false;
    };
    void shutdownWorkers();
    bool _workersStopped = false;
    qint64 _cacheMaxBytes = 512 * 1024 * 1024;
    int _cacheMaxFiles = 20000;
    int _cacheTriggerFiles = 2000;
    int _cacheFilesSinceSweep = 0;
    void pumpPubQueue();
    QList<PubRequest> _pubWaitQueue;
    qint64 _pubInFlightBytes = 0;
    qint64 _cacheBytesSinceSweep = 0;
    QList<std::weak_ptr<ArtState>> _artStateRegistry;
    QHash<QString, ArtFlight *> _artFlights;                 // fetchKey -> flight
    QHash<QString, QString> _artRequestKeys;                 // frontend key -> fetchKey
    QHash<QString, QList<ThumbDone>> _thumbFlights;          // identity|edge -> subs
    QHash<QString, qint64> _artNegative;                     // identity -> expiry (ms)
    QHash<QString, QString> _albumResolver;                  // endpoint|album|artist -> uri
    QHash<QString, std::shared_ptr<BannerFlight>> _bannerFlights;
    QHash<QString, QString> _bannerRequestKeys;              // frontend key -> banner identity
    QHash<QString, QString> _bannerMbidByName;               // normalized name -> mbid (session)
    bool _artistBannersEnabled = false;
    QString _fanartApiKey;
    QString _fanartBaseUrl = QStringLiteral("https://webservice.fanart.tv/v3.2");
    QString _audiodbBaseUrl = QStringLiteral("https://www.theaudiodb.com/api/v1/json/123");
    QString _mbBaseUrl = QStringLiteral("https://musicbrainz.org/ws/2");
    bool _bannerHttpBusy = false;
    qint64 _bannerNextAllowedMs = 0;
    qint64 _lastMbCallMs = 0;
    QList<std::pair<std::function<void()>, bool>> _bannerHttpQueue;
    QTimer _bannerGateTimer;

    // Lyrics state.
    QHash<QString, QList<Done>> _lyricsInFlight;
    int _lyricsGen = 0;
    QHash<QString, QJsonObject> _lyricsCache;
    QList<QString> _lyricsCacheOrder;
    qint64 _lyricsCacheBytes = 0;
};

} // namespace vb::mpd
