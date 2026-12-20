#pragma once

#include "backendtypes.h"

#include <QHash>
#include <QJsonArray>
#include <QJsonObject>
#include <QList>
#include <QSet>
#include <QString>
#include <QStringList>

#include <memory>
#include <optional>

namespace vb::mpd {

// Search folding: case-folded, compatibility-decomposed, combining marks
// stripped ("Björk" and "BJORK" both fold to "bjork"). ASCII input takes
// a fast path. Used for both haystacks and queries so they always agree.
QString foldForSearch(QStringView text);

// A read-only, in-memory projection of the MPD database, built by the
// service from paged `search "(base '')" window` reads and swapped in
// whole (readers never observe a partial build). MPD stays the source of
// truth: the service rebuilds on the `database` idle event and on every
// endpoint change, and serves the previous complete index until the new
// one commits.
//
// What this buys, measured against a real MPD 0.25 with 7k songs:
// - search: the frontend's two server scans (`any` + `file` contains,
// ~63 + 75 ms on one FIFO lane) become one in-memory pass (< 2 ms)
// with multi-token AND matching, diacritic folding and ranking;
// - albums carry their artist, year, track count and a representative
// URI (artwork) in one reply, instead of one `find` per album tile;
// - sorting the library or search results happens here with folded keys
// instead of `localeCompare` over thousands of rows in QML.
//
// Song replies use the direct MPD conversion on the requested page.
class LibraryIndex {
public:
    enum Field : int {
        FTitle = 0,
        FArtist,      // Artist (+ ArtistSort)
        FAlbum,
        FAlbumArtist,
        FGenre,
        FComposer,
        FPerformer,
        FOther,       // remaining textual tags (conductor, work, label, comment, date,...)
        FFile,
        FieldCount
    };

    enum class Sort { None, Title, Artist, Album, Duration, Added, Date, Track };

    struct Song {
        // MPD emits the same ordered tag layout for many songs. Share that
        // layout while retaining each song's values, including repeated tags.
        QStringList tagKeys;
        QStringList tagValues;
        QString file;
        QString title;        // Title tag, else file basename without extension
        QString album;
        QString albumArtist;  // AlbumArtist tag (may be empty)
        QString date;
        int year = 0;
        int disc = 0;
        int track = 0;
        double duration = 0;
        qint64 addedMs = 0;
        int albumIndex = -1;
        QString fold[FieldCount];
        QString sortTitle, sortArtist, sortAlbum; // folded, *Sort tags preferred
    };

    struct Album {
        QString key;          // stable identity within one index generation
        QString name;
        QString artist;       // album artist, common track artist, or "Various Artists"
        QString foldName;
        QString foldArtist;
        int year = 0;
        double duration = 0;
        qint64 addedMs = 0;   // newest track's Added stamp
        QList<int> songs;     // disc/track order
    };

    struct Named {
        QString name;         // first-seen spelling
        QString fold;
        QList<int> songs;     // DB order
        QList<int> albums;    // album indices, unique
    };

    // --- build (staging; not visible to readers until commit) ----------
    // Parses one `file:`-delimited record page. Returns the number of
    // songs added. Returns -1 once `maxSongs` would be exceeded (the
    // caller abandons the build and keeps serving from MPD).
    int addRecords(const Entries &entries, int maxSongs, const LibraryIndex *previous = nullptr);
    // Finalizes aggregates (albums/artists/genres, orders).
    void finalize();
    int songCount() const { return int(_songs.size()); }
    int albumCount() const { return int(_albums.size()); }
    int artistCount() const { return int(_artists.size()); }
    int genreCount() const { return int(_genres.size()); }

    // --- queries (all return song indices unless noted) ----------------
    static Sort parseSort(const QString &key);
    // `tag`: any (all fields + file), artist (artist + album artist),
    // album, albumartist, title, genre, composer, performer, file.
    // Unknown tags return std::nullopt (caller falls back to MPD).
    std::optional<QList<int>> search(const QString &query, const QString &tag) const;
    QList<int> allSongs() const;
    QList<int> recentlyAdded(int limit) const;
    // Album by key (exact), else every album named `name` (folded match),
    // narrowed by `artist` when given.
    QList<int> albumSongs(const QString &key, const QString &name, const QString &artist) const;
    QList<int> artistSongs(const QString &artist) const;
    QList<int> genreSongs(const QString &genre) const;
    void sortSongs(QList<int> &indices, Sort sort, bool descending) const;

    QVector<MpdRecord> songRecords(const QList<int> &indices, int offset, int limit) const;
    QVector<MpdAlbum> albumList(const QString &filter) const;
    QVector<MpdAlbum> artistAlbumList(const QString &artist) const;
    QVector<MpdNamed> namedList(bool artists, const QString &filter) const;
    // Representative track URI for album artwork (first track by disc/track).
    QString albumUri(const QString &name, const QString &artist) const;

    const Song &song(int index) const { return _songs.at(index); }

private:
    int findArtist(const QString &name) const;
    MpdAlbum albumValue(int albumIndex) const;

    QList<Song> _songs;
    QSet<QString> _entryKeys;
    QSet<QStringList> _tagLayouts;
    QSet<QString> _sharedTagValues;
    QSet<QString> _scalarTagValues;
    QSet<QString> _foldedTagValues;
    QList<Album> _albums;
    QHash<QString, int> _albumByKey;
    QHash<QString, QList<int>> _albumsByFoldName;
    QList<Named> _artists;
    QHash<QString, int> _artistByFold;
    QList<Named> _genres;
    QHash<QString, int> _genreByFold;
    QList<int> _byAdded; // newest first
};

} // namespace vb::mpd
