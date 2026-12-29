#pragma once

// Provider adapter boundary. All YouTube-Music-specific request
// construction and response parsing lives behind this interface; the
// service, queue, audio engine and frontend only ever see domain
// types. Metadata retrieval is kept separate from playback-source
// resolution, and expiring source URLs are never persisted.

#include "account.h"
#include "backendtypes.h"
#include "domain.h"
#include "http.h"
#include "innertube.h"
#include "innertube_player.h"
#include "innertube_write.h"

#include <QObject>
#include <QSet>
#include <QThreadPool>

#include <functional>
#include <memory>
#include <optional>

namespace vb::ytmusic {

struct BrowseReply {
    bool ok = false;
    ProviderError error; // typed failure when !ok
    BrowsePage page; // typed browse page
    std::optional<Track> songCounterpart; // internal playback metadata from next
};

// One browse read. Every field that changes the result is part of the
// request identity (service cache key, provider continuation scope).
struct BrowseRequest {
    // home | search | artist | album | playlist | page | radio |
    // library | history | track | trackMetadata | podcast | episode |
    // credits | playlistSuggestions
    // home: optional mood-chip params (info.chips[].params)
    // podcast: a show (MPSP…); episode: an episode page (MPED…);
    // credits: song credits (MPTC…); playlistSuggestions: songs to add
    // to an owned playlist (VL…), continuation = refresh
    // radio: params empty (mix) or an item's shuffleParams (shuffle)
    // page: any browseable page id (explore, charts, moods & genres,
    // categories, artist "see all" lists) with its opaque params
    // radio: up-next/radio queue seeded by a video id (`next` endpoint)
    // trackMetadata: the matching video row from `next` without Related
    // library: id is the sub-surface (liked | playlists | albums |
    // artists); history: id empty. Both are account pages and
    // are gated by the service before they reach a provider.
    QString kind;
    QString id; // browse id, or video id for radio
    QString query; // search text
    QString continuation; // scoped token from an earlier page of this same request
    QString searchType = QStringLiteral("songs"); // search only: all|songs|videos|artists|albums|playlists|podcasts|episodes
    QString params; // opaque provider params (page kinds), replayed verbatim
};

// Search suggestions: completion queries plus rich entity rows.
struct SuggestReply {
    bool ok = false;
    ProviderError error;
    QJsonObject result; // {queries:[string], items:[domain item]}
};

// Account write completion: result carries the confirmed outcome
// (e.g. {playlistId} for playlistCreate).
struct MutateReply {
    bool ok = false;
    ProviderError error;
    QJsonObject result;
};

// Resolution completion: exactly one of source / error is meaningful.
using ResolveDone = std::function<void(std::optional<SourceDesc>, ProviderError)>;

// Per-resolution options. `quality` unset means the
// provider's playback policy applies; `contentConfirmed` is true only
// for the single user-confirmed retry of a track that failed with
// content-confirmation-required, never by default.
struct ResolveOptions {
    std::optional<innertube::QualityPolicy> quality;
    bool contentConfirmed = false;
    bool songsOnly = false;
    // Explicit signed retry of an age-restricted track (the manual
    // "Play signed-in" fallback). Default false everywhere except that
    // retry.
    bool signedRetry = false;
    // Standing setting-backed signed fallback for foreground playback:
    // when the signedPlayback setting is on and the session is verified,
    // an age-restricted track retries through the signed profile without
    // a manual confirmation. Downloads, track-cache fetches and
    // next-track preparation leave this false and stay anonymous.
    bool signedAuto = false;
};

class Provider : public QObject {
    Q_OBJECT
signals:
    // Updated session values from a signed response. Opaque here;
    // AccountManager::mergeSessionUpdates decides what to accept.
    void sessionUpdated(const QList<QPair<QByteArray, QByteArray>> &updates);

public:
    explicit Provider(QObject *parent = nullptr) : QObject(parent) {}
    ~Provider() override = default;

