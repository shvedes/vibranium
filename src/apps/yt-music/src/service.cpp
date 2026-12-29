#include "service.h"

#include "mediahttp.h"
#include "album_discs.h"

#include "actions.h"

#include <QNetworkInformation>
#include "innertube_write.h"

#include "domain.h"

#include <vb/lyrics/lyrics.h>

#include <QCoreApplication>
#include <QCryptographicHash>
#include <QDateTime>
#include <QFileInfo>
#include <QPointer>
#include <QDir>
#include <QFile>
#include <QJsonDocument>
#include <QNetworkRequest>
#include <QSaveFile>
#include <QStandardPaths>
#include <QUrl>

#include <cmath>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

namespace vb::ytmusic {
namespace {

constexpr qint64 kMaxJsonId = 9007199254740991LL;
// Session-verification episode bounds (see Service::beginVerifyEpisode):
// at most this many probe launches per sign-in/restore and this long
// between Unknown verdicts.
constexpr int kMaxVerifyAttempts = 3;
constexpr int kVerifyRetryDelayMs = 1000;

quint64 jsonU64(const QJsonValue &v)
{
    if (v.isString()) {
        bool ok = false;
        const quint64 parsed = v.toString().toULongLong(&ok);
        return ok && parsed <= kMaxJsonId ? parsed : 0;
    }
    const qint64 parsed = v.toInteger(-1);
    return parsed >= 0 && parsed <= kMaxJsonId ? parsed : 0;
}

int jsonIndex(const QJsonValue &v, int fallback = 0)
{
    return v.toInt(fallback);
}

QString pendingKey(const QString &clientId, const QJsonValue &id)
{
    return clientId + (id.isString() ? QStringLiteral("/s/") : QStringLiteral("/n/"))
        + (id.isString() ? id.toString() : QString::number(id.toInteger()));
}

QString clientReplaceKey(const QString &clientId, const QString &replaceKey)
{
    return clientId + QLatin1Char('/') + replaceKey;
}

// Cache identity of a browse read: every BrowseRequest field that can
// change the result, plus the provider mode and account namespace (so an
// account's private pages can never be served to another identity).
QString browseCacheKey(const QString &mode, const QString &account, const BrowseRequest &r)
{
    const QByteArray tuple = QJsonDocument(QJsonArray{
        // Version the parsed page data so cached pages pick up parser changes.
        QStringLiteral("browse-v10"), mode, account, r.kind, r.id, r.query, r.continuation,
        r.kind == QLatin1String("search") ? r.searchType : QString(), r.params
    }).toJson(QJsonDocument::Compact);
    return QString::fromLatin1(QCryptographicHash::hash(tuple, QCryptographicHash::Sha256).toHex());
}

// Continuation-independent identity of a browse: the cache key the
// first-page request would have. Entries of every page of one
// browse carry it as their store scope, so invalidating a scope
// drops the whole paginated browse, not just page one.
QString browseScopeKey(const QString &mode, const QString &account, const BrowseRequest &r)
{
    BrowseRequest first = r;
    first.continuation = QString();
    return browseCacheKey(mode, account, first);
}

// Track cache budget default when the setting is unset: 1024 MiB, or
// VB_YT_MUSIC_TRACK_CACHE_MIB (test seam: the driver turns the cache off
// for sections that measure network recovery request-by-request).
int defaultTrackCacheMiB()
{
    bool ok = false;
    const int env = qEnvironmentVariableIntValue("VB_YT_MUSIC_TRACK_CACHE_MIB", &ok);
    return ok ? qBound(0, env, 16384) : 1024;
}

bool localFixtureAllowed(const QUrl &url)
{
    if (!url.host().isEmpty() || !url.query().isEmpty() || !url.fragment().isEmpty())
        return false;
    const QFileInfo file(url.toLocalFile());
    if (!file.isAbsolute() || !file.isFile())
        return false;
    if (qEnvironmentVariable("VB_YT_MUSIC_ALLOW_LOCAL_FILES") == QLatin1String("1"))
        return true;
    const QString fixture = qEnvironmentVariable("VB_YT_MUSIC_FIXTURE_MEDIA_DIR");
    const QString dir = fixture.isEmpty() ? QString{} : QFileInfo(fixture).canonicalFilePath();
    return !dir.isEmpty() && dir != QLatin1String("/")
        && file.canonicalFilePath().startsWith(dir + QLatin1Char('/'));
}

} // namespace

static QString lyricsFileText(const QJsonObject &result, const Track &track, bool *synced);

Service::Service(QString stateDir, QString cacheDir, QObject *parent)
    : QObject(parent)
    , _stateDir(std::move(stateDir))
    , _cacheDir(std::move(cacheDir))
    , _audioMode(qEnvironmentVariable("VB_YT_MUSIC_AUDIO", QStringLiteral("pipewire")))
    // YouTube Music is the product default; the synthetic fixture
    // catalog is opt-in (VB_YT_MUSIC_PROVIDER=fixture, or Settings).
    , _providerMode(qEnvironmentVariable("VB_YT_MUSIC_PROVIDER", QStringLiteral("innertube")))
    , _store(QDir(_stateDir).filePath(QStringLiteral("state.db")))
    , _http(this)
    , _artwork(&_http, QDir(_cacheDir).filePath(QStringLiteral("artwork")), this)
    , _account(this)
    , _downloads(
          _stateDir,
          [this](const Track &track, std::optional<innertube::QualityPolicy> quality,
                 ResolveDone done) -> quint64 {
              if (!_provider) {
                  done(std::nullopt, ProviderError::make(QStringLiteral("playback-unsupported"),
                                                         QStringLiteral("No provider is active."),
                                                         QStringLiteral("provider"), false));
                  return 0;
              }
              const QPointer<Provider> provider(_provider);
              ResolveOptions opts;
              opts.quality = quality;
              opts.contentConfirmed = false; // downloads never confirm content
              return provider->resolveSource(track, std::move(done), opts);
          },
          this)
    , _lyrics(this)
    , _playback(
          [this](const Track &track, quint64, bool contentConfirmed, bool signedRetry,
                 bool signedAuto, ResolveDone done) -> std::function<void()> {
              // Local-only files of the offline library.
              if (track.id.startsWith(QLatin1String("local:"))) {
                  if (auto file = _local ? _local->sourceFor(track.id) : std::nullopt)
                      done(file, ProviderError{});
                  else
                      done(std::nullopt, ProviderError::make(QStringLiteral("content-unavailable"),
                                                             QStringLiteral("This local file is no longer available."),
                                                             QStringLiteral("track"), false));
                  return {};
              }
              // Files indexed by the original ID can contain the video
              // soundtrack. Only reuse them when that source is allowed.
              if (canUseOriginalSource(track)) {
                  if (auto local = _downloads.localSource(track.id)) {
                      done(local, ProviderError{});
                      return {};
                  }
                  if (_trackCache) {
                      if (auto cached = _trackCache->localSource(track.id)) {
                          done(cached, ProviderError{});
                          return {};
                      }
                  }
              }
              if (!_provider) {
                  done(std::nullopt, ProviderError::make(QStringLiteral("playback-unsupported"),
                                                         QStringLiteral("No provider is active."),
                                                         QStringLiteral("provider"), false));
                  return {};
              }
              const QPointer<Provider> provider(_provider);
              ResolveOptions opts; // quality unset: the provider playback policy applies
              opts.contentConfirmed = contentConfirmed;
              opts.songsOnly = _songsOnly;
              opts.signedRetry = signedRetry;
              opts.signedAuto = signedAuto;
              const quint64 token = provider->resolveSource(track, std::move(done), opts);
              return token ? std::function<void()>([provider, token] {
                  if (provider)
                      provider->cancelResolution(token);
              }) : std::function<void()>{};
          },
          this)
    , _mpris(this)
    , _tray(this)
{
    // Media streams (playback, track cache, downloads) share this
    // manager instead of FFmpeg's GnuTLS stack (mediahttp.h).
    setMediaNetwork(&_http.network());
    _uptime.start();
    const int configuredVerifyMs = qEnvironmentVariableIntValue("VB_YT_MUSIC_VERIFY_DEADLINE_MS");
    if (configuredVerifyMs > 0)
        _verifyDeadlineMs = qBound(1000, configuredVerifyMs, 300000);

    _store.setMainPoster([this](std::function<void()> fn) {
        QTimer::singleShot(0, this, std::move(fn));
    });

    _changedTimer.setSingleShot(true);
    _changedTimer.setInterval(30);
    connect(&_changedTimer, &QTimer::timeout, this, &Service::publishChanged);
    connect(&_playback, &PlaybackCoordinator::queueExhausted, this, &Service::continueEndlessPlayback);
    _endlessPreloadTimer.setSingleShot(true);
    _endlessPreloadTimer.setInterval(0);
    connect(&_endlessPreloadTimer, &QTimer::timeout, this, &Service::updateEndlessPreload);
    connect(&_playback, &PlaybackCoordinator::stateChanged, this, [this] { _endlessPreloadTimer.start(); });
    connect(&_playback, &PlaybackCoordinator::queuePersistRequested, this, [this] { _endlessPreloadTimer.start(); });
    connect(&_playback, &PlaybackCoordinator::stateChanged, this, [this] {
        if (!_changedTimer.isActive())
            _changedTimer.start();
        // Resume position: saved periodically while playing and once
        // whenever playback stops being "playing" (pause, stop, error).
        const bool playing = _playback.state() == PlayState::Playing;
        if (playing && !_positionPersistTimer.isActive()) {
            _positionPersistTimer.start();
        } else if (!playing && _positionPersistTimer.isActive()) {
            _positionPersistTimer.stop();
            scheduleQueuePersist();
        }
        if (_playback.state() == PlayState::Playing) {
            if (!_anchorTimer.isActive())
                _anchorTimer.start();
        } else {
            _anchorTimer.stop();
        }
        refreshIdle();
    });
    connect(&_playback, &PlaybackCoordinator::queuePersistRequested, this,
            &Service::scheduleQueuePersist);
    // Track cache: fetches go through the provider directly (never the
    // playback resolver, which would answer from the cache itself).
    _trackCache = new TrackCache(QDir(_cacheDir).filePath(QStringLiteral("tracks")),
        [this](const Track &track, ResolveDone done) -> std::function<void()> {
            if (!_provider) {
                done(std::nullopt, {});
                return {};
            }
            const QPointer<Provider> provider(_provider);
            const quint64 token = provider->resolveSource(track, std::move(done), ResolveOptions{});
            return token ? std::function<void()>([provider, token] {
                if (provider)
                    provider->cancelResolution(token);
            }) : std::function<void()>{};
        },
        this);
    connect(_trackCache, &TrackCache::cached, this, [this](const QString &trackId) {
        // The playing track is now whole on disk: its next seek or
        // recovery uses the file instead of the network.
        // Offer it for every queue entry of this track: the current one
        // (seek/recovery upgrade) and a prepared next one.
        for (const QueueEntry &entry : _playback.queue().entries()) {
            if (entry.track.id != trackId || !canUseOriginalSource(entry.track))
                continue;
            if (auto local = _trackCache->localSource(trackId))
                _playback.offerLocalSource(entry.entryId, *local);
        }
    });
    connect(&_playback, &PlaybackCoordinator::stateChanged, this, &Service::updateTrackCache);
    connect(_trackCache, &TrackCache::refused, this, [this] { onMediaRefused(QStringLiteral("prefetch")); });
    connect(&_downloads, &DownloadManager::mediaRefused, this, [this] { onMediaRefused(QStringLiteral("download")); });
    connect(&_playback, &PlaybackCoordinator::stateChanged, this, [this] {
        // One reaction per error episode.
        const bool denied = _playback.state() == PlayState::Error
            && _playback.snapshot().value(QStringLiteral("errorCode")).toString()
                == QLatin1String("source-access-denied");
        if (denied && !_refusalHandled)
            onMediaRefused(QStringLiteral("playback"));
        _refusalHandled = denied;
    });
    connect(&_playback, &PlaybackCoordinator::queuePersistRequested, this, &Service::updateTrackCache);
    connect(&_playback, &PlaybackCoordinator::seekCompleted, &_mpris, &MprisPublisher::seeked);

    _anchorTimer.setInterval(5000);
    connect(&_anchorTimer, &QTimer::timeout, this, &Service::publishChanged);
    _idleTimer.setSingleShot(true);
    connect(&_idleTimer, &QTimer::timeout, this, &Service::checkIdle);
    _mbTimer.setSingleShot(true);
    connect(&_mbTimer, &QTimer::timeout, this, &Service::pumpMusicBrainz);
    _collectionTimer.setSingleShot(true);
    _collectionTimer.setInterval(45000);
    connect(&_collectionTimer, &QTimer::timeout, this, [this] {
        failPending(_collectionPending, QStringLiteral("collection-incomplete"),
                    QStringLiteral("Collection loading timed out."));
    });
    _queuePersistTimer.setSingleShot(true);
    _queuePersistTimer.setInterval(250);
    connect(&_queuePersistTimer, &QTimer::timeout, this, &Service::persistQueue);
    _positionPersistTimer.setInterval(10000);
    connect(&_positionPersistTimer, &QTimer::timeout, this, &Service::persistQueue);

    connect(&_artwork, &ArtworkCache::artworkReady, this,
            [this](const QString &url, int edge, const QString &path) {
                broadcastEvent({{QStringLiteral("event"), QStringLiteral("artworkReady")},
                                {QStringLiteral("key"), url},
                                {QStringLiteral("url"), url},
                                {QStringLiteral("size"), edge},
                                {QStringLiteral("path"), path}});
            });

    _mpris.setPositionSource([this] { return _playback.positionSec(); });
    _mpris.setTrackSource([this] {
        const Track *track = _playback.currentTrack();
        return MprisPublisher::trackObjectPath(_playback.currentEntryId(), track ? track->id : QString{});
    });
    _mpris.setCommandSink([this](const QString &action, double value) {
        if (action == QLatin1String("play") || action == QLatin1String("pause")
            || action == QLatin1String("togglePlay") || action == QLatin1String("stop")
            || action == QLatin1String("next") || action == QLatin1String("previous")
            || action == QLatin1String("seek"))
            cancelCollection();
        if (action == QLatin1String("play"))
            _playback.play();
        else if (action == QLatin1String("pause"))
            _playback.pause();
        else if (action == QLatin1String("togglePlay"))
            _playback.togglePlay();
        else if (action == QLatin1String("stop"))
            _playback.stop();
        else if (action == QLatin1String("next"))
            _playback.next();
        else if (action == QLatin1String("previous"))
            _playback.previous();
        else if (action == QLatin1String("seek"))
            _playback.seek(value);
        else if (action == QLatin1String("setVolume"))
            _playback.setVolume(value);
        else if (action == QLatin1String("setShuffle"))
            _playback.setShuffle(value > 0.5);
        else if (action == QLatin1String("setRepeat"))
            _playback.setRepeat(value >= 1.5 ? RepeatMode::One
                                : value >= 0.5 ? RepeatMode::All
                                               : RepeatMode::Off);
        else if (action == QLatin1String("quit"))
            requestQuit();
        refreshIdle();
    });
    _mpris.setRaiseSink([this] { activateFrontend(); });
    _mpris.setCanRaiseSource([this] { return frontendConnected(); });

    // LyricsManager owns its worker thread and sidecar pool; the
    // service only supplies paths and projects its state to IPC.
    _lyrics.setLocalPathFn([this](const QString &trackId) {
        if (trackId.startsWith(QLatin1String("local:")) && _local)
            return _local->pathFor(trackId);
        return _downloads.localFilePath(trackId);
    });
    _lyrics.setSavePathFn([this](const Track &track) {
        return downloadPath(_downloads.downloadDir(), track, QStringLiteral("lrc"));
    });
    connect(&_lyrics, &LyricsManager::lyricsChanged, this,
            [this](const QString &trackId, const QString &status, const QJsonObject &lyrics) {
                QJsonObject event{{QStringLiteral("event"), QStringLiteral("lyricsChanged")},
                                  {QStringLiteral("trackId"), trackId},
                                  {QStringLiteral("status"), status}};
                if (status == QLatin1String("ready") && !lyrics.isEmpty())
                    event.insert(QStringLiteral("lyrics"), lyrics);
                broadcastEvent(event);
            });
    connect(&_downloads, &DownloadManager::downloadsChanged, this,
            [this](const QJsonArray &changed) {
                // One state pass (limit 0: no done window) for counts + batch.
                const QJsonObject state = _downloads.state(0, 0);
                const QJsonObject counts = state.value(QStringLiteral("counts")).toObject();
                _downloadsBusy = counts.value(QStringLiteral("queued")).toInt() > 0
                    || counts.value(QStringLiteral("active")).toInt() > 0;
                for (const QJsonValue &c : changed) {
                    if (c.toObject().value(QStringLiteral("state")).toString() == QLatin1String("done")) {
                        _localRescanTimer.start(); // debounced: an album finishes as one rescan
                        break;
                    }
                }
                broadcastEvent({{QStringLiteral("event"), QStringLiteral("downloadsChanged")},
                                {QStringLiteral("counts"), counts},
                                {QStringLiteral("batch"), state.value(QStringLiteral("batch"))},
                                {QStringLiteral("collections"), state.value(QStringLiteral("collections"))},
                                {QStringLiteral("changed"), changed}});
                // The current track just landed in the download
                // index: republish the snapshot so its `downloaded`
                // annotation (player-panel checkmark) updates now,
                // not at the next anchor publish.
                if (const Track *cur = _playback.currentTrack()) {
                    for (const QJsonValue &c : changed) {
                        const QJsonObject e = c.toObject();
                        if (e.value(QStringLiteral("state")).toString()
                                == QLatin1String("done")
                            && e.value(QStringLiteral("trackId")).toString() == cur->id) {
                            if (!_changedTimer.isActive())
                                _changedTimer.start();
                            break;
                        }
                    }
                }
                refreshIdle();
                // Embedded lyrics are the default; the separate file is opt-in.
                if (_downloadLyrics && _lyricsSidecar) {
                    for (const QJsonValue &value : changed) {
                        const QJsonObject entry = value.toObject();
                        if (entry.value(QStringLiteral("state")).toString() != QLatin1String("done"))
                            continue;
                        const QString trackId = entry.value(QStringLiteral("trackId")).toString();
                        Track track = _downloadTracks.take(trackId);
                        if (track.id.isEmpty()) {
                            // Fallback (e.g. metadata not kept): the done
                            // window still carries title and artist.
                            track.id = trackId;
                            const QJsonArray doneJobs = _downloads.state().value(QStringLiteral("done"))
                                                            .toObject().value(QStringLiteral("items")).toArray();
                            for (const QJsonValue &job : doneJobs) {
                                if (job.toObject().value(QStringLiteral("trackId")).toString() != trackId)
                                    continue;
                                track.title = job.toObject().value(QStringLiteral("title")).toString();
                                track.artist = job.toObject().value(QStringLiteral("artist")).toString();
                                break;
                            }
                        }
                        if (track.id.isEmpty() || track.title.isEmpty())
                            continue;
                        const LyricsQuery query{track.title, track.artist, track.album, track.durationSec};
                        _lyrics.fetchOnDemand(query, [this, track](const QJsonObject &result, bool ok) {
                            if (ok)
                                writeDownloadLyricsSidecar(track, result);
                        });
                    }
                }
            });

    // Account identity is single-owned by _account; the service only
    // mirrors its snapshot onto the provider and republishes. The
    // heavier transition cleanup (cache clear, pending failure) is
    // done by the handlers that change the session, not here, so a
    // plain verification flip cannot clear caches spuriously.
    // Rotated session values from signed responses go to the account owner;
    // a refreshed session is re-installed on the provider without any
    // sign-in transition (nothing refetched, caches kept).
    connect(&_account, &AccountManager::sessionRefreshed, this, [this] { syncProviderSession(); });
    _rotator = new SessionRotator(&_account, &_http, this);
    // Embedded download metadata: cover from the artwork cache (the
    // large tier, usually already on disk) and lyrics from the lyrics
    // manager, gathered in parallel and bounded at 10 s so a slow lyrics
    // service never blocks a download.
    _downloads.setMetadataFetch([this](const Track &track, std::function<void(DownloadMetadata)> done) {
        struct Gather {
            DownloadMetadata metadata;
            int pending = 0;
            bool finished = false;
            std::function<void(DownloadMetadata)> done;
        };
        auto g = std::make_shared<Gather>();
        g->done = std::move(done);
        const auto finish = [g] {
            if (g->finished)
                return;
            g->finished = true;
            g->done(g->metadata);
        };
        const bool wantCover = !track.artworkUrl.isEmpty();
        const bool wantLyrics = _downloadLyrics && !track.title.isEmpty();
        g->pending = int(wantCover) + int(wantLyrics);
        if (g->pending == 0) {
            finish();
            return;
        }
        QTimer::singleShot(10000, this, finish);
        if (wantCover) {
            _artwork.fetch(track.artworkUrl, 1200, [g, finish](const QString &path) {
                QFile file(path);
                if (!path.isEmpty() && file.open(QIODevice::ReadOnly) && file.size() <= 4 * 1024 * 1024)
                    g->metadata.coverJpeg = file.readAll();
                if (--g->pending == 0)
                    finish();
            });
        }
        if (wantLyrics) {
            const LyricsQuery query{track.title, track.artist, track.album, track.durationSec};
            _lyrics.fetchOnDemand(query, [g, finish, track](const QJsonObject &result, bool ok) {
                if (ok)
                    g->metadata.lyrics = lyricsFileText(result, track, nullptr);
                if (--g->pending == 0)
                    finish();
            });
        }
    });
    _shellSettings = new ShellSettings(this);
    connect(_shellSettings, &ShellSettings::externalChange, this, [this](const QJsonObject &section) {
        // A UI (ShellState) or hand edit of the "ytMusic" section: apply live.
        _settings = section;
        _settings.remove(QStringLiteral("keepPlayingOnShellRestart"));
        _settings.remove(QStringLiteral("discordApplicationId"));
        applySettings(_settings);
        broadcastEvent({{QStringLiteral("event"), QStringLiteral("settingsChanged")}});
        publishSoon();
    });
    _local = new LocalLibrary(_stateDir, this);
    connect(_local, &LocalLibrary::changed, this, [this](const QJsonObject &summary) {
        broadcastEvent({{QStringLiteral("event"), QStringLiteral("localLibraryChanged")},
                        {QStringLiteral("summary"), summary}});
    });
    _localRescanTimer.setSingleShot(true);
    _localRescanTimer.setInterval(2000);
    connect(&_localRescanTimer, &QTimer::timeout, this, [this] { _local->rescan(downloadJoin()); });
    // Network reachability (offline mode): republish on change; the
    // snapshot's `network` and action availability follow it.
    if (QNetworkInformation::loadBackendByFeatures(QNetworkInformation::Feature::Reachability)) {
        connect(QNetworkInformation::instance(), &QNetworkInformation::reachabilityChanged, this,
                [this] { publishSoon(); });
    }
    _sessionRefreshTimer.setInterval(3 * 60 * 60 * 1000);
    connect(&_sessionRefreshTimer, &QTimer::timeout, this, [this] {
        if (accountVerified())
            startSessionProbe(); // a signed request: collects rotations, detects expiry
    });
    // Verification-episode timers: the deadline guarantees "verifying"
    // ends even if a probe completion never arrives (provider replaced
    // mid-probe, cancelled token); the retry timer relaunches a probe
    // after an Unknown verdict, bounded by the attempt count.
    _verifyDeadlineTimer.setSingleShot(true);
    connect(&_verifyDeadlineTimer, &QTimer::timeout, this, [this] { onVerifyDeadline(); });
    _verifyRetryTimer.setSingleShot(true);
    connect(&_verifyRetryTimer, &QTimer::timeout, this, [this] {
        const auto session = _account.session();
        if (session && _account.state() == AccountManager::State::Verifying
            && session->generation == _probeEpisode)
            startSessionProbe();
    });
    connect(&_account, &AccountManager::sessionChanged, this, [this] {
        ++_endlessEpoch;
        _endlessTail = 0;
        _rotator->sessionChanged();
        if (_account.session() && !_sessionRefreshTimer.isActive())
            _sessionRefreshTimer.start();
        else if (!_account.session())
            _sessionRefreshTimer.stop();
        // Episode bookkeeping follows the manager state exactly:
        // entering Verifying for a new generation arms the deadline;
        // any other state (signedIn, invalid, signedOut) disarms it.
        const auto session = _account.session();
        if (session && _account.state() == AccountManager::State::Verifying) {
            if (_probeEpisode != session->generation)
                beginVerifyEpisode(session->generation);
        } else {
            _verifyDeadlineTimer.stop();
            _verifyRetryTimer.stop();
            _probeEpisode = 0;
            _probeAttempts = 0;
        }
        syncProviderSession();
        refreshLibraryPlaylists();
        publishSoon();
    });

    _tray.onActivate = [this] { activateFrontend(); };
    _tray.onCommand = [this](const QString &cmd) {
        cancelCollection();
        if (cmd == QLatin1String("playPause"))
            _playback.togglePlay();
        else if (cmd == QLatin1String("next"))
            _playback.next();
        else if (cmd == QLatin1String("previous"))
            _playback.previous();
        else if (cmd == QLatin1String("quit"))
            requestQuit();
        refreshIdle();
    };
}

Service::~Service()
{
    setLifecycle(Lifecycle::ShuttingDown);
    // Streams opened from here on fall back to FFmpeg; open ones finish
    // against the manager, which outlives the playback member.
    setMediaNetwork(nullptr);
    _discord.setEnabled(false);
    const auto requests = _pending.keys();
    for (const QString &key : requests) {
        Pending p = takePending(key);
        if (p.cancel)
            p.cancel();
    }
    if (_currentArtworkRequest)
        _artwork.cancel(_currentArtworkRequest);
    // Always persist on shutdown: the queue may have changed in this
    // event-loop turn, and the position always has.
    persistQueue();
    _playback.stopAudio();
    if (_sessionProbeToken && _provider)
        _provider->cancel(_sessionProbeToken);
    delete _provider;
    _store.shutdown();
}

void Service::setLifecycle(Lifecycle l)
{
    _lifecycle = l;
}

Provider *Service::makeProvider(const QString &mode)
{
    if (mode == QLatin1String("innertube"))
        return new InnerTubeProvider(&_http, this);
    return new FixtureProvider(this);
}

bool Service::applyIpFamily(const QString &family)
{
    if (!_http.setIpFamily(family))
        return false;
    _lyrics.setFamilyProxy(_http.familyProxy());
    return true;
}

void Service::applySettings(const QJsonObject &stored)
{
    applyIpFamily(stored.value(QStringLiteral("ipFamily")).toString(QStringLiteral("automatic")));
    const QString pm = stored.value(QStringLiteral("providerMode")).toString(_providerMode);
    if (!_provider || (pm != _providerMode
        && (pm == QLatin1String("innertube") || pm == QLatin1String("fixture")))) {
        if (_provider) {
            // Provider selection supersedes its outstanding reads.
            const auto keys = _byReplaceKey.values();
            for (const QString &key : keys)
                failPending(key, QStringLiteral("superseded"), QStringLiteral("Provider changed."));
            cancelCollection();
            _endlessTail = 0;
            _playback.stop();
            delete _provider;
        }
        _providerMode = pm == QLatin1String("fixture") ? pm : QStringLiteral("innertube");
        _provider = makeProvider(_providerMode);
        connect(_provider, &Provider::sessionUpdated, this,
                [this](const QList<QPair<QByteArray, QByteArray>> &updates) { _account.mergeSessionUpdates(updates); });
        // The probe in flight on the replaced provider will never
        // complete (its completion is fenced by the dead provider):
        // restart it on the new one inside the same episode (the
        // deadline still bounds the whole episode).
        syncProviderSession();
        if (_sessionProbeToken)
            _provider->cancel(_sessionProbeToken);
        _sessionProbeToken = 0;
        if (_account.session() && _account.state() == AccountManager::State::Verifying)
            startSessionProbe();
    }
    // A (possibly) fresh provider starts from the current account
    // snapshot; see syncProviderSession.
    syncProviderSession();
    if (_provider)
        _provider->setSignedPlaybackEnabled(stored.value(QStringLiteral("signedPlayback")).toBool(false));
    const QString am = stored.value(QStringLiteral("audioMode")).toString(_audioMode);
    if (am != _audioMode && (am == QLatin1String("pipewire") || am == QLatin1String("null")
                            || am == QLatin1String("null-fast"))) {
        if (_initialized) {
            _playback.stop();
            _playback.stopAudio();
            _playback.setAudioMode(am);
            _playback.startAudio(am);
        }
        _audioMode = am;
    }
    if (_provider)
        _playback.setPreparationEnabled(_provider->capabilities().playback());
    if (_provider) {
        const QString qp = stored.value(QStringLiteral("qualityPolicy")).toString();
        _provider->setQualityPolicy(qp == QLatin1String("bandwidth-conscious")
                                        ? innertube::QualityPolicy::BandwidthConscious
                                        : innertube::QualityPolicy::Automatic);
    }
    if (qEnvironmentVariable("VB_YT_MUSIC_NO_TRAY") != QLatin1String("1")
        && stored.value(QStringLiteral("trayEnabled")).toBool(true))
        _tray.start();
    else
        _tray.stop();
    // Downloads and lyrics settings (validated on write; trusted here).
    QString dir = stored.value(QStringLiteral("downloadDir")).toString();
    if (dir.isEmpty() || !QDir::isAbsolutePath(dir))
        dir = defaultDownloadDir();
    _downloads.setDownloadDir(dir);
    if (!dir.isEmpty())
        QDir().mkpath(dir);
    if (_local)
        _local->setRoot(_downloads.downloadDir(), downloadJoin()); // rescans (cached tags make it cheap)
    _downloads.setQuality(stored.value(QStringLiteral("downloadQuality")).toString() == QLatin1String("bandwidth-conscious")
                              ? std::optional<innertube::QualityPolicy>(innertube::QualityPolicy::BandwidthConscious)
                              : std::optional<innertube::QualityPolicy>(innertube::QualityPolicy::Automatic));
    _downloadLyrics = stored.value(QStringLiteral("downloadLyrics")).toBool(true);
    _lyricsSidecar = stored.value(QStringLiteral("lyricsSidecar")).toBool(false);
    _downloads.setConcurrency(qBound(1, stored.value(QStringLiteral("downloadConcurrency")).toInt(2), 4));
    const bool songsOnly = stored.value(QStringLiteral("songsOnly")).toBool(false);
    if (std::exchange(_songsOnly, songsOnly) != songsOnly && _providerMode == QLatin1String("innertube")) {
        updateTrackCache();
        _playback.sourcePolicyChanged();
    }
    const bool endlessPlayback = stored.value(QStringLiteral("endlessPlayback")).toBool(false);
    if (_endlessPlayback != endlessPlayback) {
        _endlessPlayback = endlessPlayback;
        ++_endlessEpoch;
        _endlessTail = 0;
        _endlessPreloadTimer.start(); // preload now if enabled on the last track
    }
    // Crossfade seconds (0 = off, the gapful advance); the coordinator owns it.
    _playback.setCrossfade(qBound(0.0, stored.value(QStringLiteral("crossfadeSec")).toDouble(0), 12.0));
    if (_trackCache)
        _trackCache->setBudgetBytes(qint64(qBound(0, stored.value(QStringLiteral("trackCacheMiB")).toInt(defaultTrackCacheMiB()), 16384))
                                    * 1024 * 1024);
    _lyrics.setAutoEnabled(stored.value(QStringLiteral("lyricsAuto")).toBool(true));
    const bool discordEnabled = stored.value(QStringLiteral("discordPresence")).toBool();
    _discord.setEnabled(discordEnabled);
    if (discordEnabled)
        _discord.publish(currentSnapshot());
}

QString Service::defaultDownloadDir() const
{
    const QString music = QStandardPaths::writableLocation(QStandardPaths::MusicLocation);
    if (!music.isEmpty())
        return QDir(music).filePath(QStringLiteral("YouTube Music"));
    return QDir(_stateDir).filePath(QStringLiteral("downloads"));
}

// A media server refused a freshly issued URL (HTTP 403). The field
// symptom is that this persists for the whole session until a restart;
// the provider drops the anonymous session (visitor pass + cookies), and
// everything resolved under the old session is discarded: the prepared
// next track and the in-flight cache fetch. Nothing is retried here.
void Service::onMediaRefused(const QString &where)
{
    if (!_provider || !_provider->resetAnonymousSession(where))
        return; // rate-limited (once a minute) or not applicable
    _playback.dropRemotePreparation();
    if (_trackCache)
        _trackCache->sessionReset();
}

// Download index joined into the offline library: absolute path -> track.
DownloadJoin Service::downloadJoin() const
{
    DownloadJoin join;
    for (const DownloadEntry &e : _downloads.entries())
        join.insert(QFileInfo(e.path).absoluteFilePath(), e.track);
    return join;
}

// "online" | "offline" | "unknown" (no reachability backend: treated as
// online for action availability).
QString Service::networkState() const
{
    // Deterministic test seam: fixture-driven suites run in an offline
    // container where QNetworkInformation reports Offline even though the
    // provider talks to local fixture servers. Production leaves this unset.
    const QString forced = qEnvironmentVariable("VB_YT_MUSIC_NETWORK");
    if (forced == QLatin1String("online") || forced == QLatin1String("offline")
        || forced == QLatin1String("unknown"))
        return forced;
    const QNetworkInformation *net = QNetworkInformation::instance();
    if (!net || net->reachability() == QNetworkInformation::Reachability::Unknown)
        return QStringLiteral("unknown");
    return net->reachability() == QNetworkInformation::Reachability::Online ? QStringLiteral("online")
                                                                            : QStringLiteral("offline");
}

void Service::continueEndlessPlayback()
{
    const Track *seed = _playback.currentTrack();
    if (!_endlessPlayback || !_provider || !_provider->capabilities().playback()
        || shutdownRequested() || !_collectionPending.isEmpty() || !seed
        || networkState() == QLatin1String("offline")) {
        dropEndlessPreload();
        return;
    }

    // A preload started while this last track played: use it instead of
    // requesting the radio again.
    if (_endlessPreload.active && endlessPreloadValid()
        && (!_endlessPreload.tracks.isEmpty() || !_endlessPreload.appended.isEmpty()
            || !_endlessPreload.waiting)) {
        if (!_endlessPreload.appended.isEmpty()) {
            // Already appended: the queue no longer ends here, so this
            // cannot normally happen. Keep the appended tracks.
            _endlessPreload = EndlessPreload{};
            return;
        }
        if (!_endlessPreload.tracks.isEmpty()) {
            const EndlessPreload ready = std::move(_endlessPreload);
            _endlessPreload = EndlessPreload{};
            applyEndlessTracks(ready.tracks, ready.next);
            return;
        }
        _endlessPreload.waiting = true; // its reply continues playback
        return;
    }
    dropEndlessPreload();

    EndlessRead read;
    if (_endlessTail == _playback.currentEntryId())
        read.request = std::move(_endlessRadio);
    _endlessTail = 0;
    if (read.request.continuation.isEmpty()) {
        read.request.kind = QStringLiteral("radio");
        read.request.id = seed->id;
    }
    read.generation = _playback.generation();
    read.queueRevision = _playback.queue().revision();
    read.epoch = _endlessEpoch;
    readEndlessPage(std::move(read));
}

// A preload still applies only to the queue entry and queue state it was
// started for, with endless playback still enabled in the same epoch.
bool Service::endlessPreloadValid() const
{
    const EndlessPreload &p = _endlessPreload;
    // The playback generation is deliberately not compared: seeks and
    // local-source upgrades renew it for the same queue entry.
    return p.active && _endlessPlayback && p.epoch == _endlessEpoch
        && p.entryId == _playback.currentEntryId()
        && p.queueRevision == _playback.queue().revision();
}

void Service::discardEndlessPreload()
{
    _endlessPreload = EndlessPreload{};
}

// The entry that was last when the preload started has finished and
// playback moved on into the tracks this preload appended.
bool Service::endlessPreloadConsumed() const
{
    const quint64 current = _playback.currentEntryId();
    return current != 0 && _endlessPreload.appended.contains(current);
}

// The appended entries are still exactly the queue tail, in the order
// they were appended, and none of them is current.
bool Service::endlessAppendUntouchedTail() const
{
    const QList<quint64> &ids = _endlessPreload.appended;
    const QList<QueueEntry> &entries = _playback.queue().entries();
    if (ids.isEmpty() || entries.size() < ids.size())
        return false;
    const qsizetype start = entries.size() - ids.size();
    for (qsizetype i = 0; i < ids.size(); ++i)
        if (entries[start + i].entryId != ids[i])
            return false;
    return !ids.contains(_playback.currentEntryId());
}

// Ends the current preload. Tracks it appended ahead of time are removed
// again only when they are still untouched at the tail; once playback
// reached them, or the user moved, removed or followed them with other
// entries, they stay as ordinary queue entries.
void Service::dropEndlessPreload()
{
    if (_endlessPreload.active && !_endlessPreload.appended.isEmpty()
        && !endlessPreloadConsumed() && endlessAppendUntouchedTail()) {
        const QList<quint64> ids = _endlessPreload.appended;
        _endlessPreload.appended.clear(); // removals re-enter through the deferred update
        for (auto it = ids.crbegin(); it != ids.crend(); ++it)
            _playback.removeEntry(*it);
        _endlessTail = _endlessPreload.previousTail;
        _endlessRadio = _endlessPreload.previousRadio;
    }
    _endlessPreload = EndlessPreload{};
}

// Runs (deferred) after playback state, queue or endless-setting changes.
// Starts the radio request early once the last queue entry is loaded
// with repeat off, and drops a preload that no longer applies.
void Service::updateEndlessPreload()
{
    if (_endlessPreload.active && !endlessPreloadValid()) {
        const bool waiting = _endlessPreload.waiting;
        dropEndlessPreload();
        // The queue ran out while waiting for a preload that was then
        // invalidated: fall back to the ordinary request for the new state
        // (deferred, so this never recurses through queueExhausted).
        if (waiting && _playback.state() == PlayState::Ended)
            QTimer::singleShot(0, this, &Service::continueEndlessPlayback);
    }
    if (_endlessPreload.active || !_endlessPlayback || !_provider
        || !_provider->capabilities().playback() || shutdownRequested()
        || !_collectionPending.isEmpty() || networkState() == QLatin1String("offline"))
        return;
    const PlayState state = _playback.state();
    if (state != PlayState::Resolving && state != PlayState::Buffering
        && state != PlayState::Playing && state != PlayState::Paused
        && state != PlayState::Seeking)
        return;
    const Queue &queue = _playback.queue();
    const Track *seed = _playback.currentTrack();
    if (!seed || _playback.currentEntryId() == 0 || queue.repeat() != RepeatMode::Off
        || queue.canAdvance())
        return;

    EndlessRead read;
    if (_endlessTail == _playback.currentEntryId())
        read.request = _endlessRadio;
    if (read.request.continuation.isEmpty()) {
        read.request.kind = QStringLiteral("radio");
        read.request.id = seed->id;
    }
    read.generation = _playback.generation();
    read.queueRevision = queue.revision();
    read.epoch = _endlessEpoch;
    read.preloadSerial = ++_endlessPreloadSerial;

    _endlessPreload = EndlessPreload{};
    _endlessPreload.active = true;
    _endlessPreload.serial = read.preloadSerial;
    _endlessPreload.entryId = _playback.currentEntryId();
    _endlessPreload.queueRevision = read.queueRevision;
    _endlessPreload.epoch = read.epoch;
    readEndlessPage(std::move(read));
}

// Appends radio tracks after the ended last entry and continues, then
// remembers the continuation and the batch's last entry as before.
void Service::applyEndlessTracks(const QList<Track> &tracks, const BrowseRequest &next)
{
    _endlessRadio = next;
    _endlessTail = _playback.continueQueue(tracks);
}

void Service::readEndlessPage(EndlessRead read)
{
    const QPointer<Provider> provider(_provider);
    const BrowseRequest request = read.request;
    provider->browse(request, [this, provider, read = std::move(read)](BrowseReply reply) mutable {
        // `preload` marks the reply of the early request for this entry.
        const bool preload = read.preloadSerial != 0 && _endlessPreload.active
            && read.preloadSerial == _endlessPreload.serial;
        const bool failed = !reply.ok || !provider || provider != _provider || shutdownRequested();
        if (preload) {
            const PlayState state = _playback.state();
            const bool loaded = state == PlayState::Resolving || state == PlayState::Buffering
                || state == PlayState::Playing || state == PlayState::Paused
                || state == PlayState::Seeking;
            if (!endlessPreloadValid() || failed || !(loaded || state == PlayState::Ended)) {
                const bool waiting = _endlessPreload.waiting;
                dropEndlessPreload();
                if (waiting && _playback.state() == PlayState::Ended)
                    QTimer::singleShot(0, this, &Service::continueEndlessPlayback);
                return;
            }
        } else if (failed || read.epoch != _endlessEpoch
            || read.generation != _playback.generation() || _playback.state() != PlayState::Ended
            || read.queueRevision != _playback.queue().revision()) {
            return;
        }
        if (!_collectionPending.isEmpty()) {
            if (preload) {
                const bool waiting = _endlessPreload.waiting;
                dropEndlessPreload();
                if (waiting && _playback.state() == PlayState::Ended)
                    QTimer::singleShot(0, this, &Service::continueEndlessPlayback);
            }
            return;
        }

        QSet<QString> queuedIds;
        for (const QueueEntry &entry : _playback.queue().entries())
            queuedIds.insert(entry.track.id);
        QList<Track> tracks;
        for (const BrowseSection &section : reply.page.sections) {
            for (const BrowseItem &item : section.items) {
                if (!item.playable.value_or(true) || queuedIds.contains(item.track.id)
                    || (_songsOnly && actions::hiddenBySongsOnly(item, read.request.kind))
                    || !queueTrackFits(item.track))
                    continue;
                queuedIds.insert(item.track.id);
                tracks.append(item.track);
            }
        }

        // A page may contain only the seed or other queued tracks.
        const QString continuation = reply.page.continuation.value_or(QString());
        const bool canContinue = !continuation.isEmpty() && continuation != read.request.continuation;
        read.request.continuation = canContinue ? continuation : QString();
        if (!tracks.isEmpty()) {
            if (preload && _playback.state() != PlayState::Ended) {
                // Append ahead of time so the next track's audio can be
                // prepared (and crossfaded) before this last entry ends.
                _endlessPreload.previousTail = _endlessTail;
                _endlessPreload.previousRadio = _endlessRadio;
                const QList<quint64> ids = _playback.appendContinuationTracks(tracks);
                if (ids.isEmpty()) {
                    _endlessPreload.tracks = std::move(tracks);
                    _endlessPreload.next = std::move(read.request);
                } else {
                    _endlessPreload.appended = ids;
                    _endlessRadio = std::move(read.request);
                    _endlessTail = ids.last();
                    // Our own append changed the revision.
                    _endlessPreload.queueRevision = _playback.queue().revision();
                }
            } else {
                if (preload)
                    dropEndlessPreload();
                applyEndlessTracks(tracks, read.request);
            }
        } else if (canContinue && --read.pagesLeft > 0) {
            readEndlessPage(std::move(read));
        } else if (preload) {
            // Nothing usable: let the end-of-queue request try as before.
            const bool waiting = _endlessPreload.waiting;
            dropEndlessPreload();
            if (waiting && _playback.state() == PlayState::Ended)
                QTimer::singleShot(0, this, &Service::continueEndlessPlayback);
        }
    });
}

// Track cache wanted set (track_cache.h), in priority order: the current
// track (so the rest of it survives network loss), the next two queue
// entries (instant, offline starts), then the previous one. Downloaded
// tracks are skipped: they already play from disk.
bool Service::canUseOriginalSource(const Track &track) const
{
    return !_songsOnly || _providerMode != QLatin1String("innertube") || track.canPlayOriginalInSongsOnly();
}

void Service::updateTrackCache()
{
    if (!_trackCache)
        return;
    const Queue &queue = _playback.queue();
    QList<Track> wanted;
    QStringList key;
    const auto add = [&](quint64 entryId) {
        const int index = queue.indexOfEntry(entryId);
        if (index < 0)
            return;
        const Track &track = queue.entries().at(index).track;
        if (!canUseOriginalSource(track) || _downloads.isDownloaded(track.id))
            return;
        wanted.append(track);
        key.append(track.id);
    };
    if (const QueueEntry *cur = queue.current())
        add(cur->entryId);
    for (quint64 id : queue.upcoming(2))
        add(id);
    add(queue.peekPrevious());
    const QString joined = key.join(QLatin1Char(','));
    if (joined == _trackCacheKey)
        return;
    _trackCacheKey = joined;
    _trackCache->want(wanted);
}

// Maps write scopes (innertube_write.h) to the first-page browse cache
// keys they made stale, for the account that performed the write.
void Service::invalidateAccountScopes(const QStringList &scopes, const QString &account)
{
    QStringList keys;
    const auto add = [&](const QString &kind, const QString &id) {
        BrowseRequest r;
        r.kind = kind;
        r.id = id;
        keys.append(browseCacheKey(_providerMode, account, r));
    };
    for (const QString &scope : scopes) {
        if (scope.startsWith(QLatin1String("library:"))) {
            const QString sub = scope.mid(8);
            add(QStringLiteral("library"), sub);
            if (sub == QLatin1String("liked"))
                add(QStringLiteral("playlist"), QStringLiteral("VLLM"));
        } else if (scope == QLatin1String("history")) {
            add(QStringLiteral("history"), QString());
        } else if (scope == QLatin1String("home")) {
            // Recommendation feedback: the plain home feed. Chip-filtered
            // homes expire on their own (1 h) and the UI hides the item.
            add(QStringLiteral("home"), QString());
        } else if (scope.startsWith(QLatin1String("playlist:"))) {
            add(QStringLiteral("playlist"), scope.mid(9));
        } else if (scope.startsWith(QLatin1String("artist:"))) {
            add(QStringLiteral("artist"), scope.mid(7));
        }
    }
    // Keys double as scopes: add builds continuation-less
    // requests, whose cache key IS the scope identity.
    _store.removeBrowseCache(keys, keys);
}

// --- Library playlists for the sidebar ----------------------
// One owner (the service) keeps the signed-in user's playlist list warm
// so a sidebar can render on launch without a round trip:
// session loaded (keyring, before verification) -> last known list from
// the browse cache, even if expired (source "cache", instant, offline)
// session verified -> one network refresh (source "network"); the page
// is written under the SAME cache key a UI browse{library, playlists}
// uses, so the UI's own browse is a cache hit
// a write that touches library:playlists -> refresh again
// sign-out / invalid -> list cleared (state "signedOut")
// Each publication broadcasts `libraryPlaylists{state, source, items}` and
// prefetches every item's artwork at the 160 px tier, so sidebar thumbnails
// come from disk. Fenced by the session generation.
void Service::refreshLibraryPlaylists()
{
    const auto session = _account.session();
    if (_libraryPlaylistsToken && _provider)
        _provider->cancel(_libraryPlaylistsToken);
    _libraryPlaylistsToken = 0;
    if (_libraryPlaylistsCacheTicket)
        _store.cancelCacheRead(_libraryPlaylistsCacheTicket);
    _libraryPlaylistsCacheTicket = 0;
    if (!session || !_provider || _account.state() == AccountManager::State::Invalid) {
        const bool changed = !_libraryPlaylists.isEmpty() || _libraryPlaylistsState != QLatin1String("signedOut");
        _libraryPlaylists = {};
        _libraryPlaylistsSource = QStringLiteral("none");
        _libraryPlaylistsState = QStringLiteral("signedOut");
        _libraryPlaylistsGeneration = 0;
        if (changed)
            broadcastEvent(libraryPlaylistsJson());
        return;
    }
    const quint64 generation = session->generation;
    BrowseRequest request;
    request.kind = QStringLiteral("library");
    request.id = QStringLiteral("playlists");
    const QString cacheKey = browseCacheKey(_providerMode, accountNamespace(), request);
    if (_libraryPlaylistsGeneration != generation) {
        _libraryPlaylists = {};
        _libraryPlaylistsGeneration = generation;
    }
    if (_libraryPlaylists.isEmpty()) {
        _libraryPlaylistsState = QStringLiteral("loading");
        _libraryPlaylistsCacheTicket = _store.getBrowseCache(cacheKey, [this, generation](QByteArray json, bool) {
            _libraryPlaylistsCacheTicket = 0;
            const auto current = _account.session();
            if (!current || current->generation != generation || json.isEmpty())
                return;
            if (_libraryPlaylistsSource == QLatin1String("network"))
                return;
            publishLibraryPlaylists(browsePageFromJsonObject(QJsonDocument::fromJson(json).object()),
                                    QStringLiteral("cache"), generation);
        });
    }
    if (!accountVerified())
        return;
    const QPointer<Provider> provider(_provider);
    _libraryPlaylistsToken = provider->browse(request, [this, generation, cacheKey, request](const BrowseReply &reply) {
        _libraryPlaylistsToken = 0;
        const auto current = _account.session();
        if (!current || current->generation != generation)
            return;
        if (!reply.ok) {
            if (_libraryPlaylists.isEmpty()) {
                _libraryPlaylistsState = QStringLiteral("error");
                broadcastEvent(libraryPlaylistsJson());
            }
            return;
        }
        _store.putBrowseCache(cacheKey,
                              QJsonDocument(browsePageToJsonObject(reply.page)).toJson(QJsonDocument::Compact),
                              3600, browseScopeKey(_providerMode, accountNamespace(), request));
        publishLibraryPlaylists(reply.page, QStringLiteral("network"), generation);
    });
}

void Service::publishLibraryPlaylists(const BrowsePage &rawPage, const QString &source, quint64 generation)
{
    BrowsePage page = rawPage;
    if (!page.hasKind) {
        page.hasKind = true;
        page.kind = QStringLiteral("library");
    }
    annotateDownloaded(page, QStringLiteral("playlists"));
    QJsonArray items;
    for (const BrowseSection &section : page.sections) {
        for (const BrowseItem &item : section.items) {
            if (item.track.kind != QLatin1String("playlist")
                || !item.track.id.startsWith(QLatin1String("VL")))
                continue;
            items.append(browseItemToJsonObject(item));
            const QString art = item.track.artworkUrl;
            if (!art.isEmpty())
                _artwork.fetch(art, 160, [](const QString &) {});
        }
    }
    _libraryPlaylists = items;
    _libraryPlaylistsSource = source;
    _libraryPlaylistsState = QStringLiteral("ready");
    _libraryPlaylistsGeneration = generation;
    broadcastEvent(libraryPlaylistsJson());
}

QJsonObject Service::libraryPlaylistsJson() const
{
    return {{QStringLiteral("event"), QStringLiteral("libraryPlaylists")},
            {QStringLiteral("state"), _libraryPlaylistsState},
            {QStringLiteral("source"), _libraryPlaylistsSource},
            {QStringLiteral("items"), _libraryPlaylists}};
}

QString Service::accountNamespace() const
{
    const auto session = _account.session();
    return session ? session->accountHash : QStringLiteral("anon");
}

bool Service::accountVerified() const
{
    return _account.session() != nullptr
        && _account.state() == AccountManager::State::SignedIn;
}

QJsonObject Service::accountJson() const
{
    const qint64 now = QDateTime::currentMSecsSinceEpoch();
    return {{QStringLiteral("state"), _account.stateName()},
            {QStringLiteral("authenticated"), accountVerified()},
            // Secret-free why: "" normally, "signed-out" /
            // "verification-unknown" / "verification-failed" /
            // "verification-timeout" (see AccountManager::reason).
            {QStringLiteral("reason"), _account.reason()},
            // Session upkeep evidence; secret-free.
            {QStringLiteral("sessionRefreshes"), double(_account.refreshCount())},
            {QStringLiteral("lastRefreshAgoSec"),
             _account.lastRefreshMs() > 0 ? double(now - _account.lastRefreshMs()) / 1000.0 : -1.0},
            {QStringLiteral("renewal"), _rotator ? _rotator->diagnostics() : QJsonObject{}},
            {QStringLiteral("signedInForSec"),
             _account.signedInSinceMs() > 0 ? double(now - _account.signedInSinceMs()) / 1000.0 : -1.0},
            {QStringLiteral("persistence"),
             _account.persistenceIsSessionOnly() ? QStringLiteral("session")
                                                  : QStringLiteral("secret-service")}};
}

void Service::publishSoon()
{
    if (!_changedTimer.isActive())
        _changedTimer.start();
}

void Service::syncProviderSession()
{
    if (!_provider)
        return;
    // An Invalid session stays in the manager (the user can replace
    // or sign it out) but is not installed on the provider, so its
    // capabilities and metadata requests are anonymous again.
    const auto session = _account.state() == AccountManager::State::Invalid
        ? std::shared_ptr<const AccountSession>{}
        : _account.session();
    _provider->setSession(session);
    _provider->setSessionVerified(session != nullptr && accountVerified());
}

void Service::beginVerifyEpisode(quint64 generation)
{
    _probeEpisode = generation;
    _probeAttempts = 0;
    _verifyRetryTimer.stop();
    _verifyDeadlineTimer.start(_verifyDeadlineMs);
}

void Service::onVerifyDeadline()
{
    const auto session = _account.session();
    if (!session || _account.state() != AccountManager::State::Verifying
        || session->generation != _probeEpisode)
        return; // episode already concluded (verdict / sign-out won)
    if (_sessionProbeToken && _provider)
        _provider->cancel(_sessionProbeToken);
    _sessionProbeToken = 0;
    failSessionVerification(QStringLiteral("verification-timeout"));
}

void Service::failSessionVerification(const QString &reason)
{
    // Emits sessionChanged (disarming the episode timers and syncing
    // the provider) only when the episode was still Verifying.
    _account.failVerification(reason);
    terminalInvalidCleanup();
}

void Service::terminalInvalidCleanup()
{
    // Manager state is Invalid (session retained there): transition
    // cleanup exactly as on explicit sign-out.
    syncProviderSession();
    clearLikedState();
    ++_cacheEpoch;
    _store.clearCaches();
    failAllPendingSuperseded();
    publishSoon();
}

void Service::startSessionProbe()
{
    const auto session = _account.session();
    if (!session || !_provider)
        return;
    if (_sessionProbeToken) {
        _provider->cancel(_sessionProbeToken);
        _sessionProbeToken = 0;
    }
    const quint64 generation = session->generation;
    if (_account.state() == AccountManager::State::Verifying) {
        if (_probeEpisode != generation)
            beginVerifyEpisode(generation);
        ++_probeAttempts;
    }
    const QPointer<Provider> provider(_provider);
    _sessionProbeToken = provider->probeSession([this, generation](SessionProbe verdict) {
        _sessionProbeToken = 0;
        // Fence: a verdict from before a sign-out/re-sign-in is stale.
        const auto current = _account.session();
        if (!current || current->generation != generation)
            return;
        if (verdict == SessionProbe::Unknown) {
            // Records "verification-unknown" while Verifying; a
            // periodic check on a SignedIn session changes nothing.
            _account.setVerification(SessionProbe::Unknown);
            if (_account.state() != AccountManager::State::Verifying)
                return;
            // Bounded retry inside the episode deadline, then a
            // terminal invalid with a reason — "verifying" must end.
            // A RotateCookies failure never reaches this branch: it
            // is reported in renewal.* only, and the probe verdict
            // above is what decides validity.
            if (_probeEpisode == generation && _probeAttempts < kMaxVerifyAttempts) {
                _verifyRetryTimer.start(kVerifyRetryDelayMs);
                publishSoon();
            } else {
                failSessionVerification(QStringLiteral("verification-failed"));
            }
            return;
        }
        if (verdict == SessionProbe::SignedOut && _rescuedGeneration != generation) {
            // Before accepting "signed out": one renewal attempt, then one
            // re-check. A lapsed short-lived part with a still-valid
            // primary session is renewable; only a second "signed out"
            // (or a failed renewal) ends the session. The
            // episode deadline bounds this wait too.
            _rescuedGeneration = generation;
            _rotator->rescue([this, generation](bool renewed) {
                const auto now = _account.session();
                if (!now || now->generation != generation)
                    return;
                if (renewed) {
                    startSessionProbe();
                    return;
                }
                _account.setVerification(SessionProbe::SignedOut);
                terminalInvalidCleanup();
            });
            return;
        }
        if (verdict == SessionProbe::SignedIn)
            _rescuedGeneration = 0; // a later lapse gets its own rescue
        _account.setVerification(verdict); // emits -> sync + publishSoon
        if (verdict == SessionProbe::SignedIn) {
            startLikedWalk();
        } else if (verdict == SessionProbe::SignedOut) {
            terminalInvalidCleanup();
        }
        publishSoon();
    });
}

void Service::failAllPendingSuperseded()
{
    const auto keys = _pending.keys();
    for (const QString &key : keys)
        failPending(key, QStringLiteral("superseded"), QStringLiteral("Account changed."));
}

// Decorates a browse page (network or cache) just before it is sent:
// `downloaded` from the download index, and the action model (actions.h):
// each item's structural `actions` and `shareUrl`, plus the header's
// `info.actions`. Done at reply time, never cached, so it always reflects
// the current download index; session-dependent availability is not
// baked in here but published separately as snapshot.actions.
void Service::annotateDownloaded(BrowsePage &page, const QString &pageId) const
{
    const QString pageKind = page.kind;
    actions::Context context;
    context.pageKind = pageKind;
    context.playlistEditable = page.info.editable.value_or(false);
    const auto annotateItem = [this, &context](BrowseItem item) {
        const QString id = item.track.id;
        const bool downloaded = !id.isEmpty() && _downloads.isDownloaded(id);
        if (downloaded)
            item.downloaded = true;
        if (downloaded || (_trackCache && !id.isEmpty() && _trackCache->contains(id)))
            item.offline = true;
        item.actions = actions::itemActions(item, context, downloaded);
        const QString url = actions::shareUrl(item.track.kind, id);
        if (!url.isEmpty())
            item.shareUrl = url;
        return item;
    };
    if (pageKind == QLatin1String("track") && page.info.track)
        page.info.track = annotateItem(*page.info.track);
    const QStringList headerActions = actions::pageActions(pageKind, pageId, page.info);
    if (!headerActions.isEmpty()) {
        page.info.actions = headerActions;
        const QString url = actions::shareUrl(pageKind, pageId);
        if (!url.isEmpty())
            page.info.shareUrl = url;
    }
    if (!page.info.isEmpty())
        page.hasInfo = true;
    QVector<BrowseSection> sections;
    if (_songsOnly) {
        for (const BrowseSection &original : page.sections) {
            BrowseSection section = original;
            section.items.clear();
            for (const BrowseItem &item : original.items) {
                if (!actions::hiddenBySongsOnly(item, pageKind))
                    section.items.append(item);
            }
            if (!section.items.isEmpty())
                sections.append(std::move(section));
        }
    } else {
        sections = page.sections;
    }
    for (BrowseSection &section : sections) {
        for (BrowseItem &item : section.items)
            item = annotateItem(item);
    }
    page.sections = std::move(sections);
    page.hasSections = true;
}

// Liked-state seeding/annotation. The parser
// already extracts likeStatus extras from row menus; verified
// browse replies seed the known map from them, and items the map
// knows as liked gain liked:true at reply time (never cached).
void Service::annotateLiked(BrowsePage &page)
{
    if (!accountVerified())
        return;
    for (BrowseSection &section : page.sections) {
        for (BrowseItem &item : section.items) {
            const QString id = item.track.id;
            if (!id.isEmpty()) {
                QString status = item.likeStatus.value_or(QString());
                if (const auto written = _ratingWritten.constFind(id); written != _ratingWritten.constEnd()) {
                    status = written.value();
                    item.likeStatus = status;
                }
                if (status == QLatin1String("like") || status == QLatin1String("dislike")
                    || status == QLatin1String("indifferent")) {
                    _likedKnown.insert(id, status == QLatin1String("like"));
                    if (status == QLatin1String("dislike"))
                        _dislikedKnown.insert(id);
                    else
                        _dislikedKnown.remove(id);
                }
                if (_likedKnown.value(id, false))
                    item.liked = true;
                if (_dislikedKnown.contains(id))
                    item.disliked = true;
            }
        }
    }
}

// A confirmed rating write (setLiked or like): the known maps, and the
// session override that outranks cached pages. Bounded: oldest entries
// beyond 4096 are forgotten (they then fall back to page state).
void Service::noteRating(const QString &videoId, const QString &status)
{
    _likedKnown.insert(videoId, status == QLatin1String("like"));
    if (status == QLatin1String("dislike"))
        _dislikedKnown.insert(videoId);
    else
        _dislikedKnown.remove(videoId);
    if (_ratingWritten.size() >= 4096 && !_ratingWritten.contains(videoId))
        _ratingWritten.erase(_ratingWritten.begin());
    _ratingWritten.insert(videoId, status);
}

void Service::clearLikedState()
{
    if (_likedWalk && _likedWalk->token && _provider)
        _provider->cancel(_likedWalk->token);
    _likedWalk.reset();
    _likedKnown.clear();
    _dislikedKnown.clear();
    _ratingWritten.clear();
    _likedWalkComplete = false;
    _likedWalkGeneration = 0;
}

// Bounded VLLM walk on the verified transition: the playlist browse
// shape (browseId VLLM) through the shared collection walker with
// its 45 s / 128-page budgets. Only a complete walk marks ids and
// sets the known-false flag for unwalked tracks; a failed walk
// leaves any already-seeded entries untouched and the flag unset.
void Service::startLikedWalk()
{
    if (!accountVerified() || !_provider)
        return;
    const auto session = _account.session();
    if (!session)
        return;
    const quint64 generation = session->generation;
    if (_likedWalk && _likedWalkGeneration == generation)
        return;
    if (_likedWalkComplete && _likedWalkGeneration == generation)
        return;
    auto walk = std::make_shared<CollectionWalk>();
    walk->internal = true;
    walk->first.kind = QStringLiteral("playlist");
    walk->first.id = QStringLiteral("VLLM");
    walk->maxTracks = kMaxQueueEntries;
    _likedWalk = walk;
    _likedWalkGeneration = generation;
    walk->done = [this, generation](const QList<Track> &tracks, const QString &error) {
        _likedWalk.reset();
        const auto current = _account.session();
        if (!current || current->generation != generation
            || _account.state() != AccountManager::State::SignedIn)
            return;
        if (!error.isEmpty())
            return; // incomplete walk: snapshot.liked stays absent
        for (const Track &track : tracks)
            _likedKnown.insert(track.id, true);
        _likedWalkComplete = true;
        publishSoon();
    };
    enumerateCollection(QString(), 0, walk);
}

// Total songs for an artist page: the header carries no count, so
// walk the Top-songs see-all page (the section whose more target is
// an MPAD artist list) with the shared bounded walker, dedupe by
// track id, cache 1 h, and broadcast artistTrackCount. One walk per
// artist at a time (placeholder entry dedupes cache checks and
// settles); failures are silent — the UI keeps its plain label.
void Service::maybeStartArtistSongCount(const QString &browseId, const BrowsePage &page)
{
    if (browseId.isEmpty() || !_provider || _artistCountWalks.contains(browseId))
        return;
    QString targetId;
    QString targetParams;
    for (const BrowseSection &section : page.sections) {
        if (!section.more)
            continue;
        const QString id = section.more->id;
        const QString moreKind = section.more->kind;
        const bool pageTarget = moreKind == QLatin1String("page") && id.startsWith(QStringLiteral("MPAD"));
        const bool playlist = moreKind == QLatin1String("playlist") && id.startsWith(QStringLiteral("VL"));
        if (!pageTarget && !playlist)
            continue;
        bool hasTracks = false;
        for (const BrowseItem &item : section.items) {
            if (item.track.kind == QLatin1String("track")) {
                hasTracks = true;
                break;
            }
        }
        if (!hasTracks)
            continue;
        targetId = id;
        targetParams = section.more->params.value_or(QString());
        break;
    }
    if (targetId.isEmpty())
        return;
    _artistCountWalks.insert(browseId, {});
    const QByteArray tuple = QJsonDocument(QJsonArray{
        QStringLiteral("artist-song-count-v1"), browseId})
        .toJson(QJsonDocument::Compact);
    const QString cacheKey = QString::fromLatin1(
        QCryptographicHash::hash(tuple, QCryptographicHash::Sha256).toHex());
    _store.getBrowseCache(cacheKey,
        [this, browseId, targetId, targetParams, cacheKey](QByteArray json, bool) {
            auto it = _artistCountWalks.find(browseId);
            if (it == _artistCountWalks.end())
                return;
            if (!json.isEmpty()) {
                const int count = QJsonDocument::fromJson(json).object()
                                      .value(QStringLiteral("count")).toInt(-1);
                _artistCountWalks.remove(browseId);
                if (count >= 0)
                    broadcastEvent({{QStringLiteral("event"), QStringLiteral("artistTrackCount")},
                                    {QStringLiteral("browseId"), browseId},
                                    {QStringLiteral("count"), count}});
                return;
            }
            if (!_provider || it->walk) {
                if (!_provider)
                    _artistCountWalks.remove(browseId);
                return;
            }
            auto walk = std::make_shared<CollectionWalk>();
            walk->internal = true;
            const bool playlistTarget = targetId.startsWith(QStringLiteral("VL"));
            walk->first.kind = playlistTarget ? QStringLiteral("playlist") : QStringLiteral("page");
            walk->first.id = targetId;
            walk->first.params = playlistTarget ? QString() : targetParams;
            walk->maxTracks = 6000;
            it->walk = walk;
            walk->done = [this, browseId, cacheKey, walk](const QList<Track> &tracks,
                                                          const QString &error) {
                auto wit = _artistCountWalks.find(browseId);
                if (wit == _artistCountWalks.end() || wit->walk != walk)
                    return;
                _artistCountWalks.remove(browseId);
                if (!error.isEmpty())
                    return;
                QSet<QString> ids;
                for (const Track &track : tracks) {
                    if (!track.id.isEmpty())
                        ids.insert(track.id);
                }
                const int count = ids.size();
                _store.putBrowseCache(cacheKey,
                    QJsonDocument(QJsonObject{{QStringLiteral("count"), count}})
                        .toJson(QJsonDocument::Compact),
                    3600);
                broadcastEvent({{QStringLiteral("event"), QStringLiteral("artistTrackCount")},
                                {QStringLiteral("browseId"), browseId},
                                {QStringLiteral("count"), count}});
            };
            enumerateCollection(QString(), 0, walk);
        });
}

// Lyrics result -> file text: LRC with [ti]/[ar]/[al]/[length] tags when
// synced, plain lines otherwise. Shared by the embedded tag and the
// optional sidecar (one format everywhere). Empty when there are none.
static QString lyricsFileText(const QJsonObject &result, const Track &track, bool *synced)
{
    if (synced)
        *synced = false;
    if (result.isEmpty() || result.value(QStringLiteral("source")).toString() == QLatin1String("none"))
        return {};
    vb::lyrics::Candidate candidate;
    for (const QJsonValue &value : result.value(QStringLiteral("lines")).toArray()) {
        if (!value.isObject())
            continue;
        const QJsonObject line = value.toObject();
        candidate.lines.append(vb::lyrics::Line{line.value(QStringLiteral("t")).toDouble(),
                                                line.value(QStringLiteral("x")).toString()});
    }
    if (candidate.lines.isEmpty()) {
        for (const QString &row : result.value(QStringLiteral("text")).toString().split(QLatin1Char('\n'))) {
            if (!row.trimmed().isEmpty())
                candidate.lines.append(vb::lyrics::Line{0, row.trimmed()});
        }
    }
    if (candidate.lines.isEmpty())
        return {};
    candidate.synced = result.value(QStringLiteral("synced")).toBool() && !result.value(QStringLiteral("lines")).toArray().isEmpty();
    if (synced)
        *synced = candidate.synced;
    return candidate.synced ? vb::lyrics::toLrc(candidate, track.title, track.artist, track.album, track.durationSec)
                            : vb::lyrics::toLrc(candidate);
}

void Service::writeDownloadLyricsSidecar(const Track &track, const QJsonObject &result)
{
    if (result.isEmpty() || result.value(QStringLiteral("source")).toString() == QLatin1String("none"))
        return;
    const auto local = _downloads.localFilePath(track.id);
    if (!local)
        return;
    vb::lyrics::Candidate candidate;
    for (const QJsonValue &value : result.value(QStringLiteral("lines")).toArray()) {
        if (!value.isObject())
            continue;
        const QJsonObject line = value.toObject();
        candidate.lines.append(vb::lyrics::Line{line.value(QStringLiteral("t")).toDouble(),
                                                line.value(QStringLiteral("x")).toString()});
    }
    if (candidate.lines.isEmpty()) {
        for (const QString &row : result.value(QStringLiteral("text")).toString().split(QLatin1Char('\n'))) {
            if (!row.trimmed().isEmpty())
                candidate.lines.append(vb::lyrics::Line{0, row.trimmed()});
        }
    }
    if (candidate.lines.isEmpty())
        return;
    candidate.synced = result.value(QStringLiteral("synced")).toBool() && !result.value(QStringLiteral("lines")).toArray().isEmpty();
    const QString content = candidate.synced
        ? vb::lyrics::toLrc(candidate, track.title, track.artist, track.album, track.durationSec)
        : vb::lyrics::toLrc(candidate);
    const QString target = lyricsSidecarBase(*local) + (candidate.synced ? QStringLiteral(".lrc") : QStringLiteral(".txt"));
    const QByteArray bytes = content.toUtf8();
    if (QFileInfo::exists(target)) {
        // Never overwrite an existing sidecar, differing or not.
        return;
    }
    const QString parent = QFileInfo(target).absolutePath();
    if (!parent.isEmpty() && !QFileInfo::exists(parent) && !QDir().mkpath(parent))
        return;
    // Synchronous by design (see service.h): this is one small text
    // file written atomically, on the completion of a download.
    QSaveFile out(target);
    if (!out.open(QIODevice::WriteOnly) || out.write(bytes) != bytes.size()) {
        out.cancelWriting();
        return;
    }
    out.commit();
}

void Service::persistSettings()
{
    // The shell's shared state file is the settings store; the old
    // SQLite copy is only read once, for migration.
    if (_shellSettings)
        _shellSettings->save(_settings);
}

void Service::scheduleQueuePersist()
{
    _queuePersistTimer.start();
}

void Service::persistQueue()
{
    // The current entry's position travels with the queue, so the next
    // launch resumes there (PlaybackCoordinator::restoreQueue).
    QJsonObject queue = _playback.queue().queueJson();
    if (_playback.queue().current())
        queue.insert(QStringLiteral("positionSec"), _playback.positionSec());
    _store.saveQueue(queue);
}

void Service::begin()
{
    const int configuredIdleMs = qEnvironmentVariableIntValue("VB_YT_MUSIC_IDLE_MS");
    const int defaultIdleMs = _ownerMode ? 10000 : 180000;
    _idleTimer.setInterval(configuredIdleMs > 0 ? configuredIdleMs : defaultIdleMs);
    _store.start();
    _store.loadState([this](Store::Restored restored) {
        if (shutdownRequested())
            return;
        _storeAvailable = restored.available;
        // Settings: the "ytMusic" section of $VIBRANIUM_STATE/shell.jsonc.
        // First start after the move: migrate the SQLite settings once.
        bool shellOk = false;
        const QJsonObject fromShell = _shellSettings->load(&shellOk);
        if (!fromShell.isEmpty()) {
            _settings = fromShell;
        } else if (restored.ok && !restored.settings.isEmpty()) {
            _settings = restored.settings;
            if (shellOk)
                persistSettings();
        }
        bool droppedLegacySetting = false;
        if (!_settings.take(QStringLiteral("discordApplicationId")).isUndefined())
            droppedLegacySetting = true;
        if (!_settings.take(QStringLiteral("keepPlayingOnShellRestart")).isUndefined())
            droppedLegacySetting = true;
        if (droppedLegacySetting)
            persistSettings();
        if (restored.ok) {
            if (restored.queueRestored)
                _playback.restoreQueue(std::move(restored.queue), restored.positionSec);
        }
        applySettings(_settings);
        // Restore a persisted account session (if any) and verify it
        // once per start. loadPersisted emits sessionChanged, which
        // already syncs the provider; sync is idempotent.
        _account.loadPersisted();
        syncProviderSession();
        if (_account.session() && _account.state() != AccountManager::State::Invalid)
            startSessionProbe();
        // Spawn the output now, not on first play: the stream node
        // must exist (and its channelVolumes synced) before the
        // presentation spawns, or the volume slider would mirror
        // the no-output placeholder 1.0 until playback starts.
        _playback.startAudio(_audioMode);
        _initialized = true;
        setLifecycle(Lifecycle::Ready);
        emit ready();
        refreshIdle();
        publishChanged();
    });
}

void Service::clientDisconnected(const QString &clientId)
{
    _mpris.refreshCanRaise();
    QList<QString> keys;
    for (auto it = _pending.cbegin(); it != _pending.cend(); ++it) {
        if (it.value().clientId == clientId)
            keys.append(it.key());
    }
    for (const QString &key : keys) {
        Pending p = takePending(key);
        if (p.cancel)
            p.cancel();
    }
    refreshIdle();
}

void Service::stdoutDisconnected()
{
    _eventSender = {};
    _stdoutAttached = false;
    clientDisconnected(QStringLiteral("stdout"));
}

bool Service::isPlayingLike() const
{
    const PlayState s = _playback.state();
    return s == PlayState::Playing || s == PlayState::Buffering
        || s == PlayState::Resolving || s == PlayState::Seeking;
}

void Service::setPresentationAttached(bool attached)
{
    if (_presentationAttached == attached)
        return;
    _presentationAttached = attached;
    refreshIdle();
}

bool Service::hasOwnerHold() const
{
    const bool attached = _stdoutAttached || (_ownerMode && _presentationAttached);
    return attached || isPlayingLike() || _playback.state() == PlayState::Paused
        || _playback.queue().length() > 0 || !_pending.isEmpty()
        || _downloadsBusy || _tray.registered();
}

void Service::refreshIdle()
{
    if (!_initialized || shutdownRequested())
        return;
    const bool attached = _stdoutAttached || (_ownerMode && _presentationAttached);
    // Owner mode never idles out while work or a deliberate hold
    // exists: a window, playback, a resumable queue (playing, paused,
    // stopped or restored), pending work, a transfer or an active tray.
    // With none of those, the owner can write its checkpoint and exit;
    // the next open starts cold and restores the queue.
    const bool busy = attached || isPlayingLike() || !_pending.isEmpty()
        || _downloadsBusy;
    const bool holds = _ownerMode
        ? busy || _playback.state() == PlayState::Paused
            || _playback.queue().length() > 0 || _tray.registered()
        : busy;
    if (holds) {
        _idleTimer.stop();
        setLifecycle(Lifecycle::Active);
        return;
    }
    setLifecycle(Lifecycle::Idle);
    _idleTimer.start();
}

void Service::checkIdle()
{
    if (_ownerMode)
        persistQueue(); // checkpoint before the process exits
    requestQuit();
}

void Service::requestQuit(bool announce)
{
    if (shutdownRequested())
        return;
    setLifecycle(Lifecycle::ShuttingDown);
    _discord.setEnabled(false);
    if (!announce) {
        emit quitRequested();
        return;
    }
    // Tell the in-process facade this is a deliberate quit (tray / MPRIS /
    // `shutdown`), not a crash: it stops accepting work and closes.
    broadcastEvent({{QStringLiteral("event"), QStringLiteral("quitting")}});
    emit quitRequested();
}

bool Service::frontendConnected() const
{
    return _ownerMode || _stdoutAttached;
}

void Service::activateFrontend()
{
    if (shutdownRequested())
        return;
    if (_ownerMode) {
        if (_activateSink)
            _activateSink();
    } else if (frontendConnected()) {
        broadcastEvent({{QStringLiteral("event"), QStringLiteral("activateRequested")}});
    }
    refreshIdle();
}

void Service::broadcastEvent(QJsonObject event)
{
    if (!_eventSender)
        return;
    _eventSender(event);
}

QJsonObject Service::currentSnapshot() const
{
    QJsonObject snap = _playback.snapshot();
    QJsonObject track = snap.value(QStringLiteral("track")).toObject();
    bool trackAnnotated = false;
    if (!_currentArtworkPath.isEmpty()
        && track.value(QStringLiteral("artworkUrl")).toString() == _currentArtworkUrl) {
        track.insert(QStringLiteral("artworkPath"), _currentArtworkPath);
        trackAnnotated = true;
    }
    // Local-file playback marker (offline-first resolution above):
    // lets the player panel badge tracks playing from the download
    // index, mirroring the browse annotation.
    const QString trackId = track.value(QStringLiteral("id")).toString();
    if (!trackId.isEmpty() && _downloads.isDownloaded(trackId)) {
        track.insert(QStringLiteral("downloaded"), true);
        trackAnnotated = true;
    }
    if (trackAnnotated)
        snap.insert(QStringLiteral("track"), track);
    snap.insert(QStringLiteral("lifecycle"), lifecycle());
    snap.insert(QStringLiteral("providerMode"), _providerMode);
    // Provider-wide capabilities travel with every snapshot: they change
    // only on provider or account transitions, which publish. The
    // top-level "authenticated" is the verified state (secret-free);
    // capabilities.account reports the installed session, and the
    // "account" object carries state/persistence for the frontend.
    const QJsonObject caps = _provider ? _provider->capabilities().toJson() : QJsonObject{};
    snap.insert(QStringLiteral("capabilities"), caps);
    snap.insert(QStringLiteral("authenticated"), accountVerified());
    // Frozen heart contract: `liked` is present only for a verified
    // session whose state for the current track is known (map hit,
    // or a completed VLLM walk making unwalked tracks known-false).
    if (accountVerified()) {
        const auto known = _likedKnown.constFind(trackId);
        if (!trackId.isEmpty() && known != _likedKnown.constEnd())
            snap.insert(QStringLiteral("liked"), known.value());
        else if (!trackId.isEmpty() && _likedWalkComplete)
            snap.insert(QStringLiteral("liked"), false);
        // Thumbs-down state, present only when known disliked.
        if (!trackId.isEmpty() && _dislikedKnown.contains(trackId))
            snap.insert(QStringLiteral("disliked"), true);
    }
    // Action availability (actions.h): the UI shows an entry only when
    // the object lists it AND this map says it is available now.
    actions::State actionState;
    actionState.playback = caps.value(QStringLiteral("playback")).toBool();
    actionState.downloads = !_downloads.downloadDir().isEmpty();
    actionState.online = networkState() != QLatin1String("offline");
    snap.insert(QStringLiteral("network"), networkState());
    actionState.accountWrites = caps.value(QStringLiteral("accountWrites")).toBool() && accountVerified();
    actionState.signInAvailable = caps.value(QStringLiteral("signInAvailable")).toBool(
        _providerMode == QLatin1String("innertube"));
    snap.insert(QStringLiteral("actions"), actions::availability(actionState));
    snap.insert(QStringLiteral("account"), accountJson());
    return snap;
}

QJsonObject Service::snapshot() const
{
    return currentSnapshot();
}

void Service::publishMpris(const QJsonObject &snap)
{
    _mpris.publish(snap.toVariantMap(), _playback.queue().canAdvance(),
                   _playback.queue().canGoBack());
    const QJsonObject track = snap.value(QStringLiteral("track")).toObject();
    _tray.setPlaying(_playback.state() == PlayState::Playing);
    const QString title = track.value(QStringLiteral("title")).toString();
    const QString artist = track.value(QStringLiteral("artist")).toString();
    _tray.setTitle(title.isEmpty() ? QStringLiteral("YouTube Music")
                   : artist.isEmpty() ? title : artist + QStringLiteral(" - ") + title);
}

void Service::updateCurrentArtwork(const QString &url)
{
    if (_currentArtworkUrl == url)
        return;
    if (_currentArtworkRequest)
        _artwork.cancel(_currentArtworkRequest);
    _currentArtworkUrl = url;
    _currentArtworkPath.clear();
    const quint64 ticket = ++_currentArtworkTicket;
    _currentArtworkRequest = url.isEmpty() ? 0
        : _artwork.fetch(url, 512, [this, ticket](const QString &path) {
            if (ticket != _currentArtworkTicket || path == _currentArtworkPath)
                return;
            _currentArtworkPath = path;
            if (!_changedTimer.isActive())
                _changedTimer.start();
        });
}

void Service::publishChanged()
{
    const QJsonObject snap = currentSnapshot();
    const Track track = Track::fromJson(snap.value(QStringLiteral("track")).toObject());
    // Lyrics automation: a changed published current track (entry id,
    // track id and fields) re-points the LyricsManager exactly once;
    // republishes of the same snapshot (anchors) do not re-trigger it.
    {
        const quint64 entry = static_cast<quint64>(snap.value(QStringLiteral("entryId")).toDouble());
        if (entry != 0 || !track.id.isEmpty()) {
            const QString identity = QString::number(entry) + QLatin1Char('|') + track.id
                + QLatin1Char('|') + track.title + QLatin1Char('|') + track.artist
                + QLatin1Char('|') + track.album + QLatin1Char('|') + QString::number(track.durationSec);
            if (identity != _lyricsTrackIdentity) {
                _lyricsTrackIdentity = identity;
                _lyrics.trackChanged(track);
            }
        } else {
            _lyricsTrackIdentity.clear();
        }
    }
    // Trivial local play tracking for the Local home shelves
    // (throttled + persisted inside the library).
    if (_local && !track.id.isEmpty())
        _local->notePlay(track.id, snap.value(QStringLiteral("positionSec")).toDouble(),
                         track.durationSec,
                         snap.value(QStringLiteral("state")).toString()
                             == QLatin1String("playing"));
    updateCurrentArtwork(snap.value(QStringLiteral("track")).toObject()
                             .value(QStringLiteral("artworkUrl")).toString());
    broadcastEvent({{QStringLiteral("event"), QStringLiteral("changed")},
                    {QStringLiteral("snapshot"), snap}});
    publishMpris(snap);
    _discord.publish(snap);
}

Service::Pending Service::takePending(const QString &key)
{
    Pending p = _pending.take(key);
    if (!p.replaceKey.isEmpty() && _byReplaceKey.value(p.replaceKey) == key)
        _byReplaceKey.remove(p.replaceKey);
    if (_collectionPending == key) {
        _collectionPending.clear();
        _collectionTimer.stop();
    }
    return p;
}

bool Service::pendingCurrent(const QString &key, quint64 ticket) const
{
    const auto it = _pending.constFind(key);
    return it != _pending.cend() && it->ticket == ticket;
}

void Service::setPendingCancel(const QString &key, quint64 ticket,
                               std::function<void()> cancel)
{
    const auto it = _pending.find(key);
    if (it != _pending.end() && it->ticket == ticket)
        it->cancel = std::move(cancel);
    else if (cancel)
        cancel();
}

void Service::settle(const QString &key, quint64 ticket, const vb::ipc::Reply &reply)
{
    if (!pendingCurrent(key, ticket))
        return;
    Pending p = takePending(key);
    p.sender(p.id, reply);
    refreshIdle();
}

void Service::settleBrowse(const QString &key, quint64 ticket, const BrowseCommandReply &reply)
{
    if (!pendingCurrent(key, ticket))
        return;
    Pending p = takePending(key);
    if (p.browseSender)
        p.browseSender(p.id, reply);
    else if (p.sender)
        p.sender(p.id, browseCommandReplyToReply(reply));
    refreshIdle();
}

void Service::failPending(const QString &key, const QString &code, const QString &message)
{
    Pending p = takePending(key);
    if (!p.sender && !p.browseSender)
        return;
    if (p.cancel)
        p.cancel();
    if (p.browseSender)
        p.browseSender(p.id, BrowseCommandReply::failure(code, message));
    else
        p.sender(p.id, vb::ipc::Reply::fail(code, message));
    refreshIdle();
}

void Service::cancelCollection()
{
    if (!_collectionPending.isEmpty())
        failPending(_collectionPending, QStringLiteral("superseded"),
                    QStringLiteral("Superseded by a newer playback action."));
}

// Shared bounded collection walker for playCollection and
// downloadCollection. Budgets are exactly the historical Play All ones:
// a 45-second deadline, at most 128 pages, repeat-token detection and
// the queue track limits. `done` fires once at the terminal step; a
// superseded pending stops the walk silently (its reply already went).
void Service::enumerateCollection(const QString &key, quint64 ticket,
                                  std::shared_ptr<CollectionWalk> walk)
{
    if (!walk->internal && !pendingCurrent(key, ticket))
        return;
    const auto reject = [walk](const QString &message) {
        if (walk->done)
            walk->done({}, message);
    };
    if (walk->deadline.hasExpired() || walk->seen.size() >= 128) {
        reject(QStringLiteral("The collection could not be loaded within its request limits."));
        return;
    }
    walk->seen.insert(walk->continuation);
    const QPointer<Provider> provider(_provider);
    BrowseRequest page = walk->first;
    page.continuation = walk->continuation;
    const quint64 token = provider->browse(page, [this, key, ticket, walk](BrowseReply reply) {
        if (!walk->internal && !pendingCurrent(key, ticket))
            return;
        const auto reject = [walk](const QString &message) {
            if (walk->done)
                walk->done({}, message);
        };
        if (!reply.ok) {
            reject(reply.error.message);
            return;
        }
        const bool radio = walk->first.kind == QLatin1String("radio");
        for (const BrowseSection &section : reply.page.sections) {
            for (const BrowseItem &item : section.items) {
                // Listable-only rows (no identity, provider-greyed) never enter the queue.
                if (!item.playable.value_or(true)
                    || (radio && _songsOnly && actions::hiddenBySongsOnly(item, walk->first.kind)))
                    continue;
                const Track track = item.track;
                if (track.kind != QLatin1String("track") || !track.isValid())
                    continue;
                if (walk->tracks.size() >= walk->maxTracks || !queueTrackFits(track)) {
                    reject(QStringLiteral("The complete collection exceeds the queue limits."));
                    return;
                }
                walk->tracks.append(track);
            }
        }
        // A mix starts from the provider's initial queue, as on the
        // browse-and-play path. Its continuation can be open-ended.
        walk->continuation = radio ? QString()
            : reply.page.continuation.value_or(QString());
        if (!walk->continuation.isEmpty()) {
            if (walk->seen.contains(walk->continuation)) {
                reject(QStringLiteral("The provider repeated a pagination token."));
                return;
            }
            QMetaObject::invokeMethod(this, [this, key, ticket, walk] {
                enumerateCollection(key, ticket, walk);
            }, Qt::QueuedConnection);
            return;
        }
        if (walk->done)
            walk->done(walk->tracks, {});
    });
    if (token) {
        if (walk->internal) {
            walk->token = token;
        } else {
            setPendingCancel(key, ticket, [provider, token] {
                if (provider)
                    provider->cancel(token);
            });
        }
    }
}

bool Service::pendingAtClientLimit(const QString &clientId) const
{
    int count = 0;
    for (auto it = _pending.begin(); it != _pending.end(); ++it) {
        if (it.value().clientId == clientId && ++count >= kMaxPendingIpcPerClientLimit)
            return true;
    }
    return false;
}

int Service::workerCount() const
{
    int count = _http.activeCount();
    count += _store.workerCount();
    count += _artwork.workerCount();
    if (_provider != nullptr)
        count += _provider->workerCount();
    count += _downloads.workerCount();
    count += _lyrics.workerCount();
    count += _playback.workerCount();
    if (_trackCache != nullptr)
        count += _trackCache->workerCount();
    if (_local != nullptr)
        count += _local->workerCount();
    return count;
}

QJsonObject Service::diagnostics() const
{
    QJsonObject d;
    d.insert(QStringLiteral("lifecycle"), lifecycle());
    d.insert(QStringLiteral("uptimeSec"),
             _uptime.elapsed() / 1000);
    d.insert(QStringLiteral("state"), stateName(_playback.state()));
    d.insert(QStringLiteral("audioBackend"), _playback.audioBackend());
    d.insert(QStringLiteral("bufferedMs"), _playback.bufferedMs());
    d.insert(QStringLiteral("underruns"), double(_playback.underruns()));
    d.insert(QStringLiteral("httpActive"), _http.activeCount());
    d.insert(QStringLiteral("httpQueued"), _http.queuedCount());
    d.insert(QStringLiteral("artworkDiskBytes"), double(_artwork.diskBytes()));
    const QString storeError = _store.lastError();
    d.insert(QStringLiteral("storeError"), storeError);
    d.insert(QStringLiteral("socketListening"), false);
    d.insert(QStringLiteral("socketClients"), 0);
    d.insert(QStringLiteral("stdoutAttached"), _stdoutAttached);
    d.insert(QStringLiteral("pendingIpc"), _pending.size());
    d.insert(QStringLiteral("account"), accountJson());
    if (_provider) {
        d.insert(QStringLiteral("capabilities"), _provider->capabilities().toJson());
        d.insert(QStringLiteral("provider"), _provider->diagnostics());
        d.insert(QStringLiteral("media"), _playback.lastMediaFailure());
        d.insert(QStringLiteral("crossfade"), _playback.crossfadeDiagnostics());
        d.insert(QStringLiteral("session"), QJsonObject{
            {QStringLiteral("daemon"), false},
            {QStringLiteral("unit"), QString()},
            {QStringLiteral("independent"), false},
            {QStringLiteral("staleBuild"), false}});
        d.insert(QStringLiteral("audio"), _playback.outputDiagnostics());
        if (_trackCache)
            d.insert(QStringLiteral("trackCache"), _trackCache->diagnostics());
    }
    QJsonObject categories;
    categories.insert(QStringLiteral("backend"), lifecycle() == QLatin1String("failed")
                                                     ? QStringLiteral("failed")
                                                     : QStringLiteral("ok"));
    categories.insert(QStringLiteral("ffmpeg"), QStringLiteral("ok"));
    categories.insert(QStringLiteral("pipewire"), _playback.outputState());
    categories.insert(QStringLiteral("database"),
                      !_initialized ? QStringLiteral("initializing")
                      : _storeAvailable && (storeError.isEmpty() || storeError == QLatin1String("ok"))
                          ? QStringLiteral("ok") : QStringLiteral("degraded"));
    categories.insert(QStringLiteral("provider"),
                      _providerMode == QLatin1String("fixture")
                          ? QStringLiteral("fixture")
                          : QStringLiteral("innertube"));
    // Secret-free account state name only (signedOut maps to the
    // historical "anonymous" category value).
    categories.insert(QStringLiteral("authentication"),
                      _account.state() == AccountManager::State::SignedOut
                          ? QStringLiteral("anonymous")
                          : _account.state() == AccountManager::State::SignedIn
                              ? QStringLiteral("signed-in")
                              : _account.state() == AccountManager::State::Invalid
                                  ? QStringLiteral("invalid")
                                  : QStringLiteral("verifying"));
    categories.insert(QStringLiteral("artwork"), QStringLiteral("ok"));
    categories.insert(QStringLiteral("mpris"),
                      _mpris.registered() ? QStringLiteral("ok") : QStringLiteral("unavailable"));
    categories.insert(QStringLiteral("tray"),
                      _tray.registered() ? QStringLiteral("ok") : QStringLiteral("unavailable"));
    categories.insert(QStringLiteral("ipc"), QStringLiteral("ok"));
    d.insert(QStringLiteral("categories"), categories);
    return d;
}

BrowseCommandReply Service::handleBrowse(const BrowseCommandRequest &request, const QJsonValue &id,
                                         const BrowseResponseSender &sender, const QString &clientId)
{
    refreshIdle();
    if (!(id.isString() ? !id.toString().isEmpty() && id.toString().size() <= 128
                        : id.isDouble() && id.toInteger(-1) >= 0 && id.toInteger() <= kMaxJsonId))
        return BrowseCommandReply::failure(QStringLiteral("invalid-argument"),
                                           QStringLiteral("Invalid request id."));
    const QString key = pendingKey(clientId, id);
    if (_pending.contains(key))
        return BrowseCommandReply::pendingReply();
    if (shutdownRequested())
        return BrowseCommandReply::failure(QStringLiteral("backend-stopping"),
                                           QStringLiteral("The backend is shutting down."));

    const QString kind = request.kind;
    const QString bid = request.browseId;
    const QString query = request.query;
    const QString continuation = request.continuation;
    const QString params = request.params;
    const QString sub = request.sub;
    QString replaceKey = request.replaceKey;
    const QString fallback = QStringLiteral("browse:") + kind + QLatin1Char(':')
        + (kind == QLatin1String("search") ? query
           : kind == QLatin1String("library") ? sub : bid);
    // Without a key from the caller, a repeat of the same read replaces the
    // earlier one.
    if (!request.replaceKeyProvided)
        replaceKey = fallback;
    const bool detail = kind == QLatin1String("album") || kind == QLatin1String("artist")
        || kind == QLatin1String("playlist") || kind == QLatin1String("podcast");
    const bool needsId = detail || kind == QLatin1String("page") || kind == QLatin1String("radio")
        || kind == QLatin1String("track") || kind == QLatin1String("trackMetadata")
        || kind == QLatin1String("episode") || kind == QLatin1String("credits")
        || kind == QLatin1String("playlistSuggestions");
    const bool libraryOrHistory = kind == QLatin1String("library") || kind == QLatin1String("history")
        || kind == QLatin1String("playlistSuggestions");
    const bool librarySubValid = sub == QLatin1String("liked")
        || sub == QLatin1String("playlists") || sub == QLatin1String("albums")
        || sub == QLatin1String("artists") || sub == QLatin1String("songs")
        || sub == QLatin1String("subscriptions") || sub == QLatin1String("podcasts")
        || sub == QLatin1String("channels") || sub == QLatin1String("episodes")
        || sub == QLatin1String("newEpisodes");
    if (bid.size() > 512 || query.size() > 512 || continuation.size() > 16384
        || params.size() > 1024 || replaceKey.size() > 1024 || request.url.size() > 8192
        || kind.size() > 32 || sub.size() > 32 || (needsId && bid.isEmpty())
        || (kind == QLatin1String("library") && !librarySubValid))
        return BrowseCommandReply::failure(QStringLiteral("invalid-argument"),
                                           QStringLiteral("Invalid read arguments."));
    if (libraryOrHistory && !accountVerified())
        return BrowseCommandReply::failure(QStringLiteral("authentication-required"),
                                           QStringLiteral("Sign in to view your library and history."));
    if (!replaceKey.isEmpty()) {
        replaceKey = clientReplaceKey(clientId, replaceKey);
        const QString prior = _byReplaceKey.value(replaceKey);
        if (!prior.isEmpty())
            failPending(prior, QStringLiteral("superseded"),
                        QStringLiteral("Superseded by a newer browse request."));
    }
    if (_pending.size() >= kMaxPendingIpcPerClient || pendingAtClientLimit(clientId))
        return BrowseCommandReply::failure(QStringLiteral("busy"),
                                           QStringLiteral("Too many pending requests."));
    // The ticket tells this read apart from a later one with the same id, so
    // late callbacks can be ignored.
    const quint64 ticket = ++_nextTicket;
    Pending pending;
    pending.id = id;
    pending.browseSender = sender;
    pending.clientId = clientId;
    pending.replaceKey = replaceKey;
    pending.ticket = ticket;
    _pending.insert(key, std::move(pending));
    if (!replaceKey.isEmpty())
        _byReplaceKey.insert(replaceKey, key);
    refreshIdle();

    BrowseRequest read;
    read.kind = kind;
    read.id = kind == QLatin1String("library") ? sub
        : kind == QLatin1String("history") ? QString() : bid;
    read.query = query;
    read.continuation = continuation;
    read.params = params;
    const QString requestedSearchType = request.searchType;
    static const QSet<QString> searchTypes{QStringLiteral("all"), QStringLiteral("songs"),
                                           QStringLiteral("videos"), QStringLiteral("artists"),
                                           QStringLiteral("albums"), QStringLiteral("playlists"),
                                           QStringLiteral("podcasts"), QStringLiteral("episodes")};
    read.searchType = kind == QLatin1String("search") && searchTypes.contains(requestedSearchType)
        ? requestedSearchType : QStringLiteral("songs");
    const QString cacheKey = browseCacheKey(_providerMode, accountNamespace(), read);
    const QPointer<Provider> provider(_provider);
    const quint64 cacheEpoch = _cacheEpoch;
    const quint64 cacheTicket = _store.getBrowseCache(cacheKey,
        [this, key, ticket, read, cacheKey, provider, cacheEpoch]
        (QByteArray json, bool fresh) {
            if (!pendingCurrent(key, ticket))
                return;
            if (!provider) {
                failPending(key, QStringLiteral("superseded"), QStringLiteral("Provider changed."));
                return;
            }
            // Suggestions are always read live, never from the cache.
            const bool live = read.kind == QLatin1String("playlistSuggestions");
            const bool hasCached = !live && cacheEpoch == _cacheEpoch && !json.isEmpty();
            if (hasCached && fresh) {
                BrowsePage cached = browsePageFromJsonObject(QJsonDocument::fromJson(json).object());
                if (!cached.isEmpty()) {
                    annotateDownloaded(cached, read.id);
                    annotateLiked(cached);
                    cached.source = QStringLiteral("cache");
                    cached.fresh = true;
                    if (read.kind == QLatin1String("artist") && read.continuation.isEmpty())
                        maybeStartArtistSongCount(read.id, cached);
                    settleBrowse(key, ticket, BrowseCommandReply::success(std::move(cached)));
                    return;
                }
            }
            const quint64 token = provider->browse(read,
                [this, key, ticket, cacheKey, cacheEpoch, hasCached, read](BrowseReply reply) {
                    if (!pendingCurrent(key, ticket))
                        return;
                    if (!reply.ok) {
                        // The network failed. An expired cached page is better than an
                        // error, unless the cache was cleared since.
                        if (!hasCached || cacheEpoch != _cacheEpoch) {
                            failPending(key, reply.error.code, reply.error.message);
                            return;
                        }
                        const quint64 fallback = _store.getBrowseCache(cacheKey,
                            [this, key, ticket, cacheEpoch, read, error = std::move(reply.error)]
                            (QByteArray bytes, bool stillFresh) {
                                if (!pendingCurrent(key, ticket))
                                    return;
                                BrowsePage cached = cacheEpoch == _cacheEpoch
                                    ? browsePageFromJsonObject(QJsonDocument::fromJson(bytes).object())
                                    : browsePageFromJsonObject(QJsonObject{});
                                if (cached.isEmpty()) {
                                    failPending(key, error.code, error.message);
                                    return;
                                }
                                annotateDownloaded(cached, read.id);
                                annotateLiked(cached);
                                cached.source = QStringLiteral("cache");
                                cached.fresh = stillFresh;
                                if (read.kind == QLatin1String("artist") && read.continuation.isEmpty())
                                    maybeStartArtistSongCount(read.id, cached);
                                settleBrowse(key, ticket, BrowseCommandReply::success(std::move(cached)));
                            });
                        if (fallback)
                            setPendingCancel(key, ticket,
                                [this, fallback] { _store.cancelCacheRead(fallback); });
                        return;
                    }
                    reply.page.source = QStringLiteral("remote");
                    const QByteArray payload =
                        QJsonDocument(browsePageToJsonObject(reply.page)).toJson(QJsonDocument::Compact);
                    BrowsePage replyPage = reply.page;
                    annotateDownloaded(replyPage, read.id);
                    annotateLiked(replyPage);
                    const QByteArray replyPayload =
                        QJsonDocument(browsePageToJsonObject(replyPage)).toJson(QJsonDocument::Compact);
                    if (replyPayload.size() > kMaxIpcOutBytesPerClient - 1024) {
                        failPending(key, QStringLiteral("response-too-large"),
                                    QStringLiteral("The normalized browse page exceeds the reply limit."));
                        return;
                    }
                    if (cacheEpoch == _cacheEpoch && read.kind != QLatin1String("playlistSuggestions"))
                        _store.putBrowseCache(cacheKey, payload, 3600,
                                              browseScopeKey(_providerMode,
                                                             accountNamespace(), read));
                    if (read.kind == QLatin1String("artist") && read.continuation.isEmpty())
                        maybeStartArtistSongCount(read.id, reply.page);
                    settleBrowse(key, ticket, BrowseCommandReply::success(std::move(replyPage)));
                });
            if (token)
                setPendingCancel(key, ticket, [provider, token] {
                    if (provider)
                        provider->cancel(token);
                });
        });
    if (cacheTicket)
        setPendingCancel(key, ticket, [this, cacheTicket] { _store.cancelCacheRead(cacheTicket); });
    return BrowseCommandReply::pendingReply();
}

vb::ipc::Reply Service::handle(const QJsonObject &request, const ReplySender &sender,
                               const QString &clientId)
{
    const QString cmd = request.value(QStringLiteral("cmd")).toString();
    const QJsonValue id = request.value(QStringLiteral("id"));
    refreshIdle();
    const bool fromStdout = clientId == QLatin1String("stdout");

    auto ok = [](QJsonObject result = {}) { return vb::ipc::Reply::ok(result); };
    auto fail = [](const QString &code, const QString &message) {
        return vb::ipc::Reply::fail(code, message);
    };

    if (!(id.isString() ? !id.toString().isEmpty() && id.toString().size() <= 128
                        : id.isDouble() && id.toInteger(-1) >= 0 && id.toInteger() <= kMaxJsonId))
        return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid request id."));
    if (cmd == QLatin1String("browse")) {
        const BrowseCommandRequest typed = browseCommandRequestFromJson(request);
        const BrowseResponseSender typedSender = [sender](const QJsonValue &replyId,
                                                          const BrowseCommandReply &reply) {
            sender(replyId, browseCommandReplyToReply(reply));
        };
        const BrowseCommandReply reply = handleBrowse(typed, id, typedSender, clientId);
        if (reply.pending)
            return {};
        if (reply.ok)
            return ok(browsePageToJsonObject(reply.page));
        return fail(reply.error.code, reply.error.message);
    }
    const QString key = pendingKey(clientId, id);
    if (_pending.contains(key))
        return {};
    if (shutdownRequested())
        return fail(QStringLiteral("backend-stopping"), QStringLiteral("The backend is shutting down."));
    if (cmd == QLatin1String("ping")) {
        return ok({{QStringLiteral("pong"), true},
                   {QStringLiteral("pid"), double(QCoreApplication::applicationPid())},
                   {QStringLiteral("lifecycle"), lifecycle()}});
    }
    if (cmd == QLatin1String("shutdown")) {
        requestQuit();
        return ok({{QStringLiteral("shutdown"), true}});
    }
    if (cmd == QLatin1String("clientAttached") || cmd == QLatin1String("clientDetached")) {
        const bool attached = cmd == QLatin1String("clientAttached");
        if (fromStdout)
            _stdoutAttached = attached;
        refreshIdle();
        _mpris.refreshCanRaise();
        return ok({{attached ? QStringLiteral("attached") : QStringLiteral("detached"), true}});
    }
    if (cmd == QLatin1String("snapshot")) {
        return ok({{QStringLiteral("snapshot"), currentSnapshot()}});
    }
    if (cmd == QLatin1String("diagnostics")) {
        return ok({{QStringLiteral("diagnostics"), diagnostics()}});
    }
    if (cmd == QLatin1String("resolveUri")) {
        const QJsonObject target = actions::resolveUri(request.value(QStringLiteral("uri")).toString());
        const QString replaceKey = clientReplaceKey(clientId, QStringLiteral("resolveUri"));
        const QString prior = _byReplaceKey.value(replaceKey);
        if (!prior.isEmpty())
            failPending(prior, QStringLiteral("superseded"), QStringLiteral("Superseded by a newer link."));
        if (target.isEmpty())
            return fail(QStringLiteral("invalid-argument"),
                        QStringLiteral("Unsupported YouTube Music link."));
        if (target.value(QStringLiteral("kind")) != QLatin1String("artistHandle"))
            return ok(target);
        if (_pending.size() >= kMaxPendingIpcPerClient || pendingAtClientLimit(clientId))
            return fail(QStringLiteral("busy"), QStringLiteral("Too many pending requests."));
        const quint64 ticket = ++_nextTicket;
        _pending.insert(key, Pending{id, sender, clientId, replaceKey, ticket, {}});
        _byReplaceKey.insert(replaceKey, key);
        refreshIdle();
        const QPointer<Provider> provider(_provider);
        const quint64 token = provider->resolveArtistHandle(target.value(QStringLiteral("id")).toString(),
            [this, key, ticket](const QString &channelId, const ProviderError &error) {
                if (!error.isEmpty()) {
                    settle(key, ticket, vb::ipc::Reply::fail(error.code, error.message));
                    return;
                }
                settle(key, ticket, vb::ipc::Reply::ok({
                    {QStringLiteral("kind"), QStringLiteral("artist")},
                    {QStringLiteral("id"), channelId}
                }));
            });
        if (token)
            setPendingCancel(key, ticket, [provider, token] {
                if (provider)
                    provider->cancel(token);
            });
        return {};
    }

    // --- transport -------------------------------------------------
    static const QSet<QString> supersedesCollection{
        QStringLiteral("play"), QStringLiteral("pause"), QStringLiteral("togglePlay"),
        QStringLiteral("stop"), QStringLiteral("next"), QStringLiteral("previous"),
        QStringLiteral("seek"), QStringLiteral("playQueueEntry"), QStringLiteral("playTracks"),
        QStringLiteral("queueAppend"), QStringLiteral("queuePlayNext"),
        QStringLiteral("queueRemove"), QStringLiteral("queueMove"), QStringLiteral("queueClear"),
        QStringLiteral("playUrl"), QStringLiteral("playCollection"),
        QStringLiteral("downloadCollection"), QStringLiteral("confirmContent"),
        QStringLiteral("confirmSignedPlayback"), QStringLiteral("retryPlayback")
    };
    if (supersedesCollection.contains(cmd))
        cancelCollection();

    if (cmd == QLatin1String("play")) { _playback.play(); return ok(); }
    if (cmd == QLatin1String("pause")) { _playback.pause(); return ok(); }
    if (cmd == QLatin1String("togglePlay")) { _playback.togglePlay(); return ok(); }
    if (cmd == QLatin1String("stop")) { _playback.stop(); return ok(); }
    if (cmd == QLatin1String("next")) { _playback.next(); return ok(); }
    if (cmd == QLatin1String("previous")) { _playback.previous(); return ok(); }
    if (cmd == QLatin1String("seek")) {
        const double pos = request.value(QStringLiteral("positionSec")).toDouble(-1);
        if (!std::isfinite(pos) || pos < 0)
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid seek position."));
        if (!_playback.seek(pos))
            return fail(QStringLiteral("not-seekable"),
                        QStringLiteral("The current source is not seekable."));
        return ok();
    }
    if (cmd == QLatin1String("setVolume")) {
        const QJsonValue raw = request.contains(QStringLiteral("volume"))
            ? request.value(QStringLiteral("volume"))
            : request.value(QStringLiteral("value"));
        if (!raw.isDouble())
            return fail(QStringLiteral("invalid-argument"),
                        QStringLiteral("Volume must be between 0 and 1."));
        const double level = raw.toDouble();
        if (!std::isfinite(level) || level < 0.0 || level > 1.0)
            return fail(QStringLiteral("invalid-argument"),
                        QStringLiteral("Volume must be between 0 and 1."));
        if (!_playback.setVolume(level))
            return fail(QStringLiteral("unavailable"),
                        QStringLiteral("The PipeWire stream is not available."));
        return ok();
    }
    if (cmd == QLatin1String("setMuted")) {
        const QJsonValue raw = request.value(QStringLiteral("muted"));
        if (!raw.isBool())
            return fail(QStringLiteral("invalid-argument"),
                        QStringLiteral("Muted must be true or false."));
        if (!_playback.setMuted(raw.toBool()))
            return fail(QStringLiteral("unavailable"),
                        QStringLiteral("The PipeWire stream is not available."));
        return ok();
    }
    if (cmd == QLatin1String("setShuffle")) {
        _playback.setShuffle(request.value(QStringLiteral("enabled")).toBool());
        return ok();
    }
    if (cmd == QLatin1String("setRepeat")) {
        _playback.setRepeat(repeatFromString(
            request.value(QStringLiteral("mode")).toString()));
        return ok();
    }
    if (cmd == QLatin1String("playQueueEntry")) {
        const quint64 entry = jsonU64(request.value(QStringLiteral("entryId")));
        if (!_playback.queue().byEntry(entry))
            return fail(QStringLiteral("not-found"), QStringLiteral("No such queue entry."));
        _playback.playEntry(entry);
        return ok();
    }
    if (cmd == QLatin1String("playTracks")) {
        const auto items = request.value(QStringLiteral("tracks")).toArray();
        if (items.isEmpty() || items.size() > kMaxQueueEntries)
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid track count."));
        QList<Track> tracks;
        tracks.reserve(items.size());
        for (const QJsonValue &v : items)
            tracks.append(Track::fromJson(v.toObject()));
        const QJsonObject source = request.value(QStringLiteral("playOrigin")).toObject();
        const PlaybackOrigin origin{source.value(QStringLiteral("kind")).toString(),
                                    source.value(QStringLiteral("id")).toString()};
        if (request.contains(QStringLiteral("playOrigin"))
            && (origin.id.isEmpty() || origin.id.size() > 512 || origin.kind.isEmpty() || origin.kind.size() > 32))
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid playback origin."));
        if (!_playback.playTracks(tracks, jsonIndex(request.value(QStringLiteral("startIndex"))), origin))
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Tracks exceed queue limits."));
        return origin.id.isEmpty() ? ok()
            : ok({{QStringLiteral("queueRevision"), double(_playback.queue().revision())}});
    }
    if (cmd == QLatin1String("queueAppend") || cmd == QLatin1String("queuePlayNext")) {
        const Track t = Track::fromJson(request.value(QStringLiteral("track")).toObject());
        const quint64 eid = cmd == QLatin1String("queueAppend")
            ? _playback.appendTrack(t) : _playback.playNextTrack(t);
        if (!eid)
            return fail(QStringLiteral("queue-rejected"), QStringLiteral("Queue full or invalid track."));
        return ok({{QStringLiteral("entryId"), double(eid)}});
    }
    if (cmd == QLatin1String("queueRemove")) {
        const quint64 entry = jsonU64(request.value(QStringLiteral("entryId")));
        if (!_playback.removeEntry(entry))
            return fail(QStringLiteral("not-found"), QStringLiteral("No such queue entry."));
        return ok();
    }
    if (cmd == QLatin1String("queueMove")) {
        const quint64 entry = jsonU64(request.value(QStringLiteral("entryId")));
        const int to = jsonIndex(request.value(QStringLiteral("toIndex")), -1);
        const auto expected = request.value(QStringLiteral("revision"));
        if (!expected.isUndefined() && jsonU64(expected) != _playback.queue().revision())
            return fail(QStringLiteral("stale-queue"), QStringLiteral("The queue changed before the move."));
        if (to < 0)
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid queue position."));
        const int from = _playback.queue().indexOfEntry(entry);
        if (from < 0)
            return fail(QStringLiteral("not-found"), QStringLiteral("No such queue entry."));
        if (from != to)
            _playback.moveEntry(entry, to);
        return ok();
    }
    if (cmd == QLatin1String("queueClear")) {
        _playback.clearQueue();
        return ok();
    }
    if (cmd == QLatin1String("queueWindow")) {
        const int offset = jsonIndex(request.value(QStringLiteral("offset")));
        const int limit = qBound(1, jsonIndex(request.value(QStringLiteral("limit")), 50), 200);
        const Queue &q = _playback.queue();
        QJsonArray arr;
        const int from = qBound(0, offset, q.length());
        const int to = qMin(q.length(), from + limit);
        for (int i = from; i < to; ++i) {
            const QueueEntry &e = q.entries()[i];
            arr.append(QJsonObject{
                {QStringLiteral("entryId"), double(e.entryId)},
                {QStringLiteral("track"), e.track.toJson()}});
        }
        return ok({{QStringLiteral("entries"), arr},
                   {QStringLiteral("revision"), double(q.revision())},
                   {QStringLiteral("length"), q.length()},
                   {QStringLiteral("offset"), from},
                   {QStringLiteral("currentEntryId"), double(q.currentEntryId())}});
    }
    if (cmd == QLatin1String("playUrl")) {
        const QString url = request.value(QStringLiteral("url")).toString();
        const QUrl parsed(url, QUrl::StrictMode);
        const QString scheme = parsed.scheme();
        const bool remote = (scheme == QLatin1String("http") || scheme == QLatin1String("https"))
            && !parsed.host().isEmpty() && parsed.userInfo().isEmpty();
        if (url.size() > 8192 || !parsed.isValid()
            || !(remote || (parsed.isLocalFile() && localFixtureAllowed(parsed))))
            return fail(QStringLiteral("forbidden-source"),
                        QStringLiteral("Use an http(s) URL or a file in the fixture media directory."));
        Track track;
        track.id = QString::fromLatin1(
            QCryptographicHash::hash(url.toUtf8(), QCryptographicHash::Sha256).toHex());
        track.title = request.value(QStringLiteral("title")).toString(QStringLiteral("Local fixture"));
        if (track.title.isEmpty())
            track.title = QStringLiteral("Local fixture");
        track.artist = request.value(QStringLiteral("artist")).toString();
        track.durationSec = request.value(QStringLiteral("durationSec")).toDouble();
        if (!queueTrackFits(track))
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid track metadata."));
        SourceDesc src;
        src.url = url;
        src.trustedLocal = scheme == QLatin1String("file");
        src.seekable = true;
        src.durationSec = track.durationSec;
        _playback.playSource(src, track);
       
        return ok();
    }

    // --- retries, downloads, lyrics state ------------------
    if (cmd == QLatin1String("confirmContent")) {
        if (_playback.errorCode() == QLatin1String("content-confirmation-required")
            && _playback.retryCurrent(true))
            return ok();
        return fail(QStringLiteral("not-applicable"),
                    QStringLiteral("Content confirmation is not applicable to the current playback state."));
    }
    if (cmd == QLatin1String("confirmSignedPlayback")) {
        if (_playback.errorCode() == QLatin1String("age-restricted")
            && accountVerified()
            && _provider && _provider->capabilities().authenticatedPlayback
            && _playback.retryCurrentSigned())
            return ok();
        return fail(QStringLiteral("not-applicable"),
                    QStringLiteral("Signed playback is not applicable to the current playback state."));
    }
    if (cmd == QLatin1String("retryPlayback")) {
        if (_playback.errorRetryable() && _playback.retryCurrent(false))
            return ok();
        return fail(QStringLiteral("not-applicable"),
                    QStringLiteral("Retry is not applicable to the current playback state."));
    }
    if (cmd == QLatin1String("download")) {
        const auto items = request.value(QStringLiteral("tracks")).toArray();
        if (items.isEmpty() || items.size() > kMaxQueueEntries)
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid track count."));
        QList<Track> tracks;
        tracks.reserve(items.size());
        for (const QJsonValue &v : items) {
            Track track = Track::fromJson(v.toObject());
            if (track.isValid())
                _downloadTracks.insert(track.id, track);
            tracks.append(std::move(track));
        }
        const DownloadManager::EnqueueResult result = _downloads.enqueue(tracks);
        return ok({{QStringLiteral("queued"), result.queued},
                   {QStringLiteral("skipped"), result.skipped}});
    }
    if (cmd == QLatin1String("downloads")) {
        const int offset = jsonIndex(request.value(QStringLiteral("offset")));
        const int limit = jsonIndex(request.value(QStringLiteral("limit")), 100);
        return ok(_downloads.state(offset, limit));
    }
    if (cmd == QLatin1String("downloadCancel")) {
        _downloads.cancel(request.value(QStringLiteral("trackId")).toString());
        return ok();
    }
    if (cmd == QLatin1String("downloadRemove")) {
        const QString trackId = request.value(QStringLiteral("trackId")).toString();
        if (trackId.isEmpty())
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid download track id."));
        if (!_downloads.remove(trackId, request.value(QStringLiteral("deleteFile")).toBool()))
            return fail(QStringLiteral("not-found"), QStringLiteral("No such download."));
        _downloadTracks.remove(trackId);
        _localRescanTimer.start();
        return ok();
    }
    // --- offline library + downloads management ---------------
    if (cmd == QLatin1String("localLibrary")) {
        const QString view = request.value(QStringLiteral("view")).toString(QStringLiteral("tracks"));
        // `target` (not `id`: that is every request's envelope id).
        const QString lid = request.value(QStringLiteral("target")).toString();
        const QString path = request.value(QStringLiteral("path")).toString();
        const QString query = request.value(QStringLiteral("query")).toString();
        if (view.size() > 16 || lid.size() > 128 || path.size() > 1024 || query.size() > 256)
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid local library arguments."));
        QJsonObject page = _local->page(view, lid, path, query, jsonIndex(request.value(QStringLiteral("offset"))),
                                        jsonIndex(request.value(QStringLiteral("limit")), 200));
        if (page.contains(QStringLiteral("error")))
            return fail(QStringLiteral("invalid-argument"), page.value(QStringLiteral("error")).toString());
        return ok(page);
    }
    if (cmd == QLatin1String("localRescan")) {
        _local->rescan(downloadJoin());
        return ok(_local->summary());
    }
    if (cmd == QLatin1String("localDelete")) {
        const QString lid = request.value(QStringLiteral("trackId")).toString();
        // App downloads are removed through the download manager (index +
        // file + sidecars); other files directly by the library.
        const bool removed = lid.startsWith(QLatin1String("local:"))
            ? _local->deleteLocal(lid)
            : _downloads.remove(lid, true);
        if (!removed)
            return fail(QStringLiteral("not-found"), QStringLiteral("No such local track."));
        _localRescanTimer.start();
        return ok();
    }
    if (cmd == QLatin1String("downloadRetry")) {
        return ok({{QStringLiteral("queued"),
                    _downloads.retryFailed(request.value(QStringLiteral("trackId")).toString().left(128))}});
    }
    if (cmd == QLatin1String("downloadsClear")) {
        const QString what = request.value(QStringLiteral("what")).toString(QStringLiteral("done"));
        if (what != QLatin1String("done") && what != QLatin1String("all"))
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("what must be done or all."));
        return ok({{QStringLiteral("cleared"), _downloads.clearFinished(what == QLatin1String("all"))}});
    }
    if (cmd == QLatin1String("libraryPlaylists")) {
        // Immediate: the warm list (see refreshLibraryPlaylists).
        QJsonObject state = libraryPlaylistsJson();
        state.remove(QStringLiteral("event"));
        return ok(state);
    }
    if (cmd == QLatin1String("lyricsSave")) {
        QString errorCode;
        const auto path = _lyrics.saveCurrent(request.value(QStringLiteral("force")).toBool(), &errorCode);
        if (!path) {
            QString message = QStringLiteral("The lyrics could not be saved.");
            if (errorCode == QLatin1String("not-ready"))
                message = QStringLiteral("Lyrics are not ready to save.");
            else if (errorCode == QLatin1String("exists"))
                message = QStringLiteral("A different lyrics sidecar already exists.");
            else if (errorCode == QLatin1String("no-path"))
                message = QStringLiteral("No lyrics save path is available.");
            else if (errorCode == QLatin1String("io-error"))
                message = QStringLiteral("The lyrics file could not be written.");
            return fail(errorCode.isEmpty() ? QStringLiteral("io-error") : errorCode, message);
        }
        return ok({{QStringLiteral("path"), *path}});
    }
    if (cmd == QLatin1String("lyrics")
        && request.value(QStringLiteral("title")).toString().trimmed().isEmpty())
        return ok(_lyrics.currentState()); // immediate: not a pending request

