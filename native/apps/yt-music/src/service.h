#pragma once

// Application service: owns the provider, HTTP scheduler, artwork
// cache, store, playback coordinator, MPRIS, tray and both IPC
// transports (stdout JSON Lines for the shell child process, and a
// private Unix socket for reconnectable clients). The service is the
// backend authority; the frontend is a replaceable client.

#include "account.h"
#include "artwork.h"
#include "downloads.h"
#include "http.h"
#include "local_library.h"
#include "shell_settings.h"
#include "lyrics_manager.h"
#include "mpris.h"
#include "discord_presence.h"
#include "playback.h"
#include "provider.h"
#include "store.h"
#include "track_cache.h"
#include "tray.h"

#include <vb/ipc/reply.h>

#include <QLocalServer>
#include <QDeadlineTimer>
#include <QElapsedTimer>
#include <QObject>
#include <QThread>
#include <QTimer>

#include <functional>
#include <memory>

namespace vb::ytmusic {

enum class Lifecycle { Starting, Ready, Active, Idle, ShuttingDown, Failed };

inline QString lifecycleName(Lifecycle l)
{
    switch (l) {
    case Lifecycle::Starting: return QStringLiteral("starting");
    case Lifecycle::Ready: return QStringLiteral("ready");
    case Lifecycle::Active: return QStringLiteral("active");
    case Lifecycle::Idle: return QStringLiteral("idle");
    case Lifecycle::ShuttingDown: return QStringLiteral("shutting-down");
    case Lifecycle::Failed: return QStringLiteral("failed");
    }
    return QStringLiteral("starting");
}

class Service : public QObject {
    Q_OBJECT
public:
    Service(QString stateDir, QString cacheDir, QObject *parent = nullptr);
    ~Service() override;

    using Sender = std::function<void(const QByteArray &)>;
    void setStdoutSender(Sender sender) { _stdoutSender = std::move(sender); }
    void begin(bool socketRequired);
    // Daemon mode only (main.cpp, after the socket is bound): the path the
    // daemon was launched by (the stable `current/...` link) and the
    // executable it actually runs. Enables leaving the shell's cgroup
    // (keepPlayingOnShellRestart) and the update handoff
    // (ARCHITECTURE.md "Surviving shell restarts").
    void setDaemonContext(const QString &launchPath, const QString &runningExe);
    void stdoutDisconnected();

    vb::ipc::Reply handle(const QJsonObject &request, const Sender &sender,
                          const QString &clientId);
    void handleSocketLine(const QString &clientId, const Sender &sender,
                          const QJsonObject &request);
    void clientDisconnected(const QString &clientId);

    bool shutdownRequested() const { return _lifecycle == Lifecycle::ShuttingDown; }
    bool socketListening() const { return _socketServer != nullptr && _socketServer->isListening(); }
    QString socketPath() const { return _socketPath; }
    int socketClientCount() const { return _socketClients; }

    QJsonObject snapshot() const;
    QJsonObject diagnostics() const;

signals:
    void ready();
    void quitRequested();

private:
    struct Pending {
        QJsonValue id;
        Sender sender;
        QString clientId;
        QString replaceKey;
        quint64 ticket = 0;
        std::function<void()> cancel;
    };
    // Shared bounded collection walker state (playCollection and
    // downloadCollection): one browse chain, one deadline, one page
    // bound. `done` receives the enumerated tracks, or a non-empty
    // error message when enumeration fails (the IPC error code for an
    // incomplete collection is the caller's to settle).
    struct CollectionWalk {
        BrowseRequest first;
        QString continuation;
        QSet<QString> seen;
        QList<Track> tracks;
        QDeadlineTimer deadline{45000};
        int maxTracks = 5000;
        std::function<void(const QList<Track> &, const QString &)> done;
        // Internal walks (liked-state VLLM walk) have no IPC pending:
        // pendingCurrent gating is skipped and the browse token is
        // kept here so a transition can cancel the page in flight.
        bool internal = false;
        quint64 token = 0;
    };

