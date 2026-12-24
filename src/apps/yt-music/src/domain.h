#pragma once

// Domain models for vb-app-yt-music. Provider-specific shapes (InnerTube
// renderers, fixture JSON) stop at the provider adapter; everything past
// it speaks these types. See ARCHITECTURE.md.

#include <QDeadlineTimer>
#include <QJsonArray>
#include <QJsonObject>
#include <QString>

#include <cstdint>

namespace vb::ytmusic {

struct Track {
    QString id; // provider-scoped opaque id ("fixture0001", video id,...)
    QString title;
    QString artist;
    QString album;
    QString artistId;
    QString albumId;
    double durationSec = 0;
    QString artworkUrl;
    QString kind = QStringLiteral("track"); // track|album|artist|playlist|page
    // Opaque provider browse params for kind=page (and "see all" pages):
    // replayed verbatim with `id` to open the destination. Never parsed.
    QString params;
    bool explicitContent = false; // provider-supplied explicit badge only
    // Release type from the source surface ("single", "ep", "album",
    // "song", "video",...), empty when unknown. Persisted with the
    // queue entry so the UI can tell a standalone single/EP from a
    // full-album track (title-click destination).
    QString itemType;
    QString videoType; // provider classification: song, officialVideo, userVideo, episode, upload
    // Podcast episode identity (browse extras): the show's MPSP id
    // and display name, plus this episode's MPED id. Carried so the
    // player panel can route the show name to the podcast page.
    QString podcastId;
    QString podcast;
    QString episodeId;
    // Individual artist credits, in display order: [{name, id?}]. A
    // "feat." track has several; `artist`/`artistId` stay the display
    // string and the primary (first linked) artist. Empty when unknown.
    QJsonArray artists;
    // Release year and album track number when known (browse extras with the
    // same names): carried into download tags.
    int year = 0;
    int trackNumber = 0;
    // Disc of a multi-disc album (trackNumber is then within the disc).
    // YouTube never sends it; the album page derives it (albumDiscs).
    int discNumber = 0;

    QJsonObject toJson() const
    {
        QJsonObject o{{QStringLiteral("id"), id},
                      {QStringLiteral("title"), title},
                      {QStringLiteral("artist"), artist},
                      {QStringLiteral("album"), album},
                      {QStringLiteral("artistId"), artistId},
                      {QStringLiteral("albumId"), albumId},
                      {QStringLiteral("durationSec"), durationSec},
                      {QStringLiteral("artworkUrl"), artworkUrl},
                      {QStringLiteral("kind"), kind}};
        if (explicitContent)
            o.insert(QStringLiteral("explicit"), true);
        if (!itemType.isEmpty())
            o.insert(QStringLiteral("itemType"), itemType);
        if (!videoType.isEmpty())
            o.insert(QStringLiteral("videoType"), videoType);
        if (!podcastId.isEmpty())
            o.insert(QStringLiteral("podcastId"), podcastId);
        if (!podcast.isEmpty())
            o.insert(QStringLiteral("podcast"), podcast);
        if (!episodeId.isEmpty())
            o.insert(QStringLiteral("episodeId"), episodeId);
        if (!params.isEmpty())
            o.insert(QStringLiteral("params"), params);
        if (!artists.isEmpty())
            o.insert(QStringLiteral("artists"), artists);
        if (year > 0)
            o.insert(QStringLiteral("year"), year);
        if (trackNumber > 0)
            o.insert(QStringLiteral("trackNumber"), trackNumber);
        if (discNumber > 0)
            o.insert(QStringLiteral("discNumber"), discNumber);
        return o;
    }
    static Track fromJson(const QJsonObject &o)
    {
        Track t;
        t.id = o.value(QStringLiteral("id")).toString();
        t.title = o.value(QStringLiteral("title")).toString();
        t.artist = o.value(QStringLiteral("artist")).toString();
        t.album = o.value(QStringLiteral("album")).toString();
        t.artistId = o.value(QStringLiteral("artistId")).toString();
        t.albumId = o.value(QStringLiteral("albumId")).toString();
        t.durationSec = o.value(QStringLiteral("durationSec")).toDouble();
        t.artworkUrl = o.value(QStringLiteral("artworkUrl")).toString();
        t.kind = o.value(QStringLiteral("kind")).toString(QStringLiteral("track"));
        t.explicitContent = o.value(QStringLiteral("explicit")).toBool();
        t.itemType = o.value(QStringLiteral("itemType")).toString().left(32);
        t.videoType = o.value(QStringLiteral("videoType")).toString().left(32);
        const QString podcastId = o.value(QStringLiteral("podcastId")).toString();
        if (podcastId.startsWith(QStringLiteral("MPSP")) && podcastId.size() <= 64)
            t.podcastId = podcastId;
        t.podcast = o.value(QStringLiteral("podcast")).toString().trimmed().left(256);
        const QString episodeId = o.value(QStringLiteral("episodeId")).toString();
        if (episodeId.startsWith(QStringLiteral("MPED")) && episodeId.size() <= 64)
            t.episodeId = episodeId;
        t.params = o.value(QStringLiteral("params")).toString().left(1024);
        t.year = qBound(0, o.value(QStringLiteral("year")).toInt(), 9999);
        t.trackNumber = qBound(0, o.value(QStringLiteral("trackNumber")).toInt(), 9999);
        t.discNumber = qBound(0, o.value(QStringLiteral("discNumber")).toInt(), 99);
        for (const QJsonValue &v : o.value(QStringLiteral("artists")).toArray()) {
            const QJsonObject a = v.toObject();
            const QString name = a.value(QStringLiteral("name")).toString().trimmed().left(256);
            if (name.isEmpty() || t.artists.size() >= 16)
                continue;
            QJsonObject credit{{QStringLiteral("name"), name}};
            const QString id = a.value(QStringLiteral("id")).toString();
            if ((id.startsWith(QLatin1String("UC"))
                 || id.startsWith(QLatin1String("MPSP"))) && id.size() <= 64)
                credit.insert(QStringLiteral("id"), id);
            t.artists.append(credit);
        }
        return t;
    }
    bool isValid() const { return !id.isEmpty() && !title.isEmpty(); }
    bool canPlayOriginalInSongsOnly() const
    {
        return videoType == QLatin1String("song") || videoType == QLatin1String("upload")
            || videoType == QLatin1String("episode")
            || (videoType.isEmpty() && itemType == QLatin1String("episode"));
    }
};

struct QueueEntry {
    quint64 entryId = 0; // stable, distinct from track id; duplicates allowed
    Track track;
    QJsonObject toJson() const
    {
        QJsonObject o = track.toJson();
        o.insert(QStringLiteral("entryId"), double(entryId));
        return o;
    }
};

// A typed provider failure (see ARCHITECTURE.md "Provider errors").
// `code` is a stable machine identifier from the documented taxonomy,
// `message` is human-readable and never carries URLs, tokens or
// response bodies. `scope` says what the failure applies to:
// request - this read or resolution only (network, HTTP, parsing)
// track - this track identity (content unavailable)
// provider - every track of the active provider (capability absent)
// `retryable` is true only when repeating the same request later can
// succeed without any change of account, provider or content.
struct ProviderError {
    QString code;
    QString message;
    QString scope = QStringLiteral("request");
    bool retryable = false;