    // --- account --------------------------------------------
    // signIn validates and stores the pasted session header, installs
    // it on the provider, and starts the one async probe; the reply
    // is immediate and the verdict republishes the snapshot when it
    // lands. The header value itself is never echoed, logged, or
    // persisted anywhere except the Secret Service (account.cpp).
    if (cmd == QLatin1String("signIn")) {
        const QString cookie = request.value(QStringLiteral("cookie")).toString();
        QString errorCode;
        if (!_account.signIn(cookie, &errorCode)) {
            return fail(errorCode.isEmpty() ? QStringLiteral("invalid-cookie") : errorCode,
                        QStringLiteral("The cookie is not a valid session header (a SAPISID "
                                       "cookie is required)."));
        }
        if (_sessionProbeToken && _provider)
            _provider->cancel(_sessionProbeToken);
        _sessionProbeToken = 0;
        syncProviderSession(); // sessionChanged already synced; idempotent
        startSessionProbe();
        publishSoon();
        return ok({{QStringLiteral("state"), QStringLiteral("verifying")},
                   {QStringLiteral("persistence"),
                    _account.persistenceIsSessionOnly() ? QStringLiteral("session")
                                                        : QStringLiteral("secret-service")}});
    }
    if (cmd == QLatin1String("signOut")) {
        if (_sessionProbeToken && _provider)
            _provider->cancel(_sessionProbeToken);
        _sessionProbeToken = 0;
        _account.signOut(); // erases the secret, bumps the generation
        syncProviderSession();
        clearLikedState();
        // Whole-cache clear (+ epoch fence): cache keys are SHA-256
        // hashes with no namespace column, so a scoped delete is not
        // possible; clearing everything is the accepted simplification.
        ++_cacheEpoch;
        _store.clearCaches();
        failAllPendingSuperseded();
        publishSoon();
        return ok({{QStringLiteral("state"), _account.stateName()}});
    }