    void settle(const QString &key, quint64 ticket, const vb::ipc::Reply &reply);
    void failPending(const QString &key, const QString &code, const QString &message);
    Pending takePending(const QString &key);
    bool pendingCurrent(const QString &key, quint64 ticket) const;
    void setPendingCancel(const QString &key, quint64 ticket, std::function<void()> cancel);
    void enumerateCollection(const QString &key, quint64 ticket,
                             std::shared_ptr<CollectionWalk> walk);
    void cancelCollection();
    // Adds downloaded:true to browse items present in the download
    // index (one index lookup per item).
    void annotateDownloaded(QJsonObject &page, const QString &pageId = {}) const;
    // Seeds the liked map from parser likeStatus extras, then adds
    // liked:true to items the map knows as liked. Verified only.
    void annotateLiked(QJsonObject &page);
    // Bounded VLLM walk that seeds the liked map on the verified
    // transition; generation-fenced and cancellable.
    void startLikedWalk();
    void clearLikedState();
    // Kick off (or answer from cache) the total-songs count for an
    // artist page settle: walks the Top-songs see-all page through
    // the shared collection walker and broadcasts the deduped count.
    void maybeStartArtistSongCount(const QString &browseId, const QJsonObject &page);
    QString defaultDownloadDir() const;
    // Best-effort .lrc/.txt sidecar write beside a finished download.
    // Synchronous by design: one small text file, written atomically;
    // a differing existing sidecar is never overwritten.
    void writeDownloadLyricsSidecar(const Track &track, const QJsonObject &result);
    // True when this client already holds the per-client async pending
    // cap (browse/artwork); checked before inserting a new Pending.
    bool pendingAtClientLimit(const QString &clientId) const;
    void broadcastEvent(QJsonObject event);
    void publishChanged();
    void publishMpris(const QJsonObject &snapshot);
    void updateCurrentArtwork(const QString &url);
    bool frontendConnected() const;
    QString shellActivator() const;
    void activateFrontend();
    QJsonObject currentSnapshot() const;
    void applySettings(const QJsonObject &stored);
    void persistSettings();
    void scheduleQueuePersist();
    void persistQueue();
    void refreshIdle();
    void checkIdle();
    // announce=false: a restart for an update; attached windows see an
    // unexpected socket loss and relaunch the (new) backend.
    void requestQuit(bool announce = true);
    void updateSessionScope();
    void checkBuildHandoff();
    QJsonObject sessionDiagnostics() const;
    QString lifecycle() const { return lifecycleName(_lifecycle); }
    void setLifecycle(Lifecycle l);
    bool isPlayingLike() const;
    Provider *makeProvider(const QString &mode);
    // Cache namespace of the current identity: the session account
    // hash when a session is installed, else "anon". Private pages
    // are keyed by it, so they can never be served to another
    // identity. The hash itself is internal only (never published).
    QString accountNamespace() const;
    // True only for a session the probe verified SignedIn.
    bool accountVerified() const;
    void invalidateAccountScopes(const QStringList &scopes, const QString &account);
    // The signed-in user's playlists, kept warm for a sidebar (WP-24).
    void refreshLibraryPlaylists();
    void publishLibraryPlaylists(const QJsonObject &page, const QString &source, quint64 generation);
    QJsonObject libraryPlaylistsJson() const;
    QJsonArray _libraryPlaylists;
    QString _libraryPlaylistsSource = QStringLiteral("none"); // none | cache | network
    QString _libraryPlaylistsState = QStringLiteral("signedOut"); // signedOut | loading | ready | error
    quint64 _libraryPlaylistsGeneration = 0; // session generation the list belongs to
    quint64 _libraryPlaylistsToken = 0;
    quint64 _libraryPlaylistsCacheTicket = 0;
    QJsonObject accountJson() const;
    // Installs the manager session (or its absence) plus the verified
    // flag on the provider. An Invalid manager session is retained
    // by the manager but NOT installed on the provider.
    void syncProviderSession();
    // Starts the single session probe for the current generation;
    // a verdict stamped with an older generation is dropped.
    void startSessionProbe();
    // Verification episode bookkeeping: entering Verifying (sign-in
    // or keyring restore) resets the attempt count and arms the
    // deadline timer, so "verifying" always ends — by verdict,
    // bounded Unknown retries, or the deadline — never hangs even
    // if a probe completion is lost (provider replaced, cancelled).
    void beginVerifyEpisode(quint64 generation);
    void onVerifyDeadline();
    // Terminal verification failure (AccountManager::failVerification)
    // plus the service-side cleanup: provider drops the session,
    // caches cleared, outstanding pendings superseded.
    void failSessionVerification(const QString &reason);
    void terminalInvalidCleanup();
    // Account-transition cleanup: every outstanding browse/artwork
    // pending settles superseded (bounded and safe).
    void failAllPendingSuperseded();
    void publishSoon();
    void startSocketServer();
    void onSocketConnection();
    void readSocketClient(const QString &clientId);
    void sendSocketClient(const QString &clientId, const QByteArray &line);

    struct SocketClient {
        class QLocalSocket *socket = nullptr;
        QByteArray buffer;
        bool attached = true;
        bool frontend = false;
        bool readScheduled = false;
    };
    QHash<QString, SocketClient> _clients;
    int _socketClients = 0;
    quint64 _nextClientId = 0;

