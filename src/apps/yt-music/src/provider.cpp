#include "provider.h"

#include "decipher.h"

#include "innertube.h"
#include "innertube_player.h"

#include <QBuffer>
#include <QCryptographicHash>
#include <QImageReader>
#include <QDir>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QDate>
#include <QDateTime>
#include <QNetworkRequest>
#include <QPointer>
#include <QSet>
#include <QThreadPool>
#include <QTimer>
#include <QRegularExpression>
#include <QUrl>
#include <QUrlQuery>

#include <algorithm>
#include <cmath>

namespace vb::ytmusic {
namespace {

// ------------------------------------------------------------------
// Fixture catalog (synthetic, deterministic; ids are not real videos).
// ------------------------------------------------------------------
BrowseItem item(const Track &t)
{
    return browseItemFromTrack(t);
}

BrowseSection section(const QString &title, const QList<Track> &tracks)
{
    BrowseSection out;
    out.title = title;
    for (const Track &t : tracks)
        out.items.append(item(t));
    return out;
}

BrowsePage page(const QString &kind, const QString &title, QVector<BrowseSection> sections,
                const QString &continuation = {})
{
    BrowsePage out;
    out.hasKind = true;
    out.kind = kind;
    out.hasTitle = true;
    out.title = title;
    out.hasSections = true;
    out.sections = std::move(sections);
    if (!continuation.isEmpty())
        out.continuation = continuation;
    return out;
}

BrowseReply okReply(BrowsePage p)
{
    BrowseReply r;
    r.ok = true;
    r.page = std::move(p);
    return r;
}


BrowseReply errReply(ProviderError e)
{
    BrowseReply r;
    r.ok = false;
    r.error = std::move(e);
    return r;
}

ProviderError requestError(const char *code, const char *message)
{
    return ProviderError::make(QString::fromLatin1(code), QString::fromLatin1(message),
                               QStringLiteral("request"), false);
}

constexpr int kMaxTokenLength = innertube::kMaxTokenLength;

QString contextKey(const QString &kind, const QString &id, const QString &query)
{
    const auto encoded = QJsonDocument(QJsonArray{kind, id, query}).toJson(QJsonDocument::Compact);
    return QString::fromLatin1(QCryptographicHash::hash(encoded, QCryptographicHash::Sha256).toHex());
}

bool validFixtureId(const QString &id)
{
    static const QRegularExpression allowed(QStringLiteral("^[a-zA-Z0-9_-]{1,128}$"));
    return allowed.match(id).hasMatch();
}

} // namespace

// ------------------------------------------------------------------
// FixtureProvider
// ------------------------------------------------------------------

FixtureProvider::FixtureProvider(QObject *parent)
    : Provider(parent)
    , _mediaDir(qEnvironmentVariable("VB_YT_MUSIC_FIXTURE_MEDIA_DIR"))
    , _urlPrefix(qEnvironmentVariable("VB_YT_MUSIC_FIXTURE_URL_PREFIX"))
{
}

QList<Track> FixtureProvider::catalog()
{
    QList<Track> out;
    const struct {
        const char *id, *title, *artist, *album;
        double secs;
    } rows[] = {
        {"fixture-tone-1", "Fixture Tone One", "Vb Fixtures", "Generated Signals", 12},
        {"fixture-tone-2", "Fixture Tone Two", "Vb Fixtures", "Generated Signals", 12},
        {"fixture-sweep", "Fixture Sweep", "Vb Fixtures", "Generated Signals", 15},
        {"fixture-chord", "Fixture Chord", "Vb Fixtures", "Generated Signals", 12},
        {"fixture-voice", "Fixture Voice", "Vb Fixtures", "Spoken Fixtures", 8},
    };
    for (const auto &row : rows) {
        Track t;
        t.id = QString::fromUtf8(row.id);
        t.title = QString::fromUtf8(row.title);
        t.artist = QString::fromUtf8(row.artist);
        t.album = QString::fromUtf8(row.album);
        t.durationSec = row.secs;
        t.artistId = QStringLiteral("fixture-artist-vb");
        t.albumId = QStringLiteral("fixture-album-signals");
        out.append(t);
    }
    return out;
}

ProviderCapabilities FixtureProvider::capabilities() const
{
    // Deterministic offline catalog. Playback is a real capability only
    // when a fixture media source is configured; otherwise every track
    // would fail, so it is not advertised.
    ProviderCapabilities c;
    c.providerMode = QStringLiteral("fixture");
    c.anonymousBrowse = c.anonymousSearch = true;
    c.home = c.artist = c.album = c.playlist = true;
    c.anonymousPlayback = !_mediaDir.isEmpty() || !_urlPrefix.isEmpty();
    c.seeking = true;
    c.backgroundPlayback = true;
    if (!c.anonymousPlayback)
        c.playbackReason = QStringLiteral("fixture-media-unconfigured");
    return c;
}

QJsonObject FixtureProvider::accountState() const
{
    return {{QStringLiteral("authenticated"), false},
            {QStringLiteral("mode"), QStringLiteral("fixture")},
            {QStringLiteral("identity"), QStringLiteral("anonymous fixture catalog")}};
}

quint64 FixtureProvider::setLiked(const QString &videoId, bool liked,
                                  std::function<void(const ProviderError &)> done)
{
    // In-memory round-trip for tests: the fixture catalog has no
    // account, so this never leaves the process and never changes
    // capabilities (libraryModification stays false).
    if (!validFixtureId(videoId)) {
        done(ProviderError::make(QStringLiteral("content-unavailable"),
                                  QStringLiteral("This is not a fixture track identity."),
                                  QStringLiteral("track"), false));
        return 0;
    }
    if (liked)
        _likedTracks.insert(videoId);
    else
        _likedTracks.remove(videoId);
    done(ProviderError{});
    return 0;
}

quint64 FixtureProvider::browse(const BrowseRequest &request, std::function<void(BrowseReply)> done)
{
    const QString &kind = request.kind;
    const QString &id = request.id;
    const QString &query = request.query;
    const QString &continuation = request.continuation;
    const QString &searchType = request.searchType;
    if (!continuation.isEmpty()) {
        done(errReply(requestError("invalid-continuation", "The fixture catalog has no further pages.")));
        return 0;
    }
    const QList<Track> cat = catalog();
    if (kind == QLatin1String("home")) {
        QVector<BrowseSection> sections;
        sections.append(section(QStringLiteral("Fixture tracks"), cat));
        Track artist;
        artist.id = QStringLiteral("fixture-artist-vb");
        artist.title = QStringLiteral("Vb Fixtures");
        artist.kind = QStringLiteral("artist");
        Track album;
        album.id = QStringLiteral("fixture-album-signals");
        album.title = QStringLiteral("Generated Signals");
        album.artist = QStringLiteral("Vb Fixtures");
        album.kind = QStringLiteral("album");
        sections.append(section(QStringLiteral("Fixture artists & albums"), {artist, album}));
        done(okReply(page(kind, QStringLiteral("Home"), sections)));
        return 0;
    }
    if (kind == QLatin1String("search")) {
        QList<Track> hits;
        const QString needle = query.trimmed().toLower();
        for (const Track &t : cat) {
            if (needle.isEmpty() || t.title.toLower().contains(needle)
                || t.artist.toLower().contains(needle)
                || t.album.toLower().contains(needle))
                hits.append(t);
        }
        // Plus the artist/album pseudo-items so navigation is exercised.
        if (needle.isEmpty() || QStringLiteral("vb fixtures").contains(needle)) {
            Track artist;
            artist.id = QStringLiteral("fixture-artist-vb");
            artist.title = QStringLiteral("Vb Fixtures");
            artist.kind = QStringLiteral("artist");
            hits.prepend(artist);
        }
        QVector<BrowseSection> sections;
        if (searchType == QLatin1String("all")) {
            // Typed discovery shape ("All" search): songs keep their shelf;
            // artist/album/playlist pseudo-items get their own.
            Track artist;
            artist.id = QStringLiteral("fixture-artist-vb");
            artist.title = QStringLiteral("Vb Fixtures");
            artist.kind = QStringLiteral("artist");
            artist.artistId = artist.id;
            artist.artist = artist.title;
            Track album;
            album.id = QStringLiteral("fixture-album-signals");
            album.title = QStringLiteral("Generated Signals");
            album.artist = QStringLiteral("Vb Fixtures");
            album.kind = QStringLiteral("album");
            album.albumId = album.id;
            Track playlist;
            playlist.id = QStringLiteral("fixture-playlist-signals");
            playlist.title = QStringLiteral("Fixture Signals Playlist");
            playlist.artist = QStringLiteral("Vb Fixtures");
            playlist.kind = QStringLiteral("playlist");
            const QList<Track> songs = hits;
            if (!songs.isEmpty())
                sections.append(section(QStringLiteral("Top results"), {songs.first()}));
            sections.append(section(QStringLiteral("Songs"), songs));
            sections.append(section(QStringLiteral("Artists"), {artist}));
            sections.append(section(QStringLiteral("Albums"), {album}));
            sections.append(section(QStringLiteral("Playlists"), {playlist}));
        } else {
            sections.append(section(query.isEmpty() ? QStringLiteral("Results")
                                                    : QStringLiteral("Results for “") + query + QStringLiteral("”"),
                                    hits));
        }
        done(okReply(page(kind, query, sections)));
        return 0;
    }
    if (kind == QLatin1String("artist")) {
        QVector<BrowseSection> sections;
        sections.append(section(QStringLiteral("Popular"), cat));
        Track album;
        album.id = QStringLiteral("fixture-album-signals");
        album.title = QStringLiteral("Generated Signals");
        album.artist = QStringLiteral("Vb Fixtures");
        album.kind = QStringLiteral("album");
        sections.append(section(QStringLiteral("Albums"), {album}));
        done(okReply(page(kind, id.isEmpty() ? QStringLiteral("Vb Fixtures") : id, sections)));
        return 0;
    }
    if (kind == QLatin1String("album")) {
        QVector<BrowseSection> sections;
        sections.append(section(QStringLiteral("Tracks"), cat));
        done(okReply(page(kind, id.isEmpty() ? QStringLiteral("Generated Signals") : id, sections)));
        return 0;
    }
    if (kind == QLatin1String("playlist")) {
        QVector<BrowseSection> sections;
        sections.append(section(QStringLiteral("Tracks"), cat));
        done(okReply(page(kind, id.isEmpty() ? QStringLiteral("Fixture Playlist") : id, sections)));
        return 0;
    }
    done(errReply(requestError("invalid-argument", "Unsupported browse kind.")));
    return 0;
}

quint64 FixtureProvider::resolveSource(const Track &track, ResolveDone done, const ResolveOptions &opts)
{
    (void)opts; // fixture media ignores quality and content confirmation
    const auto unavailable = [](QString message) {
        return ProviderError::make(QStringLiteral("content-unavailable"), std::move(message),
                                   QStringLiteral("track"), false);
    };
    if (!validFixtureId(track.id)) {
        done(std::nullopt, unavailable(QStringLiteral("This is not a fixture track identity.")));
        return 0;
    }
    if (_mediaDir.isEmpty() && _urlPrefix.isEmpty()) {
        done(std::nullopt, ProviderError::make(
            QStringLiteral("playback-unsupported"),
            QStringLiteral("No fixture media source is configured (VB_YT_MUSIC_FIXTURE_MEDIA_DIR "
                           "or VB_YT_MUSIC_FIXTURE_URL_PREFIX)."),
            QStringLiteral("provider"), false));
        return 0;
    }
    static const QStringList exts = {QStringLiteral("m4a"), QStringLiteral("mp4"),
                                     QStringLiteral("opus"), QStringLiteral("webm"),
                                     QStringLiteral("ogg"), QStringLiteral("mp3")};
    // Test seam (source-recovery driver fixtures): optionally stamp a short
    // monotonic lifetime so expiration-by-deadline is exercisable
    // against local HTTP fixtures. Never set in production.
    const auto applyExpiry = [](SourceDesc &desc) {
        const int expireSec = qEnvironmentVariableIntValue("VB_YT_MUSIC_FIXTURE_EXPIRE_SEC");
        if (expireSec > 0)
            desc.expires = QDeadlineTimer(qint64(expireSec) * 1000);
    };
    if (!_urlPrefix.isEmpty()) {
        SourceDesc s;
        // `r` numbers this provider's resolutions so controlled fixtures
        // can tell a renewal (new resolution) from a reopen (same URL).
        s.url = _urlPrefix + QLatin1Char('/') + track.id + QStringLiteral(".m4a?r=")
            + QString::number(++_urlResolutions);
        s.seekable = true;
        s.durationSec = track.durationSec;
        applyExpiry(s);
        done(s, ProviderError{});
        return 0;
    }
    if (!_mediaDir.isEmpty()) {
        const QDir dir(_mediaDir);
        for (const QString &ext : exts) {
            const QString path = dir.filePath(track.id + QLatin1Char('.') + ext);
            if (const QFileInfo file(path); file.isFile() && !file.isSymLink()) {
                SourceDesc s;
                s.url = QUrl::fromLocalFile(path).toString();
                s.trustedLocal = true;
                s.seekable = true;
                s.durationSec = track.durationSec;
                applyExpiry(s);
                done(s, ProviderError{});
                return 0;
            }
        }
    }
    done(std::nullopt, unavailable(QStringLiteral("No fixture media exists for “%1”.").arg(track.id)));
    return 0;
}

// ------------------------------------------------------------------
// InnerTubeProvider (anonymous metadata only)
// ------------------------------------------------------------------

namespace {

innertube::MediaUrlPolicy mediaPolicy()
{
    innertube::MediaUrlPolicy policy;
    policy.allowLoopbackFixture = innertube::isLoopbackBase(innertube::playerBase());
    return policy;
}

// One request builder for both identities, so every InnerTube call
// carries a consistent header set: the profile's User-Agent, Origin and
// client name/version headers (YouTube cross-checks them against
// context.client), and the visitor id when the request belongs to the
// visitor session. SameOriginRedirectPolicy: InnerTube never needs a
// cross-origin redirect, so following one would only expose the request
// to an unexpected host. The caller decides whether a request is signed
// by passing a session snapshot; this file never names credential header
// literals (the playback path invariant is enforced by the static suite).
// Anonymous player resolutions pass no session; only signed playback of
// an age-restricted track passes its pinned snapshot.
QNetworkRequest innertubeRequest(const QString &base, const QString &endpoint,
                                 const innertube::ClientProfile &profile, const QString &visitor,
                                 const std::shared_ptr<const AccountSession> &session = nullptr)
{
    QUrl url(base + endpoint);
    url.setQuery(QStringLiteral("prettyPrint=false"));
    QNetworkRequest req(url);
    req.setMaximumRedirectsAllowed(5);
    req.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::SameOriginRedirectPolicy);
    req.setHeader(QNetworkRequest::ContentTypeHeader, QStringLiteral("application/json"));
    req.setRawHeader("User-Agent", profile.userAgent.toUtf8());
    req.setRawHeader("Origin", profile.origin.toUtf8());
    req.setRawHeader("X-YouTube-Client-Name", profile.clientId);
    req.setRawHeader("X-YouTube-Client-Version", profile.clientVersion.toUtf8());
    if (innertube::validVisitor(visitor))
        req.setRawHeader("X-Goog-Visitor-Id", visitor.toUtf8());
    if (session && profile.acceptsSignedSession) {
        // Signed requests carry exactly the user's session: never mixed
        // with the anonymous session's state (account.cpp).
        isolateSignedRequest(req);
        const qint64 nowSecs = QDateTime::currentSecsSinceEpoch();
        for (const auto &pair : signingHeaders(*session, nowSecs, profile.origin))
            req.setRawHeader(pair.first, pair.second);
    }
    return req;
}

// URLs expire `expiresInSeconds` after the response; keep a margin so a
// descriptor is never opened in its last minute.
constexpr int kExpiryMarginSec = 60;

} // namespace