    // --- asynchronous reads and collection playback ----------------
    // --- like/unlike ------------------------------------------
    // albumDiscs{browseId, title, artist, trackCount} ->
    // ok{browseId, discs:[n,...], source}. YouTube Music has no disc
    // numbers (album_discs.h); the layout comes from MusicBrainz
    // releases that match exactly and agree. `discs` is empty when there
    // is no confident layout. Cached per album and track count: layouts
    // for 30 days, "no layout" for 7; transport failures are not cached
    // (a stale entry is served instead when there is one).
    if (cmd == QLatin1String("albumDiscs")) {
        const QString browseId = request.value(QStringLiteral("browseId")).toString();
        const QString title = request.value(QStringLiteral("title")).toString().trimmed();
        const QString artist = request.value(QStringLiteral("artist")).toString().trimmed();
        const int trackCount = request.value(QStringLiteral("trackCount")).toInt();
        if (!browseId.startsWith(QLatin1String("MPRE")) || browseId.size() > 64
            || title.isEmpty() || title.size() > 512 || artist.isEmpty() || artist.size() > 512
            || trackCount < 2 || trackCount > 500)
            return fail(QStringLiteral("invalid-argument"),
                        QStringLiteral("albumDiscs needs an album browseId, title, artist and trackCount (2-500)."));
        if (_pending.size() >= kMaxPendingIpcPerClient || pendingAtClientLimit(clientId))
            return fail(QStringLiteral("busy"), QStringLiteral("Too many pending requests."));
        const quint64 ticket = ++_nextTicket;
        _pending.insert(key, Pending{id, sender, clientId, QString(), ticket, {}});
        refreshIdle();
        const QByteArray tuple = QJsonDocument(QJsonArray{
            QStringLiteral("album-discs-v2"), browseId, trackCount,
            discs::normalize(title), discs::normalize(artist)}).toJson(QJsonDocument::Compact);
        const QString cacheKey = QString::fromLatin1(
            QCryptographicHash::hash(tuple, QCryptographicHash::Sha256).toHex());
        // `transient`: the lookup failed (MusicBrainz busy, network), so
        // the empty layout means "unknown", not "single disc"; the
        // client may ask again later.
        const auto replyWith = [this, key, ticket, browseId](const QJsonArray &layout,
                                                             bool transient = false) {
            QJsonObject out{{QStringLiteral("browseId"), browseId},
                            {QStringLiteral("discs"), layout},
                            {QStringLiteral("source"), QStringLiteral("musicbrainz")}};
            if (transient)
                out.insert(QStringLiteral("transient"), true);
            settle(key, ticket, vb::ipc::Reply::ok(out));
        };
        _store.getBrowseCache(cacheKey,
            [this, key, ticket, title, artist, trackCount, cacheKey, replyWith](QByteArray json, bool fresh) {
                if (!pendingCurrent(key, ticket))
                    return;
                const QJsonArray cached = QJsonDocument::fromJson(json).object()
                                              .value(QStringLiteral("discs")).toArray();
                if (!json.isEmpty() && fresh) {
                    replyWith(cached);
                    return;
                }
                const bool haveStale = !json.isEmpty();
                // Self-reference is weak (no cycle); the request in flight
                // holds the strong one until its reply settles.
                auto attempt = std::make_shared<std::function<bool(int)>>();
                const std::weak_ptr<std::function<bool(int)>> weakAttempt = attempt;
                *attempt = [this, key, ticket, title, artist, trackCount, cacheKey,
                            replyWith, cached, haveStale, weakAttempt](int tries) -> bool {
                    const auto self = weakAttempt.lock();
                    if (!pendingCurrent(key, ticket))
                        return false; // the client left: no request, no slot used
                    const QUrl url = discs::releaseSearchUrl(_mbBase, title, artist);
                    QNetworkRequest req(url);
                    req.setRawHeader("User-Agent", "vibranium-yt-music/1.0");
                    req.setRawHeader("Accept", "application/json");
                    const quint64 token = _http.submit(HttpPriority::Speculative,
                        QStringLiteral("mb:") + url.toString(), req, QByteArray(), true,
                        [this, key, ticket, title, artist, trackCount, cacheKey, replyWith, cached,
                         haveStale, self, tries](const HttpResult &result) {
                            if (!pendingCurrent(key, ticket))
                                return;
                            if (!result.ok || result.httpStatus != 200) {
                                // MusicBrainz sheds load with 503: one
                                // more try through the gate, later.
                                if (self && tries < 1 && (result.httpStatus == 503 || result.httpStatus == 0)) {
                                    _mbNextMs = QDateTime::currentMSecsSinceEpoch() + 3000;
                                    _mbQueue.append([self, tries] { return (*self)(tries + 1); });
                                    pumpMusicBrainz();
                                    return;
                                }
                                if (haveStale)
                                    replyWith(cached);
                                else
                                    replyWith(QJsonArray{}, true);
                                return;
                            }
                            const QList<int> layout = discs::pickLayout(
                                QJsonDocument::fromJson(result.body).object(), title, artist, trackCount);
                            QJsonArray out;
                            for (int n : layout)
                                out.append(n);
                            _store.putBrowseCache(cacheKey,
                                QJsonDocument(QJsonObject{{QStringLiteral("discs"), out}})
                                    .toJson(QJsonDocument::Compact),
                                out.isEmpty() ? 7 * 86400 : 30 * 86400);
                            replyWith(out);
                        },
                        2 * 1024 * 1024);
                    if (!token) {
                        if (haveStale)
                            replyWith(cached);
                        else
                            replyWith(QJsonArray{}, true);
                    }
                    return true;
                };
                _mbQueue.append([attempt] { return (*attempt)(0); });
                pumpMusicBrainz();
            });
        return {};
    }