    // Provider-wide capabilities for the current access mode. Stable
    // for the provider's lifetime until authentication exists.
    virtual ProviderCapabilities capabilities() const = 0;
    // Returns a cancellation token (cancel), or 0 when `done` already ran.
    virtual quint64 browse(const BrowseRequest &request, std::function<void(BrowseReply)> done) = 0;
    using ArtistHandleDone = std::function<void(const QString &channelId, const ProviderError &error)>;
    virtual quint64 resolveArtistHandle(const QString &, ArtistHandleDone done)
    {
        done({}, ProviderError::make(QStringLiteral("unsupported"),
                                     QStringLiteral("Artist handles are unavailable with this provider."),
                                     QStringLiteral("provider"), false));
        return 0;
    }
    // Search suggestions for a partial query; default: unsupported.
    virtual quint64 suggest(const QString &query, std::function<void(SuggestReply)> done)
    {
        SuggestReply r;
        r.error = ProviderError::make(QStringLiteral("invalid-argument"),
                                      QStringLiteral("Suggestions are not supported by this provider."),
                                      QStringLiteral("provider"), false);
        done(r);
        (void)query;
        return 0;
    }
    // Quality preference (QualityPolicy): provider-internal representation
    // choice; the default implementation ignores it (no selection
    // capability). Takes effect on the next resolution.
    virtual void setQualityPolicy(innertube::QualityPolicy) {}
    // Signed-in session snapshot (immutable; null clears). The
    // default implementation ignores it: providers without account
    // support stay anonymous. setSessionVerified reports the probe
    // verdict (true only for a verified SignedIn session).
    virtual void setSession(std::shared_ptr<const AccountSession>) {}
    virtual void setSessionVerified(bool) {}
    // Signed playback opt-in (Settings). Default no-op like the
    // quality policy; gates automatic and explicit signed retries from
    // the next resolution.
    virtual void setSignedPlaybackEnabled(bool) {}
    // Account write. The plan is already validated
    // (innertube::planMutation). Default: unsupported. Implementations
    // must refuse unless the session is probe-verified.
    virtual quint64 mutate(const innertube::MutationPlan &plan, std::function<void(MutateReply)> done)
    {
        MutateReply r;
        r.error = ProviderError::make(QStringLiteral("authentication-required"),
                                      QStringLiteral("Account changes need a signed-in YouTube Music account."),
                                      QStringLiteral("request"), false);
        done(r);
        (void)plan;
        return 0;
    }
    // Like/unlike one song.
    // Exactly one signed WEB_REMIX request when it runs; never
    // anonymous, never retried past a denial. Default:
    // authentication-required, completed synchronously with token 0.
    virtual quint64 setLiked(const QString &videoId, bool liked,
                             std::function<void(const ProviderError &)> done)
    {
        done(ProviderError::make(
            QStringLiteral("authentication-required"),
            QStringLiteral("Liking songs needs a signed-in YouTube Music account."),
            QStringLiteral("request"), false));
        (void)videoId;
        (void)liked;
        return 0;
    }
    // Playlist artwork upload: resumable two-step upload of a local
    // image file, completing with the encrypted blob id the edit
    // action carries. Default: unsupported. Implementations must
    // refuse unless the session is probe-verified, like mutate.
    virtual quint64 uploadPlaylistThumbnail(
        const QString &, std::function<void(const QString &, ProviderError)> done)
    {
        done(QString(), ProviderError::make(QStringLiteral("provider-unavailable"),
                                            QStringLiteral("Playlist artwork upload is not supported by this provider."),
                                            QStringLiteral("request"), false));
        return 0;
    }
    // Session probe (browse VLLM classification). Default: Unknown,
    // completed synchronously with token 0.
    virtual quint64 probeSession(std::function<void(SessionProbe)> done)
    {
        done(SessionProbe::Unknown);
        return 0;
    }
    // Resolves a stable track identity into a currently valid source.
    // Returns a cancellation token, or 0 when `done` already ran.
    virtual quint64 resolveSource(const Track &track, ResolveDone done,
                                  const ResolveOptions &opts = {}) = 0;
    virtual QJsonObject accountState() const = 0;
    // Cancels a browse token.
    virtual void cancel(quint64) {}
    // Cancels a resolveSource token (its own namespace). A cancelled
    // resolution never calls `done`.
    virtual void cancelResolution(quint64 token) { cancel(token); }
    // Anonymous-session reset after a media refusal: forget the visitor
    // pass and session cookies so later resolutions start fresh (what an
    // app restart does). Returns false when rate-limited or unsupported.
    virtual bool resetAnonymousSession(const QString &reason)
    {
        (void)reason;
        return false;
    }
    // Provider-specific, secret-free diagnostics (no URLs, no visitor id).
    virtual QJsonObject diagnostics() const { return {}; }
    virtual int workerCount() const { return 0; }
};

// Deterministic fixture catalog: the default provider and the test
// seam. Tracks carry synthetic ids; media resolves to files under
// VB_YT_MUSIC_FIXTURE_MEDIA_DIR (or http://127.0.0.1 URLs under
// VB_YT_MUSIC_FIXTURE_URL_PREFIX) when present.
class FixtureProvider : public Provider {
public:
    explicit FixtureProvider(QObject *parent = nullptr);
    // Account choice for the fixture catalog: session setters are
    // deliberate no-ops. Capabilities stay anonymous and library or
    // history reads stay gated by the service (the fixture probe
    // verdict is Unknown, so it never verifies).
    void setSession(std::shared_ptr<const AccountSession>) override {}
    void setSessionVerified(bool) override {}
    // In-memory like set (capability stays false; the UI gates on
    // signed-in, which fixture mode never reaches).
    quint64 setLiked(const QString &videoId, bool liked,
                     std::function<void(const ProviderError &)> done) override;
    ProviderCapabilities capabilities() const override;
    quint64 browse(const BrowseRequest &request, std::function<void(BrowseReply)> done) override;
    quint64 resolveSource(const Track &track, ResolveDone done, const ResolveOptions &opts = {}) override;
    QJsonObject accountState() const override;
    static QList<Track> catalog();

private:
    QString _mediaDir;
    QString _urlPrefix;
    quint64 _urlResolutions = 0;
    QSet<QString> _likedTracks;
};

// Anonymous InnerTube provider (unofficial; PROVIDER-RESEARCH.md).
//
// Metadata: WEB_REMIX `browse`/`search` on music.youtube.com.
// Playback: one `player` request per resolution with the fixed profile
// from innertube_client.h, interpreted by innertube_player.cpp. The
// result is a plain, expiring media URL that the provider-agnostic
// decoder opens with the profile's User-Agent.
//
// Resolution sequence (each step cancellable; tokens are this class's
// own namespace, see cancelResolution):
// 1. visitor session: reuse the in-memory visitor id, or bootstrap
// one (`visitor_id`), coalescing concurrent waiters;
// 2. `player` request at Critical priority (never starved by browse
// or artwork);
// 3. parse: playability verdict, delivery boundary, format policy;
// 4. honor any server-enforced pre-roll window before completing;
// 5. complete with a SourceDesc carrying the URL's expiry.
// A refusal at any step completes once with a typed ProviderError and
// is final for that resolution. There is no client hopping and no URL
// re-rolling. Deciphering happens only for signed playback of an
// `age-restricted` track: one TVHTML5 request with the pinned verified
// session, one selected format. Foreground playback retries
// automatically when `signedPlayback` is on and the session is verified
// (signedAuto option); the explicit `signedRetry` option is the manual
// fallback. Age-restricted track ids are remembered in memory so a
// repeat play goes straight to the signed profile.
//
// Account session: an immutable snapshot installed with setSession
// signs WEB_REMIX metadata requests and signed playback retries
// (automatic or explicit) (the header material comes from account.cpp;
// this file never names credential headers). Normal playback `player` requests use the
// playback profile with no session argument, so they stay anonymous
// whether or not a session is installed. Capabilities flip to signed-in
// access only after setSessionVerified(true) (the probe verdict);
// authenticatedPlayback additionally requires signedPlayback enabled.
class InnerTubeProvider : public Provider {
public:
    InnerTubeProvider(HttpScheduler *http, QObject *parent = nullptr);
    ~InnerTubeProvider() override;
    ProviderCapabilities capabilities() const override;
    quint64 browse(const BrowseRequest &request, std::function<void(BrowseReply)> done) override;
    quint64 resolveArtistHandle(const QString &handle, ArtistHandleDone done) override;
    quint64 suggest(const QString &query, std::function<void(SuggestReply)> done) override;
    quint64 mutate(const innertube::MutationPlan &plan, std::function<void(MutateReply)> done) override;
    quint64 uploadPlaylistThumbnail(
        const QString &path, std::function<void(const QString &, ProviderError)> done) override;
    quint64 setLiked(const QString &videoId, bool liked,
                     std::function<void(const ProviderError &)> done) override;
    void setQualityPolicy(innertube::QualityPolicy policy) override { _quality = policy; }
    void setSession(std::shared_ptr<const AccountSession> session) override;
    void setSessionVerified(bool verified) override;
    void setSignedPlaybackEnabled(bool enabled) override { _signedPlaybackEnabled = enabled; }
    quint64 probeSession(std::function<void(SessionProbe)> done) override;
    quint64 resolveSource(const Track &track, ResolveDone done, const ResolveOptions &opts = {}) override;
    QJsonObject accountState() const override;
    QJsonObject diagnostics() const override;
    int workerCount() const override { return _parsePool.activeThreadCount(); }