InnerTubeProvider::InnerTubeProvider(HttpScheduler *http, QObject *parent)
    : Provider(parent), _http(http), _decipher(new FormatDecipher(http, this))
{
    // Parsing is CPU-bound and short (a 2.5 MB page walks in ~10 ms); two
    // threads keep a parallel home + detail load concurrent without
    // competing with the decoder and output threads.
    _parsePool.setMaxThreadCount(2);
    _parsePool.setExpiryTimeout(30000);
}

InnerTubeProvider::~InnerTubeProvider()
{
    // Workers post completions to this object: let them finish first.
    _parsePool.clear();
    _parsePool.waitForDone();
    const auto ids = _resolutions.keys();
    for (quint64 id : ids)
        cancelResolution(id);
    if (_visitorToken)
        _http->cancel(_visitorToken);
}

void InnerTubeProvider::setSession(std::shared_ptr<const AccountSession> session)
{
    const bool changed = (!_session != !session)
        || (_session && session
            && (_session->generation != session->generation
                || _session->accountHash != session->accountHash));
    _session = std::move(session);
    if (!_session)
        _sessionVerified = false;
    if (changed) {
        QList<quint64> superseded;
        for (auto it = _resolutions.begin(); it != _resolutions.end(); ++it) {
            if (it->signedRetry)
                superseded.append(it.key());
        }
        for (quint64 id : superseded)
            failSignedSession(id);
    }
}

void InnerTubeProvider::setSessionVerified(bool verified)
{
    const bool was = _sessionVerified;
    _sessionVerified = verified && _session != nullptr;
    if (was && !_sessionVerified) {
        QList<quint64> superseded;
        for (auto it = _resolutions.begin(); it != _resolutions.end(); ++it) {
            if (it->signedRetry)
                superseded.append(it.key());
        }
        for (quint64 id : superseded)
            failSignedSession(id);
    }
}

ProviderCapabilities InnerTubeProvider::capabilities() const
{
    // Live-verified anonymous surfaces (2026-12-14): home, songs search
    // with continuation, artist, album and public playlist pages, and
    // anonymous playback through the unofficial player path.
    // Seeking was verified with deep ranges; background playback is the
    // daemon's own. Account surfaces flip only for a session
    // the probe verified SignedIn; an installed but unverified
    // session still reports account signed-in with no private access.
    // The account hash is never published here. Playback stays on the
    // anonymous path in every state, so authenticatedPlayback
    // remains false by design (see ARCHITECTURE.md).
    ProviderCapabilities c;
    c.providerMode = QStringLiteral("innertube");
    c.signInAvailable = true;
    c.account = _session ? QStringLiteral("signed-in") : QStringLiteral("anonymous");
    const bool verified = _session != nullptr && _sessionVerified;
    c.authenticatedAccount = verified;
    c.authenticatedBrowse = c.privateLibrary = c.historySync = c.accountWrites
        = c.libraryModification = verified;
    c.authenticatedPlayback = verified && _signedPlaybackEnabled;
    c.anonymousBrowse = c.anonymousSearch = true;
    c.home = c.artist = c.album = c.playlist = true;
    c.anonymousPlayback = true;
    c.qualitySelection = true;
    c.seeking = true;
    c.backgroundPlayback = true;
    return c;
}

QJsonObject InnerTubeProvider::diagnostics() const
{
    const innertube::ClientProfile profile = innertube::playbackProfile();
    return {{QStringLiteral("playerClient"), profile.clientName + QLatin1Char(' ') + profile.clientVersion},
            {QStringLiteral("accountSession"), _session != nullptr},
            {QStringLiteral("accountVerified"), _session != nullptr && _sessionVerified},
            {QStringLiteral("accountWrites"), QJsonObject{{QStringLiteral("ok"), double(_writesOk)},
                                                         {QStringLiteral("failed"), double(_writesFailed)},
                                                         {QStringLiteral("lastError"), _lastWriteError}}},
            {QStringLiteral("visitorSession"), !_visitor.isEmpty()},
            {QStringLiteral("sessionResets"), double(_sessionResets)},
            {QStringLiteral("lastSessionResetReason"), _lastSessionResetReason},
            {QStringLiteral("lastSessionResetAgoSec"),
             _lastSessionResetMs > 0 ? double(QDateTime::currentMSecsSinceEpoch() - _lastSessionResetMs) / 1000.0
                                     : -1.0},
            {QStringLiteral("resolutionsPending"), int(_resolutions.size())},
            {QStringLiteral("resolutionsStarted"), double(_resolveStarted)},
            {QStringLiteral("resolutionsSucceeded"), double(_resolveSucceeded)},
            {QStringLiteral("resolutionsFailed"), double(_resolveFailed)},
            {QStringLiteral("ageCounterpartOk"), double(_ageCounterpartOk)},
            {QStringLiteral("ageCounterpartFailed"), double(_ageCounterpartFailed)},
            {QStringLiteral("signedAttempts"), double(_signedAttempts)},
            {QStringLiteral("signedOk"), double(_signedOk)},
            {QStringLiteral("signedDenied"), double(_signedDenied)},
            {QStringLiteral("lastSignedPlayability"), _lastSignedPlayability},
            {QStringLiteral("decipherOk"), _decipher->diagnostics().value(QStringLiteral("decipherOk"))},
            {QStringLiteral("decipherFailed"), _decipher->diagnostics().value(QStringLiteral("decipherFailed"))},
            {QStringLiteral("jsEngine"), _decipher->diagnostics().value(QStringLiteral("jsEngine"))},
            {QStringLiteral("potOk"), 0},
            {QStringLiteral("potFailed"), 0},
            {QStringLiteral("potOff"), 0},
            {QStringLiteral("potProvider"), false},
            {QStringLiteral("lastPlayability"), _lastPlayability},
            {QStringLiteral("lastError"), _lastError},
            {QStringLiteral("lastFormat"), _lastFormat},
            {QStringLiteral("sessionProbe"),
             QJsonObject{{QStringLiteral("attempts"), double(_probeAttempts)},
                         {QStringLiteral("lastVerdict"), _probeLastVerdict},
                         {QStringLiteral("lastHttpStatus"), _probeLastHttpStatus},
                         {QStringLiteral("lastError"), _probeLastError},
                         {QStringLiteral("lastBodyBytes"), double(_probeLastBodyBytes)},
                         {QStringLiteral("lastShelfPresent"), _probeLastShelf},
                         {QStringLiteral("lastLoggedOutSignal"), _probeLastLoggedOut},
                         {QStringLiteral("lastShelfCount"), _probeLastShelfCount},
                         {QStringLiteral("lastShelfMaxArray"), _probeLastShelfMaxArray},
                         {QStringLiteral("lastShelfKeys"), _probeLastShelfKeys},
                         {QStringLiteral("lastLoggedIn1"), _probeLastLoggedIn1},
                         {QStringLiteral("lastLoggedIn0"), _probeLastLoggedIn0},
                         {QStringLiteral("lastSignInEndpoint"), _probeLastSignInEndpoint},
                         {QStringLiteral("lastVisitorData"), _probeLastVisitorData}}}};
}

QJsonObject InnerTubeProvider::accountState() const
{
    const bool verified = _session != nullptr && _sessionVerified;
    return {{QStringLiteral("authenticated"), verified},
            {QStringLiteral("mode"), _session ? QStringLiteral("signed-in") : QStringLiteral("anonymous")},
            {QStringLiteral("identity"),
             _session ? QStringLiteral("signed-in account") : QStringLiteral("anonymous (no account)")}};
}

quint64 InnerTubeProvider::post(const QString &endpoint, const QJsonObject &payload,
                               HttpPriority priority, std::function<void(const HttpResult &)> done,
                               const QString &visitor, bool idempotent, bool anonymous)
{
    // Metadata endpoints carry the current session snapshot (the
    // request builder gates it to the WEB_REMIX profile). The dedupe
    // key includes the account namespace so anonymous and signed
    // replies for the same body never share an exchange. Anonymous
    // callers (the age-restricted counterpart search) never sign.
    const std::shared_ptr<const AccountSession> session = anonymous ? nullptr : _session;
    const QNetworkRequest req = innertubeRequest(innertube::metadataBase(), endpoint,
                                                 innertube::metadataProfile(), visitor, session);
    const QByteArray body = QJsonDocument(payload).toJson(QJsonDocument::Compact);
    const QByteArray digest = QCryptographicHash::hash(body, QCryptographicHash::Sha256).toHex();
    const QString namespaceKey = session ? session->accountHash : QStringLiteral("anon");
    if (session) {
        // Signed: the server may rotate session values; forward them to
        // the account owner (never interpreted here).
        const QPointer<InnerTubeProvider> self(this);
        done = [self, done = std::move(done)](const HttpResult &result) {
            if (self && !result.sessionUpdates.isEmpty())
                emit self->sessionUpdated(result.sessionUpdates);
            done(result);
        };
    }
    return _http->submit(priority,
                         endpoint + QLatin1Char(':') + QString::fromLatin1(digest) + QLatin1Char(':')
                             + namespaceKey,
                         req, body, idempotent, std::move(done));
}