    // setLiked{trackId, liked} -> ok{trackId, liked}. Gated on a
    // probe-verified session before any request; the provider sends
    // exactly one signed like/like|like/removelike request. On
    // success the known map and the liked cache scopes update, so
    // the snapshot and the next browse reflect the change.
    if (cmd == QLatin1String("setLiked")) {
        const QString trackId = request.value(QStringLiteral("trackId")).toString();
        const QJsonValue likedValue = request.value(QStringLiteral("liked"));
        if (trackId.isEmpty() || trackId.size() > 512
            || trackId.contains(QLatin1Char('/')) || trackId.contains(QLatin1Char('?'))
            || !likedValue.isBool())
            return fail(QStringLiteral("invalid-argument"),
                        QStringLiteral("setLiked needs a trackId and liked (bool)."));
        if (!accountVerified())
            return fail(QStringLiteral("authentication-required"),
                        QStringLiteral("Sign in to like songs."));
        if (_pending.size() >= kMaxPendingIpcPerClient || pendingAtClientLimit(clientId))
            return fail(QStringLiteral("busy"), QStringLiteral("Too many pending requests."));
        const bool liked = likedValue.toBool();
        const quint64 ticket = ++_nextTicket;
        _pending.insert(key, Pending{id, sender, clientId, QString(), ticket, {}});
        refreshIdle();
        const QString account = accountNamespace();
        const QPointer<Provider> provider(_provider);
        const quint64 token = provider->setLiked(trackId, liked,
            [this, key, ticket, trackId, liked, account](const ProviderError &error) {
                if (!pendingCurrent(key, ticket))
                    return;
                if (!error.isEmpty()) {
                    failPending(key, error.code, error.message);
                    return;
                }
                noteRating(trackId, liked ? QStringLiteral("like") : QStringLiteral("indifferent"));
                ++_cacheEpoch;
                invalidateAccountScopes({QStringLiteral("library:liked")}, account);
                broadcastEvent({{QStringLiteral("event"), QStringLiteral("libraryChanged")},
                                {QStringLiteral("command"), QStringLiteral("setLiked")},
                                {QStringLiteral("scopes"),
                                 QJsonArray{QStringLiteral("library:liked")}}});
                publishSoon();
                settle(key, ticket, vb::ipc::Reply::ok(
                    {{QStringLiteral("trackId"), trackId}, {QStringLiteral("liked"), liked}}));
            });
        if (token)
            setPendingCancel(key, ticket, [provider, token] {
                if (provider)
                    provider->cancel(token);
            });
        return {};
    }