    void cancel(quint64 token) override { _http->cancel(token); }
    void cancelResolution(quint64 token) override;

private:
    struct Resolution {
        QString videoId;
        Track track;
        double durationHint = 0;
        std::optional<innertube::QualityPolicy> quality;
        bool contentConfirmed = false;
        bool signedRetry = false;
        bool signedAuto = false;
        QString requestedId; // track id at resolve start (age-gate cache key)
        std::shared_ptr<const AccountSession> signedSession;
        quint64 signedGeneration = 0;
        bool signedRequestSent = false;
        bool signedSessionCounted = false;
        bool ageCounterpartTried = false;
        bool ageCounterpartMode = false;
        bool ageCounterpartCounted = false;
        ResolveDone done;
        quint64 httpToken = 0; // player request in flight
        quint64 decipherToken = 0;
        bool awaitingVisitor = false;
        class QTimer *preroll = nullptr; // pre-roll window in progress
    };

    quint64 post(const QString &endpoint, const QJsonObject &payload, HttpPriority priority,
                 std::function<void(const HttpResult &)> done, const QString &visitor = {},
                 bool idempotent = true, bool anonymous = false);
    void completeBrowse(const BrowseRequest &request, const QString &scope,
                        const QString &requestVisitor, bool json, const innertube::Page &parsed,
                        const QString &responseVisitor, const std::function<void(BrowseReply)> &done);
    // Visitor session (in memory only, never logged or persisted).
    void requireVisitor(quint64 resolution);
    void visitorSettled(const ProviderError &error);
    void noteVisitor(const QString &visitor);
    quint64 browseRequest(const BrowseRequest &request, std::function<void(BrowseReply)> done,
                          bool anonymous);
    quint64 browseTrack(const BrowseRequest &request, std::function<void(BrowseReply)> done,
                        bool anonymous = false);
    quint64 browsePlaylistSuggestions(const BrowseRequest &request, std::function<void(BrowseReply)> done);
    static QString browseScope(const BrowseRequest &request);
public:
    bool resetAnonymousSession(const QString &reason) override;
private:
    qint64 _lastSessionResetMs = 0;
    quint64 _sessionResets = 0;
    QString _lastSessionResetReason;
    void requestPlayer(quint64 resolution);
    void requestSignedPlayer(quint64 resolution);
    bool signedPlaybackEligible() const;
    bool startSignedResolution(quint64 resolution);
    void applySignedPlayer(quint64 resolution, const innertube::PlayerResult &parsed,
                           const innertube::AudioFormat &format);
    void finishPlayerSource(quint64 resolution, const innertube::PlayerResult &parsed,
                            const innertube::AudioFormat &format, const QString &userAgent);
    void failSignedSession(quint64 resolution);
    void resolveSongVersion(quint64 resolution, const Track &track, bool anonymous = false);
    void searchSongVersion(quint64 resolution, const Track &track, bool anonymous = false);
    void verifySongRelease(quint64 resolution, QList<Track> candidates, bool anonymous = false);
    void useSongVersion(quint64 resolution, const Track &song);
    void finish(quint64 resolution, std::optional<SourceDesc> source, ProviderError error);
    // Shared account-write token bucket (mutate and setLiked).
    bool consumeWriteToken();

