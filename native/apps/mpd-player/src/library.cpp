#include "library.h"

#include <QDateTime>
#include <QSet>

#include <algorithm>

namespace vb::mpd {

QString foldForSearch(QStringView text)
{
    bool ascii = true;
    for (const QChar c : text) {
        if (c.unicode() >= 0x80) {
            ascii = false;
            break;
        }
    }
    if (ascii)
        return text.toString().toLower();
    const QString decomposed = text.toString().normalized(QString::NormalizationForm_KD);
    QString out;
    out.reserve(decomposed.size());
    for (const QChar c : decomposed) {
        const QChar::Category category = c.category();
        if (category == QChar::Mark_NonSpacing || category == QChar::Mark_SpacingCombining
            || category == QChar::Mark_Enclosing)
            continue;
        // Letters NFKD leaves whole but a Latin keyboard spells plainly.
        switch (c.unicode()) {
        case 0x00D8: case 0x00F8: out.append(QLatin1Char('o')); continue;        // Ø ø
        case 0x00C6: case 0x00E6: out.append(QLatin1String("ae")); continue;     // Æ æ
        case 0x0152: case 0x0153: out.append(QLatin1String("oe")); continue;     // Œ œ
        case 0x0141: case 0x0142: out.append(QLatin1Char('l')); continue;        // Ł ł
        case 0x0110: case 0x0111: case 0x00D0: case 0x00F0:
            out.append(QLatin1Char('d')); continue;                               // Đ đ Ð ð
        case 0x00DE: case 0x00FE: out.append(QLatin1String("th")); continue;     // Þ þ
        case 0x00DF: case 0x1E9E: out.append(QLatin1String("ss")); continue;    // ß ẞ
        default: break;
        }
        out.append(c);
    }
    return out.toCaseFolded();
}

namespace {

int leadingInt(const QString &text)
{
    int value = 0;
    int digits = 0;
    for (const QChar c : text) {
        if (!c.isDigit())
            break;
        value = value * 10 + c.digitValue();
        if (++digits >= 9)
            break;
    }
    return digits > 0 ? value : 0;
}

qint64 parseStampMs(const QString &text)
{
    if (text.isEmpty())
        return 0;
    const QDateTime stamp = QDateTime::fromString(text, Qt::ISODate);
    return stamp.isValid() ? stamp.toMSecsSinceEpoch() : 0;
}

void appendFold(QString &haystack, const QString &value)
{
    if (value.isEmpty())
        return;
    if (!haystack.isEmpty())
        haystack.append(QLatin1Char('\n'));
    haystack.append(foldForSearch(value));
}

QString dirOf(const QString &file)
{
    const int slash = file.lastIndexOf(QLatin1Char('/'));
    return slash > 0 ? file.left(slash) : QString();
}

QString baseTitle(const QString &file)
{
    QString base = file.mid(file.lastIndexOf(QLatin1Char('/')) + 1);
    const int dot = base.lastIndexOf(QLatin1Char('.'));
    if (dot > 0)
        base.truncate(dot);
    return base;
}

bool containsAll(const QString &haystack, const QStringList &tokens)
{
    for (const QString &token : tokens)
        if (!haystack.contains(token))
            return false;
    return true;
}

// Raw MPD key (lower-cased) -> indexed field. Keys not listed (format,
// musicbrainz ids, pos/id, range, ...) are kept in the song JSON but are
// not searchable text.
int fieldForKey(const QString &lower)
{
    static const QHash<QString, int> map = {
        {QStringLiteral("title"), LibraryIndex::FTitle},
        {QStringLiteral("titlesort"), LibraryIndex::FTitle},
        {QStringLiteral("artist"), LibraryIndex::FArtist},
        {QStringLiteral("artistsort"), LibraryIndex::FArtist},
        {QStringLiteral("album"), LibraryIndex::FAlbum},
        {QStringLiteral("albumsort"), LibraryIndex::FAlbum},
        {QStringLiteral("albumartist"), LibraryIndex::FAlbumArtist},
        {QStringLiteral("albumartistsort"), LibraryIndex::FAlbumArtist},
        {QStringLiteral("genre"), LibraryIndex::FGenre},
        {QStringLiteral("composer"), LibraryIndex::FComposer},
        {QStringLiteral("composersort"), LibraryIndex::FComposer},
        {QStringLiteral("performer"), LibraryIndex::FPerformer},
        {QStringLiteral("conductor"), LibraryIndex::FOther},
        {QStringLiteral("work"), LibraryIndex::FOther},
        {QStringLiteral("ensemble"), LibraryIndex::FOther},
        {QStringLiteral("movement"), LibraryIndex::FOther},
        {QStringLiteral("location"), LibraryIndex::FOther},
        {QStringLiteral("grouping"), LibraryIndex::FOther},
        {QStringLiteral("mood"), LibraryIndex::FOther},
        {QStringLiteral("label"), LibraryIndex::FOther},
        {QStringLiteral("comment"), LibraryIndex::FOther},
        {QStringLiteral("name"), LibraryIndex::FOther},
        {QStringLiteral("date"), LibraryIndex::FOther},
        {QStringLiteral("originaldate"), LibraryIndex::FOther},
    };
    return map.value(lower, -1);
}

} // namespace

int LibraryIndex::addRecords(const Entries &entries, int maxSongs)
{
    int added = 0;
    qsizetype start = 0;
    const qsizetype count = entries.size();
    while (start < count) {
        // A record runs from one `file` key to the next.
        qsizetype end = start + 1;
        while (end < count && entries.at(end).first.compare(QLatin1String("file"), Qt::CaseInsensitive) != 0)
            ++end;
        if (entries.at(start).first.compare(QLatin1String("file"), Qt::CaseInsensitive) != 0) {
            start = end; // stray non-song lines (directories) are skipped
            continue;
        }
        if (maxSongs > 0 && _songs.size() >= maxSongs)
            return -1;

        const Entries record = entries.mid(start, end - start);
        Song song;
        song.json = entriesToObject(record);
        QString lastModified;
        QString titleSort, artistSort, albumSort, albumArtistSort;
        bool haveDuration = false;
        for (const auto &pair : record) {
            const QString key = pair.first.toLower();
            const QString &value = pair.second;
            if (key == QLatin1String("file")) {
                song.file = value;
                song.fold[FFile] = foldForSearch(value);
                continue;
            }
            if (key == QLatin1String("duration")) {
                song.duration = value.toDouble();
                haveDuration = true;
                continue;
            }
            if (key == QLatin1String("time")) {
                if (!haveDuration)
                    song.duration = value.toDouble();
                continue;
            }
            if (key == QLatin1String("added")) {
                song.addedMs = parseStampMs(value);
                continue;
            }
            if (key == QLatin1String("last-modified")) {
                lastModified = value;
                continue;
            }
            if (key == QLatin1String("track")) {
                song.track = leadingInt(value);
                continue;
            }
            if (key == QLatin1String("disc")) {
                song.disc = leadingInt(value);
                continue;
            }
            const int field = fieldForKey(key);
            if (field < 0)
                continue;
            appendFold(song.fold[field], value);
            if (key == QLatin1String("title")) {
                if (song.title.isEmpty())
                    song.title = value;
            } else if (key == QLatin1String("titlesort")) {
                if (titleSort.isEmpty())
                    titleSort = value;
            } else if (key == QLatin1String("artist")) {
                if (!value.isEmpty())
                    song.artists.append(value);
            } else if (key == QLatin1String("artistsort")) {
                if (artistSort.isEmpty())
                    artistSort = value;
            } else if (key == QLatin1String("album")) {
                if (song.album.isEmpty())
                    song.album = value;
            } else if (key == QLatin1String("albumsort")) {
                if (albumSort.isEmpty())
                    albumSort = value;
            } else if (key == QLatin1String("albumartist")) {
                if (song.albumArtist.isEmpty())
                    song.albumArtist = value;
            } else if (key == QLatin1String("albumartistsort")) {
                if (albumArtistSort.isEmpty())
                    albumArtistSort = value;
            } else if (key == QLatin1String("genre")) {
                if (!value.isEmpty())
                    song.genres.append(value);
            } else if (key == QLatin1String("date")) {
                if (song.date.isEmpty()) {
                    song.date = value;
                    song.year = leadingInt(value);
                }
            }
        }
        if (song.title.isEmpty())
            song.title = baseTitle(song.file);
        if (song.addedMs == 0)
            song.addedMs = parseStampMs(lastModified);
        song.sortTitle = foldForSearch(titleSort.isEmpty() ? song.title : titleSort);
        const QString primaryArtist = !artistSort.isEmpty() ? artistSort
            : !song.artists.isEmpty() ? song.artists.first()
            : !albumArtistSort.isEmpty() ? albumArtistSort
                                         : song.albumArtist;
        song.sortArtist = foldForSearch(primaryArtist);
        song.sortAlbum = foldForSearch(albumSort.isEmpty() ? song.album : albumSort);
        _songs.append(std::move(song));
        ++added;
        start = end;
    }
    return added;
}

void LibraryIndex::finalize()
{
    _albums.clear();
    _albumByKey.clear();
    _albumsByFoldName.clear();
    _artists.clear();
    _artistByFold.clear();
    _genres.clear();
    _genreByFold.clear();

    // Albums: identity is (album, album artist); without an AlbumArtist
    // tag the containing directory stands in, so an untagged compilation
    // stays one album instead of splitting per track artist.
    for (int i = 0; i < _songs.size(); ++i) {
        Song &song = _songs[i];
        if (song.album.isEmpty())
            continue;
        const QString foldName = foldForSearch(song.album);
        const QString key = foldName + QChar(0x1f)
            + (song.albumArtist.isEmpty() ? QStringLiteral("d:") + dirOf(song.file)
                                          : QStringLiteral("a:") + foldForSearch(song.albumArtist));
        auto found = _albumByKey.constFind(key);
        int index;
        if (found == _albumByKey.constEnd()) {
            index = int(_albums.size());
            Album album;
            album.key = key;
            album.name = song.album;
            album.foldName = foldName;
            _albums.append(album);
            _albumByKey.insert(key, index);
            _albumsByFoldName[foldName].append(index);
        } else {
            index = found.value();
        }
        song.albumIndex = index;
        Album &album = _albums[index];
        album.songs.append(i);
        album.duration += song.duration;
        album.addedMs = qMax(album.addedMs, song.addedMs);
        if (song.year > 0 && (album.year == 0 || song.year < album.year))
            album.year = song.year;
    }
    for (Album &album : _albums) {
        std::stable_sort(album.songs.begin(), album.songs.end(), [this](int a, int b) {
            const Song &x = _songs.at(a);
            const Song &y = _songs.at(b);
            if (x.disc != y.disc)
                return x.disc < y.disc;
            if (x.track != y.track)
                return x.track < y.track;
            return a < b;
        });
        QString artist;
        for (int index : album.songs) {
            if (!_songs.at(index).albumArtist.isEmpty()) {
                artist = _songs.at(index).albumArtist;
                break;
            }
        }
        if (artist.isEmpty()) {
            QString common;
            bool mixed = false;
            for (int index : album.songs) {
                const QStringList &artists = _songs.at(index).artists;
                const QString first = artists.isEmpty() ? QString() : artists.first();
                if (common.isEmpty())
                    common = first;
                else if (!first.isEmpty() && first != common) {
                    mixed = true;
                    break;
                }
            }
            artist = mixed ? QStringLiteral("Various Artists") : common;
        }
        album.artist = artist;
        album.foldArtist = foldForSearch(artist);
    }

    // Artists: every Artist tag plus the album artist, so album-only
    // credits are browsable too. Genres from every Genre tag.
    auto addNamed = [](QList<Named> &list, QHash<QString, int> &byFold, const QString &name,
                       int songIndex, int albumIndex) {
        const QString fold = foldForSearch(name);
        auto found = byFold.constFind(fold);
        int index;
        if (found == byFold.constEnd()) {
            index = int(list.size());
            list.append(Named{name, fold, {}, {}});
            byFold.insert(fold, index);
        } else {
            index = found.value();
        }
        Named &named = list[index];
        if (named.songs.isEmpty() || named.songs.last() != songIndex)
            named.songs.append(songIndex);
        if (albumIndex >= 0 && !named.albums.contains(albumIndex))
            named.albums.append(albumIndex);
    };
    for (int i = 0; i < _songs.size(); ++i) {
        const Song &song = _songs.at(i);
        for (const QString &artist : song.artists)
            addNamed(_artists, _artistByFold, artist, i, song.albumIndex);
        if (!song.albumArtist.isEmpty())
            addNamed(_artists, _artistByFold, song.albumArtist, i, song.albumIndex);
        for (const QString &genre : song.genres)
            addNamed(_genres, _genreByFold, genre, i, song.albumIndex);
    }

    _byAdded.resize(_songs.size());
    for (int i = 0; i < _songs.size(); ++i)
        _byAdded[i] = i;
    std::stable_sort(_byAdded.begin(), _byAdded.end(), [this](int a, int b) {
        return _songs.at(a).addedMs > _songs.at(b).addedMs;
    });
}

LibraryIndex::Sort LibraryIndex::parseSort(const QString &key)
{
    if (key == QLatin1String("title"))
        return Sort::Title;
    if (key == QLatin1String("artist"))
        return Sort::Artist;
    if (key == QLatin1String("album"))
        return Sort::Album;
    if (key == QLatin1String("duration"))
        return Sort::Duration;
    if (key == QLatin1String("added"))
        return Sort::Added;
    if (key == QLatin1String("date") || key == QLatin1String("year"))
        return Sort::Date;
    if (key == QLatin1String("track"))
        return Sort::Track;
    return Sort::None;
}

std::optional<QList<int>> LibraryIndex::search(const QString &query, const QString &tag) const
{
    // Field masks per scope, in ranking priority order.
    static const QHash<QString, QList<int>> scopes = {
        {QStringLiteral("any"), {FTitle, FArtist, FAlbumArtist, FAlbum, FComposer, FPerformer,
                                 FGenre, FOther, FFile}},
        {QStringLiteral("artist"), {FArtist, FAlbumArtist}},
        {QStringLiteral("albumartist"), {FAlbumArtist}},
        {QStringLiteral("album"), {FAlbum}},
        {QStringLiteral("title"), {FTitle}},
        {QStringLiteral("genre"), {FGenre}},
        {QStringLiteral("composer"), {FComposer}},
        {QStringLiteral("performer"), {FPerformer}},
        {QStringLiteral("file"), {FFile}},
    };
    const auto scope = scopes.constFind(tag.isEmpty() ? QStringLiteral("any") : tag.toLower());
    if (scope == scopes.constEnd())
        return std::nullopt;
    const QList<int> &fields = scope.value();

    const QString phrase = foldForSearch(query).simplified();
    const QStringList tokens = phrase.split(QLatin1Char(' '), Qt::SkipEmptyParts);
    QList<int> out;
    if (tokens.isEmpty())
        return out;

    // Rank: phrase prefix of the first scoped field (title for `any`),
    // then the phrase inside a field (by field priority), then matches
    // whose tokens are spread across fields. Ties keep DB order.
    struct Hit {
        int rank;
        int index;
    };
    QList<Hit> hits;
    const int spreadRank = int(fields.size()) + 1;
    for (int i = 0; i < _songs.size(); ++i) {
        const Song &song = _songs.at(i);
        bool all = true;
        for (const QString &token : tokens) {
            bool found = false;
            for (int field : fields) {
                if (song.fold[field].contains(token)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                all = false;
                break;
            }
        }
        if (!all)
            continue;
        int rank = spreadRank;
        for (int f = 0; f < fields.size(); ++f) {
            const QString &haystack = song.fold[fields.at(f)];
            const qsizetype at = haystack.indexOf(phrase);
            if (at < 0)
                continue;
            const bool prefix = f == 0 && (at == 0 || haystack.at(at - 1) == QLatin1Char('\n'));
            rank = prefix ? 0 : f + 1;
            break;
        }
        hits.append(Hit{rank, i});
    }
    std::stable_sort(hits.begin(), hits.end(),
                     [](const Hit &a, const Hit &b) { return a.rank < b.rank; });
    out.reserve(hits.size());
    for (const Hit &hit : hits)
        out.append(hit.index);
    return out;
}

QList<int> LibraryIndex::allSongs() const
{
    QList<int> out(_songs.size());
    for (int i = 0; i < _songs.size(); ++i)
        out[i] = i;
    return out;
}

QList<int> LibraryIndex::recentlyAdded(int limit) const
{
    return _byAdded.mid(0, qMax(0, limit));
}

QList<int> LibraryIndex::albumSongs(const QString &key, const QString &name,
                                    const QString &artist) const
{
    QList<int> out;
    if (!key.isEmpty()) {
        const auto found = _albumByKey.constFind(key);
        if (found != _albumByKey.constEnd())
            return _albums.at(found.value()).songs;
    }
    const QString foldArtist = foldForSearch(artist);
    const QList<int> candidates = _albumsByFoldName.value(foldForSearch(name));
    for (int index : candidates) {
        const Album &album = _albums.at(index);
        if (!foldArtist.isEmpty() && album.foldArtist != foldArtist) {
            // A track-artist credit also identifies the album (albums
            // without AlbumArtist resolve to their common artist).
            bool credited = false;
            for (int s : album.songs) {
                for (const QString &a : _songs.at(s).artists) {
                    if (foldForSearch(a) == foldArtist) {
                        credited = true;
                        break;
                    }
                }
                if (credited)
                    break;
            }
            if (!credited)
                continue;
        }
        out.append(album.songs);
    }
    return out;
}

int LibraryIndex::findArtist(const QString &name) const
{
    return _artistByFold.value(foldForSearch(name), -1);
}

QList<int> LibraryIndex::artistSongs(const QString &artist) const
{
    const int index = findArtist(artist);
    return index < 0 ? QList<int>{} : _artists.at(index).songs;
}

QList<int> LibraryIndex::genreSongs(const QString &genre) const
{
    const int index = _genreByFold.value(foldForSearch(genre), -1);
    return index < 0 ? QList<int>{} : _genres.at(index).songs;
}

void LibraryIndex::sortSongs(QList<int> &indices, Sort sort, bool descending) const
{
    if (sort == Sort::None)
        return;
    auto albumOrder = [this](const Song &x, const Song &y, int a, int b) {
        if (x.disc != y.disc)
            return x.disc < y.disc;
        if (x.track != y.track)
            return x.track < y.track;
        return a < b;
    };
    // Returns <0, 0, >0 on the primary key only; ties fall through to a
    // fixed ascending secondary order so `descending` never scrambles
    // the tracks inside an album.
    auto primary = [this, sort](const Song &x, const Song &y) -> int {
        switch (sort) {
        case Sort::Title:
            return x.sortTitle.compare(y.sortTitle);
        case Sort::Artist: {
            const int c = x.sortArtist.compare(y.sortArtist);
            return c != 0 ? c : x.sortAlbum.compare(y.sortAlbum);
        }
        case Sort::Album:
            return x.sortAlbum.compare(y.sortAlbum);
        case Sort::Duration:
            return x.duration < y.duration ? -1 : (x.duration > y.duration ? 1 : 0);
        case Sort::Added:
            return x.addedMs < y.addedMs ? -1 : (x.addedMs > y.addedMs ? 1 : 0);
        case Sort::Date: {
            if (x.year != y.year)
                return x.year < y.year ? -1 : 1;
            const int c = x.date.compare(y.date);
            return c != 0 ? c : x.sortAlbum.compare(y.sortAlbum);
        }
        case Sort::Track:
        case Sort::None:
            return 0;
        }
        return 0;
    };
    std::stable_sort(indices.begin(), indices.end(), [&](int a, int b) {
        const Song &x = _songs.at(a);
        const Song &y = _songs.at(b);
        const int c = primary(x, y);
        if (c != 0)
            return descending ? c > 0 : c < 0;
        return albumOrder(x, y, a, b);
    });
}

QJsonArray LibraryIndex::songsJson(const QList<int> &indices, int offset, int limit) const
{
    QJsonArray out;
    const int start = qBound(0, offset, int(indices.size()));
    const int end = limit < 0 ? int(indices.size()) : qMin(int(indices.size()), start + limit);
    for (int i = start; i < end; ++i)
        out.append(_songs.at(indices.at(i)).json);
    return out;
}

QJsonObject LibraryIndex::albumJson(int albumIndex) const
{
    const Album &album = _albums.at(albumIndex);
    return QJsonObject{
        {QStringLiteral("key"), album.key},
        {QStringLiteral("album"), album.name},
        {QStringLiteral("artist"), album.artist},
        {QStringLiteral("year"), album.year},
        {QStringLiteral("tracks"), int(album.songs.size())},
        {QStringLiteral("duration"), album.duration},
        {QStringLiteral("addedMs"), double(album.addedMs)},
        {QStringLiteral("uri"), album.songs.isEmpty() ? QString() : _songs.at(album.songs.first()).file},
    };
}

QJsonArray LibraryIndex::albumsJson(const QString &filter) const
{
    const QStringList tokens = foldForSearch(filter).split(QLatin1Char(' '), Qt::SkipEmptyParts);
    QList<int> order;
    order.reserve(_albums.size());
    for (int i = 0; i < _albums.size(); ++i) {
        const Album &album = _albums.at(i);
        if (!tokens.isEmpty()
            && !containsAll(album.foldName + QLatin1Char('\n') + album.foldArtist, tokens))
            continue;
        order.append(i);
    }
    std::stable_sort(order.begin(), order.end(), [this](int a, int b) {
        const Album &x = _albums.at(a);
        const Album &y = _albums.at(b);
        const int c = x.foldName.compare(y.foldName);
        return c != 0 ? c < 0 : x.foldArtist.compare(y.foldArtist) < 0;
    });
    QJsonArray out;
    for (int index : order)
        out.append(albumJson(index));
    return out;
}

QJsonArray LibraryIndex::artistAlbumsJson(const QString &artist) const
{
    const int index = findArtist(artist);
    if (index < 0)
        return {};
    QList<int> albums = _artists.at(index).albums;
    // Newest first, then by name: the order discographies are read in.
    std::stable_sort(albums.begin(), albums.end(), [this](int a, int b) {
        const Album &x = _albums.at(a);
        const Album &y = _albums.at(b);
        if (x.year != y.year)
            return x.year > y.year;
        return x.foldName.compare(y.foldName) < 0;
    });
    QJsonArray out;
    for (int album : albums)
        out.append(albumJson(album));
    return out;
}

QJsonArray LibraryIndex::namedJson(bool artists, const QString &filter) const
{
    const QList<Named> &list = artists ? _artists : _genres;
    const QStringList tokens = foldForSearch(filter).split(QLatin1Char(' '), Qt::SkipEmptyParts);
    QList<int> order;
    for (int i = 0; i < list.size(); ++i)
        if (tokens.isEmpty() || containsAll(list.at(i).fold, tokens))
            order.append(i);
    std::stable_sort(order.begin(), order.end(), [&list](int a, int b) {
        return list.at(a).fold.compare(list.at(b).fold) < 0;
    });
    QJsonArray out;
    for (int index : order) {
        const Named &named = list.at(index);
        out.append(QJsonObject{
            {QStringLiteral("name"), named.name},
            {QStringLiteral("tracks"), int(named.songs.size())},
            {QStringLiteral("albums"), int(named.albums.size())},
        });
    }
    return out;
}

QString LibraryIndex::albumUri(const QString &name, const QString &artist) const
{
    const QList<int> songs = albumSongs({}, name, artist);
    if (!songs.isEmpty())
        return _songs.at(songs.first()).file;
    if (!artist.isEmpty()) {
        const QList<int> any = albumSongs({}, name, {});
        if (!any.isEmpty())
            return _songs.at(any.first()).file;
    }
    return {};
}

} // namespace vb::mpd