    // --- account writes ----------------------------------------
    // like, librarySave, playlistCreate, playlistEdit, playlistDelete,
    // subscribe, historyRemove. Validated into one request by the pure
    // planner (innertube_write.cpp), gated on a probe-verified session,
    // and replied to only after YouTube confirms. On success the pages
    // the write changed are dropped from the browse cache and
    // `libraryChanged{command, scopes}` is broadcast so open views can
    // re-browse. Writes are never superseded or deduplicated by the
    // service: each one is an explicit user action.
    if (innertube::isWriteCommand(cmd)) {
        // Playlist edits may carry a local artwork file: upload it
        // first (provider step), then re-plan around the blob id it
        // returns — the planner stays pure and never touches a file.
        const bool thumbEdit = cmd == QLatin1String("playlistEdit")
            && request.contains(QStringLiteral("thumbnailPath"));
        if (thumbEdit && (!request.value(QStringLiteral("thumbnailPath")).isString()
                          || request.value(QStringLiteral("thumbnailPath")).toString().isEmpty()))
            return fail(QStringLiteral("invalid-argument"),
                        QStringLiteral("thumbnailPath must be a non-empty file path."));
        innertube::MutationPlan plan;
        if (!thumbEdit) {
            plan = innertube::planMutation(cmd, request);
            if (!plan.ok)
                return fail(QStringLiteral("invalid-argument"), plan.error);
        }
        if (!accountVerified())
            return fail(QStringLiteral("authentication-required"),
                        QStringLiteral("Sign in to change your YouTube Music library."));
        if (_pending.size() >= kMaxPendingIpcPerClient || pendingAtClientLimit(clientId))
            return fail(QStringLiteral("busy"), QStringLiteral("Too many pending requests."));
        const quint64 ticket = ++_nextTicket;
        _pending.insert(key, Pending{id, sender, clientId, QString(), ticket, {}});
        refreshIdle();
        const QString account = accountNamespace();
        const auto fireMutate = [this, key, ticket, account](const innertube::MutationPlan &p) {
        _provider->mutate(p, [this, key, ticket, p, account](const MutateReply &reply) {
            if (reply.ok && p.invalidates.contains(QStringLiteral("library:playlists")))
                QTimer::singleShot(0, this, [this] { refreshLibraryPlaylists(); });
            if (reply.ok && p.command == QLatin1String("like")) {
                // Rating state for the snapshot and later pages. Disliking
                // the song that is playing skips it, as the web client does.
                const QString videoId = p.body.value(QStringLiteral("target")).toObject()
                                            .value(QStringLiteral("videoId")).toString();
                const QString status = p.endpoint == QLatin1String("like/like") ? QStringLiteral("like")
                    : p.endpoint == QLatin1String("like/dislike")              ? QStringLiteral("dislike")
                                                                                : QStringLiteral("indifferent");
                noteRating(videoId, status);
                const Track *current = _playback.currentTrack();
                if (status == QLatin1String("dislike") && current && current->id == videoId)
                    _playback.next();
                publishSoon();
            }
            if (reply.ok) {
                // Fence: reads already in flight still reply, but their
                // (possibly pre-write) pages are no longer cached.
                ++_cacheEpoch;
                invalidateAccountScopes(p.invalidates, account);
                broadcastEvent({{QStringLiteral("event"), QStringLiteral("libraryChanged")},
                                {QStringLiteral("command"), p.command},
                                {QStringLiteral("scopes"), QJsonArray::fromStringList(p.invalidates)}});
            }
            if (!pendingCurrent(key, ticket))
                return;
            if (!reply.ok) {
                failPending(key, reply.error.code, reply.error.message);
                return;
            }
            settle(key, ticket, vb::ipc::Reply::ok(reply.result));
        });
        };
        if (thumbEdit) {
            const QString thumbPath = request.value(QStringLiteral("thumbnailPath")).toString();
            _provider->uploadPlaylistThumbnail(thumbPath,
                [this, key, ticket, request, fireMutate](const QString &blobId, const ProviderError &error) {
                    if (!pendingCurrent(key, ticket))
                        return;
                    if (!error.isEmpty()) {
                        failPending(key, error.code, error.message);
                        return;
                    }
                    QJsonObject args = request;
                    args.remove(QStringLiteral("thumbnailPath"));
                    args.insert(QStringLiteral("thumbnailBlobId"), blobId);
                    const innertube::MutationPlan planned =
                        innertube::planMutation(QStringLiteral("playlistEdit"), args);
                    if (!planned.ok) {
                        failPending(key, QStringLiteral("invalid-argument"), planned.error);
                        return;
                    }
                    fireMutate(planned);
                });
            return {};
        }
        fireMutate(plan);
        return {};
    }