// Account write. Signed like every metadata request (post →
// innertubeRequest → signingHeaders), but only once the session probe
// verified it: an unverified or invalid session must never act on an
// account. Non-idempotent plans (playlist create, reorder) are sent with
// retries disabled, so the HTTP layer never repeats them.
quint64 InnerTubeProvider::mutate(const innertube::MutationPlan &plan, std::function<void(MutateReply)> done)
{
    const auto fail = [&](const QString &code, const QString &message, bool retryable) {
        MutateReply r;
        r.error = ProviderError::make(code, message, QStringLiteral("request"), retryable);
        _lastWriteError = code;
        ++_writesFailed;
        done(r);
        return quint64(0);
    };
    if (!plan.ok)
        return fail(QStringLiteral("invalid-argument"), plan.error, false);
    if (!_session || !_sessionVerified)
        return fail(QStringLiteral("authentication-required"),
                    QStringLiteral("Account changes need a signed-in YouTube Music account."), false);
    if (!consumeWriteToken())
        return fail(QStringLiteral("rate-limited"),
                    QStringLiteral("Too many account changes at once; try again in a moment."), true);

    QJsonObject payload = plan.body;
    payload.insert(QStringLiteral("context"), innertube::clientContext(innertube::metadataProfile(), _visitor));
    bool attachesArtwork = false;
    if (plan.command == QLatin1String("playlistEdit")) {
        const QJsonArray actions = plan.body.value(QStringLiteral("actions")).toArray();
        attachesArtwork = std::any_of(actions.cbegin(), actions.cend(), [](const QJsonValue &action) {
            return action.toObject().value(QStringLiteral("action")) == QLatin1String("ACTION_SET_CUSTOM_THUMBNAIL");
        });
    }
    const QPointer<InnerTubeProvider> self(this);
    return post(plan.endpoint, payload, HttpPriority::User,
        [self, plan, attachesArtwork, done = std::move(done)](const HttpResult &result) mutable {
            if (!self)
                return;
            MutateReply r;
            if (!result.ok) {
                r.error = innertube::classifyTransport(result.error, result.httpStatus, result.networkError);
                if (attachesArtwork && result.httpStatus == 403)
                    r.error = ProviderError::make(QStringLiteral("provider-request-rejected"),
                                                  QStringLiteral("YouTube Music accepted the image upload but refused to set it as playlist artwork (HTTP 403)."),
                                                  QStringLiteral("request"), false);
                else if (result.httpStatus == 401 || result.httpStatus == 403)
                    r.error = ProviderError::make(QStringLiteral("authentication-required"),
                                                  QStringLiteral("YouTube Music refused the change; sign in again."),
                                                  QStringLiteral("request"), false);
            } else {
                const QJsonDocument doc = QJsonDocument::fromJson(result.body);
                const innertube::MutationResult parsed = innertube::parseMutationResult(
                    plan, doc.isObject() ? doc.object() : QJsonObject{});
                if (!doc.isObject() || !parsed.ok) {
                    r.error = ProviderError::make(QStringLiteral("provider-request-rejected"),
                                                  QStringLiteral("YouTube Music did not confirm the change.")
                                                      + (parsed.error.isEmpty() ? QString()
                                                                                : QStringLiteral(" (%1)").arg(parsed.error)),
                                                  QStringLiteral("request"), false);
                } else {
                    r.ok = true;
                    r.result = parsed.result;
                }
            }
            if (r.ok) {
                ++self->_writesOk;
            } else {
                ++self->_writesFailed;
                self->_lastWriteError = r.error.code;
            }
            done(r);
        },
        _visitor, plan.idempotent);
}

// Playlist artwork upload: the web client's resumable protocol
// (ytmusicapi PR #938): start handshake on the signed WEB_REMIX
// request, then the image bytes to the returned session URL, which
// answers the encrypted blob id the edit action carries
// (ACTION_SET_CUSTOM_THUMBNAIL, innertube_write.cpp). The file is
// read whole (bounded at 10 MiB) before the handshake; the upload
// itself runs on the HTTP scheduler like every metadata request.
quint64 InnerTubeProvider::uploadPlaylistThumbnail(
    const QString &path, std::function<void(const QString &, ProviderError)> done)
{
    const auto fail = [&done](const QString &code, const QString &message, bool retryable) {
        done(QString(), ProviderError::make(code, message, QStringLiteral("request"), retryable));
        return quint64(0);
    };
    if (!_session || !_sessionVerified)
        return fail(QStringLiteral("authentication-required"),
                    QStringLiteral("Playlist artwork needs a signed-in YouTube Music account."), false);
    const QFileInfo info(path);
    if (!info.isFile())
        return fail(QStringLiteral("invalid-argument"),
                    QStringLiteral("Playlist artwork file does not exist."), false);
    const QString suffix = info.suffix().toLower();
    if (suffix != QLatin1String("jpg") && suffix != QLatin1String("jpeg")
        && suffix != QLatin1String("png"))
        return fail(QStringLiteral("invalid-argument"),
                    QStringLiteral("Playlist artwork must be a JPG or PNG image."), false);
    constexpr qint64 kMaxArtworkBytes = 10 * 1024 * 1024;
    if (info.size() <= 0 || info.size() > kMaxArtworkBytes)
        return fail(QStringLiteral("invalid-argument"),
                    QStringLiteral("Playlist artwork must be between 1 byte and 10 MiB."), false);
    // Decode (EXIF-autorotated), center-crop square — the custom
    // thumbnail slot is square (studio_square_thumbnail) and the
    // web client crops before uploading — cap the long edge, and
    // re-encode in the picked format.
    QImageReader reader(path);
    reader.setAutoTransform(true);
    QImage image = reader.read();
    if (image.isNull() || image.width() <= 0 || image.height() <= 0)
        return fail(QStringLiteral("invalid-argument"),
                    QStringLiteral("Playlist artwork cannot be read."), false);
    const int side = qMin(image.width(), image.height());
    if (side != image.width() || side != image.height())
        image = image.copy((image.width() - side) / 2, (image.height() - side) / 2, side, side);
    if (side > 1024)
        image = image.scaled(1024, 1024);
    QByteArray bytes;
    {
        QBuffer buffer(&bytes);
        if (!buffer.open(QIODevice::WriteOnly)
            || !image.save(&buffer, suffix == QLatin1String("png") ? "PNG" : "JPEG", 90))
            return fail(QStringLiteral("invalid-argument"),
                        QStringLiteral("Playlist artwork cannot be read."), false);
    }

    const QPointer<InnerTubeProvider> self(this);
    const QString namespaceKey = _session->accountHash;
    const auto transportError = [](const HttpResult &result) {
        if (result.httpStatus == 401 || result.httpStatus == 403)
            return ProviderError::make(QStringLiteral("authentication-required"),
                                       QStringLiteral("YouTube Music refused the artwork upload; sign in again."),
                                       QStringLiteral("request"), false);
        return innertube::classifyTransport(result.error, result.httpStatus, result.networkError);
    };
    const QUrl endpoint = QUrl(innertube::metadataBase()).resolved(
        QUrl(QStringLiteral("/playlist_image_upload/playlist_custom_thumbnail")));
    QNetworkRequest start = innertubeRequest(endpoint.toString(QUrl::FullyEncoded), QString(),
                                             innertube::metadataProfile(), _visitor, _session);
    {
        // The web client's handshake carries the auth user as a query
        // param (ytmusicapi PR #866, live-verified shape).
        const QByteArray authUser = start.rawHeader("X-Goog-AuthUser");
        QUrl url = start.url();
        QUrlQuery query;
        query.addQueryItem(QStringLiteral("authuser"),
                           authUser.isEmpty() ? QStringLiteral("0") : QString::fromLatin1(authUser));
        url.setQuery(query);
        start.setUrl(url);
    }
    start.setHeader(QNetworkRequest::ContentTypeHeader,
                    QStringLiteral("text/plain; charset=utf-8"));
    start.setRawHeader("X-Goog-Upload-Command", QByteArrayLiteral("start"));
    start.setRawHeader("X-Goog-Upload-Header-Content-Length", QByteArray::number(bytes.size()));
    start.setRawHeader("X-Goog-Upload-Protocol", QByteArrayLiteral("resumable"));
    return _http->submit(HttpPriority::User,
        {}, start, QByteArrayLiteral(""), false,
        [self, done = std::move(done), transportError, bytes, namespaceKey, endpoint](const HttpResult &result) mutable {
            if (!self)
                return;
            if (!result.sessionUpdates.isEmpty())
                emit self->sessionUpdated(result.sessionUpdates);
            if (!result.ok) {
                done(QString(), transportError(result));
                return;
            }
            QString uploadUrl;
            for (const auto &pair : result.responseHeaders) {
                if (QString::fromLatin1(pair.first).toLower() == QLatin1String("x-goog-upload-url")) {
                    uploadUrl = QString::fromLatin1(pair.second).trimmed();
                    break;
                }
            }
            const QUrl sessionUrl(uploadUrl);
            const int defaultPort = endpoint.scheme() == QLatin1String("https") ? 443 : 80;
            if (!sessionUrl.isValid() || sessionUrl.scheme() != endpoint.scheme()
                || sessionUrl.host() != endpoint.host() || sessionUrl.port(defaultPort) != endpoint.port(defaultPort)
                || !sessionUrl.userInfo().isEmpty()) {
                done(QString(), ProviderError::make(QStringLiteral("provider-request-rejected"),
                                                    QStringLiteral("YouTube Music did not start the artwork upload."),
                                                    QStringLiteral("request"), false));
                return;
            }
            if (!self->_sessionVerified || !self->_session || self->_session->accountHash != namespaceKey) {
                done(QString(), ProviderError::make(QStringLiteral("authentication-required"),
                                                    QStringLiteral("The YouTube Music account changed during the upload."),
                                                    QStringLiteral("request"), false));
                return;
            }
            // Step two is a fresh signed request (cookie isolation
            // and a fresh SAPISIDHASH included) retargeted at the
            // session URL, without the handshake's content-length
            // declaration.
            QNetworkRequest upload = innertubeRequest(QString(), QString(),
                                                      innertube::metadataProfile(),
                                                      self->_visitor, self->_session);
            upload.setUrl(sessionUrl);
            upload.setHeader(QNetworkRequest::ContentTypeHeader,
                             QStringLiteral("text/html; charset=UTF-8"));
            upload.setRawHeader("X-Goog-Upload-Protocol", QByteArrayLiteral("resumable"));
            upload.setRawHeader("X-Goog-Upload-Command", QByteArrayLiteral("upload, finalize"));
            upload.setRawHeader("X-Goog-Upload-Offset", QByteArrayLiteral("0"));
            self->_http->submit(HttpPriority::User,
                {}, upload, bytes, false,
                [self, done = std::move(done), transportError](const HttpResult &uploadResult) mutable {
                    if (!self)
                        return;
                    if (!uploadResult.sessionUpdates.isEmpty())
                        emit self->sessionUpdated(uploadResult.sessionUpdates);
                    if (!uploadResult.ok) {
                        done(QString(), transportError(uploadResult));
                        return;
                    }
                    const QJsonDocument doc = QJsonDocument::fromJson(uploadResult.body);
                    QString blobId;
                    if (doc.isObject()) {
                        blobId = doc.object().value(QStringLiteral("playlistScottyEncryptedBlobId")).toString();
                        if (blobId.isEmpty())
                            blobId = doc.object().value(QStringLiteral("encryptedBlobId")).toString();
                    }
                    if (blobId.isEmpty()) {
                        done(QString(), ProviderError::make(QStringLiteral("provider-request-rejected"),
                                                            QStringLiteral("YouTube Music did not confirm the artwork upload."),
                                                            QStringLiteral("request"), false));
                        return;
                    }
                    done(blobId, ProviderError{});
                });
        });
}

