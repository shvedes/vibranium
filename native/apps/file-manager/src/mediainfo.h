#pragma once

#include <QString>
#include <QtGlobal>

// The small, presentation-neutral subset of MediaInfo's report that the
// preview pane uses. It is deliberately not the library's full dump: the
// backend keeps only the fields that answer "what is this media file?" for a
// compact sidebar.
struct MediaFacts {
    // "audio", "video" or "image". The preview uses this instead of
    // guessing from a width: an audio file with embedded cover art still has
    // image dimensions, but it is not an image and must not show Resolution.
    QString kind;
    // The General-stream Format, kept apart from the display fallback below
    // so a video without a general format cannot label its codec as the
    // container type.
    QString container;
    QString format;
    QString video;
    QString audio;
    QString artist;
    QString title;
    QString album;
    QString year;
    QString description;
    qint64 durationMs = 0;
    int width = 0;
    int height = 0;
    int channels = 0;
    int sampleRate = 0;
    double frameRate = 0;
    qint64 bitRate = 0;
    qint64 streamBitRate = 0;
    bool valid = false;
};

// Reads `path` through libmediainfo when the backend was built with it. A
// missing library, an unsupported file, or a format with no useful fields all
// return false; that is not an operation error, it only means the preview has
// no extra rows.
bool mediaFactsForPath(const QString &path, MediaFacts *facts);

// True when this build linked MediaInfoLib. Diagnostics reports a missing
// library as a red row instead of letting the preview silently stay empty.
bool mediaInfoAvailable();