    if (cmd == QLatin1String("artwork")
        || cmd == QLatin1String("playCollection") || cmd == QLatin1String("downloadCollection")
        || cmd == QLatin1String("suggest")
        || cmd == QLatin1String("lyrics")) {
        const QString kind = request.value(QStringLiteral("kind")).toString(QStringLiteral("home"));
        const QString bid = request.value(QStringLiteral("browseId")).toString();
        const QString query = request.value(QStringLiteral("query")).toString();
        const QString continuation = request.value(QStringLiteral("continuation")).toString();
        const QString params = request.value(QStringLiteral("params")).toString();
        const QString sub = request.value(QStringLiteral("sub")).toString();
        const QString url = request.value(QStringLiteral("url")).toString();
        const int edge = jsonIndex(request.value(QStringLiteral("size")), 256);
        QString replaceKey;
        if (cmd == QLatin1String("browse")) {
            const QString fallback = QStringLiteral("browse:") + kind + QLatin1Char(':')
                + (kind == QLatin1String("search") ? query
                   : kind == QLatin1String("library") ? sub : bid);
            replaceKey = request.value(QStringLiteral("replaceKey")).toString(fallback);
        } else if (cmd == QLatin1String("lyrics")) {
            replaceKey = request.value(QStringLiteral("replaceKey")).toString(QStringLiteral("lyrics"));
        } else if (cmd == QLatin1String("suggest")) {
            // Suggestions fire per keystroke: by default each one
            // supersedes the previous one from the same client.
            replaceKey = request.value(QStringLiteral("replaceKey")).toString(QStringLiteral("suggest"));
        }
        const bool detail = kind == QLatin1String("album") || kind == QLatin1String("artist")
            || kind == QLatin1String("playlist") || kind == QLatin1String("podcast");
        const bool playCollection = cmd == QLatin1String("playCollection");
        const bool radio = kind == QLatin1String("radio");
        const bool needsId = detail || radio || kind == QLatin1String("page")
            || kind == QLatin1String("track") || kind == QLatin1String("trackMetadata")
            || kind == QLatin1String("episode") || kind == QLatin1String("credits")
            || kind == QLatin1String("playlistSuggestions");
        // Suggestions exist only for the signed-in user's own playlists.
        const bool libraryOrHistory = cmd == QLatin1String("browse")
            && (kind == QLatin1String("library") || kind == QLatin1String("history")
                || kind == QLatin1String("playlistSuggestions"));
        const bool librarySubValid = sub == QLatin1String("liked")
            || sub == QLatin1String("playlists") || sub == QLatin1String("albums")
            || sub == QLatin1String("artists") || sub == QLatin1String("songs")
            || sub == QLatin1String("subscriptions") || sub == QLatin1String("podcasts")
            || sub == QLatin1String("channels") || sub == QLatin1String("episodes")
            || sub == QLatin1String("newEpisodes");
        if (bid.size() > 512 || query.size() > 512 || continuation.size() > 16384
            || params.size() > 1024 || replaceKey.size() > 1024 || url.size() > 8192 || kind.size() > 32
            || sub.size() > 32
            || (needsId && bid.isEmpty())
            || (kind == QLatin1String("library") && cmd == QLatin1String("browse") && !librarySubValid)
            || (playCollection && !detail && !radio)
            || (cmd == QLatin1String("downloadCollection") && !detail)
            )
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid read arguments."));
        // Account pages are gated before any cache lookup or network
        // request: without a probe-verified session they are a typed
        // authentication-required error (request scope, not retryable;
        // the IPC envelope carries code/message only).
        if (libraryOrHistory && !accountVerified())
            return fail(QStringLiteral("authentication-required"),
                        QStringLiteral("Sign in to view your library and history."));
        if (!replaceKey.isEmpty()) {
            replaceKey = clientReplaceKey(clientId, replaceKey);
            const QString prior = _byReplaceKey.value(replaceKey);
            if (!prior.isEmpty())
                failPending(prior, QStringLiteral("superseded"),
                            QStringLiteral("Superseded by a newer browse request."));
        }
        // Artwork is exempt from the general request cap: a large grid plus
        // the queue asks for hundreds of images at once, and a refused
        // artwork request is final for the UI. The artwork cache
        // bounds it itself (in-flight limits + a 2048-entry waiting list).
        if (cmd == QLatin1String("artwork") ? _pending.size() >= 4096
                                            : (_pending.size() >= kMaxPendingIpcPerClient || pendingAtClientLimit(clientId)))
            return fail(QStringLiteral("busy"), QStringLiteral("Too many pending requests."));
        const quint64 ticket = ++_nextTicket;
        _pending.insert(key, Pending{id, sender, clientId, replaceKey, ticket, {}});
        if (!replaceKey.isEmpty())
            _byReplaceKey.insert(replaceKey, key);
        refreshIdle();
        if (cmd == QLatin1String("lyrics")) {
            // On demand for any track: {title, artist, album, durationSec}.
            // A no-title read returned the current state synchronously
            // above, so reaching here means a real query is present.
            const LyricsQuery lyricsQuery{
                request.value(QStringLiteral("title")).toString().left(256),
                request.value(QStringLiteral("artist")).toString().left(256),
                request.value(QStringLiteral("album")).toString().left(256),
                request.value(QStringLiteral("durationSec")).toDouble()};
            _lyrics.fetchOnDemand(lyricsQuery, [this, key, ticket](const QJsonObject &result, bool ok) {
                if (!pendingCurrent(key, ticket))
                    return;
                if (!ok) {
                    failPending(key, QStringLiteral("lyrics-unavailable"),
                                QStringLiteral("The lyrics service could not be reached."));
                    return;
                }
                settle(key, ticket, vb::ipc::Reply::ok({{QStringLiteral("lyrics"), result}}));
            });
            return {};
        }
        if (cmd == QLatin1String("suggest")) {
            const QPointer<Provider> provider(_provider);
            const quint64 token = provider->suggest(query, [this, key, ticket](SuggestReply reply) {
                if (!pendingCurrent(key, ticket))
                    return;
                if (!reply.ok) {
                    failPending(key, reply.error.code, reply.error.message);
                    return;
                }
                if (_songsOnly) {
                    QJsonArray items;
                    for (const QJsonValue &item : reply.result.value(QStringLiteral("items")).toArray()) {
                        if (!actions::hiddenBySongsOnly(item.toObject(), QStringLiteral("search")))
                            items.append(item);
                    }
                    reply.result.insert(QStringLiteral("items"), items);
                }
                settle(key, ticket, vb::ipc::Reply::ok(reply.result));
            });
            if (token)
                setPendingCancel(key, ticket, [provider, token] {
                    if (provider)
                        provider->cancel(token);
                });
            return {};
        }
        if (cmd == QLatin1String("playCollection") || cmd == QLatin1String("downloadCollection")) {
            _collectionPending = key;
            _collectionTimer.start();
            auto walk = std::make_shared<CollectionWalk>();
            walk->first.kind = kind;
            walk->first.id = bid;
            walk->maxTracks = kMaxQueueEntries;
            if (cmd == QLatin1String("playCollection")) {
                // mode:"append" queues the collection behind what is
                // already queued without disturbing playback (the
                // card menu's Add to queue); the default replaces
                // the queue and plays from its first track.
                const bool append = request.value(QStringLiteral("mode")) == QLatin1String("append");
                walk->done = [this, key, ticket, append, kind, bid](const QList<Track> &tracks, const QString &error) {
                    if (!error.isEmpty()) {
                        failPending(key, QStringLiteral("collection-incomplete"), error);
                        return;
                    }
                    if (append) {
                        int added = 0;
                        for (const Track &track : tracks) {
                            if (_playback.appendTrack(track))
                                ++added;
                        }
                        if (added == 0) {
                            failPending(key, QStringLiteral("collection-incomplete"),
                                        QStringLiteral("There are no queueable tracks in this collection."));
                            return;
                        }
                        settle(key, ticket, vb::ipc::Reply::ok(
                            {{QStringLiteral("count"), added}, {QStringLiteral("appended"), true}}));
                        return;
                    }
                    if (tracks.isEmpty() || !_playback.playTracks(tracks, 0, {kind, bid})) {
                        failPending(key, QStringLiteral("collection-incomplete"),
                                    QStringLiteral("There are no queueable tracks in this collection."));
                        return;
                    }
                    settle(key, ticket, vb::ipc::Reply::ok(
                        {{QStringLiteral("count"), tracks.size()},
                         {QStringLiteral("queueRevision"), double(_playback.queue().revision())}}));
                };
            } else {
                // Live per-collection progress: "preparing" while the
                // song list is gathered, then counts per collection id.
                _downloads.beginCollection(bid);
                walk->done = [this, key, ticket, bid](const QList<Track> &tracks, const QString &error) {
                    if (!error.isEmpty()) {
                        _downloads.endCollection(bid);
                        failPending(key, QStringLiteral("collection-incomplete"), error);
                        return;
                    }
                    for (const Track &track : tracks)
                        _downloadTracks.insert(track.id, track);
                    const DownloadManager::EnqueueResult result = _downloads.enqueue(tracks);
                    // After enqueueing: the collection never reads as idle in between.
                    _downloads.setCollectionTracks(bid, tracks);
                    settle(key, ticket, vb::ipc::Reply::ok({{QStringLiteral("queued"), result.queued},
                                                            {QStringLiteral("skipped"), result.skipped}}));
                };
            }
            enumerateCollection(key, ticket, std::move(walk));
            return {};
        }
        if (cmd == QLatin1String("artwork")) {
            const quint64 token = _artwork.fetch(url, edge, [this, key, ticket, url, edge](const QString &path) {
                settle(key, ticket, vb::ipc::Reply::ok({{QStringLiteral("path"), path},
                    {QStringLiteral("url"), url}, {QStringLiteral("size"), edge}}));
            });
            if (token)
                setPendingCancel(key, ticket, [this, token] { _artwork.cancel(token); });
            return {};
        }

        return {};
    }

