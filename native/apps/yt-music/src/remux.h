#pragma once

// Download remux: copies one audio stream from a resolved SourceDesc into
// a local, tagged file. Provider-agnostic (it only sees a SourceDesc) and
// blocking, so it runs on a worker thread (DownloadManager's pool).
//
// No transcoding: the provider's own encoding is kept bit-for-bit, only
// the container changes to one music players read well and that carries
// tags:  Opus -> Ogg (.opus, Vorbis comments)   AAC -> MP4 (.m4a, faststart)
//        anything else -> Matroska audio (.mka)
// The output is written as `<target>.part` by the caller's choice of path,
// re-opened and verified (an audio stream, a positive duration within
// tolerance of the expected one) before success is reported, so a
// truncated transfer can never look like a finished download.

#include "domain.h"

#include <QString>

#include <atomic>
#include <functional>

namespace vb::ytmusic {

struct RemuxTags {
    QString title;
    QString artist;
    QString album;
    QString albumArtist;
    QString date; // year, when known
    QString trackNumber;
    QString discNumber;
    QString comment; // provenance, e.g. "https://music.youtube.com/watch?v=<id>"
    // Embedded lyrics (WP-35): LRC text when synced ("[mm:ss.cc]line"), plain
    // text otherwise. Written as the `lyrics` tag (MP4 ©lyr / Vorbis comment).
    QString lyrics;
    // Embedded front cover, JPEG bytes (empty = none). MP4: an attached-
    // picture stream (covr). Ogg/Opus: a METADATA_BLOCK_PICTURE comment.
    QByteArray coverJpeg;
};

// Lyrics embedded in a local audio file (the `lyrics` tag), or empty.
QString readEmbeddedLyrics(const QString &path);

// FLAC/Vorbis picture block for a front-cover JPEG, base64-encoded: the
// METADATA_BLOCK_PICTURE value Ogg players read. Pure; unit-tested.
QByteArray pictureBlockBase64(const QByteArray &jpeg);

struct RemuxResult {
    bool ok = false;
    QString code; // download-cancelled | source-access-denied | transport-interrupted | remux-failed | verify-failed
    QString message; // never contains the source URL
    int httpStatus = 0;
    qint64 bytes = 0;
    double durationSec = 0;
};

// Container decision for a codec name as reported by the provider/FFmpeg
// ("opus", "mp4a.40.2", "aac", ...): {muxer, extension}.
struct RemuxContainer {
    const char *muxer;
    const char *extension;
};
RemuxContainer containerForCodec(const QString &codec);

// Blocking. `progress` receives 0..1 (by timestamp; best effort) and may
// be called from this thread. `cancel` is polled by FFmpeg's interrupt
// callback, so cancellation also interrupts blocked network reads.
RemuxResult remuxToFile(const SourceDesc &source, const QString &outputPath, const RemuxContainer &container,
                        const RemuxTags &tags, double expectedDurationSec, const std::atomic<bool> &cancel,
                        const std::function<void(double)> &progress);

} // namespace vb::ytmusic
