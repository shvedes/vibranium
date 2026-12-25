#pragma once

// InnerTube wire contract: every identity, host and opaque value this
// backend presents to YouTube, in one file.
//
// InnerTube (youtubei/v1) is YouTube's private client API. It is not
// documented, versioned or stable, and nothing in it is promised to us.
// Everything below was copied from what YouTube's own clients send, as
// recorded by maintained public catalogues (yt-dlp, ytmusicapi), and
// was live-verified on 2026-12-14. When YouTube changes something, the
// fix usually belongs in this file. MAINTENANCE.md maps symptoms
// (diagnostics fields, error codes) to the entries here.
//
// Three identities are used, for three different jobs:
//
// metadataProfile WEB_REMIX, the music.youtube.com web app. Used for
// browse/search/visitor_id and signed account writes. Its responses are
// the renderer trees parsed by innertube.cpp.
// playbackProfile VISIONOS, the Apple Vision Pro YouTube app. Used
// only for `player`. Chosen because YouTube serves
// it plain audio URLs: no signatureCipher, no `n`
// challenge and no GVS PO-token requirement.
// signedPlaybackProfile TVHTML5 (tv_downgraded). Used only for signed
// playback of a track the anonymous profile refused as age-restricted,
// with a probe-verified session and the `signedPlayback` setting on.
// That setting is standing approval: foreground playback retries
// automatically (the explicit confirm remains a manual fallback). Its
// audio formats are ciphered and need the TV player JS solver
// (decipher.cpp).
//
// Access-control boundary: the anonymous profile is the default. There
// is no anonymous client hopping, no sequence of signed clients, and no
// use of any client to evade an `AGE_VERIFICATION_REQUIRED` verdict for
// an unverified account. A signed refusal is final; the signed profile
// must never be used for downloads, prefetch, preparation or the track
// cache.

#include <QByteArray>
#include <QDate>
#include <QJsonObject>
#include <QRegularExpression>
#include <QString>
#include <QUrl>

