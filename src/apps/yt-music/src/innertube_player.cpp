#include "innertube_player.h"

#include <QJsonArray>
#include <QRegularExpression>
#include <QUrl>
#include <QUrlQuery>

#include <cmath>

namespace vb::ytmusic::innertube {
namespace {

constexpr int kMaxReason = 200;
constexpr double kMaxPrerollSec = 600; // larger values are treated as malformed
constexpr int kMaxUrlLength = 8192;

ProviderError trackError(const char *code, QString message, bool retryable = false)
{
    return ProviderError::make(QString::fromLatin1(code), std::move(message),
                               QStringLiteral("track"), retryable);
}

QString reasonText(const QJsonObject &status)
{
    QString reason = status.value(QStringLiteral("reason")).toString();
    if (reason.isEmpty()) {
        const QJsonObject screen = status.value(QStringLiteral("errorScreen")).toObject()
                                       .value(QStringLiteral("playerErrorMessageRenderer")).toObject();
        const QJsonObject text = screen.value(QStringLiteral("reason")).toObject();
        reason = text.value(QStringLiteral("simpleText")).toString();
        for (const QJsonValue &run : text.value(QStringLiteral("runs")).toArray())
            reason += run.toObject().value(QStringLiteral("text")).toString();
    }
    reason = reason.simplified().left(kMaxReason);
    // Never relay anything URL-like from a provider message.
    static const QRegularExpression url(QStringLiteral("https?://\\S+"));
    reason.replace(url, QStringLiteral("…"));
    return reason;
}


QString codecOf(const QString &mimeType)
{
    const int at = mimeType.indexOf(QLatin1String("codecs=\""));
    if (at < 0)
        return {};
    const int start = at + 8;
    const int end = mimeType.indexOf(QLatin1Char('"'), start);
    return end > start ? mimeType.mid(start, end - start).trimmed() : QString();
}

// Multi-language audio identity of one format, mirroring yt-dlp's
// rule: language code is audioTrack.id before the first '.', a
// displayName containing "original" marks the original-language
// track, audioIsDefault marks the default track, and descriptive
// (audio-description) tracks rank last. Untagged formats (single
// soundtrack responses) all share one preference, leaving the
// codec/bitrate policy below to decide as before.
void audioTrackOf(const QJsonObject &f, QString &language, int &preference)
{
    language.clear();
    preference = -1;
    const QJsonObject track = f.value(QStringLiteral("audioTrack")).toObject();
    if (track.isEmpty())
        return;
    QString code = track.value(QStringLiteral("id")).toString().section(QLatin1Char('.'), 0, 0);
    if (code.size() <= 16 && code.contains(QRegularExpression(QStringLiteral("^[A-Za-z0-9-]+$"))))
        language = code;
    const QString display = track.value(QStringLiteral("displayName")).toString().toLower();
    if (display.contains(QLatin1String("descriptive")))
        preference = -10;
    else if (display.contains(QLatin1String("original")))
        preference = 10;
    else if (track.value(QStringLiteral("audioIsDefault")).toBool())
        preference = 5;
}

int codecRank(const AudioFormat &f)
{
    if (f.codec == QLatin1String("opus") && f.mimeType == QLatin1String("audio/webm"))
        return 3;
    if (f.codec == QLatin1String("mp4a.40.2") && f.mimeType == QLatin1String("audio/mp4"))
        return 2;
    if (f.codec.startsWith(QLatin1String("mp4a.")) || f.codec == QLatin1String("vorbis"))
        return 1;
    return 0; // not chosen by the automatic policy
}

double seconds(const QJsonValue &value, double scale = 1)
{
    bool ok = false;
    const double v = (value.isString() ? value.toString().toDouble(&ok) : value.toDouble()) / scale;
    return (value.isDouble() || ok) && std::isfinite(v) && v > 0 ? v : 0;
}

// One before-content ad renderer -> seconds the server withholds media.
double prerollSeconds(const QJsonObject &renderer)
{
    const QJsonObject ad = renderer.value(QStringLiteral("instreamVideoAdRenderer")).toObject();
    if (ad.isEmpty())
        return 0;
    const double skip = seconds(ad.value(QStringLiteral("skipOffsetMilliseconds")), 1000);
    if (skip > 0)
        return skip;
    const QUrlQuery vars(ad.value(QStringLiteral("playerVars")).toString());
    return seconds(QJsonValue(vars.queryItemValue(QStringLiteral("length_seconds"))));
}

// Mirrors the server-enforced pre-playback window yt-dlp honors
// (_get_available_at_timestamp): before-content ads delay media access
// by their skip offset, or their full length when not skippable.
double prerollWindow(const QJsonObject &response)
{
    double total = 0;
    for (const QJsonValue &v : response.value(QStringLiteral("adPlacements")).toArray()) {
        const QJsonObject placement = v.toObject().value(QStringLiteral("adPlacementRenderer")).toObject();
        if (placement.value(QStringLiteral("config")).toObject()
                .value(QStringLiteral("adPlacementConfig")).toObject()
                .value(QStringLiteral("kind")).toString() == QLatin1String("AD_PLACEMENT_KIND_START"))
            total += prerollSeconds(placement.value(QStringLiteral("renderer")).toObject());
    }
    for (const QJsonValue &v : response.value(QStringLiteral("adSlots")).toArray()) {
        const QJsonObject slot = v.toObject().value(QStringLiteral("adSlotRenderer")).toObject();
        if (slot.value(QStringLiteral("adSlotMetadata")).toObject()
                .value(QStringLiteral("triggerEvent")).toString()
            != QLatin1String("SLOT_TRIGGER_EVENT_BEFORE_CONTENT"))
            continue;
        const QJsonObject layout = slot.value(QStringLiteral("fulfillmentContent")).toObject()
                                       .value(QStringLiteral("fulfilledLayout")).toObject()
                                       .value(QStringLiteral("playerBytesAdLayoutRenderer")).toObject();
        const QJsonObject content = layout.value(QStringLiteral("renderingContent")).toObject();
        total += prerollSeconds(content);
        for (const QJsonValue &seq : content.value(QStringLiteral("playerBytesSequentialLayoutRenderer"))
                                         .toObject().value(QStringLiteral("sequentialLayouts")).toArray())
            total += prerollSeconds(seq.toObject().value(QStringLiteral("playerBytesAdLayoutRenderer"))
                                        .toObject().value(QStringLiteral("renderingContent")).toObject());
    }
    return total;
}

} // namespace

// playabilityStatus -> typed, track-scoped verdict. Classification uses
// the status enum first; reason text only refines LOGIN_REQUIRED and
// UNPLAYABLE where YouTube states the cause itself.
bool hasLegacyAgeGateReason(const QJsonValue &legacy)
{
    if (legacy.isUndefined() || legacy.isNull())
        return false;
    switch (legacy.type()) {
    case QJsonValue::Bool:
        return legacy.toBool();
    case QJsonValue::Double:
        return legacy.toDouble() != 0;
    case QJsonValue::String:
        return !legacy.toString().isEmpty();
    case QJsonValue::Object:
        return !legacy.toObject().isEmpty();
    case QJsonValue::Array:
        return !legacy.toArray().isEmpty();
    default:
        return false;
    }
}

ProviderError playabilityError(const QJsonObject &status)
{
    const QString code = status.value(QStringLiteral("status")).toString();
    const QString reason = reasonText(status);
    const auto with = [&](const char *fallback) {
        return reason.isEmpty() ? QString::fromLatin1(fallback) : reason;
    };
    if (code == QLatin1String("AGE_CHECK_REQUIRED")
        || code == QLatin1String("AGE_VERIFICATION_REQUIRED"))
        return trackError("age-restricted", with("This track is age-restricted and requires sign-in."));
    if (code == QLatin1String("LOGIN_REQUIRED")) {
        if (reason.contains(QLatin1String("bot"), Qt::CaseInsensitive))
            return ProviderError::make(QStringLiteral("provider-verification-required"),
                                       with("YouTube requires a verification this client does not perform."),
                                       QStringLiteral("provider"), false);
        const QJsonValue legacy = status.value(QStringLiteral("desktopLegacyAgeGateReason"));
        const bool legacyPresent = hasLegacyAgeGateReason(legacy);
        if (legacyPresent
            || reason.contains(QLatin1String("age"), Qt::CaseInsensitive)
            || reason.contains(QLatin1String("inappropriate"), Qt::CaseInsensitive))
            return trackError("age-restricted", with("This track is age-restricted and requires sign-in."));
        return trackError("authentication-required", with("This track requires signing in."));
    }
    if (code == QLatin1String("CONTENT_CHECK_REQUIRED"))
        return trackError("content-confirmation-required",
                          with("This track needs a content confirmation before playback."));
    if (code == QLatin1String("UNPLAYABLE") && reason.contains(QLatin1String("country"), Qt::CaseInsensitive))
        return trackError("region-restricted", reason);
    if (code == QLatin1String("LIVE_STREAM_OFFLINE"))
        return trackError("unsupported-media-representation", with("Live streams are not supported."));
    return trackError("content-unavailable", with("This track is not available."));
}

bool validVideoId(const QString &id)
{
    static const QRegularExpression pattern(QStringLiteral("^[A-Za-z0-9_-]{11}$"));
    return pattern.match(id).hasMatch();
}

bool MediaUrlPolicy::accepts(const QString &url) const
{
    if (url.isEmpty() || url.size() > kMaxUrlLength)
        return false;
    const QUrl parsed(url, QUrl::StrictMode);
    if (!parsed.isValid() || !parsed.userInfo().isEmpty())
        return false;
    const QString host = parsed.host().toLower();
    if (parsed.scheme() == QLatin1String("https") && host.endsWith(QLatin1String(".googlevideo.com")))
        return true;
    return allowLoopbackFixture && parsed.scheme() == QLatin1String("http")
        && (host == QLatin1String("127.0.0.1") || host == QLatin1String("localhost"));
}

QJsonObject playerRequestBody(const ClientProfile &profile, const QString &videoId,
                              const QString &visitorData, bool contentConfirmed)
{
    // Deliberately absent unless the user explicitly confirmed this one
    // track: the content confirmation flags. Also absent:
    // signatureTimestamp (no player JS) and the attestation fields (no
    // attestation is ever produced).
    QJsonObject body{{QStringLiteral("context"), clientContext(profile, visitorData)},
                     {QStringLiteral("videoId"), videoId},
                     {QStringLiteral("playbackContext"),
                      QJsonObject{{QStringLiteral("contentPlaybackContext"),
                                   QJsonObject{{QStringLiteral("html5Preference"),
                                                QStringLiteral("HTML5_PREF_WANTS")}}}}}};
    if (contentConfirmed) {
        body.insert(QStringLiteral("contentCheckOk"), true);
        body.insert(QStringLiteral("racyCheckOk"), true);
    }
    return body;
}

QJsonObject playerRequestBodySigned(const ClientProfile &profile, const QString &videoId,
                                    const QString &visitorData, int signatureTimestamp)
{
    QJsonObject body = playerRequestBody(profile, videoId, visitorData, true);
    QJsonObject context = body.value(QStringLiteral("playbackContext")).toObject();
    QJsonObject playback = context.value(QStringLiteral("contentPlaybackContext")).toObject();
    playback.insert(QStringLiteral("signatureTimestamp"), signatureTimestamp);
    context.insert(QStringLiteral("contentPlaybackContext"), playback);
    body.insert(QStringLiteral("playbackContext"), context);
    return body;
}

namespace {

PlayerResult parsePlayerInternal(const QJsonObject &response, const MediaUrlPolicy &policy,
                                 QualityPolicy quality, bool allowProtected)
{
    PlayerResult result;
    const QJsonObject status = response.value(QStringLiteral("playabilityStatus")).toObject();
    result.playability = status.value(QStringLiteral("status")).toString().left(64);
    if (status.isEmpty()) {
        result.error = ProviderError::make(QStringLiteral("provider-response-incompatible"),
                                           QStringLiteral("YouTube returned a player response this version cannot read."),
                                           QStringLiteral("request"), false);
        return result;
    }
    if (result.playability != QLatin1String("OK")) {
        result.error = playabilityError(status);
        return result;
    }

    const QJsonObject streaming = response.value(QStringLiteral("streamingData")).toObject();
    result.expiresInSec = int(qBound(0.0, seconds(streaming.value(QStringLiteral("expiresInSeconds"))), 86400.0));
    const double preroll = prerollWindow(response);
    if (preroll > kMaxPrerollSec) {
        result.error = ProviderError::make(QStringLiteral("provider-response-incompatible"),
                                           QStringLiteral("YouTube returned an implausible pre-playback window."),
                                           QStringLiteral("request"), false);
        return result;
    }
    result.availableAfterSec = preroll;
    const double fallbackDuration = seconds(response.value(QStringLiteral("videoDetails")).toObject()
                                                .value(QStringLiteral("lengthSeconds")));

    int bestRank = 0;
    for (const QJsonValue &value : streaming.value(QStringLiteral("adaptiveFormats")).toArray()) {
        const QJsonObject f = value.toObject();
        const QString mime = f.value(QStringLiteral("mimeType")).toString();
        if (!mime.startsWith(QLatin1String("audio/")))
            continue;
        AudioFormat format;
        format.itag = f.value(QStringLiteral("itag")).toInt();
        format.mimeType = mime.section(QLatin1Char(';'), 0, 0).trimmed();
        format.codec = codecOf(mime);
        format.bitrate = f.value(QStringLiteral("bitrate")).toInt();
        format.sampleRate = f.value(QStringLiteral("audioSampleRate")).toString().toInt();
        format.channels = f.value(QStringLiteral("audioChannels")).toInt();
        format.contentLength = f.value(QStringLiteral("contentLength")).toString().toLongLong();
        format.durationSec = seconds(f.value(QStringLiteral("approxDurationMs")), 1000);
        if (format.durationSec <= 0)
            format.durationSec = fallbackDuration;
        const QString plainUrl = f.value(QStringLiteral("url")).toString();
        format.url = plainUrl;
        audioTrackOf(f, format.language, format.languagePreference);

        const QString signatureCipher = f.value(QStringLiteral("signatureCipher")).toString();
        const QString cipher = !signatureCipher.isEmpty()
            ? signatureCipher : f.value(QStringLiteral("cipher")).toString();
        const bool ciphered = !cipher.isEmpty();
        const bool drm = !f.value(QStringLiteral("drmFamilies")).toArray().isEmpty();
        if (ciphered && allowProtected) {
            const QUrlQuery parts(cipher);
            const QString url = parts.queryItemValue(QStringLiteral("url"), QUrl::FullyDecoded);
            const QString s = parts.queryItemValue(QStringLiteral("s"), QUrl::FullyDecoded);
            QString sp = parts.queryItemValue(QStringLiteral("sp"), QUrl::FullyDecoded);
            if (sp.isEmpty())
                sp = QStringLiteral("sig");
            if (url.isEmpty() || s.isEmpty()) {
                ++result.rejectedFormats;
                continue;
            }
            format.url = url;
            format.ciphered = true;
            format.cipherSignature = s;
            format.cipherParam = sp;
            format.nChallenge = QUrlQuery(QUrl(url).query())
                                    .queryItemValue(QStringLiteral("n"), QUrl::FullyDecoded);
        } else if (!ciphered) {
            const QUrlQuery query(QUrl(plainUrl).query());
            if (query.hasQueryItem(QStringLiteral("n")))
                format.nChallenge = query.queryItemValue(QStringLiteral("n"), QUrl::FullyDecoded);
        }
        if (allowProtected) {
            if ((ciphered && !format.ciphered) || drm || !policy.accepts(format.url)) {
                ++result.rejectedFormats;
                continue;
            }
        } else {
            const QUrlQuery query(QUrl(plainUrl).query());
            const bool challenge = query.hasQueryItem(QStringLiteral("n"));
            if (ciphered || drm || challenge || !policy.accepts(plainUrl)) {
                ++result.rejectedFormats;
                continue;
            }
        }
        const int rank = codecRank(format);
        if (rank == 0)
            continue;
        bool better = false;
        if (!result.format) {
            better = true;
        } else if (format.languagePreference != result.format->languagePreference) {
            // Original-language (then default) tracks outrank every
            // dub regardless of codec or bitrate; descriptive tracks
            // lose to everything tagged or untagged.
            better = format.languagePreference > result.format->languagePreference;
        } else if (quality == QualityPolicy::BandwidthConscious) {
            const auto tier = [](const AudioFormat &f) {
                if (f.itag == 249) return 0;
                if (f.itag == 250) return 1;
                if (f.codec == QLatin1String("opus")) return 2;
                if (f.codec == QLatin1String("mp4a.40.2")) return 3;
                return 4;
            };
            const int tc = tier(format);
            const int tb = tier(*result.format);
            better = tc < tb
                || (tc == tb && (format.bitrate < result.format->bitrate
                                 || (format.bitrate == result.format->bitrate
                                     && format.itag < result.format->itag)));
        } else {
            better = rank > bestRank
                || (rank == bestRank && format.bitrate > result.format->bitrate);
        }
        if (better) {
            result.format = format;
            bestRank = rank;
        }
    }
    if (!result.format) {
        if (allowProtected) {
            result.error = trackError("provider-integration-unsupported",
                                      QStringLiteral("YouTube offered this track only in a protected "
                                                     "or player-code-dependent form, which this client cannot play."));
        } else {
            result.error = result.rejectedFormats > 0
                ? trackError("provider-integration-unsupported",
                             QStringLiteral("YouTube offered this track only in a protected or "
                                            "player-code-dependent form, which this client does not use."))
                : trackError("unsupported-media-representation",
                             QStringLiteral("YouTube offered no audio format this client can play."));
        }
    }
    return result;
}

} // namespace

PlayerResult parsePlayer(const QJsonObject &response, const MediaUrlPolicy &policy, QualityPolicy quality)
{
    return parsePlayerInternal(response, policy, quality, false);
}

PlayerResult parsePlayerSigned(const QJsonObject &response, const MediaUrlPolicy &policy, QualityPolicy quality)
{
    return parsePlayerInternal(response, policy, quality, true);
}

bool applyDecipheredUrl(AudioFormat &format, const QString &signature, const QString &n,
                        const MediaUrlPolicy &policy)
{
    static const QRegularExpression safePart(QStringLiteral("^[A-Za-z0-9_\\-=.+/]+$"));
    if (format.url.isEmpty() || format.url.size() > kMaxUrlLength)
        return false;
    QString url = format.url;
    if (!format.nChallenge.isEmpty()) {
        if (n.isEmpty() || n.size() > 512 || !safePart.match(n).hasMatch())
            return false;
        QUrl parsed(url);
        if (!parsed.isValid())
            return false;
        QUrlQuery query(parsed);
        query.removeAllQueryItems(QStringLiteral("n"));
        query.addQueryItem(QStringLiteral("n"), n);
        parsed.setQuery(query);
        url = parsed.toString(QUrl::FullyEncoded);
    }
    if (format.ciphered) {
        if (signature.isEmpty() || signature.size() > 512 || !safePart.match(signature).hasMatch())
            return false;
        const QString param = format.cipherParam.isEmpty() ? QStringLiteral("sig") : format.cipherParam;
        url += QLatin1Char('&') + param + QLatin1Char('=') + signature;
    }
    if (url.size() > kMaxUrlLength || !policy.accepts(url))
        return false;
    format.url = url;
    format.ciphered = false;
    format.cipherSignature.clear();
    format.cipherParam.clear();
    format.nChallenge.clear();
    return true;
}

} // namespace vb::ytmusic::innertube
