#pragma once

// Shared lyrics rules for native backends: LRC parsing (a port of the
// shell's NowPlaying.js parseLrc), plain-text splitting, lrclib.net
// candidate scoring and LRC writing. Pure functions, no I/O.

#include <QJsonArray>
#include <QJsonObject>
#include <QList>
#include <QString>
#include <QStringList>

#include <optional>

namespace vb::lyrics {

struct Line {
    double t = 0;
    QString x;
};

struct Candidate {
    bool synced = false;
    QList<Line> lines;
    // Recording length the candidate claims, seconds; 0 when unknown. Used
    // only to prefer the cut whose length matches the playing track.
    double durationSec = 0;
};

// LRC body -> timed lines. Port of the shared shell rule
// (shell/common/NowPlaying.js parseLrc): `[mm:ss.cc]` stamps ahead of the
// words they time, metadata tags ignored, `[offset:...]` shifting every
// stamp, several stamps on one line repeating the cue, enhanced `<mm:ss.cc>`
// word stamps stripped, wordless rows dropped.
QList<Line> parseLrc(const QString &text);

// Plain text -> one trimmed non-empty row per line.
QStringList parsePlain(const QString &text);

// Classify a raw lyric text: an LRC body becomes synced lines, anything else
// plain lines. Nullopt when the text carries no words at all.
std::optional<Candidate> classify(const QString &text);

// The record to show out of a provider search: timed beats untimed, and
// among equals the length identifies the right recording (the shared
// lyricsFromSearch scoring rule).
std::optional<Candidate> pickBest(const QList<Candidate> &candidates, double lengthSec);

// LRCLIB search payload (a JSON array of records with syncedLyrics /
// plainLyrics / duration fields) -> the winning candidate, if any.
std::optional<Candidate> fromLrcLibPayload(const QJsonArray &payload, double lengthSec);

QJsonObject toJson(const Candidate &candidate, const QString &source);

// Candidate -> file text for saving: synced lines as an LRC body
// ("[mm:ss.cc]words"), plain lines one per row. Optional ID tags
// ([ti:], [ar:], [al:], [length:]) head an LRC body when given.
QString toLrc(const Candidate &candidate, const QString &title = {}, const QString &artist = {},
              const QString &album = {}, double lengthSec = 0);
QJsonObject noneJson(const QString &source);

// First entry whose key contains "lyric" (case-insensitive) with a non-empty
// value, or "" — embedded lyrics arrive under tag spellings such as
// "Lyrics", "UNSYNCEDLYRICS" or "SYNCEDLYRICS" depending on the server.
QString embeddedFromTags(const QJsonObject &tags);

} // namespace vb::lyrics