    // --- settings / maintenance --------------------------------------
    if (cmd == QLatin1String("settingsGet")) {
        QJsonObject out = _settings;
        out.insert(QStringLiteral("providerMode"), _providerMode);
        out.insert(QStringLiteral("audioMode"), _audioMode);
        out.insert(QStringLiteral("ipFamily"), _http.ipFamily());
        out.insert(QStringLiteral("qualityPolicy"),
                   _settings.value(QStringLiteral("qualityPolicy")).toString(QStringLiteral("default")));
        out.insert(QStringLiteral("downloadDir"), _downloads.downloadDir());
        out.insert(QStringLiteral("downloadQuality"),
                   _settings.value(QStringLiteral("downloadQuality")).toString(QStringLiteral("best")));
        out.insert(QStringLiteral("downloadLyrics"),
                   _settings.value(QStringLiteral("downloadLyrics")).toBool(true));
        out.insert(QStringLiteral("downloadConcurrency"),
                   _settings.value(QStringLiteral("downloadConcurrency")).toInt(2));
        out.insert(QStringLiteral("songsOnly"), _settings.value(QStringLiteral("songsOnly")).toBool(false));
        out.insert(QStringLiteral("signedPlayback"), _settings.value(QStringLiteral("signedPlayback")).toBool(false));
        out.insert(QStringLiteral("endlessPlayback"), _endlessPlayback);
        out.insert(QStringLiteral("lyricsSidecar"), _settings.value(QStringLiteral("lyricsSidecar")).toBool(false));
        out.insert(QStringLiteral("trackCacheMiB"), _settings.value(QStringLiteral("trackCacheMiB")).toInt(defaultTrackCacheMiB()));
        out.insert(QStringLiteral("crossfadeSec"), _playback.crossfadeSec());
        out.insert(QStringLiteral("lyricsAuto"),
                   _settings.value(QStringLiteral("lyricsAuto")).toBool(true));
        out.insert(QStringLiteral("discordPresence"), _settings.value(QStringLiteral("discordPresence")).toBool());
        out.insert(QStringLiteral("authenticated"), accountVerified());
        out.insert(QStringLiteral("account"), accountJson());
        if (_provider)
            out.insert(QStringLiteral("capabilities"), _provider->capabilities().toJson());
        return ok(out);
    }
    if (cmd == QLatin1String("settingsSet")) {
        const QString skey = request.value(QStringLiteral("key")).toString();
        const QJsonValue sval = request.value(QStringLiteral("value"));
        if (skey == QLatin1String("providerMode")) {
            const QString mode = sval.toString();
            if (mode != QLatin1String("fixture") && mode != QLatin1String("innertube"))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("providerMode must be fixture or innertube."));
            _settings.insert(skey, mode);
            applySettings(_settings);
            if (!_changedTimer.isActive())
                _changedTimer.start();
           
        } else if (skey == QLatin1String("ipFamily")) {
            const QString family = sval.toString();
            if (family != QLatin1String("automatic") && family != QLatin1String("ipv4")
                && family != QLatin1String("ipv6"))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("Connection type must be Automatic, IPv4, or IPv6."));
            if (!applyIpFamily(family))
                return fail(QStringLiteral("network"), QStringLiteral("Could not switch the connection type."));
            _settings.insert(skey, family);
        } else if (skey == QLatin1String("audioMode")) {
            const QString mode = sval.toString();
            if (mode != QLatin1String("pipewire") && mode != QLatin1String("null")
                && mode != QLatin1String("null-fast"))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("unknown audioMode."));
            _settings.insert(skey, mode);
            applySettings(_settings);
            if (!_changedTimer.isActive())
                _changedTimer.start();
        } else if (skey == QLatin1String("qualityPolicy")) {
            const QString mode = sval.toString();
            if (mode != QLatin1String("default") && mode != QLatin1String("bandwidth-conscious"))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("qualityPolicy must be default or bandwidth-conscious."));
            _settings.insert(skey, mode);
            applySettings(_settings);
        } else if (skey == QLatin1String("trayEnabled")) {
            _settings.insert(skey, sval.toBool());
            applySettings(_settings);
        } else if (skey == QLatin1String("downloadDir")) {
            const QString dir = sval.toString();
            if (!sval.isString() || dir.isEmpty() || !QDir::isAbsolutePath(dir))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("downloadDir must be an absolute path."));
            _settings.insert(skey, dir);
            applySettings(_settings);
        } else if (skey == QLatin1String("downloadQuality")) {
            const QString mode = sval.toString();
            if (mode != QLatin1String("best") && mode != QLatin1String("bandwidth-conscious"))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("downloadQuality must be best or bandwidth-conscious."));
            _settings.insert(skey, mode);
            applySettings(_settings);
        } else if (skey == QLatin1String("downloadLyrics")) {
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("downloadLyrics must be a boolean."));
            _settings.insert(skey, sval.toBool());
            applySettings(_settings);
        } else if (skey == QLatin1String("lyricsSidecar")) {
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"), QStringLiteral("lyricsSidecar must be a boolean."));
            _settings.insert(skey, sval.toBool());
            applySettings(_settings);
        } else if (skey == QLatin1String("songsOnly") || skey == QLatin1String("endlessPlayback")) {
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("%1 must be a boolean.").arg(skey));
            _settings.insert(skey, sval.toBool());
            applySettings(_settings);
        } else if (skey == QLatin1String("signedPlayback")) {
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("signedPlayback must be a boolean."));
            const bool changed = _settings.value(skey).toBool(false) != sval.toBool();
            _settings.insert(skey, sval.toBool());
            applySettings(_settings);
            if (changed) {
                // Enabling the setting during an age-restricted error is
                // the same standing approval as having it on first: retry
                // through the signed profile now.
                if (sval.toBool()
                    && _playback.errorCode() == QLatin1String("age-restricted")
                    && accountVerified() && _provider
                    && _provider->capabilities().authenticatedPlayback)
                    _playback.retryCurrentSigned();
                publishSoon();
            }
        } else if (skey == QLatin1String("crossfadeSec")) {
            // Slider value in seconds, kept to one decimal; 0 turns it off.
            const double value = sval.toDouble(-1);
            if (!sval.isDouble() || !std::isfinite(value) || value < 0 || value > 12)
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("crossfadeSec must be a number of seconds from 0 (off) to 12."));
            _settings.insert(skey, std::round(value * 10.0) / 10.0);
            applySettings(_settings);
        } else if (skey == QLatin1String("trackCacheMiB")) {
            const double value = sval.toDouble(-1);
            if (!sval.isDouble() || value < 0 || value > 16384 || value != int(value))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("trackCacheMiB must be an integer from 0 (off) to 16384."));
            _settings.insert(skey, int(value));
            applySettings(_settings);
        } else if (skey == QLatin1String("downloadConcurrency")) {
            const double value = sval.toDouble(-1);
            if (!sval.isDouble() || value < 1 || value > 4 || value != int(value))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("downloadConcurrency must be an integer from 1 to 4."));
            _settings.insert(skey, int(value));
            applySettings(_settings);
        } else if (skey == QLatin1String("lyricsAuto")) {
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("lyricsAuto must be a boolean."));
            _settings.insert(skey, sval.toBool());
            applySettings(_settings);
        } else if (skey == QLatin1String("discordPresence")) {
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("discordPresence must be a boolean."));
            _settings.insert(skey, sval);
            applySettings(_settings);
        } else if (skey == QLatin1String("sidebarLocked")) {
            // Frontend-owned UI preference, persisted opaquely like
            // trayEnabled's storage half. applySettings reads only
            // specific keys, so it tolerates this key untouched; no
            // backend side effect is needed here.
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("sidebarLocked must be a boolean."));
            _settings.insert(skey, sval.toBool());
        } else if (skey == QLatin1String("trayHintShown")) {
            // Frontend-owned preference: the first-close hint that the
            // app keeps running in the tray is shown once.
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("trayHintShown must be a boolean."));
            _settings.insert(skey, sval.toBool());
        } else if (skey == QLatin1String("queuePanelShown")) {
            // Frontend-owned UI preference (window right panel, the
            // mpd-player pattern): persisted opaquely, boolean only.
            if (!sval.isBool())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("queuePanelShown must be a boolean."));
            _settings.insert(skey, sval.toBool());
        } else if (skey == QLatin1String("queuePanelWidth")) {
            const double value = sval.toDouble(-1);
            if (!sval.isDouble() || value < 360 || value > 560 || value != int(value))
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("queuePanelWidth must be an integer from 360 to 560."));
            _settings.insert(skey, int(value));
        } else if (skey == QLatin1String("recentSearches")) {
            // Frontend-owned search history, persisted opaquely like
            // sidebarLocked. Shape: newest first, each entry either a
            // legacy query string or a {q, t} object (query + search
            // type); kept in the shape sent, sanitized here so
            // storage stays bounded.
            if (!sval.isArray())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("recentSearches must be an array."));
            static const QStringList kRecentTypes = {
                QStringLiteral("all"), QStringLiteral("songs"),
                QStringLiteral("videos"), QStringLiteral("artists"),
                QStringLiteral("albums"), QStringLiteral("playlists")};
            QJsonArray clean;
            for (const QJsonValue &entry : sval.toArray()) {
                if (clean.size() >= 24)
                    break;
                if (entry.isString()) {
                    const QString q = entry.toString().trimmed();
                    if (!q.isEmpty())
                        clean.append(q.left(200));
                } else if (entry.isObject()) {
                    const QJsonObject obj = entry.toObject();
                    const QString q = obj.value(QStringLiteral("q")).toString().trimmed();
                    if (q.isEmpty())
                        continue;
                    QString t = obj.value(QStringLiteral("t")).toString();
                    if (!kRecentTypes.contains(t))
                        t = QStringLiteral("all");
                    clean.append(QJsonObject{{QStringLiteral("q"), q.left(200)},
                                             {QStringLiteral("t"), t}});
                }
            }
            _settings.insert(skey, clean);
        } else if (skey == QLatin1String("playedEpisodes")) {
            // Frontend-owned local "Mark as played" episode list,
            // persisted opaquely like recentSearches. Shape: newest
            // first episode ids; trimmed, deduped, capped.
            if (!sval.isArray())
                return fail(QStringLiteral("invalid-argument"),
                            QStringLiteral("playedEpisodes must be an array."));
            QJsonArray clean;
            QStringList seen;
            for (const QJsonValue &entry : sval.toArray()) {
                if (clean.size() >= 500)
                    break;
                if (!entry.isString())
                    continue;
                const QString id = entry.toString().trimmed();
                if (id.isEmpty() || id.size() > 64 || seen.contains(id))
                    continue;
                seen.append(id);
                clean.append(id);
            }
            _settings.insert(skey, clean);
        } else {
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Unknown settings key."));
        }
        persistSettings();
        return ok({{QStringLiteral("settings"), _settings}});
    }
    if (cmd == QLatin1String("forceFetch")) {
        // Outside-the-app edits (for example a playlist added on the
        // web) leave the browse cache stale. Drop it, clear session
        // rating overrides, fetch the sidebar playlist list from the
        // network again, and tell open views to re-browse.
        ++_cacheEpoch;
        clearLikedState();
        _store.clearCaches();
        refreshLibraryPlaylists();
        const QJsonArray scopes{
            QStringLiteral("library:playlists"), QStringLiteral("library:albums"),
            QStringLiteral("library:artists"), QStringLiteral("library:subscriptions"),
            QStringLiteral("library:podcasts"), QStringLiteral("library:episodes"),
            QStringLiteral("library:newEpisodes"), QStringLiteral("library:songs"),
            QStringLiteral("library:liked"), QStringLiteral("history"),
            QStringLiteral("home")};
        broadcastEvent({{QStringLiteral("event"), QStringLiteral("libraryChanged")},
                        {QStringLiteral("command"), QStringLiteral("forceFetch")},
                        {QStringLiteral("scopes"), scopes}});
        return ok({{QStringLiteral("cleared"), true},
                   {QStringLiteral("scopes"), scopes}});
    }
    if (cmd == QLatin1String("cacheClear")) {
        ++_cacheEpoch;
        updateCurrentArtwork(QString{});
        _artwork.clear();
        _store.clearCaches();
        if (!_changedTimer.isActive())
            _changedTimer.start();
        return ok({{QStringLiteral("cleared"), true}});
    }
    if (cmd == QLatin1String("cancelRead")) {
        const QString rk = request.value(QStringLiteral("replaceKey")).toString();
        const QString pendingRead = _byReplaceKey.value(clientReplaceKey(clientId, rk));
        if (!pendingRead.isEmpty())
            failPending(pendingRead, QStringLiteral("cancelled"), QStringLiteral("Cancelled by the client."));
        return ok();
    }

    return fail(QStringLiteral("unknown-command"), QStringLiteral("Unknown command."));
}

// MusicBrainz allows one request per second per client. Lookups queue
// here and leave at least 1.1 s apart; a task whose requester is gone
// is skipped without spending a slot.
void Service::pumpMusicBrainz()
{
    while (!_mbQueue.isEmpty()) {
        const qint64 now = QDateTime::currentMSecsSinceEpoch();
        if (now < _mbNextMs) {
            if (!_mbTimer.isActive())
                _mbTimer.start(int(_mbNextMs - now));
            return;
        }
        const std::function<bool()> task = _mbQueue.takeFirst();
        if (task()) {
            _mbNextMs = now + 1100;
        }
    }
}

} // namespace vb::ytmusic