bool InnerTubeProvider::consumeWriteToken()
{
    const qint64 now = QDateTime::currentMSecsSinceEpoch();
    if (_writeRefillMs > 0)
        _writeTokens = qMin(5.0, _writeTokens + double(now - _writeRefillMs) / 1000.0);
    _writeRefillMs = now;
    if (_writeTokens < 1.0)
        return false;
    _writeTokens -= 1.0;
    return true;
}

// Like/unlike one song. The wire shape is the
// planner's (ytmusicapi rate_song: POST like/like for LIKE or
// like/removelike for INDIFFERENT, body {target:{videoId}} plus the
// WEB_REMIX context; no params encoding). It goes out through the
// same signed post as every metadata request, but only with a
// probe-verified session, through the shared write token bucket,
// and with retries disabled: exactly one request, and any denial
// or unclear reply is final.
quint64 InnerTubeProvider::setLiked(const QString &videoId, bool liked,
                                    std::function<void(const ProviderError &)> done)
{
    const auto fail = [&done](const QString &code, const QString &message, bool retryable) {
        done(ProviderError::make(code, message, QStringLiteral("request"), retryable));
        return quint64(0);
    };
    const innertube::MutationPlan plan = innertube::planMutation(
        QStringLiteral("like"),
        {{QStringLiteral("videoId"), videoId},
         {QStringLiteral("status"), liked ? QStringLiteral("like") : QStringLiteral("none")}});
    if (!plan.ok)
        return fail(QStringLiteral("invalid-argument"), plan.error, false);
    if (!_session || !_sessionVerified)
        return fail(QStringLiteral("authentication-required"),
                    QStringLiteral("Liking songs needs a signed-in YouTube Music account."), false);
    if (!consumeWriteToken())
        return fail(QStringLiteral("rate-limited"),
                    QStringLiteral("Too many account changes at once; try again in a moment."), true);

    QJsonObject payload = plan.body;
    payload.insert(QStringLiteral("context"), innertube::clientContext(innertube::metadataProfile(), _visitor));
    const QPointer<InnerTubeProvider> self(this);
    const auto fired = std::make_shared<bool>(false);
    return post(plan.endpoint, payload, HttpPriority::User,
        [self, plan, done = std::move(done), fired](const HttpResult &result) mutable {
            if (*fired)
                return;
            *fired = true;
            if (!self)
                return;
            ProviderError error;
            if (!result.ok) {
                if (result.httpStatus == 401 || result.httpStatus == 403) {
                    error = ProviderError::make(
                        QStringLiteral("authentication-required"),
                        QStringLiteral("YouTube Music refused the change; sign in again."),
                        QStringLiteral("request"), false);
                } else {
                    error = innertube::classifyTransport(result.error, result.httpStatus,
                                                         result.networkError);
                }
            } else {
                const QJsonDocument doc = QJsonDocument::fromJson(result.body);
                const QJsonObject root = doc.isObject() ? doc.object() : QJsonObject{};
                // ytmusicapi validate_write_response: a gated write
                // answers 200 with a showEngagementPanelEndpoint
                // action instead of performing the change.
                const QJsonArray actions = root.value(QStringLiteral("actions")).toArray();
                const bool gated = !actions.isEmpty()
                    && actions.at(0).toObject().contains(QStringLiteral("showEngagementPanelEndpoint"));
                const innertube::MutationResult parsed = innertube::parseMutationResult(plan, root);
                if (!doc.isObject() || gated || !parsed.ok) {
                    error = ProviderError::make(
                        QStringLiteral("provider-response-incompatible"),
                        QStringLiteral("YouTube Music did not confirm the like change."),
                        QStringLiteral("request"), false);
                }
            }
            if (error.isEmpty()) {
                ++self->_writesOk;
            } else {
                ++self->_writesFailed;
                self->_lastWriteError = error.code;
            }
            done(error);
        },
        _visitor, false);
}

// Session probe: one signed browse of the liked-songs page,
// classified from the raw response. Transport or HTTP failure is
// Unknown (the caller keeps the session; no retry loop lives here).
// The token is in the browse namespace (cancellable via cancel);
// a cancelled probe never completes.
quint64 InnerTubeProvider::probeSession(std::function<void(SessionProbe)> done)
{
    if (!_session) {
        done(SessionProbe::Unknown);
        return 0;
    }
    const QJsonObject payload{{QStringLiteral("browseId"), QStringLiteral("VLLM")},
                              {QStringLiteral("context"),
                               innertube::clientContext(innertube::metadataProfile(), _visitor)}};
    ++_probeAttempts;
    const QPointer<InnerTubeProvider> self(this);
    const auto fired = std::make_shared<bool>(false);
    return post(QStringLiteral("browse"), payload, HttpPriority::User,
        [self, done = std::move(done), fired](const HttpResult &result) mutable {
            if (*fired)
                return;
            *fired = true;
            if (!self)
                return;
            // Secret-free evidence only: status/error class, body
            // size, and renderer/signal presence — never the body
            // or any header value.
            self->_probeLastHttpStatus = result.httpStatus;
            self->_probeLastError = result.ok ? QString() : result.error;
            self->_probeLastBodyBytes = result.body.size();
            SessionProbe verdict = SessionProbe::Unknown;
            SessionProbeHints hints;
            if (result.ok) {
                const QJsonDocument doc = QJsonDocument::fromJson(result.body);
                if (doc.isObject()) {
                    verdict = classifySessionProbe(doc.object());
                    hints = probeHints(doc.object());
                }
            }
            self->_probeLastShelf = hints.shelfCount > 0;
            self->_probeLastLoggedOut = hints.loggedIn0 || hints.signInEndpoint;
            self->_probeLastShelfCount = hints.shelfCount;
            self->_probeLastShelfMaxArray = hints.shelfMaxArray;
            self->_probeLastShelfKeys = hints.shelfKeys;
            self->_probeLastLoggedIn1 = hints.loggedIn1;
            self->_probeLastLoggedIn0 = hints.loggedIn0;
            self->_probeLastSignInEndpoint = hints.signInEndpoint;
            self->_probeLastVisitorData = hints.visitorData;
            self->_probeLastVerdict = verdict == SessionProbe::SignedIn ? QStringLiteral("signedIn")
                : verdict == SessionProbe::SignedOut ? QStringLiteral("signedOut")
                                                     : QStringLiteral("unknown");
            done(verdict);
        },
        _visitor);
}

namespace {

// Which ids each browse kind accepts. Validation happens before any
// request so a malformed or foreign id can never reach InnerTube.
// Radio `next` params: the plain radio value, or radio plus shuffle flags
// ("wAEB8gEC…", which differ between collections and artists; carried
// verbatim from the item's shuffleParams). Nothing else is replayed.
bool acceptableRadioParams(const QString &params)
{
    static const QRegularExpression shuffle(QStringLiteral("^wAEB8gEC[A-Za-z0-9%_-]{1,24}$"));
    return params.isEmpty() || params == QLatin1String(innertube::kRadioParams) || shuffle.match(params).hasMatch();
}

bool isShuffleParams(const QString &params)
{
    return params.startsWith(QLatin1String("wAEB8gEC"));
}

bool acceptableBrowseId(const QString &kind, const QString &id, const QString &params)
{
    if (id.size() > 512 || id.contains(QLatin1Char('/')) || id.contains(QLatin1Char('?')))
        return false;
    if (kind == QLatin1String("library"))
        return id == QLatin1String("liked") || id == QLatin1String("playlists")
            || id == QLatin1String("albums") || id == QLatin1String("artists")
            || id == QLatin1String("songs") || id == QLatin1String("subscriptions")
            || id == QLatin1String("podcasts") || id == QLatin1String("channels")
            || id == QLatin1String("episodes") || id == QLatin1String("newEpisodes");
    if (kind == QLatin1String("history"))
        return id.isEmpty();
    if (kind == QLatin1String("radio")) {
        if (!acceptableRadioParams(params))
            return false;
        // Shuffle plays any playlist (OLAK…, PL…, RDAO…, LM) shuffled.
        if (isShuffleParams(params))
            return innertube::validPlaylistId(id);
        return innertube::validVideoId(id) || id.startsWith(QLatin1String("RD"));
    }
    if (kind == QLatin1String("podcast"))
        return id.startsWith(QLatin1String("MPSP")) && innertube::validPlaylistId(id);
    if (kind == QLatin1String("episode"))
        return id.startsWith(QLatin1String("MPED")) && innertube::validVideoId(id.mid(4));
    if (kind == QLatin1String("credits"))
        return id.startsWith(QLatin1String("MPTC")) && innertube::validVideoId(id.mid(4));
    if (kind == QLatin1String("playlistSuggestions"))
        return id.startsWith(QLatin1String("VL")) && id != QLatin1String("VLLM")
            && innertube::validPlaylistId(id.mid(2));
    if (kind == QLatin1String("track") || kind == QLatin1String("trackMetadata"))
        return innertube::validVideoId(id);
    if (kind == QLatin1String("page"))
        return id.startsWith(QLatin1String("FEmusic_")) || id.startsWith(QLatin1String("MPAD"))
            || id.startsWith(QLatin1String("MPTR")) // a song's Related tab (track pages)
            || id.startsWith(QLatin1String("VL"))
            // An artist sub-page ("Live performances", "Playlists by...")
            // is the artist id plus params; without params it is the
            // artist page itself (kind=artist).
            || (id.startsWith(QLatin1String("UC")) && !params.isEmpty());
    return !id.isEmpty();
}

// Library sub-surface (BrowseRequest.id) to its browse id (docs/design/yt-music.md
// table). History maps to its single page id.
QString libraryBrowseId(const QString &kind, const QString &sub)
{
    if (kind == QLatin1String("history"))
        return QStringLiteral("FEmusic_history");
    if (sub == QLatin1String("liked"))
        return QStringLiteral("VLLM");
    if (sub == QLatin1String("playlists"))
        return QStringLiteral("FEmusic_liked_playlists");
    if (sub == QLatin1String("albums"))
        return QStringLiteral("FEmusic_liked_albums");
    if (sub == QLatin1String("songs"))
        return QStringLiteral("FEmusic_liked_videos"); // library songs (saved, not only liked)
    if (sub == QLatin1String("subscriptions"))
        return QStringLiteral("FEmusic_library_corpus_artists");
    if (sub == QLatin1String("artists"))
        return QStringLiteral("FEmusic_library_corpus_track_artists");
    // Podcasts (ytmusicapi get_library_podcasts / get_library_channels /
    // get_saved_episodes / get_episodes_playlist).
    if (sub == QLatin1String("podcasts"))
        return QStringLiteral("FEmusic_library_non_music_audio_list");
    if (sub == QLatin1String("channels"))
        return QStringLiteral("FEmusic_library_non_music_audio_channels_list");
    if (sub == QLatin1String("episodes"))
        return QStringLiteral("VLSE"); // "Episodes for later"
    if (sub == QLatin1String("newEpisodes"))
        return QStringLiteral("VLRDPN"); // auto-generated from subscribed shows
    return {};
}

} // namespace

quint64 InnerTubeProvider::resolveArtistHandle(const QString &handle, ArtistHandleDone done)
{
    QUrl url(QStringLiteral("https://music.youtube.com"));
    url.setPath(QLatin1Char('/') + handle);
    const QJsonObject payload{
        {QStringLiteral("url"), url.toString(QUrl::FullyEncoded)},
        {QStringLiteral("context"), innertube::clientContext(innertube::metadataProfile(), _visitor)}
    };
    return post(QStringLiteral("navigation/resolve_url"), payload, HttpPriority::User,
        [done = std::move(done)](const HttpResult &result) {
            if (!result.ok) {
                done({}, innertube::classifyTransport(result.error, result.httpStatus, result.networkError));
                return;
            }
            const QJsonDocument data = QJsonDocument::fromJson(result.body);
            if (!data.isObject()) {
                done({}, innertube::incompatibleResponse());
                return;
            }
            const QString channelId = data.object().value(QStringLiteral("endpoint")).toObject()
                .value(QStringLiteral("browseEndpoint")).toObject()
                .value(QStringLiteral("browseId")).toString();
            if (!innertube::validChannelId(channelId)) {
                done({}, requestError("not-found", "No YouTube Music artist found for this handle."));
                return;
            }
            done(channelId, {});
        }, _visitor);
}