    bool isEmpty() const { return code.isEmpty(); }
    static ProviderError make(QString code, QString message, QString scope, bool retryable)
    {
        return {std::move(code), std::move(message), std::move(scope), retryable};
    }
};

// What the active provider can actually do, by access mode. Every
// field is a verified, implemented capability; anything unsupported or
// unauthorized is false. Provider-wide only: per-track restrictions
// are reported as track-scoped ProviderErrors, never folded in here.
struct ProviderCapabilities {
    QString providerMode;
    // Installed access mode: "anonymous", or "signed-in" when an
    // account session snapshot is installed (even while it is still
    // being verified). Whether that session is verified is
    // authenticatedAccount below, never the hash itself.
    QString account = QStringLiteral("anonymous");
    bool authenticatedAccount = false; // session present AND probe-verified
    bool signInAvailable = false;
    bool anonymousBrowse = false;
    bool anonymousSearch = false;
    bool anonymousPlayback = false;
    bool authenticatedBrowse = false;
    bool authenticatedPlayback = false;
    bool home = false;
    bool artist = false;
    bool album = false;
    bool playlist = false; // public playlists (publicCollections)
    bool privateLibrary = false;
    bool libraryModification = false;
    bool historySync = false;
    // Account writes: like, library save, playlist edits,
    // subscriptions, history removal. True only for a verified session.
    bool accountWrites = false;
    bool seeking = false;
    bool qualitySelection = false;
    bool backgroundPlayback = false;
    QString playbackReason; // set when playback is false