namespace vb::ytmusic::innertube {

struct ClientProfile {
    QString clientName; // context.client.clientName
    QByteArray clientId; // X-YouTube-Client-Name (numeric InnerTube client id)
    QString clientVersion; // context.client.clientVersion and X-YouTube-Client-Version
    QString userAgent; // HTTP User-Agent; the playback one is also sent with media requests
    QString origin; // Origin header; also identifies the API host family
    // Device fields: only clients whose real apps send them set these.
    QString deviceMake;
    QString deviceModel;
    QString osName;
    QString osVersion;
    // Carried by clients whose player endpoint accepts a signed-in
    // session (the explicit caller decides when to pass one).
    bool acceptsSignedSession = false;
    // Some clients send userAgent inside context.client even without
    // device fields (WEB_REMIX and VISIONOS do not).
    bool includeUserAgentInContext = false;
};

// ---------------------------------------------------------------------------
// Metadata identity: WEB_REMIX (music.youtube.com web app)
// ---------------------------------------------------------------------------
//
// clientVersion is synthesized as "1.<today>.01.00", the same convention
// ytmusicapi uses. The server accepts any recent date-shaped version.
// Kopuz instead scrapes the live version from the music.youtube.com page.
// If browse/search start answering HTTP 400 (`provider-request-rejected`)
// or returning empty shelves, a stale or refused version is the first
// suspect: switch to the scraped value (MAINTENANCE.md).
// No API key is sent (live-verified unnecessary 2026-12-14). Do not add
// the web client's public key unless YouTube starts demanding one;
// embedding Google's key is a deliberate decision, not a quick fix.
inline ClientProfile metadataProfile()
{
    ClientProfile p;
    p.clientName = QStringLiteral("WEB_REMIX");
    p.clientId = "67";
    p.clientVersion = QStringLiteral("1.") + QDate::currentDate().toString(QStringLiteral("yyyyMMdd"))
        + QStringLiteral(".01.00");
    p.userAgent = QStringLiteral("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36");
    p.origin = QStringLiteral("https://music.youtube.com");
    p.acceptsSignedSession = true;
    return p;
}

// ---------------------------------------------------------------------------
// Playback identity: VISIONOS (Apple Vision Pro YouTube app)
// ---------------------------------------------------------------------------
//
// The tuple is copied verbatim from yt-dlp 2026.12.12 (commit 43f6de4,
// yt_dlp/extractor/youtube/_base.py, client 'visionos'; yt-dlp is public
// domain). Every field matters: YouTube validates the tuple, and an
// invented version answered HTTP 404 in an earlier build (research).
//
// Known limits of this client: "made for kids" videos are not served to
// it. yt-dlp issue #18226 reports HTTP 403 over IPv6. Kopuz reports
// random 403s on deep ranges for some URLs.
//
// When YouTube retires it (ANDROID_VR, its predecessor, died 2026-08-17),
// symptoms are `player` HTTP 4xx (`provider-request-rejected`), or
// `content-unavailable` / `provider-verification-required` on every
// track. Replace this tuple with a client from yt-dlp's current catalogue
// that it marks as needing neither the JS player nor a GVS PO token, then
// run `make live-acceptance` (MAINTENANCE.md).
// VB_YT_MUSIC_PLAYER_CLIENT_VERSION overrides only the version, as an
// operational hotfix that needs no rebuild.
inline ClientProfile playbackProfile()
{
    ClientProfile p;
    p.clientName = QStringLiteral("VISIONOS");
    p.clientId = "101";
    p.clientVersion = qEnvironmentVariable("VB_YT_MUSIC_PLAYER_CLIENT_VERSION", QStringLiteral("1.02"));
    p.userAgent = QStringLiteral("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 "
                                 "(KHTML, like Gecko) Version/26.0 Safari/605.1.15");
    p.origin = QStringLiteral("https://www.youtube.com");
    p.deviceMake = QStringLiteral("Apple");
    p.deviceModel = QStringLiteral("RealityDevice17,1");
    p.osName = QStringLiteral("visionOS");
    p.osVersion = QStringLiteral("26.5.23O471");
    return p;
}

// ---------------------------------------------------------------------------
// Signed playback identity: TVHTML5 (tv_downgraded)
// ---------------------------------------------------------------------------
//
// Used only for signed playback of an age-restricted track with a
// probe-verified session and signed playback enabled. Tuple copied from
// yt-dlp 2026.12.12 (yt_dlp/
// extractor/youtube/_base.py, client 'tv_downgraded'; yt-dlp is public
// domain) and live-verified on 2026-12-25. This client needs no GVS
// attestation token; its audio formats are ciphered and need the TV
// "tv_tcl" player variant (8-digit signature timestamp, "001" suffix).
inline ClientProfile signedPlaybackProfile()
{
    ClientProfile p;
    p.clientName = QStringLiteral("TVHTML5");
    p.clientId = "7";
    p.clientVersion = QStringLiteral("5.20260707");
    p.userAgent = QStringLiteral("Mozilla/5.0 (ChromiumStylePlatform) Cobalt/Version");
    p.origin = QStringLiteral("https://www.youtube.com");
    p.acceptsSignedSession = true;
    p.includeUserAgentInContext = true;
    return p;
}

// context.client for a profile. hl/gl are fixed to en/US: renderer text
// rules in innertube.cpp (type labels, "plays", "songs") are written
// against English, so localizing these needs parser work first.
// visitorData ties the request to the anonymous visitor session (see
// validVisitor); `user` is an empty object, as in signed-out web requests.
inline QJsonObject clientContext(const ClientProfile &p, const QString &visitorData)
{
    QJsonObject client{{QStringLiteral("clientName"), p.clientName},
                       {QStringLiteral("clientVersion"), p.clientVersion},
                       {QStringLiteral("hl"), QStringLiteral("en")},
                       {QStringLiteral("gl"), QStringLiteral("US")}};
    if (!p.userAgent.isEmpty() && (!p.deviceMake.isEmpty() || p.includeUserAgentInContext))
        client.insert(QStringLiteral("userAgent"), p.userAgent);
    if (!p.deviceMake.isEmpty()) {
        client.insert(QStringLiteral("deviceMake"), p.deviceMake);
        client.insert(QStringLiteral("deviceModel"), p.deviceModel);
        client.insert(QStringLiteral("osName"), p.osName);
        client.insert(QStringLiteral("osVersion"), p.osVersion);
    }
    if (!visitorData.isEmpty())
        client.insert(QStringLiteral("visitorData"), visitorData);
    return {{QStringLiteral("client"), client}, {QStringLiteral("user"), QJsonObject()}};
}

// ---------------------------------------------------------------------------
// Visitor session
// ---------------------------------------------------------------------------
//
// visitorData is YouTube's anonymous visitor id: a URL-safe base64 blob
// (live values are 90 characters of [A-Za-z0-9_%]). It is needed twice:
// - anonymous continuation tokens only work for the visitor they were
// issued to (live-verified);
// - an anonymous VISIONOS `player` request without a visitor returns
// no streamingData (live-verified 2026-12-14).
// It is a device-like identifier. It stays in memory and never reaches
// logs, diagnostics, IPC or disk. The strict charset check also keeps
// a malformed value out of the X-Goog-Visitor-Id header.
inline bool validVisitor(const QString &visitor)
{
    static const QRegularExpression pattern(QStringLiteral("^[A-Za-z0-9_%=-]{1,512}$"));
    return pattern.match(visitor).hasMatch();
}

// ---------------------------------------------------------------------------
// Hosts and opaque request values
// ---------------------------------------------------------------------------

// API bases. VB_YT_MUSIC_INNERTUBE_BASE (both) and VB_YT_MUSIC_PLAYER_BASE
// (player only) exist for controlled loopback fixtures in tests. A
// loopback player base also admits loopback media URLs (MediaUrlPolicy).
inline QString metadataBase()
{
    static const QString base = qEnvironmentVariable(
        "VB_YT_MUSIC_INNERTUBE_BASE", QStringLiteral("https://music.youtube.com/youtubei/v1/"));
    return base;
}

inline QString playerBase()
{
    static const QString base = [] {
        const QString explicitBase = qEnvironmentVariable("VB_YT_MUSIC_PLAYER_BASE");
        if (!explicitBase.isEmpty())
            return explicitBase;
        const QString metadata = qEnvironmentVariable("VB_YT_MUSIC_INNERTUBE_BASE");
        return metadata.isEmpty() ? QStringLiteral("https://www.youtube.com/youtubei/v1/") : metadata;
    }();
    return base;
}

inline bool isLoopbackBase(const QString &base)
{
    const QString host = QUrl(base).host();
    return host == QLatin1String("127.0.0.1") || host == QLatin1String("localhost");
}

// TV web app base used to locate the signed client's player script.
// VB_YT_MUSIC_TV_BASE exists for controlled loopback fixtures.
inline QString tvConfigBase()
{
    static const QString base = qEnvironmentVariable(
        "VB_YT_MUSIC_TV_BASE", QStringLiteral("https://www.youtube.com"));
    return base;
}

// Home feed browse id. Mood chips ("Relax", "Energize", "Podcasts",...)
// are this same id with the chip's opaque browse params
// (chipCloudChipRenderer, live-verified 2026-12-14).
inline constexpr const char *kHomeBrowseId = "FEmusic_home";

// Radio / mix / shuffle `next` params (the web client's own values,
// live-verified 2026-12-14 on home tile menus): "Start mix" sends
// wAEB with RDAMVM<videoId> (songs) or RDAMPL<playlistId> (albums,
// playlists, podcasts) or the artist's RDEM mix; "Shuffle play" sends
// the plain playlist id with the shuffle params.
inline constexpr const char *kRadioParams = "wAEB";
inline constexpr const char *kShuffleParams = "wAEB8gECKAE%3D";

// "Episodes for later": the signed-in user's saved-episodes playlist
// (episode header toggle: playlistEditEndpoint {playlistId:"SE",
// params:"cGQ%3D"}, live-observed 2026-12-14).
inline constexpr const char *kSavedEpisodesPlaylist = "SE";
inline constexpr const char *kSavedEpisodesEditParams = "cGQ%3D";

// `search` params selecting the "Songs" filter: one typed, paginated
// result shelf. This is an opaque protobuf blob copied from the web
// client (the same value ytmusicapi uses). If songs search suddenly
// returns mixed or empty results while unfiltered search works,
// YouTube changed the filter encoding: capture the current value from
// the web client's search request and replace it here.
inline constexpr const char *kSongsSearchParams = "EgWKAQIIAWoMEAMQBBAJEAoQDhAV";

// Filtered-search params for the other frozen targets (videos,
// artists, albums, playlists), composed exactly as sigma67/
// ytmusicapi master `parsers/search.py::get_search_params` /
// `_get_param2` (fetched 2026-12-14, default spelled variant, no
// scope): "EgWKAQ" + per-filter tag + "AWoMEA4QChADEAQQCRAF".
// Playlists has its own spelled constant there (the generic
// composition is bypassed for it). Cross-check: ytmusicapi's songs
// composition would be "EgWKAQIIAWoMEA4QChADEAQQCRAF", which differs
// from kSongsSearchParams above in the trailing segment; ours is
// live-verified, so the songs value stays as-is. Podcasts ("JQ") and
// episodes ("JI") use the same composition and were live-verified
// 2026-12-14 (single "Podcasts" / "Episodes" result shelves of MPSP
// shows and PODCAST_EPISODE rows). Profiles stay unsupported.
inline constexpr const char *kVideosSearchParams = "EgWKAQIQAWoMEA4QChADEAQQCRAF";
inline constexpr const char *kAlbumsSearchParams = "EgWKAQIYAWoMEA4QChADEAQQCRAF";
inline constexpr const char *kArtistsSearchParams = "EgWKAQIgAWoMEA4QChADEAQQCRAF";
inline constexpr const char *kPodcastsSearchParams = "EgWKAQJQAWoMEA4QChADEAQQCRAF";
inline constexpr const char *kEpisodesSearchParams = "EgWKAQJIAWoMEA4QChADEAQQCRAF";
inline constexpr const char *kPlaylistsSearchParams = "Eg-KAQwIABAAGAAgACgBMABqChAEEAMQCRAFEAo%3D";

// Filter params for a typed search. "all" sends no params (callers
// omit the field); songs and every unrecognized value fall back to
// the live-verified songs constant.
inline QString searchParamsForType(const QString &searchType)
{
    if (searchType == QLatin1String("videos"))
        return QString::fromLatin1(kVideosSearchParams);
    if (searchType == QLatin1String("albums"))
        return QString::fromLatin1(kAlbumsSearchParams);
    if (searchType == QLatin1String("artists"))
        return QString::fromLatin1(kArtistsSearchParams);
    if (searchType == QLatin1String("playlists"))
        return QString::fromLatin1(kPlaylistsSearchParams);
    if (searchType == QLatin1String("podcasts"))
        return QString::fromLatin1(kPodcastsSearchParams);
    if (searchType == QLatin1String("episodes"))
        return QString::fromLatin1(kEpisodesSearchParams);
    return QString::fromLatin1(kSongsSearchParams);
}

} // namespace vb::ytmusic::innertube