// One browse read for every supported page kind (BrowseRequest in
// provider.h). The request travels on the shared HttpScheduler; the
// response is decoded and walked on _parsePool (pure innertube.cpp
// functions), and only the visitor bookkeeping and the completion run
// back on the main thread. Large pages (1-2.5 MB of JSON) therefore
// never stall IPC or the playback coordinator.
quint64 InnerTubeProvider::browse(const BrowseRequest &request, std::function<void(BrowseReply)> done)
{
    return browseRequest(request, std::move(done), false);
}

quint64 InnerTubeProvider::browseRequest(const BrowseRequest &request,
                                        std::function<void(BrowseReply)> done, bool anonymous)
{
    const QString &kind = request.kind;
    static const QSet<QString> kinds{QStringLiteral("home"), QStringLiteral("search"),
                                     QStringLiteral("artist"), QStringLiteral("album"),
                                     QStringLiteral("playlist"), QStringLiteral("page"),
                                     QStringLiteral("radio"), QStringLiteral("library"),
                                     QStringLiteral("history"), QStringLiteral("track"),
                                     QStringLiteral("trackMetadata"), QStringLiteral("podcast"),
                                     QStringLiteral("episode"), QStringLiteral("credits"),
                                     QStringLiteral("playlistSuggestions")};
    if (!kinds.contains(kind)
        || (kind != QLatin1String("home") && kind != QLatin1String("search")
            && !acceptableBrowseId(kind, request.id, request.params))) {
        done(errReply(requestError("invalid-argument", "Unsupported browse kind or id.")));
        return 0;
    }
    if (kind == QLatin1String("track") || kind == QLatin1String("trackMetadata"))
        return browseTrack(request, std::move(done), anonymous);
    if (kind == QLatin1String("playlistSuggestions") && request.continuation.isEmpty())
        return browsePlaylistSuggestions(request, std::move(done));
    const bool search = kind == QLatin1String("search");
    const bool searchAll = search && request.searchType == QLatin1String("all");
    const bool radio = kind == QLatin1String("radio");

    // Continuation tokens are opaque strings bound to the request that
    // produced them. Prefixing them with a hash of the request identity
    // (kind, id, query/params, search type) makes a token from one page
    // unusable on another, which YouTube would otherwise answer with
    // foreign items.
    // (see browseScope).
    const QString scope = browseScope(request);
    const QString visitor = _visitors.value(request.continuation);
    QJsonObject payload;
    if (!request.continuation.isEmpty()) {
        const QString rawToken = request.continuation.sliced(qMin(scope.size(), request.continuation.size()));
        if (!request.continuation.startsWith(scope) || rawToken.isEmpty() || rawToken.size() > kMaxTokenLength) {
            done(errReply(requestError("invalid-continuation",
                                       "This continuation does not belong to the requested page.")));
            return 0;
        }
        payload.insert(QStringLiteral("continuation"), rawToken);
        if (search)
            payload.insert(QStringLiteral("query"), request.query);
        if (radio) {
            // Radio continuations go back to `next` with the queue flags
            // (the shape Kopuz and the web client use).
            payload.insert(QStringLiteral("isAudioOnly"), true);
            payload.insert(QStringLiteral("enablePersistentPlaylistPanel"), true);
        }
    } else if (search) {
        payload.insert(QStringLiteral("query"), request.query);
        if (!searchAll)
            payload.insert(QStringLiteral("params"),
                           innertube::searchParamsForType(request.searchType));
    } else if (radio) {
        // `next` with an RDAMVM<videoId> playlist and params "wAEB" is the
        // web client's "Start radio" request; isAudioOnly and the
        // persistent panel make the reply a plain playlistPanelRenderer
        // queue (50 entries per page, infinite continuations).
        const bool seededByVideo = innertube::validVideoId(request.id);
        if (seededByVideo)
            payload.insert(QStringLiteral("videoId"), request.id);
        payload.insert(QStringLiteral("playlistId"),
                       seededByVideo && !isShuffleParams(request.params) ? QStringLiteral("RDAMVM") + request.id
                                                                         : request.id);
        payload.insert(QStringLiteral("params"),
                       request.params.isEmpty() ? QLatin1String(innertube::kRadioParams) : request.params);
        payload.insert(QStringLiteral("isAudioOnly"), true);
        payload.insert(QStringLiteral("enablePersistentPlaylistPanel"), true);
        payload.insert(QStringLiteral("tunerSettingValue"), QStringLiteral("AUTOMIX_SETTING_NORMAL"));
    } else {
        payload.insert(QStringLiteral("browseId"),
                       kind == QLatin1String("home") ? QString::fromLatin1(innertube::kHomeBrowseId)
                       : (kind == QLatin1String("library") || kind == QLatin1String("history"))
                           ? libraryBrowseId(kind, request.id)
                           : request.id);
        if (!request.params.isEmpty())
            payload.insert(QStringLiteral("params"), request.params);
    }
    payload.insert(QStringLiteral("context"), innertube::clientContext(innertube::metadataProfile(), visitor));
    const QString endpoint = search ? QStringLiteral("search")
        : radio                     ? QStringLiteral("next")
                                    : QStringLiteral("browse");

    const QPointer<InnerTubeProvider> self(this);
    return post(endpoint, payload, HttpPriority::User,
        [self, request, searchAll, scope, visitor, done = std::move(done)](const HttpResult &result) mutable {
            if (!self)
                return;
            if (!result.ok) {
                done(errReply(innertube::classifyTransport(result.error, result.httpStatus,
                                                           result.networkError)));
                return;
            }
            // Decode + walk off the main thread. The pool is drained in the
            // destructor, so `provider` outlives every job that posts to it.
            InnerTubeProvider *provider = self.data();
            provider->_parsePool.start([provider, body = result.body, request, searchAll, scope, visitor,
                                        done = std::move(done)]() mutable {
                struct Parsed {
                    bool json = false;
                    innertube::Page page;
                    QString visitor;
                };
                auto parsed = std::make_shared<Parsed>();
                const QJsonDocument doc = QJsonDocument::fromJson(body);
                if (doc.isObject()) {
                    parsed->json = true;
                    const QJsonObject root = doc.object();
                    parsed->visitor = root.value(QStringLiteral("responseContext")).toObject()
                                          .value(QStringLiteral("visitorData")).toString();
                    parsed->page = searchAll ? innertube::parseSearchPage(root)
                                             : innertube::parsePage(request.kind, request.id, root);
                }
                QMetaObject::invokeMethod(provider, [provider, parsed, request, scope, visitor,
                                                     done = std::move(done)]() {
                    provider->completeBrowse(request, scope, visitor, parsed->json,
                                             parsed->page, parsed->visitor, done);
                }, Qt::QueuedConnection);
            });
        },
        visitor, true, anonymous);
}

// Continuation scope of a browse request: a hash of everything that
// selects the result (kind, id, and the query or opaque params), so a
// token from one page is unusable on another. Search scope includes the
// full search type, so a token issued for one filter cannot replay under
// another ("search-all" keeps its historical scope string). Home chips,
// pages and shuffled radio differ only by params.
QString InnerTubeProvider::browseScope(const BrowseRequest &request)
{
    const QString &kind = request.kind;
    const bool search = kind == QLatin1String("search");
    static const QSet<QString> typed{QStringLiteral("all"), QStringLiteral("videos"), QStringLiteral("artists"),
                                     QStringLiteral("albums"), QStringLiteral("playlists"),
                                     QStringLiteral("podcasts"), QStringLiteral("episodes")};
    const QString searchScopeType = typed.contains(request.searchType) ? request.searchType : QStringLiteral("songs");
    const bool byParams = kind == QLatin1String("page") || kind == QLatin1String("home")
        || kind == QLatin1String("radio");
    return contextKey(search ? QStringLiteral("search-") + searchScopeType : kind, request.id,
                      byParams ? request.params : request.query)
        + QLatin1Char('.');
}

// Playlist suggestions (kind "playlistSuggestions", id = VL…): the
// "Suggestions" shelf the web client shows under an owned playlist,
// empty ones included (ytmusicapi get_playlist suggestions_limit).
// 1. `browse` the playlist; take its secondary section-list token
// (innertube::playlistSectionContinuation);
// 2. `browse {continuation}`: the first section-list continuation is
// the Suggestions shelf (parsed as kind playlistSuggestions; only
// songs are kept, so a related-playlists answer for someone else's
// playlist yields no suggestions).
// The reply's `continuation` is the shelf's reload token: browsing with
// it returns a fresh batch ("Refresh"). Signed requests like every
// metadata read; the service only allows it for a verified session.
quint64 InnerTubeProvider::browsePlaylistSuggestions(const BrowseRequest &request,
                                                     std::function<void(BrowseReply)> done)
{
    const QJsonObject payload{{QStringLiteral("browseId"), request.id},
                              {QStringLiteral("context"),
                               innertube::clientContext(innertube::metadataProfile(), _visitor)}};
    const QPointer<InnerTubeProvider> self(this);
    return post(QStringLiteral("browse"), payload, HttpPriority::User,
        [self, request, done = std::move(done)](const HttpResult &result) mutable {
            if (!self)
                return;
            if (!result.ok) {
                done(errReply(innertube::classifyTransport(result.error, result.httpStatus, result.networkError)));
                return;
            }
            InnerTubeProvider *provider = self.data();
            provider->_parsePool.start([provider, body = result.body, request, done = std::move(done)]() mutable {
                const QJsonDocument doc = QJsonDocument::fromJson(body);
                const QString token = doc.isObject() ? innertube::playlistSectionContinuation(doc.object()) : QString();
                const bool json = doc.isObject();
                QMetaObject::invokeMethod(provider, [provider, json, token, request, done = std::move(done)]() mutable {
                    if (!json) {
                        done(errReply(innertube::incompatibleResponse()));
                        return;
                    }
                    if (token.isEmpty()) {
                        // No suggestions offered for this playlist.
                        BrowsePage empty = page(request.kind, QStringLiteral("Suggestions"), {});
                        empty.info.playlistId = request.id.mid(2);
                        empty.hasInfo = true;
                        done(okReply(empty));
                        return;
                    }
                    BrowseRequest next = request;
                    next.continuation = provider->browseScope(request) + token;
                    provider->browse(next, std::move(done));
                }, Qt::QueuedConnection);
            });
        },
        _visitor);
}

