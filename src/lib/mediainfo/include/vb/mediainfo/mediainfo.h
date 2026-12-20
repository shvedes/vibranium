#pragma once

#include <QByteArray>
#include <QString>
#include <QtGlobal>

namespace vb::mediainfo {

// The small, presentation-neutral subset of MediaInfo's report that the
// File Manager preview pane uses. It is deliberately not the library's
// full dump: callers that need only "what is this media file?" stay cheap.
struct MediaFacts {
    // "audio", "video" or "image". An audio file with embedded cover art
    // still has image dimensions, but it is not an image.
    QString kind;
    QString container;
    QString format;
    QString video;
    QString audio;
    QString artist;
    QString title;
    QString album;
    QString year;
    QString description;
    // Extended header-speed tags and stream facts for the preview
    // pane's verbose rows. All read with the same header parse; no
    // Complete-mode scan is implied.
    QString albumArtist;
    QString composer;
    QString genre;
    QString track;
    QString disc;
    QString encoder;
    QString comment;
    QString copyright;
    QString channelLayout;
    QString codecProfile;
    QString scanType;
    QString hdrFormat;
    QString colorPrimaries;
    QString colorTransfer;
    QString colorSpace;
    qint64 durationMs = 0;
    int width = 0;
    int height = 0;
    int channels = 0;
    int sampleRate = 0;
    int audioBitDepth = 0;
    int videoBitDepth = 0;
    int imageBitDepth = 0;
    double frameRate = 0;
    qint64 bitRate = 0;
    qint64 streamBitRate = 0;
    bool valid = false;
};

// Reads `path` through libmediainfo when this build linked it. A missing
// library, an unsupported file, or a format with no useful fields all
// return false; that is not an operation error.
bool mediaFactsForPath(const QString &path, MediaFacts *facts);

// The detailed track dump the Media Player Info panel renders: MediaInfo's
// complete JSON document (the library equivalent of the CLI's
// `--Full --Output=JSON`). Header-speed parsing is *not* used here — the
// panel is explicitly detailed, and its caller prefetches it off the
// playback path. Returns false when libmediainfo is unavailable, the file
// cannot be opened, or the document would exceed `maxBytes`.
bool mediaInfoFullJson(const QString &path, QByteArray *json,
                       qsizetype maxBytes = 7 * 1024 * 1024);

// True when this build linked MediaInfoLib. Diagnostics reports a missing
// library as a red row instead of letting the preview silently stay empty.
bool available();

} // namespace vb::mediainfo
