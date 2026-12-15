#pragma once

// Pure InnerTube `player` handling: request body construction and
// response interpretation (playability, delivery boundary, pre-roll
// window, expiry, format policy). No network and no state, so every rule
// is unit-tested against fixtures/player-*.json.
//
// Delivery boundary (PROVIDER-RESEARCH.md §10). A format is usable only
// when the server hands out a plain media URL this client may fetch as
// is. These are rejected, never worked around:
//   - signatureCipher / cipher (needs YouTube's player JavaScript),
//   - an `n` query parameter (a player-JS throughput challenge),
//   - DRM (drmFamilies), and SABR / HLS / DASH-manifest-only delivery.
// The response's `attestation` (BotGuard) challenge is ignored: no
// attestation or PO token is ever produced.

#include "domain.h"
#include "innertube_client.h"

#include <QJsonObject>
#include <QList>
#include <QString>

#include <optional>

namespace vb::ytmusic::innertube {

// YouTube video ids are 11 characters of [A-Za-z0-9_-].
bool validVideoId(const QString &id);

QJsonObject playerRequestBody(const ClientProfile &profile, const QString &videoId,
                              const QString &visitorData, bool contentConfirmed = false);

// Which media URLs a resolution may return. Production accepts only
// https on *.googlevideo.com; the controlled-fixture policy additionally
// accepts http://127.0.0.1 (selected only when the player endpoint itself
// is a loopback fixture).
struct MediaUrlPolicy {
    bool allowLoopbackFixture = false;
    bool accepts(const QString &url) const;
};

// Automatic: native-rate Opus first (48 kHz matches the output graph, so
// no resampling), then AAC-LC, then any other decodable audio; highest
// bitrate within the codec class. BandwidthConscious: prefer
// the lowest-bitrate Opus representations (itag 249, then 250, then
// the lowest Opus offered), falling back to AAC; selection only ever
// runs over formats inside the delivery boundary in parsePlayer.
// Language outranks both policies: on multi-language-audio videos
// every itag exists once per dubbed language (the dubs often carry
// higher bitrates than the original), so the original-language
// track wins first (audioTrack displayName "original", else the
// default track; descriptive audio tracks are deprioritized last).
enum class QualityPolicy { Automatic, BandwidthConscious };

struct AudioFormat {
    int itag = 0;
    QString mimeType; // audio/webm, audio/mp4
    QString codec; // opus, mp4a.40.2, ...
    int bitrate = 0;
    int sampleRate = 0;
    int channels = 0;
    qint64 contentLength = 0;
    double durationSec = 0;
    QString url; // plain signed URL: internal only, never logged or sent over IPC
    // audioTrack identity (multi-language audio): language code from
    // audioTrack.id before the first '.' ("" when untagged), and the
    // selection preference (10 original, 5 default, -1 other or
    // untagged, -10 descriptive).
    QString language;
    int languagePreference = -1;
};

struct PlayerResult {
    ProviderError error; // set when no source can be produced
    std::optional<AudioFormat> format;
    int expiresInSec = 0; // streamingData.expiresInSeconds (0 = unknown)
    double availableAfterSec = 0; // server-enforced pre-roll window
    QString playability; // playabilityStatus.status, for diagnostics
    int rejectedFormats = 0; // audio formats outside the delivery boundary
};

PlayerResult parsePlayer(const QJsonObject &response, const MediaUrlPolicy &policy,
                         QualityPolicy quality = QualityPolicy::Automatic);

} // namespace vb::ytmusic::innertube