// Track page (kind "track", id = video id): two requests, in order.
// 1. `next` {videoId, isAudioOnly}: the song (title, artists, album,
// year, length, artwork, like status) and its tab ids
// (innertube::parseWatchNext).
// 2. `browse` of the Related tab (MPTRt…) through the normal page path:
// "You might also like", "Other performances", "Recommended
// playlists", "Similar artists", "More from <artist>".
// Reply: {kind:"track", title, info:{track, relatedBrowseId?,
// lyricsBrowseId?}, sections}. If step 2 fails the song is still
// returned with no sections (the page degrades, it does not fail).
quint64 InnerTubeProvider::browseTrack(const BrowseRequest &request, std::function<void(BrowseReply)> done,
                                       bool anonymous)
{
    const bool metadataOnly = request.kind == QLatin1String("trackMetadata");
    QJsonObject payload{{QStringLiteral("videoId"), request.id},
                        {QStringLiteral("isAudioOnly"), true},
                        {QStringLiteral("enablePersistentPlaylistPanel"), true},
                        {QStringLiteral("context"), innertube::clientContext(innertube::metadataProfile(), _visitor)}};
    const QPointer<InnerTubeProvider> self(this);
    return post(QStringLiteral("next"), payload, metadataOnly ? HttpPriority::Visible : HttpPriority::User,
        [self, videoId = request.id, metadataOnly, done = std::move(done)](const HttpResult &result) mutable {
            if (!self)
                return;
            if (!result.ok) {
                done(errReply(innertube::classifyTransport(result.error, result.httpStatus, result.networkError)));
                return;
            }
            InnerTubeProvider *provider = self.data();
            provider->_parsePool.start([provider, body = result.body, videoId, metadataOnly,
                                        done = std::move(done)]() mutable {
                const QJsonDocument doc = QJsonDocument::fromJson(body);
                auto head = std::make_shared<innertube::WatchNext>();
                QString visitor;
                if (doc.isObject()) {
                    *head = innertube::parseWatchNext(doc.object(), videoId);
                    visitor = doc.object().value(QStringLiteral("responseContext")).toObject()
                                  .value(QStringLiteral("visitorData")).toString();
                }
                QMetaObject::invokeMethod(provider, [provider, head, visitor, metadataOnly,
                                                     done = std::move(done)]() mutable {
                    provider->noteVisitor(visitor);
                    if (!head->found) {
                        done(errReply(innertube::incompatibleResponse()));
                        return;
                    }
                    if (metadataOnly) {
                        BrowsePage p;
                        p.hasKind = false;
                        p.hasTitle = false;
                        p.hasSections = false;
                        p.hasTopTrack = true;
                        p.topTrack = browseItemFromJsonObject(head->track);
                        BrowseReply reply = okReply(std::move(p));
                        reply.songCounterpart = std::move(head->songCounterpart);
                        done(std::move(reply));
                        return;
                    }
                    const QString title = head->track.value(QStringLiteral("title")).toString();
                    BrowseInfo info;
                    info.track = browseItemFromJsonObject(head->track);
                    if (!head->lyricsId.isEmpty())
                        info.lyricsBrowseId = head->lyricsId;
                    const auto headOnly = [title, info]() {
                        BrowsePage p = page(QStringLiteral("track"), title, {});
                        p.info = info;
                        p.hasInfo = true;
                        return okReply(p);
                    };
                    if (head->relatedId.isEmpty()) {
                        done(headOnly());
                        return;
                    }
                    info.relatedBrowseId = head->relatedId;
                    BrowseRequest related;
                    related.kind = QStringLiteral("page");
                    related.id = head->relatedId;
                    provider->browse(related, [title, info, headOnly, done = std::move(done)](const BrowseReply &reply) mutable {
                        if (!reply.ok) {
                            done(headOnly());
                            return;
                        }
                        BrowsePage p = reply.page;
                        // The Related page's own info (its "About" text) is
                        // kept under info.related.
                        BrowseInfo merged = info;
                        if (!p.info.isEmpty())
                            merged.related = std::make_shared<BrowseInfo>(p.info);
                        p.kind = QStringLiteral("track");
                        p.title = title;
                        p.hasKind = true;
                        p.hasTitle = true;
                        p.info = merged;
                        p.hasInfo = true;
                        done(okReply(p));
                    });
                }, Qt::QueuedConnection);
            });
        },
        _visitor, true, anonymous);
}

// Main-thread half of browse: visitor bookkeeping, continuation
// scoping and the domain page shape.
void InnerTubeProvider::completeBrowse(const BrowseRequest &request, const QString &scope,
                                       const QString &requestVisitor, bool json, const innertube::Page &parsed,
                                       const QString &responseVisitor,
                                       const std::function<void(BrowseReply)> &done)
{
    if (!json || !parsed.recognized) {
        done(errReply(innertube::incompatibleResponse()));
        return;
    }
    noteVisitor(responseVisitor);
    if (parsed.tooLarge) {
        done(errReply(requestError("response-too-large", "The YouTube Music page has too many items.")));
        return;
    }
    const QString scoped = parsed.continuation.isEmpty() ? QString() : scope + parsed.continuation;
    if (!scoped.isEmpty()) {
        // Anonymous continuations only work for the visitor they were
        // issued to (live-verified): remember which one, bounded.
        const QString nextVisitor = responseVisitor.isEmpty() ? requestVisitor : responseVisitor;
        if (innertube::validVisitor(nextVisitor)) {
            if (_visitors.size() >= 512)
                _visitors.erase(_visitors.begin());
            _visitors.insert(scoped, nextVisitor);
        }
    }
    const QString &kind = request.kind;
    const bool search = kind == QLatin1String("search");
    QString title = parsed.title;
    if (kind == QLatin1String("home") && title.isEmpty())
        title = QStringLiteral("Home");
    else if (search)
        title = request.query;
    else if (kind == QLatin1String("radio") && title.isEmpty())
        title = QStringLiteral("Radio");
    else if (kind == QLatin1String("history") && title.isEmpty())
        title = QStringLiteral("History");
    else if (kind == QLatin1String("library") && title.isEmpty())
        title = request.id == QLatin1String("liked") ? QStringLiteral("Liked songs")
            : request.id == QLatin1String("playlists") ? QStringLiteral("Playlists")
            : request.id == QLatin1String("albums") ? QStringLiteral("Albums")
            : request.id == QLatin1String("artists") ? QStringLiteral("Artists")
            : request.id == QLatin1String("podcasts") ? QStringLiteral("Podcasts")
            : request.id == QLatin1String("channels") ? QStringLiteral("Channels")
            : request.id == QLatin1String("episodes") ? QStringLiteral("Episodes for later")
            : request.id == QLatin1String("newEpisodes") ? QStringLiteral("New episodes")
                                                     : QStringLiteral("Library");
    else if (kind == QLatin1String("playlistSuggestions"))
        title = QStringLiteral("Suggestions");
    // Section titles come only from the response (parser shelfTitle,
    // including strapline fallbacks). Untitled sections stay empty:
    // the frontend omits empty headings instead of showing a
    // synthesized label.
    BrowsePage out = browsePageFromParsed(kind, title, parsed.sections, scoped, parsed.info);
    done(okReply(out));
}

// Search suggestions: one `music/get_search_suggestions` request,
// parsed on the pool like browse pages.
quint64 InnerTubeProvider::suggest(const QString &query, std::function<void(SuggestReply)> done)
{
    const QString input = query.left(256);
    if (input.trimmed().isEmpty()) {
        SuggestReply r;
        r.ok = true;
        r.result = {{QStringLiteral("queries"), QJsonArray()}, {QStringLiteral("items"), QJsonArray()}};
        done(r);
        return 0;
    }
    const QJsonObject payload{{QStringLiteral("input"), input},
                              {QStringLiteral("context"),
                               innertube::clientContext(innertube::metadataProfile(), _visitor)}};
    const QPointer<InnerTubeProvider> self(this);
    return post(QStringLiteral("music/get_search_suggestions"), payload, HttpPriority::Visible,
        [self, done = std::move(done)](const HttpResult &result) mutable {
            if (!self)
                return;
            if (!result.ok) {
                SuggestReply r;
                r.error = innertube::classifyTransport(result.error, result.httpStatus, result.networkError);
                done(r);
                return;
            }
            InnerTubeProvider *provider = self.data();
            provider->_parsePool.start([provider, body = result.body, done = std::move(done)]() mutable {
                SuggestReply r;
                const QJsonDocument doc = QJsonDocument::fromJson(body);
                if (!doc.isObject()) {
                    r.error = innertube::incompatibleResponse();
                } else {
                    const innertube::Suggestions s = innertube::parseSuggestions(doc.object());
                    r.ok = true;
                    r.result = {{QStringLiteral("queries"), QJsonArray::fromStringList(s.queries)},
                                {QStringLiteral("items"), s.items}};
                    if (!s.history.isEmpty())
                        r.result.insert(QStringLiteral("history"), s.history);
                }
                QMetaObject::invokeMethod(provider, [r = std::move(r), done = std::move(done)]() { done(r); },
                                          Qt::QueuedConnection);
            });
        },
        _visitor);
}

namespace {

QJsonArray playbackCredits(const Track &track)
{
    if (!track.artists.isEmpty())
        return track.artists;
    if (track.artist.isEmpty())
        return {};
    return {QJsonObject{{QStringLiteral("name"), track.artist}, {QStringLiteral("id"), track.artistId}}};
}

QString catalogSongTitle(QString title)
{
    // An upload label can appear before the guest credits. Keep
    // recording qualifiers such as Live and Remix in the title.
    static const QRegularExpression uploadLabel(
        QStringLiteral(R"([\[(](?:(?:official\s+)?(?:music\s+|lyric\s+)?video|official\s+(?:audio|visuali[sz]er))[\])])"),
        QRegularExpression::CaseInsensitiveOption);
    return title.replace(uploadLabel, QStringLiteral(" ")).simplified();
}

QString titleWithoutGuestCredits(QString title)
{
    static const QRegularExpression guestSuffix(
        QStringLiteral(R"(\s*[\[(](?:feat\.?|ft\.?|featuring)\s+[^)\]]+[\])]$)"),
        QRegularExpression::CaseInsensitiveOption);
    return title.remove(guestSuffix).trimmed();
}

QPair<QString, QString> songSearchTerms(const Track &track, const QJsonArray &credits)
{
    const QString title = catalogSongTitle(track.title);
    const qsizetype separator = title.indexOf(QStringLiteral(" - "));
    if (separator > 0) {
        const QString artist = title.left(separator);
        for (const QJsonValue &credit : credits) {
            const QString name = credit.toObject().value(QStringLiteral("name")).toString().simplified();
            if (artist.compare(name, Qt::CaseInsensitive) == 0)
                return {title.mid(separator + 3), name};
        }
    }
    return {title, track.artist};
}

bool sameSongCredit(const QJsonValue &a, const QJsonValue &b)
{
    const QJsonObject left = a.toObject();
    const QJsonObject right = b.toObject();
    const QString leftId = left.value(QStringLiteral("id")).toString();
    const QString rightId = right.value(QStringLiteral("id")).toString();
    if (!leftId.isEmpty() && !rightId.isEmpty())
        return leftId == rightId;
    const QString name = left.value(QStringLiteral("name")).toString().simplified();
    return !name.isEmpty()
        && name.compare(right.value(QStringLiteral("name")).toString().simplified(), Qt::CaseInsensitive) == 0;
}

bool sameSongCredits(const QJsonArray &source, const QJsonArray &candidate)
{
    return !source.isEmpty() && source.size() == candidate.size()
        && std::equal(source.cbegin(), source.cend(), candidate.cbegin(), sameSongCredit);
}

bool sharesSongCredit(const QJsonArray &source, const QJsonArray &candidate)
{
    for (const QJsonValue &credit : source) {
        if (std::any_of(candidate.cbegin(), candidate.cend(), [&credit](const QJsonValue &other) {
                return sameSongCredit(credit, other);
            }))
            return true;
    }
    return false;
}

ProviderError noSongVersion()
{
    return ProviderError::make(
        QStringLiteral("content-unavailable"), QStringLiteral("Songs only could not find a matching song version."),
        QStringLiteral("track"), false);
}

} // namespace

bool InnerTubeProvider::signedPlaybackEligible() const
{
    return _session != nullptr && _sessionVerified && _signedPlaybackEnabled;
}

// Pins the current session and starts the one signed TV player attempt.
// Shared by explicit confirmation and the setting-backed automatic retry.
// Returns false when the resolution is gone or already signed.
bool InnerTubeProvider::startSignedResolution(quint64 resolution)
{
    if (!signedPlaybackEligible())
        return false;
    auto it = _resolutions.find(resolution);
    if (it == _resolutions.end() || it->signedRetry)
        return false;
    it->signedRetry = true;
    it->signedSession = _session;
    it->signedGeneration = _session->generation;
    if (!it->requestedId.isEmpty())
        _ageRestrictedIds.insert(it->requestedId);
    ++_signedAttempts;
    requestSignedPlayer(resolution);
    return true;
}