    HttpScheduler *_http;
    std::shared_ptr<const AccountSession> _session; // metadata signing snapshot; null = anonymous
    bool _sessionVerified = false; // probe verdict SignedIn for _session
    bool _signedPlaybackEnabled = false;
    // Age-restricted track ids seen by the provider, in memory only:
    // repeat foreground playback with signed eligible skips the
    // anonymous attempt. Never persisted or published.
    QSet<QString> _ageRestrictedIds;
    class FormatDecipher *_decipher = nullptr;
    // Account-write token bucket: 5 burst, 1 per second refill,
    // so a frontend bug can never hammer the user's account.
    double _writeTokens = 5;
    qint64 _writeRefillMs = 0;
    quint64 _writesOk = 0;
    quint64 _writesFailed = 0;
    QString _lastWriteError;
    QHash<QString, QString> _visitors; // scoped continuation -> visitor it was issued to
    QString _visitor; // session visitor for playback
    quint64 _visitorToken = 0; // bootstrap in flight
    QHash<quint64, Resolution> _resolutions;
    quint64 _nextResolution = 0;
    // Session-probe evidence (secret-free): why the last probe
    // concluded as it did — verdict name, HTTP status / coarse
    // transport error, response size, and whether the raw body
    // carried a playlist shelf or a logged-out signal at all. This
    // distinguishes "Google refused the request" (HTTP error) from
    // "the response shape changed" (200, no shelf) without ever
    // recording URLs, headers or bodies.
    quint64 _probeAttempts = 0;
    QString _probeLastVerdict;
    int _probeLastHttpStatus = 0;
    QString _probeLastError;
    qsizetype _probeLastBodyBytes = 0;
    bool _probeLastShelf = false;
    bool _probeLastLoggedOut = false;
    int _probeLastShelfCount = 0;
    int _probeLastShelfMaxArray = 0;
    QString _probeLastShelfKeys;
    bool _probeLastLoggedIn1 = false;
    bool _probeLastLoggedIn0 = false;
    bool _probeLastSignInEndpoint = false;
    bool _probeLastVisitorData = false;
    // Diagnostics counters (secret-free).
    quint64 _resolveStarted = 0;
    quint64 _resolveSucceeded = 0;
    quint64 _resolveFailed = 0;
    quint64 _ageCounterpartOk = 0;
    quint64 _ageCounterpartFailed = 0;
    quint64 _signedAttempts = 0;
    quint64 _signedOk = 0;
    quint64 _signedDenied = 0;
    QString _lastSignedPlayability;
    QString _lastPlayability;
    QString _lastError;
    QString _lastFormat;
    innertube::QualityPolicy _quality = innertube::QualityPolicy::Automatic;
    // Response decoding/walking pool (see browse). Declared last so it
    // is destroyed first; the destructor also drains it explicitly.
    QThreadPool _parsePool;
};

} // namespace vb::ytmusic
