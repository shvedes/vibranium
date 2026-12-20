#pragma once

// Disc layout for YouTube Music albums.
//
// YouTube Music does not publish disc numbers: an album page is one flat
// shelf numbered 1..N across all discs (checked live on 2026-12-15 against
// The Wall, The Beatles and Mellon Collie: one musicShelfRenderer, no disc
// field, continuous `index`). The layout therefore comes from MusicBrainz,
// whose releases list their media with per-medium track counts.
//
// Matching is deliberately conservative: a wrong split is worse than none.
// A release counts only if its normalized title and artist equal the
// album's and its media add up to exactly the album's track count. The
// releases then vote with their split ("13+13"), because one album has
// many editions (CD, vinyl sides, single-file digital). The winner must
// have at least two discs, at least two votes (or be the only matching
// release: digital-only albums usually have one), and twice the votes
// of any other multi-disc split. Anything else yields no layout.

#include <QJsonObject>
#include <QList>
#include <QString>
#include <QUrl>

namespace vb::ytmusic::discs {

// Lower-case, accents folded, bracketed edition suffixes removed
// ("(Remastered 2011)", "[Deluxe]"), "&" read as "and", punctuation
// other than "+" dropped and a leading "the " ignored.
QString normalize(const QString &text);

// MusicBrainz release search for `title` by `artist` (JSON, 50 results).
QUrl releaseSearchUrl(const QString &base, const QString &title, const QString &artist);

// Per-disc track counts ([13, 13]) or empty when no confident layout.
QList<int> pickLayout(const QJsonObject &releaseSearch, const QString &title,
                      const QString &artist, int trackCount);

} // namespace vb::ytmusic::discs