quint64 InnerTubeProvider::resolveSource(const Track &track, ResolveDone done, const ResolveOptions &opts)
{
    if (!innertube::validVideoId(track.id)) {
        done(std::nullopt, ProviderError::make(QStringLiteral("content-unavailable"),
                                               QStringLiteral("This is not a playable YouTube Music track."),
                                               QStringLiteral("track"), false));
        return 0;
    }
    const quint64 id = ++_nextResolution;
    Resolution r;
    r.videoId = track.id;
    r.requestedId = track.id;
    r.track = track;
    r.durationHint = track.durationSec;
    r.quality = opts.quality;
    r.contentConfirmed = opts.contentConfirmed;
    r.signedRetry = opts.signedRetry;
    r.signedAuto = opts.signedAuto;
    r.done = std::move(done);
    _resolutions.insert(id, std::move(r));
    ++_resolveStarted;
    if (opts.signedRetry) {
        if (!signedPlaybackEligible()) {
            finish(id, std::nullopt,
                   ProviderError::make(QStringLiteral("age-restricted"),
                                       QStringLiteral("This track is age-restricted and requires sign-in."),
                                       QStringLiteral("track"), false));
            return 0;
        }
        startSignedResolution(id);
        return _resolutions.contains(id) ? id : 0;
    }
    if (opts.signedAuto && signedPlaybackEligible()
        && _ageRestrictedIds.contains(track.id)) {
        startSignedResolution(id);
        return _resolutions.contains(id) ? id : 0;
    }
    if (opts.songsOnly && !track.canPlayOriginalInSongsOnly()) {
        // A song-version lookup already runs; the age-restricted
        // counterpart path must not repeat it after this one.
        _resolutions[id].ageCounterpartTried = true;
        resolveSongVersion(id, track);
    } else {
        requireVisitor(id);
    }
    return _resolutions.contains(id) ? id : 0;
}

void InnerTubeProvider::resolveSongVersion(quint64 resolution, const Track &track, bool anonymous)
{
    BrowseRequest request;
    request.kind = QStringLiteral("trackMetadata");
    request.id = track.id;
    const quint64 token = browseTrack(request, [this, resolution, track, anonymous](const BrowseReply &reply) {
        auto it = _resolutions.find(resolution);
        if (it == _resolutions.end())
            return;
        it->httpToken = 0;
        if (!reply.ok) {
            if (!track.videoType.isEmpty() && !track.artist.isEmpty())
                searchSongVersion(resolution, track, anonymous);
            else
                finish(resolution, std::nullopt, reply.error);
            return;
        }
        const Track &metadata = reply.page.topTrack.track;
        if (metadata.canPlayOriginalInSongsOnly()) {
            it->track = metadata;
            requireVisitor(resolution);
        } else if (reply.songCounterpart && innertube::validVideoId(reply.songCounterpart->id)) {
            useSongVersion(resolution, *reply.songCounterpart);
        } else {
            // Watch bylines can credit the video differently from the
            // release. Keep the queue row's album and catalog title.
            Track source = track.albumId.isEmpty() ? metadata : track;
            source.videoType = metadata.videoType.isEmpty() ? track.videoType : metadata.videoType;
            if (source.durationSec <= 0)
                source.durationSec = metadata.durationSec;
            searchSongVersion(resolution, source, anonymous);
        }
    }, anonymous);
    if (token && _resolutions.contains(resolution))
        _resolutions[resolution].httpToken = token;
}

void InnerTubeProvider::searchSongVersion(quint64 resolution, const Track &track, bool anonymous)
{
    const QJsonArray credits = playbackCredits(track);
    const auto [title, artist] = songSearchTerms(track, credits);
    const QString baseTitle = titleWithoutGuestCredits(title);
    if (baseTitle.isEmpty() || (credits.isEmpty() && track.albumId.isEmpty())) {
        finish(resolution, std::nullopt, noSongVersion());
        return;
    }
    BrowseRequest request;
    request.kind = QStringLiteral("search");
    request.searchType = QStringLiteral("songs");
    request.query = (baseTitle + QLatin1Char(' ') + artist).trimmed().left(512);
    const bool knownVideo = track.videoType == QLatin1String("officialVideo")
        || track.videoType == QLatin1String("userVideo");
    const quint64 token = browseRequest(request, [this, resolution, title, baseTitle, credits, track, knownVideo, anonymous](const BrowseReply &reply) {
        auto it = _resolutions.find(resolution);
        if (it == _resolutions.end())
            return;
        it->httpToken = 0;
        if (!reply.ok) {
            finish(resolution, std::nullopt, reply.error);
            return;
        }
        const double maxDifference = qBound(8.0, track.durationSec * 0.15, 30.0);
        const Track *creditMatch = nullptr;
        QList<Track> releaseCandidates;
        for (const BrowseSection &section : reply.page.sections) {
            for (const BrowseItem &item : section.items) {
                const Track &song = item.track;
                if (song.kind != QLatin1String("track") || song.videoType != QLatin1String("song")
                    || !item.playable.value_or(true) || !innertube::validVideoId(song.id)
                    || (knownVideo && song.id == it->videoId))
                    continue;
                const QString songTitle = catalogSongTitle(song.title);
                const bool exactTitle = title.compare(songTitle, Qt::CaseInsensitive) == 0;
                if (!exactTitle && baseTitle.compare(titleWithoutGuestCredits(songTitle), Qt::CaseInsensitive) != 0)
                    continue;
                // A matched release is stronger evidence than the
                // video length or the video's published credits.
                if (exactTitle && !track.albumId.isEmpty() && song.albumId == track.albumId
                    && (track.trackNumber == 0 || song.trackNumber == 0 || song.trackNumber == track.trackNumber)) {
                    useSongVersion(resolution, song);
                    return;
                }
                const QJsonArray songCredits = playbackCredits(song);
                const bool closeDuration = track.durationSec <= 0 || song.durationSec <= 0
                    || qAbs(track.durationSec - song.durationSec) <= maxDifference;
                if (!creditMatch && exactTitle && closeDuration && sameSongCredits(credits, songCredits))
                    creditMatch = &song;
                // A base-title match with different guest credits is
                // only a candidate until the album confirms it.
                if (releaseCandidates.size() < 3 && song.albumId.startsWith(QLatin1String("MPRE"))
                    && sharesSongCredit(credits, songCredits)
                    && std::none_of(releaseCandidates.cbegin(), releaseCandidates.cend(), [&](const Track &candidate) {
                        return candidate.albumId == song.albumId
                            && catalogSongTitle(candidate.title).compare(songTitle, Qt::CaseInsensitive) == 0;
                    }))
                    releaseCandidates.append(song);
            }
        }
        if (creditMatch)
            useSongVersion(resolution, *creditMatch);
        else
            verifySongRelease(resolution, std::move(releaseCandidates), anonymous);
    }, anonymous);
    if (token && _resolutions.contains(resolution))
        _resolutions[resolution].httpToken = token;
}

void InnerTubeProvider::verifySongRelease(quint64 resolution, QList<Track> candidates, bool anonymous)
{
    // A direct upload can lack release information. The album listing
    // can still tie its video ID to the catalog song's release.
    if (candidates.isEmpty()) {
        finish(resolution, std::nullopt, noSongVersion());
        return;
    }
    const QString albumId = candidates.constFirst().albumId;
    BrowseRequest request;
    request.kind = QStringLiteral("album");
    request.id = albumId;
    const quint64 token = browseRequest(request, [this, resolution, albumId, candidates = std::move(candidates), anonymous](const BrowseReply &reply) mutable {
        auto it = _resolutions.find(resolution);
        if (it == _resolutions.end())
            return;
        it->httpToken = 0;
        if (reply.ok) {
            for (const BrowseSection &section : reply.page.sections) {
                for (const BrowseItem &item : section.items) {
                    if (item.track.id != it->videoId || item.track.albumId != albumId)
                        continue;
                    const QString albumTitle = catalogSongTitle(item.track.title);
                    const auto match = std::find_if(candidates.cbegin(), candidates.cend(), [&](const Track &song) {
                        return song.albumId == albumId
                            && albumTitle.compare(catalogSongTitle(song.title), Qt::CaseInsensitive) == 0;
                    });
                    if (match != candidates.cend()) {
                        useSongVersion(resolution, *match);
                        return;
                    }
                }
            }
        }
        candidates.removeIf([&](const Track &song) { return song.albumId == albumId; });
        verifySongRelease(resolution, std::move(candidates), anonymous);
    }, anonymous);
    if (token && _resolutions.contains(resolution))
        _resolutions[resolution].httpToken = token;
}

void InnerTubeProvider::useSongVersion(quint64 resolution, const Track &song)
{
    auto it = _resolutions.find(resolution);
    if (it == _resolutions.end())
        return;
    it->videoId = song.id;
    it->track = song;
    it->durationHint = song.durationSec;
    requireVisitor(resolution);
}

void InnerTubeProvider::cancelResolution(quint64 token)
{
    const auto it = _resolutions.find(token);
    if (it == _resolutions.end())
        return;
    Resolution r = std::move(it.value());
    _resolutions.erase(it);
    if (r.httpToken)
        _http->cancel(r.httpToken);
    if (r.decipherToken)
        _decipher->cancel(r.decipherToken);
    delete r.preroll;
    // A visitor bootstrap is shared: it completes for the remaining
    // waiters (or idles harmlessly) and is cancelled only when none wait.
    if (_visitorToken) {
        bool waiting = false;
        for (const Resolution &other : std::as_const(_resolutions))
            waiting = waiting || other.awaitingVisitor;
        if (!waiting) {
            _http->cancel(_visitorToken);
            _visitorToken = 0;
        }
    }
}

// Anonymous-session reset (docs/design/yt-music.md). Field evidence: after a
// while a session can start receiving HTTP 403 on every media URL until
// the app restarts. The state a restart drops is the visitor pass and
// the cookies YouTube set; this drops exactly that, so the next
// resolution bootstraps a fresh visitor. It never retries the refused
// request itself (the boundary in research holds), and it runs at
// most once a minute so a genuinely blocked network cannot churn.
bool InnerTubeProvider::resetAnonymousSession(const QString &reason)
{
    const qint64 now = QDateTime::currentMSecsSinceEpoch();
    if (_lastSessionResetMs > 0 && now - _lastSessionResetMs < 60000)
        return false;
    _lastSessionResetMs = now;
    ++_sessionResets;
    _lastSessionResetReason = reason.left(64);
    _visitor.clear();
    _http->resetSessionState();
    return true;
}

void InnerTubeProvider::noteVisitor(const QString &visitor)
{
    if (_visitor.isEmpty() && innertube::validVisitor(visitor))
        _visitor = visitor;
}

void InnerTubeProvider::requireVisitor(quint64 resolution)
{
    if (!_visitor.isEmpty()) {
        requestPlayer(resolution);
        return;
    }
    _resolutions[resolution].awaitingVisitor = true;
    if (_visitorToken)
        return; // coalesce with the bootstrap in flight
    // Anonymous player responses are UNPLAYABLE without a visitor
    // (upstream-observed); obtain one the same way the web client does.
    QJsonObject payload{{QStringLiteral("context"),
                         innertube::clientContext(innertube::metadataProfile(), QString())}};
    const QPointer<InnerTubeProvider> self(this);
    _visitorToken = post(QStringLiteral("visitor_id"), payload, HttpPriority::Critical,
        [self](const HttpResult &result) {
            if (!self)
                return;
            self->_visitorToken = 0;
            if (!result.ok) {
                self->visitorSettled(innertube::classifyTransport(result.error, result.httpStatus,
                                                                  result.networkError));
                return;
            }
            self->noteVisitor(QJsonDocument::fromJson(result.body).object()
                                  .value(QStringLiteral("responseContext")).toObject()
                                  .value(QStringLiteral("visitorData")).toString());
            self->visitorSettled(self->_visitor.isEmpty() ? innertube::incompatibleResponse()
                                                          : ProviderError{});
        });
    // A synchronous admission failure already settled the waiters
    // through the callback (HttpScheduler::submit contract).
}

void InnerTubeProvider::visitorSettled(const ProviderError &error)
{
    QList<quint64> waiting;
    for (auto it = _resolutions.begin(); it != _resolutions.end(); ++it) {
        if (it->awaitingVisitor) {
            it->awaitingVisitor = false;
            waiting.append(it.key());
        }
    }
    for (quint64 id : waiting) {
        if (!error.isEmpty())
            finish(id, std::nullopt, error);
        else
            requestPlayer(id);
    }
}