    // Verified signed-in state (drives the published "authenticated"
    // flag). Distinct from `account`: a session can be installed and
    // still unverified, in which case no private surface is granted.
    bool authenticated() const { return authenticatedAccount; }
    bool playback() const
    {
        // Playback stays on the anonymous path even when signed in
        // (the player profile takes no session), so either playback
        // capability makes playback available.
        return anonymousPlayback || authenticatedPlayback;
    }
    QJsonObject toJson() const
    {
        const bool browse = anonymousBrowse || authenticatedBrowse;
        const bool search = anonymousSearch || (authenticated() && authenticatedBrowse);
        QJsonObject o{{QStringLiteral("providerMode"), providerMode},
                      {QStringLiteral("account"), account},
                      {QStringLiteral("authenticated"), authenticated()},
                      {QStringLiteral("signInAvailable"), signInAvailable},
                      {QStringLiteral("anonymousBrowse"), anonymousBrowse},
                      {QStringLiteral("anonymousSearch"), anonymousSearch},
                      {QStringLiteral("anonymousPlayback"), anonymousPlayback},
                      {QStringLiteral("authenticatedBrowse"), authenticatedBrowse},
                      {QStringLiteral("authenticatedPlayback"), authenticatedPlayback},
                      {QStringLiteral("browse"), browse},
                      {QStringLiteral("search"), search},
                      {QStringLiteral("home"), home},
                      {QStringLiteral("artist"), artist},
                      {QStringLiteral("album"), album},
                      {QStringLiteral("playlist"), playlist},
                      {QStringLiteral("publicCollections"), album || playlist},
                      {QStringLiteral("library"), privateLibrary},
                      {QStringLiteral("privateLibrary"), privateLibrary},
                      {QStringLiteral("libraryModification"), libraryModification},
                      {QStringLiteral("historySync"), historySync},
                      {QStringLiteral("accountWrites"), accountWrites},
                      {QStringLiteral("playback"), playback()},
                      {QStringLiteral("seeking"), playback() && seeking},
                      {QStringLiteral("qualitySelection"), playback() && qualitySelection},
                      {QStringLiteral("backgroundPlayback"), playback() && backgroundPlayback}};
        if (!playback())
            o.insert(QStringLiteral("playbackReason"), playbackReason);
        return o;
    }
};

// An authorized media source. Never persisted, never sent over IPC:
// it may carry expiring URLs and headers.
struct SourceDesc {
    QString url; // http(s):// or file:// (trusted local fixture path only)
    QStringList headers; // "Name: value" lines, authorized use only
    bool trustedLocal = false; // allow file:// (fixture/test seam)
    bool seekable = true;
    double durationSec = 0;
    quint64 generation = 0; // playback generation this source belongs to
    // Recovery entry point: open at this media position (0 = start).
    // Set only by the coordinator's bounded recovery path.
    double startPositionSec = 0;
    // Provider-declared lifetime of `url` (monotonic). Forever for local
    // and fixture sources. The coordinator refuses to open an expired
    // descriptor; nothing ever persists one.
    QDeadlineTimer expires{QDeadlineTimer::Forever};
    // Representation facts for diagnostics (never the URL).
    QString codec;
    int bitrate = 0;
    int sampleRate = 0;
};

// Bounded PCM policy (see ARCHITECTURE.md "PCM buffering").
inline constexpr int kOutSampleRate = 48000;
inline constexpr int kOutChannels = 2;
// Stall tolerance lives in the *compressed* read-ahead (readahead.h), not
// here: 5.5 min of Opus/AAC is 5 to 11 MiB, while 5.5 min of decoded
// stereo f32 is 121 MiB per slot. The PCM ring only absorbs decoder
// scheduling jitter: 2 s (750 KiB) per slot, producer pauses at 1.5 s.
inline constexpr qsizetype kPcmCapacityFrames = 48000 * 2;
inline constexpr qsizetype kPcmStartFrames = 4800; // ~100 ms before first output
inline constexpr qsizetype kPcmHighFrames = 48000 * 3 / 2;
// Network read-ahead per decoder slot, sized by duration at the stream's
// declared bitrate and clamped to a byte range (unknown bitrate: 256 kbps,
// the highest YouTube Music audio format).
inline constexpr int kReadAheadSec = 330;
inline constexpr int kReadAheadFallbackBitrate = 256000;
inline constexpr qsizetype kReadAheadMinBytes = 1024 * 1024;
inline constexpr qsizetype kReadAheadMaxBytes = 12 * 1024 * 1024;
inline constexpr qsizetype readAheadBudget(int bitrate)
{
    const qint64 bps = bitrate > 0 ? bitrate : kReadAheadFallbackBitrate;
    const qint64 bytes = bps / 8 * kReadAheadSec;
    return bytes < kReadAheadMinBytes ? kReadAheadMinBytes
        : bytes > kReadAheadMaxBytes ? kReadAheadMaxBytes : qsizetype(bytes);
}

// Resource budgets (enforced at the points named in ARCHITECTURE.md).
inline constexpr int kMaxHttpActive = 6;
inline constexpr int kMaxHttpQueued = 64;
inline constexpr qsizetype kMaxHttpResponseBytes = 4 * 1024 * 1024;
// Queued+inflight request-body bytes across the HTTP scheduler (sum of
// Op::body sizes; deduped subscribers add nothing). Beyond this a new
// submit is rejected immediately with "queue-full".
inline constexpr qsizetype kMaxHttpQueuedBytes = 4 * 1024 * 1024;
inline constexpr int kMaxHttpOpSubscribers = 32;
inline constexpr qsizetype kMaxArtworkBytes = 2 * 1024 * 1024;
inline constexpr qsizetype kMaxArtworkDiskBytes = 256 * 1024 * 1024; // owner decision 2026-12-14
// Historic name: enforced as the global backstop across all clients.
inline constexpr int kMaxPendingIpcPerClient = 128;
// Per-client async IPC pending (browse/artwork) cap, enforced before a
// new Pending is inserted; over this the reply is an immediate "busy".
inline constexpr int kMaxPendingIpcPerClientLimit = 64;
inline constexpr qsizetype kMaxIpcOutBytesPerClient = 4 * 1024 * 1024;
inline constexpr int kMaxDecodedPrecedingSeekPackets = 200000;

inline QJsonArray tracksToJson(const QList<Track> &tracks)
{
    QJsonArray a;
    for (const Track &t : tracks)
        a.append(t.toJson());
    return a;
}

} // namespace vb::ytmusic