    QString _stateDir;
    QString _cacheDir;
    QString _audioMode;
    QString _providerMode;
    QJsonObject _settings;
    Store _store;
    HttpScheduler _http;
    ArtworkCache _artwork;
    Provider *_provider = nullptr;
    AccountManager _account;
    quint64 _sessionProbeToken = 0; // browse-namespace probe in flight
    // Verification episode (see beginVerifyEpisode): the generation
    // being verified, attempts launched for it, the overall deadline
    // (default 30 s, VB_YT_MUSIC_VERIFY_DEADLINE_MS override) and the
    // bounded-retry delay between Unknown verdicts.
    QTimer _verifyDeadlineTimer;
    QTimer _verifyRetryTimer;
    int _verifyDeadlineMs = 30000;
    int _probeAttempts = 0;
    quint64 _probeEpisode = 0; // verifying generation in flight; 0 = none
    // Known liked state per video id (walk + likeStatus extras +
    // setLiked). Cleared on sign-out/invalid; never persisted.
    QHash<QString, bool> _likedKnown;
    // Known disliked video ids (likeStatus "dislike" or a `like` write
    // with status dislike). Same lifetime as _likedKnown.
    QSet<QString> _dislikedKnown;
    // Ratings this session wrote (like | dislike | indifferent): they
    // win over a likeStatus read from a page cached before the write.
    QHash<QString, QString> _ratingWritten;
    void noteRating(const QString &videoId, const QString &status);
    bool _likedWalkComplete = false; // unwalked tracks are known-false
    quint64 _likedWalkGeneration = 0;
    std::shared_ptr<CollectionWalk> _likedWalk;
    // Artist song-count walks keyed by artist browse id: placeholder
    // entry (walk == nullptr) dedupes cache checks in flight; a
    // started walk replaces it. Counts are cached 1 h in the browse
    // store and broadcast as artistTrackCount events.
    struct ArtistCountWalk {
        std::shared_ptr<CollectionWalk> walk;
    };
    QHash<QString, ArtistCountWalk> _artistCountWalks;
    DownloadManager _downloads;
    LyricsManager _lyrics;
    PlaybackCoordinator _playback;
    MprisPublisher _mpris;
    DiscordPresence _discord;
    TrayItem _tray;
    QLocalServer *_socketServer = nullptr;
    int _socketLockFd = -1;
    QString _socketPath;
    Sender _stdoutSender;
    QHash<QString, Pending> _pending; // key: clientId + '/' + id-string
    QHash<QString, QString> _byReplaceKey; // replaceKey -> pending key
    quint64 _nextTicket = 0;
    quint64 _cacheEpoch = 0;
    Lifecycle _lifecycle = Lifecycle::Starting;
    bool _stdoutAttached = false;
    QElapsedTimer _uptime;
    int _idleMs = 180000;
    QTimer _changedTimer;
    QTimer _anchorTimer;
    QTimer _idleTimer;
    QTimer _queuePersistTimer;
    // Saves the resume position every 10 s while playing (persistQueue).
    QTimer _positionPersistTimer;
    // Whole-track disk cache (track_cache.h); wanted set = current, next
    // two, previous. _trackCacheKey avoids re-sending an unchanged set.
    TrackCache *_trackCache = nullptr;
    QString _trackCacheKey;
    void updateTrackCache();
    // Anonymous-session reset on media refusal (WP-27).
    void onMediaRefused(const QString &where);
    bool _refusalHandled = false;
    bool _songsOnly = false;
    bool _lyricsSidecar = false; // setting "lyricsSidecar": also write .lrc/.txt next to downloads (WP-35)
    // Signed session upkeep (WP-30): a quiet verification every 3 h while
    // signed in, which also collects rotated session values.
    QTimer _sessionRefreshTimer;
    // Offline library over the download folder (WP-32).
    // Settings live in $VIBRANIUM_STATE/shell.jsonc, section "ytMusic" (WP-34).
    ShellSettings *_shellSettings = nullptr;
    LocalLibrary *_local = nullptr;
    QTimer _localRescanTimer; // debounce rescans after downloads/removals
    DownloadJoin downloadJoin() const;
    QString networkState() const;
    SessionRotator *_rotator = nullptr; // account.h: renews the signed session (WP-31)
    quint64 _rescuedGeneration = 0; // session generation already given its one rescue // setting "songsOnly" (actions::hiddenBySongsOnly)
    QTimer _collectionTimer;
    // MusicBrainz gate (albumDiscs): queued lookups, >= 1.1 s apart.
    void pumpMusicBrainz();
    QList<std::function<bool()>> _mbQueue;
    QTimer _mbTimer;
    qint64 _mbNextMs = 0;
    QString _mbBase = qEnvironmentVariable("VB_YT_MUSIC_MB_BASE",
                                           QStringLiteral("https://musicbrainz.org/ws/2"));
    bool _initialized = false;
    // Session independence and update handoff (session_scope.h).
    bool _daemon = false;
    QString _launchPath;
    QString _runningExe;
    bool _keepPlayingOnShellRestart = true;
    bool _scopeRequested = false; // one StartTransientUnit per process
    QString _scopeError;
    QTimer _handoffTimer;
    int _quietHandoffChecks = 0;
    quint64 _updateHandoffs = 0;
    bool _storeAvailable = false;
    QString _currentArtworkUrl;
    quint64 _currentArtworkRequest = 0;
    quint64 _currentArtworkTicket = 0;
    QString _currentArtworkPath; // validated local path for current track
    QString _collectionPending;
    // Lyrics automation identity of the last published snapshot
    // (entry id + track id + track fields): a change re-points the
    // LyricsManager at the new current track.
    QString _lyricsTrackIdentity;
    // Track metadata kept from download enqueue to the matching
    // completion, so a finished download can fetch its lyrics sidecar
    // without a second metadata source. Entries are taken on use.
    QHash<QString, Track> _downloadTracks;
    bool _downloadLyrics = true;
    bool _downloadsBusy = false; // last downloadsChanged counts: queued or active
};

} // namespace vb::ytmusic