// Step 2-5 of a resolution (see the class comment in provider.h): one
// `player` request for one video with the fixed playback profile.
// - Priority Critical: playback must never queue behind browse pages or
// artwork in the shared scheduler.
// - Dedupe key = hash of the request body: two concurrent resolutions of
// the same video (e.g. play + preparation) share one HTTP exchange,
// while each keeps its own subscriber token for cancellation.
// - The scheduler retries transport failures/5xx/429 at most once; this
// function itself never retries. A playability refusal is final.
void InnerTubeProvider::requestPlayer(quint64 resolution)
{
    const auto it = _resolutions.find(resolution);
    if (it == _resolutions.end())
        return;
    const innertube::ClientProfile profile = innertube::playbackProfile();
    const QNetworkRequest req = innertubeRequest(innertube::playerBase(), QStringLiteral("player"),
                                                 profile, _visitor);
    const QByteArray body = QJsonDocument(innertube::playerRequestBody(
                                profile, it->videoId, _visitor, it->contentConfirmed))
                                .toJson(QJsonDocument::Compact);
    const QByteArray digest = QCryptographicHash::hash(body, QCryptographicHash::Sha256).toHex();
    const QPointer<InnerTubeProvider> self(this);
    const quint64 token = _http->submit(HttpPriority::Critical,
        QStringLiteral("player:") + QString::fromLatin1(digest), req, body, true,
        [self, resolution, userAgent = profile.userAgent](const HttpResult &result) {
            if (!self || !self->_resolutions.contains(resolution))
                return;
            self->_resolutions[resolution].httpToken = 0;
            if (!result.ok) {
                self->finish(resolution, std::nullopt,
                             innertube::classifyTransport(result.error, result.httpStatus, result.networkError));
                return;
            }
            const QJsonDocument doc = QJsonDocument::fromJson(result.body);
            const innertube::PlayerResult parsed = innertube::parsePlayer(
                doc.object(), mediaPolicy(),
                self->_resolutions[resolution].quality.value_or(self->_quality));
            self->_lastPlayability = parsed.playability;
            if (!parsed.error.isEmpty()) {
                auto rit = self->_resolutions.find(resolution);
                if (rit != self->_resolutions.end()
                    && parsed.error.code == QLatin1String("age-restricted")) {
                    if (!rit->ageCounterpartTried
                        && !rit->track.canPlayOriginalInSongsOnly()) {
                        rit->ageCounterpartTried = true;
                        rit->ageCounterpartMode = true;
                        self->resolveSongVersion(resolution, rit->track, true);
                        return;
                    }
                    if (rit->signedAuto && self->startSignedResolution(resolution))
                        return;
                }
                self->finish(resolution, std::nullopt, parsed.error);
                return;
            }
            self->finishPlayerSource(resolution, parsed, *parsed.format, userAgent);
        });
    if (!_resolutions.contains(resolution))
        return;
    if (token)
        _resolutions[resolution].httpToken = token;
}

void InnerTubeProvider::finishPlayerSource(quint64 resolution, const innertube::PlayerResult &parsed,
                                           const innertube::AudioFormat &format, const QString &userAgent)
{
    auto it = _resolutions.find(resolution);
    if (it == _resolutions.end())
        return;
    SourceDesc source;
    source.url = format.url;
    // googlevideo URLs are issued to a client identity; media is
    // fetched with the same User-Agent the player request used, as
    // yt-dlp does. FFmpeg would otherwise send its own "Lavf/..." agent.
    source.headers = {QStringLiteral("User-Agent: ") + userAgent};
    source.seekable = true;
    source.durationSec = format.durationSec > 0 ? format.durationSec : it->durationHint;
    // Lifetime is measured from now (response receipt), minus a margin.
    // Unknown expiry stays Forever rather than guessed; the URL's own
    // `expire=` query value is deliberately not parsed.
    if (parsed.expiresInSec > 0)
        source.expires = QDeadlineTimer(qint64(qMax(0, parsed.expiresInSec - kExpiryMarginSec)) * 1000);
    source.codec = format.codec;
    source.bitrate = format.bitrate;
    source.sampleRate = format.sampleRate;
    _lastFormat = QStringLiteral("%1 %2 kbps %3 Hz (itag %4%5)")
                      .arg(format.codec).arg(format.bitrate / 1000)
                      .arg(format.sampleRate).arg(format.itag)
                      .arg(format.language.isEmpty() ? QString()
                                                     : QStringLiteral(", ") + format.language);
    if (parsed.availableAfterSec <= 0) {
        finish(resolution, std::move(source), {});
        return;
    }
    // Server-enforced pre-roll window: media is withheld until it elapses.
    auto *timer = new QTimer(this);
    timer->setSingleShot(true);
    it = _resolutions.find(resolution);
    if (it == _resolutions.end()) {
        delete timer;
        return;
    }
    it->preroll = timer;
    const QPointer<InnerTubeProvider> self(this);
    QObject::connect(timer, &QTimer::timeout, this, [self, resolution, source]() mutable {
        if (self && self->_resolutions.contains(resolution)) {
            self->_resolutions[resolution].preroll = nullptr;
            self->finish(resolution, std::move(source), {});
        }
    });
    timer->start(int(std::ceil(parsed.availableAfterSec * 1000)));
}

void InnerTubeProvider::failSignedSession(quint64 resolution)
{
    auto it = _resolutions.find(resolution);
    if (it != _resolutions.end() && it->decipherToken)
        _decipher->cancel(it->decipherToken);
    finish(resolution, std::nullopt,
           ProviderError::make(QStringLiteral("authentication-required"),
                               QStringLiteral("The signed-in account changed during signed playback."),
                               QStringLiteral("request"), false));
}

// One signed retry: pinned session snapshot, one signed TV player
// request, then decipher only the selected audio format.
void InnerTubeProvider::requestSignedPlayer(quint64 resolution)
{
    auto it = _resolutions.find(resolution);
    if (it == _resolutions.end() || !it->signedRetry)
        return;
    if (!_session || !_sessionVerified || !_signedPlaybackEnabled
        || !it->signedSession || _session->generation != it->signedGeneration
        || _session->accountHash != it->signedSession->accountHash) {
        failSignedSession(resolution);
        return;
    }
    const std::shared_ptr<const AccountSession> session = it->signedSession;
    const QString videoId = it->videoId;
    const innertube::ClientProfile profile = innertube::signedPlaybackProfile();
    const QPointer<InnerTubeProvider> self(this);
    _decipher->playerInfo([self, resolution, session, videoId, profile](
                              int sts, const ProviderError &infoError) {
        if (!self || !self->_resolutions.contains(resolution))
            return;
        auto rit = self->_resolutions.find(resolution);
        if (!rit->signedRetry)
            return;
        if (!infoError.isEmpty()) {
            self->finish(resolution, std::nullopt,
                         ProviderError::make(QStringLiteral("provider-integration-unsupported"),
                                             infoError.message, QStringLiteral("track"), false));
            return;
        }
        // Only the pinned session may finish this attempt. Turning the
        // setting off affects later retries, not this in-flight one.
        if (!self->_session || !self->_sessionVerified
            || self->_session->generation != rit->signedGeneration
            || self->_session->accountHash != session->accountHash) {
            self->failSignedSession(resolution);
            return;
        }
        const QNetworkRequest req = innertubeRequest(innertube::playerBase(), QStringLiteral("player"),
                                                     profile, self->_visitor, session);
        const QByteArray body = QJsonDocument(innertube::playerRequestBodySigned(
                                    profile, videoId, self->_visitor, sts))
                                    .toJson(QJsonDocument::Compact);
        const QByteArray digest = QCryptographicHash::hash(body, QCryptographicHash::Sha256).toHex();
        rit->signedRequestSent = true;
        const quint64 token = self->_http->submit(HttpPriority::Critical,
            QStringLiteral("player-signed:") + session->accountHash + QLatin1Char(':')
                + QString::fromLatin1(digest),
            req, body, true,
            [self, resolution, profile, session](const HttpResult &result) {
                if (!self || !self->_resolutions.contains(resolution))
                    return;
                auto sit = self->_resolutions.find(resolution);
                sit->httpToken = 0;
                if (!result.sessionUpdates.isEmpty())
                    emit self->sessionUpdated(result.sessionUpdates);
                if (!self->_session || self->_session->generation != sit->signedGeneration
                    || self->_session->accountHash != session->accountHash) {
                    self->failSignedSession(resolution);
                    return;
                }
                if (!result.ok) {
                    ProviderError error = innertube::classifyTransport(result.error, result.httpStatus,
                                                                       result.networkError);
                    if (result.httpStatus == 401 || result.httpStatus == 403)
                        error = ProviderError::make(QStringLiteral("authentication-required"),
                                                    QStringLiteral("YouTube refused the signed-in request; sign in again."),
                                                    QStringLiteral("request"), false);
                    self->finish(resolution, std::nullopt, error);
                    return;
                }
                const QJsonDocument doc = QJsonDocument::fromJson(result.body);
                const innertube::PlayerResult parsed = innertube::parsePlayerSigned(
                    doc.object(), mediaPolicy(), sit->quality.value_or(self->_quality));
                self->_lastSignedPlayability = parsed.playability;
                self->_lastPlayability = parsed.playability;
                if (!parsed.error.isEmpty()) {
                    self->finish(resolution, std::nullopt, parsed.error);
                    return;
                }
                self->applySignedPlayer(resolution, parsed, *parsed.format);
            });
        if (self && self->_resolutions.contains(resolution))
            self->_resolutions[resolution].httpToken = token;
    });
}

void InnerTubeProvider::applySignedPlayer(quint64 resolution, const innertube::PlayerResult &parsed,
                                          const innertube::AudioFormat &format)
{
    auto it = _resolutions.find(resolution);
    if (it == _resolutions.end())
        return;
    if (!format.ciphered && format.nChallenge.isEmpty()) {
        finishPlayerSource(resolution, parsed, format,
                           innertube::signedPlaybackProfile().userAgent);
        return;
    }
    if (format.cipherSignature.size() > 1024 || format.nChallenge.size() > 1024) {
        finish(resolution, std::nullopt,
               ProviderError::make(QStringLiteral("provider-integration-unsupported"),
                                   QStringLiteral("YouTube offered a signed format whose challenge is too large."),
                                   QStringLiteral("track"), false));
        return;
    }
    const QPointer<InnerTubeProvider> self(this);
    const quint64 job = _decipher->decipher(format.cipherSignature, format.nChallenge,
        [self, resolution, parsed, format](const DecipherResult &result) mutable {
            if (!self || !self->_resolutions.contains(resolution))
                return;
            auto rit = self->_resolutions.find(resolution);
            rit->decipherToken = 0;
            if (!rit->signedRetry)
                return;
            if (!result.ok) {
                self->finish(resolution, std::nullopt,
                             result.error.code.isEmpty()
                                 ? ProviderError::make(QStringLiteral("provider-integration-unsupported"),
                                                       QStringLiteral("YouTube's player code could not be evaluated for signed playback."),
                                                       QStringLiteral("track"), false)
                                 : result.error);
                return;
            }
            innertube::AudioFormat resolved = format;
            if (!innertube::applyDecipheredUrl(resolved, result.signature, result.n, mediaPolicy())) {
                self->finish(resolution, std::nullopt,
                             ProviderError::make(QStringLiteral("provider-integration-unsupported"),
                                                 QStringLiteral("The signed media address did not pass this client's media policy."),
                                                 QStringLiteral("track"), false));
                return;
            }
            self->finishPlayerSource(resolution, parsed, std::move(resolved),
                                     innertube::signedPlaybackProfile().userAgent);
        });
    if (job && _resolutions.contains(resolution))
        _resolutions[resolution].decipherToken = job;
}

void InnerTubeProvider::finish(quint64 resolution, std::optional<SourceDesc> source, ProviderError error)
{
    const auto it = _resolutions.find(resolution);
    if (it == _resolutions.end())
        return;
    Resolution r = std::move(it.value());
    _resolutions.erase(it);
    if (r.preroll)
        r.preroll->deleteLater();
    if (source) {
        ++_resolveSucceeded;
        _lastError.clear();
    } else {
        ++_resolveFailed;
        _lastError = error.code;
        if (error.code == QLatin1String("age-restricted") && !r.requestedId.isEmpty())
            _ageRestrictedIds.insert(r.requestedId);
    }
    if (r.ageCounterpartMode && !r.ageCounterpartCounted) {
        if (source)
            ++_ageCounterpartOk;
        else
            ++_ageCounterpartFailed;
    }
    if (r.signedRetry && r.signedSession) {
        if (source)
            ++_signedOk;
        else
            ++_signedDenied;
    }
    r.done(std::move(source), std::move(error));
}

} // namespace vb::ytmusic
