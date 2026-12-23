#include "service.h"

#include <QDateTime>
#include <QRegularExpression>

#include <memory>

namespace vb::mpd {

namespace {

QString codeForError(const Error &error)
{
    if (!error.valid)
        return QStringLiteral("failed");
    if (error.message == QLatin1String("cancelled"))
        return QStringLiteral("cancelled");
    if (error.message.startsWith(QStringLiteral("stale-")))
        return QStringLiteral("stale");
    if (error.message == QLatin1String("deadline"))
        return QStringLiteral("timeout");
    if (error.message == QLatin1String("response-too-large")
        || error.message == QLatin1String("Oversized response from MPD"))
        return QStringLiteral("response-too-large");
    return error.code >= 0 ? QStringLiteral("mpd-error") : QStringLiteral("unavailable");
}

QVector<MpdRecord> recordsFromEntries(const Entries &entries, const QStringList &startKeys)
{
    QVector<MpdRecord> out;
    for (const Entries &record : splitRecords(entries, startKeys))
        out.append(mpdRecordFromEntries(record));
    return out;
}

QString recordString(const MpdRecord &record, const QString &key)
{
    for (const MpdField &field : record.fields) {
        if (field.key != key || field.values.isEmpty())
            continue;
        return field.values.first().text;
    }
    return {};
}

QueueLibraryReply objectReply()
{
    QueueLibraryReply reply;
    reply.kind = QueueLibraryReplyKind::Object;
    return reply;
}

constexpr Client::Lane Q = Client::Lane::Query;

QueueLibraryReply failNow(const QString &code, const QString &message)
{
    return QueueLibraryReply::failure(code, message);
}

int limitFor(const QueueLibraryRequest &request, int fallback)
{
    return qBound(1, request.hasLimit ? request.limit : fallback, 5000);
}

} // namespace

// Newest additions, from the index when it is ready. The server fallback
// asks for "-added" order first; servers without it get an unsorted window.
QueueLibraryReply Service::recentTracks(const QueueLibraryRequest &request, const QueueLibraryDone &finish)
{
    const int limit = qBound(1, request.hasLimit ? request.limit : 8, 100);
    if (_index) {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::RecentTracks;
        reply.songs = _index->songRecords(_index->recentlyAdded(limit), 0, limit);
        reply.sorted = true;
        reply.hasSource = true;
        reply.source = QStringLiteral("index");
        return reply;
    }
    const QString range = buildRange(0, limit);
    auto deliver = [finish](const Response &response, bool sorted) {
        if (!response.ok) {
            finish(QueueLibraryReply::failure(codeForError(response.error), response.error.describe()));
            return;
        }
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::RecentTracks;
        reply.songs = recordsFromEntries(response.entries, {QStringLiteral("file")});
        reply.sorted = sorted;
        finish(reply);
    };
    _client.execQuery(QStringLiteral("search"),
                      {QStringLiteral("(base '')"), QStringLiteral("sort"),
                       QStringLiteral("-added"), QStringLiteral("window"), range},
                      [this, deliver, range, replaceKey = request.replaceKey](const Response &response) {
                          if (response.ok) {
                              deliver(response, true);
                              return;
                          }
                          _client.execQuery(QStringLiteral("search"),
                                            {QStringLiteral("(base '')"), QStringLiteral("window"), range},
                                            [deliver](const Response &retry) { deliver(retry, false); },
                                            replaceKey);
                      }, request.replaceKey);
    return QueueLibraryReply::pendingReply();
}

// Locally tracked plays, refreshed from the database. A song that has since
// left the database is rebuilt from the metadata saved with the play.
QueueLibraryReply Service::recentlyPlayed(const QueueLibraryRequest &request, const QueueLibraryDone &finish)
{
    ensureRecentPlaysLoaded();
    const int limit = qBound(1, request.hasLimit ? request.limit : 8, 50);
    const QList<PlayRecord> records = _recentPlays.mid(0, limit);
    if (records.isEmpty()) {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::RecentlyPlayed;
        reply.tracked = false;
        return reply;
    }
    QList<QStringList> commands;
    for (const PlayRecord &rec : records) {
        bool filterOk = false;
        const QStringList filterArgs = buildFilterArgs(
            {{QStringLiteral("file"), rec.file}}, QStringLiteral("=="), &filterOk);
        QStringList args = filterArgs;
        args.append(QStringLiteral("window"));
        args.append(QStringLiteral("0:1"));
        commands.append(QStringList{QStringLiteral("find")} + args);
    }
    _client.execBatch(commands,
                      [finish, records](bool ok, const QList<Response> &results, const Error &) {
                          QueueLibraryReply reply;
                          reply.kind = QueueLibraryReplyKind::RecentlyPlayed;
                          reply.tracked = true;
                          reply.hasComplete = true;
                          reply.complete = ok;
                          for (int i = 0; i < records.size(); ++i) {
                              const PlayRecord &rec = records.at(i);
                              MpdRecord song;
                              if (i < results.size() && results.at(i).ok
                                  && !results.at(i).entries.isEmpty()) {
                                  song = mpdRecordFromEntries(results.at(i).entries);
                              } else {
                                  mpdRecordAddString(song, QStringLiteral("file"), rec.file);
                                  mpdRecordAddString(song, QStringLiteral("title"), rec.title);
                                  mpdRecordAddString(song, QStringLiteral("artist"), rec.artist);
                                  mpdRecordAddString(song, QStringLiteral("album"), rec.album);
                                  mpdRecordAddString(song, QStringLiteral("albumArtist"), rec.albumArtist);
                                  mpdRecordAddNumber(song, QStringLiteral("duration"), rec.duration);
                              }
                              mpdRecordAddString(song, QStringLiteral("playedAt"),
                                                 QDateTime::fromMSecsSinceEpoch(rec.playedAtMs)
                                                     .toString(Qt::ISODate));
                              reply.songs.append(song);
                          }
                          finish(reply);
                      }, Q, 8 * 1024 * 1024);
    return QueueLibraryReply::pendingReply();
}

// Runs one command and answers with its key/value reply as an object.
void Service::runRecord(const QString &verb, const QStringList &args, Client::Lane lane,
                        const QString &replaceKey, const QueueLibraryDone &done)
{
    auto cb = [done](const Response &response) {
        if (!done)
            return;
        if (!response.ok) {
            done(QueueLibraryReply::failure(codeForError(response.error), response.error.describe()));
            return;
        }
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::Object;
        reply.object = mpdRecordFromEntries(response.entries);
        done(reply);
    };
    if (lane == Client::Lane::Query)
        _client.execQuery(verb, args, cb, replaceKey);
    else
        _client.exec(verb, args, cb);
}

// Inserts behind a queued song. MPD only takes positions, so the anchor id
// is looked up first.
QueueLibraryReply Service::insertAfterId(const QueueLibraryRequest &request, const QueueLibraryDone &finish)
{
    if (request.uri.isEmpty())
        return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A URI is required."));
    if (request.afterId < 0) {
        runRecord(QStringLiteral("addid"), {request.uri}, Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    }
    _client.exec(QStringLiteral("playlistid"), {QString::number(request.afterId)},
                 [this, finish, uri = request.uri](const Response &response) {
                     if (!response.ok || response.entries.isEmpty()) {
                         finish(QueueLibraryReply::failure(
                             codeForError(response.error),
                             response.error.describe().isEmpty()
                                 ? QStringLiteral("Anchor song is not in the queue")
                                 : response.error.describe()));
                         return;
                     }
                     const int pos = intValue(response.entries, QStringLiteral("pos"), -1);
                     if (pos < 0) {
                         finish(QueueLibraryReply::failure(QStringLiteral("unavailable"),
                                                           QStringLiteral("Anchor song has no queue position")));
                         return;
                     }
                     _client.exec(QStringLiteral("addid"), {uri, QString::number(pos + 1)},
                                  [finish](const Response &addResponse) {
                                      if (!addResponse.ok) {
                                          finish(QueueLibraryReply::failure(
                                              codeForError(addResponse.error), addResponse.error.describe()));
                                          return;
                                      }
                                      QueueLibraryReply reply;
                                      reply.kind = QueueLibraryReplyKind::Object;
                                      reply.object = mpdRecordFromEntries(addResponse.entries);
                                      finish(reply);
                                  });
                 });
    return QueueLibraryReply::pendingReply();
}

// Appends URIs in batches of 100. With playFirst the first one is added
// through "addid", so its id can be played once everything is queued.
QueueLibraryReply Service::addMany(const QueueLibraryRequest &request, const QueueLibraryDone &finish)
{
    if (request.uris.isEmpty() || request.uris.size() > 100000)
        return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A URI list is required."));
    QStringList uris;
    for (const QString &uri : request.uris) {
        if (!uri.isEmpty())
            uris.append(uri);
    }
    if (uris.isEmpty())
        return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A URI list is required."));
    const bool playFirst = request.playFirst;
    auto step = std::make_shared<std::function<void(int)>>();
    auto firstId = std::make_shared<int>(-1);
    auto added = std::make_shared<int>(0);
    *step = [this, uris, step, firstId, added, playFirst, finish](int at) {
        if (at >= uris.size()) {
            requestRefresh(FragQueueVer | FragStatus | FragCurrentSong | FragNextSong);
            if (playFirst && *firstId >= 0) {
                _client.exec(QStringLiteral("playid"), {QString::number(*firstId)},
                             [this, finish, added, firstId](const Response &response) {
                                 if (response.ok)
                                     requestRefresh(FragMutationBasic);
                                 if (!response.ok) {
                                     finish(QueueLibraryReply::failure(codeForError(response.error),
                                                                       response.error.describe()));
                                     return;
                                 }
                                 QueueLibraryReply reply = objectReply();
                                 mpdRecordAddNumber(reply.object, QStringLiteral("added"), *added);
                                 mpdRecordAddNumber(reply.object, QStringLiteral("firstId"), *firstId);
                                 finish(reply);
                             });
            } else {
                QueueLibraryReply reply = objectReply();
                mpdRecordAddNumber(reply.object, QStringLiteral("added"), *added);
                mpdRecordAddNumber(reply.object, QStringLiteral("firstId"), *firstId);
                finish(reply);
            }
            return;
        }
        QList<QStringList> commands;
        const int end = qMin(at + 100, int(uris.size()));
        for (int i = at; i < end; ++i) {
            if (i == 0 && playFirst)
                commands.append({QStringLiteral("addid"), uris.at(i)});
            else
                commands.append({QStringLiteral("add"), uris.at(i)});
        }
        const int batchCount = int(commands.size());
        _client.execBatch(commands,
                          [step, added, firstId, at, end, batchCount](bool ok,
                                                                      const QList<Response> &results,
                                                                      const Error &) {
                              if (ok)
                                  *added += batchCount;
                              else
                                  *added += int(results.size());
                              if (at == 0 && !results.isEmpty())
                                  *firstId = intValue(results.first().entries, QStringLiteral("id"), -1);
                              (*step)(end);
                          });
    };
    (*step)(0);
    return QueueLibraryReply::pendingReply();
}

// Lets the server queue its own matches. The number added is the difference
// in queue length around the command.
QueueLibraryReply Service::searchAdd(const QueueLibraryRequest &request, const QueueLibraryDone &finish)
{
    if (request.expression.trimmed().isEmpty())
        return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A filter expression is required."));
    if (_client.capabilitiesKnown() && !_client.hasCapability(QStringLiteral("searchadd")))
        return failNow(QStringLiteral("unsupported-command"),
                       QStringLiteral("This MPD server has no searchadd command."));
    _client.exec(QStringLiteral("status"), {},
                 [this, finish, expression = request.expression](const Response &statusResponse) {
                     const int fromLen = statusResponse.ok
                         ? intValue(statusResponse.entries, QStringLiteral("playlistlength"), 0) : 0;
                     _client.exec(QStringLiteral("searchadd"), {expression},
                                  [this, finish, fromLen](const Response &addResponse) {
                                      if (!addResponse.ok) {
                                          finish(QueueLibraryReply::failure(
                                              codeForError(addResponse.error), addResponse.error.describe()));
                                          return;
                                      }
                                      _client.exec(QStringLiteral("status"), {},
                                                   [this, finish, fromLen](const Response &after) {
                                                       const int toLen = after.ok
                                                           ? intValue(after.entries, QStringLiteral("playlistlength"), fromLen)
                                                           : fromLen;
                                                       requestRefresh(FragQueueVer | FragStatus);
                                                       QueueLibraryReply reply = objectReply();
                                                       mpdRecordAddNumber(reply.object, QStringLiteral("from"), fromLen);
                                                       mpdRecordAddNumber(reply.object, QStringLiteral("added"), toLen - fromLen);
                                                       finish(reply);
                                                   });
                                  });
                 });
    return QueueLibraryReply::pendingReply();
}

// Substring search, answered by the index when it covers the tag. The server
// fallback queries file names separately, then merges without duplicates; a
// total of -1 means there may be more matches than were fetched.
QueueLibraryReply Service::librarySearch(const QueueLibraryRequest &request, const QueueLibraryDone &finish)
{
    const QString query = request.query.trimmed();
    const QString tag = request.tag.isEmpty() ? QStringLiteral("any") : request.tag;
    const int offset = qBound(0, request.offset, 1000000000);
    const int limit = limitFor(request, 200);
    const LibraryIndex::Sort sort = LibraryIndex::parseSort(request.sort);
    const bool desc = request.desc;
    if (query.isEmpty()) {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::SongsPage;
        reply.hasTotal = true;
        reply.total = 0;
        reply.hasOffset = true;
        reply.offset = offset;
        reply.hasSource = true;
        reply.source = _index ? QStringLiteral("index") : QStringLiteral("mpd");
        return reply;
    }
    if (_index) {
        if (std::optional<QList<int>> hits = _index->search(query, tag)) {
            _index->sortSongs(*hits, sort, desc);
            QueueLibraryReply reply;
            reply.kind = QueueLibraryReplyKind::SongsPage;
            reply.songs = _index->songRecords(*hits, offset, limit);
            reply.total = int(hits->size());
            reply.hasTotal = true;
            reply.offset = offset;
            reply.hasOffset = true;
            reply.sorted = sort != LibraryIndex::Sort::None;
            reply.hasSorted = true;
            reply.hasSource = true;
            reply.source = QStringLiteral("index");
            return reply;
        }
    }
    const QStringList tags = tag == QLatin1String("any")
        ? QStringList{QStringLiteral("any"), QStringLiteral("file")} : QStringList{tag};
    QList<QStringList> batch;
    for (const QString &t : tags) {
        bool filterOk = false;
        const QStringList filterArgs =
            buildFilterArgs({{t, query}}, QStringLiteral("contains"), &filterOk);
        if (!filterOk)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("Invalid search tag."));
        batch.append(QStringList{QStringLiteral("search")} + filterArgs
                     + QStringList{QStringLiteral("window"), buildRange(0, offset + limit)});
    }
    _client.execBatch(batch, [finish, offset, limit](bool ok, const QList<Response> &results,
                                                     const Error &error) {
        if (results.isEmpty() && !ok) {
            finish(QueueLibraryReply::failure(codeForError(error), error.describe()));
            return;
        }
        QVector<MpdRecord> merged;
        QSet<QString> seen;
        bool full = false;
        for (const Response &part : results) {
            if (!part.ok)
                continue;
            const QVector<MpdRecord> songs = recordsFromEntries(part.entries, {QStringLiteral("file")});
            full = full || songs.size() >= offset + limit;
            for (const MpdRecord &song : songs) {
                const QString file = recordString(song, QStringLiteral("file"));
                if (seen.contains(file))
                    continue;
                seen.insert(file);
                merged.append(song);
            }
        }
        QVector<MpdRecord> page;
        for (int i = offset; i < merged.size() && i < offset + limit; ++i)
            page.append(merged.at(i));
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::SongsPage;
        reply.songs = page;
        reply.total = full ? -1 : int(merged.size());
        reply.hasTotal = true;
        reply.offset = offset;
        reply.hasOffset = true;
        reply.hasSource = true;
        reply.source = QStringLiteral("mpd");
        finish(reply);
    }, Q, 16 * 1024 * 1024);
    return QueueLibraryReply::pendingReply();
}

// Album list. The server fallback only knows names and artists.
QueueLibraryReply Service::libraryAlbums(const QueueLibraryRequest &request, const QueueLibraryDone &finish)
{
    if (_index) {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::Albums;
        reply.albums = _index->albumList(request.filter);
        reply.source = QStringLiteral("index");
        return reply;
    }
    _client.execQuery(QStringLiteral("list"),
                      {QStringLiteral("album"), QStringLiteral("group"), QStringLiteral("albumartist")},
                      [finish](const Response &response) {
        if (!response.ok) {
            finish(QueueLibraryReply::failure(codeForError(response.error), response.error.describe()));
            return;
        }
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::Albums;
        reply.source = QStringLiteral("mpd");
        QString artist;
        for (const auto &pair : response.entries) {
            if (pair.first.compare(QLatin1String("AlbumArtist"), Qt::CaseInsensitive) == 0) {
                artist = pair.second;
            } else if (pair.first.compare(QLatin1String("Album"), Qt::CaseInsensitive) == 0
                       && !pair.second.isEmpty()) {
                MpdAlbum album;
                album.album = pair.second;
                album.artist = artist;
                album.hasArtist = true;
                album.hasDetails = false;
                reply.albums.append(album);
            }
        }
        finish(reply);
    }, request.replaceKey);
    return QueueLibraryReply::pendingReply();
}

// Artist or genre names. Only the index can also give counts.
QueueLibraryReply Service::libraryNames(const QueueLibraryRequest &request, const QueueLibraryDone &finish)
{
    const bool artists = request.command == QueueLibraryCommand::LibraryArtists;
    if (_index) {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::Named;
        reply.namedGenres = !artists;
        reply.named = _index->namedList(artists, request.filter);
        reply.source = QStringLiteral("index");
        return reply;
    }
    const QString kind = artists ? QStringLiteral("artist") : QStringLiteral("genre");
    _client.execQuery(QStringLiteral("list"), {kind}, [finish, kind, artists](const Response &response) {
        if (!response.ok) {
            finish(QueueLibraryReply::failure(codeForError(response.error), response.error.describe()));
            return;
        }
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::Named;
        reply.namedGenres = !artists;
        reply.source = QStringLiteral("mpd");
        for (const auto &pair : response.entries) {
            if (pair.first.compare(kind, Qt::CaseInsensitive) == 0 && !pair.second.isEmpty()) {
                MpdNamed named;
                named.name = pair.second;
                named.hasCounts = false;
                reply.named.append(named);
            }
        }
        finish(reply);
    }, request.replaceKey);
    return QueueLibraryReply::pendingReply();
}

// Songs of one album, artist or genre. The server fallback derives an
// artist's albums from the returned page.
QueueLibraryReply Service::collection(const QueueLibraryRequest &request, const QueueLibraryDone &finish)
{
    const QString kind = request.kind;
    const QString name = request.name;
    const QString key = request.key;
    const QString artist = request.artist;
    const int offset = qBound(0, request.offset, 1000000000);
    const int limit = qBound(1, request.hasLimit ? request.limit : 2000, 10000);
    if (kind != QLatin1String("album") && kind != QLatin1String("artist")
        && kind != QLatin1String("genre"))
        return failNow(QStringLiteral("invalid-argument"), QStringLiteral("Invalid collection kind."));
    if (name.isEmpty() && key.isEmpty())
        return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A collection name is required."));
    if (_index) {
        QList<int> songs = kind == QLatin1String("album") ? _index->albumSongs(key, name, artist)
            : kind == QLatin1String("artist")              ? _index->artistSongs(name)
                                                           : _index->genreSongs(name);
        QString sortKey = request.sort;
        if (sortKey.isEmpty() && kind != QLatin1String("album"))
            sortKey = QStringLiteral("date");
        _index->sortSongs(songs, LibraryIndex::parseSort(sortKey), request.desc);
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::SongsPage;
        reply.songs = _index->songRecords(songs, offset, limit);
        reply.total = int(songs.size());
        reply.hasTotal = true;
        reply.offset = offset;
        reply.hasOffset = true;
        reply.hasSource = true;
        reply.source = QStringLiteral("index");
        if (kind == QLatin1String("artist")) {
            reply.hasAlbums = true;
            reply.albums = _index->artistAlbumList(name);
        }
        return reply;
    }
    const QString tag = kind == QLatin1String("album") ? QStringLiteral("album") : kind;
    QList<QPair<QString, QString>> conditions = {{tag, name}};
    if (kind == QLatin1String("album") && !artist.isEmpty())
        conditions.append({QStringLiteral("albumartist"), artist});
    bool filterOk = false;
    const QStringList filterArgs = buildFilterArgs(conditions, QStringLiteral("=="), &filterOk);
    if (!filterOk)
        return failNow(QStringLiteral("invalid-argument"), QStringLiteral("Invalid collection."));
    _client.execQuery(QStringLiteral("find"),
                      filterArgs + QStringList{QStringLiteral("window"), buildRange(offset, offset + limit)},
                      [finish, offset, limit, kind](const Response &response) {
        if (!response.ok) {
            finish(QueueLibraryReply::failure(codeForError(response.error), response.error.describe()));
            return;
        }
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::SongsPage;
        reply.songs = recordsFromEntries(response.entries, {QStringLiteral("file")});
        reply.total = reply.songs.size() >= limit ? -1 : int(offset + reply.songs.size());
        reply.hasTotal = true;
        reply.offset = offset;
        reply.hasOffset = true;
        reply.hasSource = true;
        reply.source = QStringLiteral("mpd");
        if (kind == QLatin1String("artist")) {
            reply.hasAlbums = true;
            QSet<QString> seen;
            for (const MpdRecord &song : reply.songs) {
                const QString album = recordString(song, QStringLiteral("album"));
                if (album.isEmpty() || seen.contains(album))
                    continue;
                seen.insert(album);
                MpdAlbum entry;
                entry.key = QString();
                entry.album = album;
                entry.hasArtist = false;
                entry.hasDetails = false;
                reply.albums.append(entry);
            }
        }
        finish(reply);
    }, request.replaceKey, 16 * 1024 * 1024);
    return QueueLibraryReply::pendingReply();
}

// Loads a stored playlist: "replace" and "play" clear the queue first,
// "append" re-adds the files in batches so the number added is known.
QueueLibraryReply Service::loadPlaylist(const QueueLibraryRequest &request, const QueueLibraryDone &finish)
{
    const QString name = request.name;
    const QString mode = request.mode.isEmpty() ? QStringLiteral("replace") : request.mode;
    if (name.isEmpty())
        return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A playlist name is required."));
    if (mode == QLatin1String("append")) {
        _client.exec(QStringLiteral("listplaylistinfo"), {name},
                     [this, finish](const Response &response) {
                         if (!response.ok) {
                             finish(QueueLibraryReply::failure(codeForError(response.error),
                                                               response.error.describe()));
                             return;
                         }
                         QStringList files;
                         for (const Entries &record : splitRecords(response.entries, {QStringLiteral("file")}))
                             files.append(firstValue(record, QStringLiteral("file")));
                         auto step = std::make_shared<std::function<void(int)>>();
                         auto added = std::make_shared<int>(0);
                         *step = [this, files, step, added, finish](int at) {
                             if (at >= files.size()) {
                                 requestRefresh(FragQueueVer | FragStatus | FragCurrentSong | FragNextSong);
                                 QueueLibraryReply reply = objectReply();
                                 mpdRecordAddNumber(reply.object, QStringLiteral("added"), *added);
                                 finish(reply);
                                 return;
                             }
                             QList<QStringList> commands;
                             const int end = qMin(at + 100, int(files.size()));
                             for (int i = at; i < end; ++i)
                                 commands.append({QStringLiteral("add"), files.at(i)});
                             const int batchCount = int(commands.size());
                             _client.execBatch(commands,
                                               [step, added, end, batchCount](bool ok,
                                                                              const QList<Response> &results,
                                                                              const Error &) {
                                                   if (ok)
                                                       *added += batchCount;
                                                   else
                                                       *added += int(results.size());
                                                   (*step)(end);
                                               });
                         };
                         (*step)(0);
                     });
        return QueueLibraryReply::pendingReply();
    }
    QStringList args = {name};
    if (request.offset >= 0)
        args.append(buildRange(request.offset, request.limit >= 0 ? request.offset + request.limit : -1));
    auto doLoad = [this, finish, mode, args] {
        _client.exec(QStringLiteral("load"), args,
                     [this, finish, mode](const Response &response) {
                         if (!response.ok) {
                             finish(QueueLibraryReply::failure(codeForError(response.error),
                                                               response.error.describe()));
                             return;
                         }
                         if (mode != QLatin1String("play")) {
                             requestRefresh(FragQueueVer | FragStatus | FragCurrentSong | FragNextSong);
                             finish(QueueLibraryReply());
                             return;
                         }
                         _client.exec(QStringLiteral("play"), {},
                                      [this, finish](const Response &playResponse) {
                                          requestRefresh(FragQueueVer | FragStatus | FragCurrentSong | FragNextSong);
                                          if (!playResponse.ok) {
                                              finish(QueueLibraryReply::failure(
                                                  codeForError(playResponse.error), playResponse.error.describe()));
                                              return;
                                          }
                                          finish(QueueLibraryReply());
                                      });
                     });
    };
    if (mode == QLatin1String("replace") || mode == QLatin1String("play")) {
        _client.exec(QStringLiteral("clear"), {},
                     [finish, doLoad](const Response &response) {
                         if (!response.ok) {
                             finish(QueueLibraryReply::failure(codeForError(response.error),
                                                               response.error.describe()));
                             return;
                         }
                         doLoad();
                     });
    } else {
        doLoad();
    }
    return QueueLibraryReply::pendingReply();
}

// Clears the queue but keeps the playing song: removes what follows it, then
// what precedes it. A stopped player has nothing to keep and is cleared whole.
QueueLibraryReply Service::clearAroundCurrent(const QueueLibraryDone &finish)
{
    _client.exec(QStringLiteral("status"), {}, [this, finish](const Response &response) {
        if (!response.ok) {
            finish(QueueLibraryReply::failure(codeForError(response.error), response.error.describe()));
            return;
        }
        const QString state = firstValue(response.entries, QStringLiteral("state"));
        const int pos = intValue(response.entries, QStringLiteral("song"), -1);
        const int length = intValue(response.entries, QStringLiteral("playlistlength"), 0);
        if (state == QLatin1String("stop") || pos < 0) {
            _client.exec(QStringLiteral("clear"), {}, [this, finish](const Response &clearResponse) {
                if (clearResponse.ok)
                    requestRefresh(FragMutationBasic);
                if (!clearResponse.ok) {
                    finish(QueueLibraryReply::failure(codeForError(clearResponse.error),
                                                      clearResponse.error.describe()));
                    return;
                }
                QueueLibraryReply reply = objectReply();
                reply.object = mpdRecordFromEntries(clearResponse.entries);
                finish(reply);
            });
            return;
        }
        QList<QStringList> deletes;
        if (pos + 1 < length)
            deletes.append({QStringLiteral("delete"), buildRange(pos + 1, -1)});
        if (pos > 0)
            deletes.append({QStringLiteral("delete"), buildRange(0, pos)});
        if (deletes.isEmpty()) {
            QueueLibraryReply reply = objectReply();
            mpdRecordAddNumber(reply.object, QStringLiteral("removed"), 0);
            finish(reply);
            return;
        }
        const int removed = length - 1;
        _client.execBatch(deletes, [this, finish, removed](bool ok, const QList<Response> &,
                                                           const Error &error) {
            if (ok)
                requestRefresh(FragMutationBasic);
            if (!ok) {
                finish(QueueLibraryReply::failure(codeForError(error), error.describe()));
                return;
            }
            QueueLibraryReply reply = objectReply();
            mpdRecordAddNumber(reply.object, QStringLiteral("removed"), removed);
            finish(reply);
        });
    });
    return QueueLibraryReply::pendingReply();
}

QueueLibraryReply Service::handleQueueLibrary(const QueueLibraryRequest &request, const QJsonValue &id)
{
    // A command either returns its reply here, or returns a pending reply and
    // answers through this once MPD has responded.
    const auto finish = [this, id](const QueueLibraryReply &reply) {
        if (_qlResponder && !reply.pending)
            _qlResponder(id, reply);
    };
    // Lists can be long, so songs get a larger reply limit. startKeys are the
    // fields that begin a new song in the response.
    const auto runSongs = [this](const QString &verb, const QStringList &args, Client::Lane lane,
                                 const QStringList &startKeys, const QString &replaceKey,
                                 const QueueLibraryDone &done) {
        auto cb = [done, startKeys](const Response &response) {
            if (!done)
                return;
            if (!response.ok) {
                done(QueueLibraryReply::failure(codeForError(response.error), response.error.describe()));
                return;
            }
            QueueLibraryReply reply;
            reply.kind = QueueLibraryReplyKind::Songs;
            reply.songs = recordsFromEntries(response.entries, startKeys);
            done(reply);
        };
        if (lane == Client::Lane::Query)
            _client.execQuery(verb, args, cb, replaceKey, 8 * 1024 * 1024);
        else
            _client.exec(verb, args, cb, Client::Lane::Control, replaceKey, 8 * 1024 * 1024);
    };
    // Changes that MPD does not answer with data refresh the parts of the
    // state named by mask.
    const auto runThenRefresh = [this](const QString &verb, const QStringList &args, quint32 mask,
                                       const QueueLibraryDone &done) {
        _client.exec(verb, args, [this, done, mask](const Response &response) {
            if (response.ok)
                requestRefresh(mask);
            if (!done)
                return;
            if (!response.ok) {
                done(QueueLibraryReply::failure(codeForError(response.error), response.error.describe()));
                return;
            }
            QueueLibraryReply reply;
            reply.kind = QueueLibraryReplyKind::Object;
            reply.object = mpdRecordFromEntries(response.entries);
            done(reply);
        });
    };

    switch (request.command) {
    // Queue reads (Query lane; supersede-able by replaceKey).
    case QueueLibraryCommand::Playlist: {
        const int offset = qBound(0, request.offset, 1000000000);
        const int limit = limitFor(request, 200);
        runSongs(QStringLiteral("playlistinfo"), {buildRange(offset, offset + limit)}, Q,
                 {QStringLiteral("file")}, request.replaceKey, finish);
        return QueueLibraryReply::pendingReply();
    }
    case QueueLibraryCommand::PlaylistChanges: {
        const int version = request.version;
        const int offset = qBound(0, request.offset, 1000000000);
        const int limit = limitFor(request, 200);
        if (_client.capabilitiesKnown() && !_client.hasCapability(QStringLiteral("plchanges")))
            return failNow(QStringLiteral("unsupported-command"),
                           QStringLiteral("This MPD server has no plchanges command."));
        const QList<QStringList> batch = {
            {QStringLiteral("status")},
            {QStringLiteral("plchanges"), QString::number(version), buildRange(offset, offset + limit)},
        };
        _client.execBatch(batch, [finish, version](bool ok, const QList<Response> &results,
                                                   const Error &error) {
            if (!ok || results.size() < 2) {
                finish(QueueLibraryReply::failure(codeForError(error), error.describe()));
                return;
            }
            QueueLibraryReply reply;
            reply.kind = QueueLibraryReplyKind::PlaylistChanges;
            reply.songs = recordsFromEntries(results.at(1).entries, {QStringLiteral("file")});
            reply.version = intValue(results.at(0).entries, QStringLiteral("playlist"), version);
            reply.length = intValue(results.at(0).entries, QStringLiteral("playlistlength"), -1);
            finish(reply);
        }, Q, 8 * 1024 * 1024);
        return QueueLibraryReply::pendingReply();
    }
    case QueueLibraryCommand::PlaylistId: {
        if (request.songId < 0)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A song id is required."));
        runSongs(QStringLiteral("playlistid"), {QString::number(request.songId)}, Q,
                 {QStringLiteral("file")}, {}, finish);
        return QueueLibraryReply::pendingReply();
    }
    case QueueLibraryCommand::RecentTracks:
        return recentTracks(request, finish);
    case QueueLibraryCommand::RecentlyPlayed:
        return recentlyPlayed(request, finish);

    // Queue mutations (Control lane).
    case QueueLibraryCommand::Add:
        if (request.uri.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A URI is required."));
        runRecord(QStringLiteral("add"), {request.uri}, Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    case QueueLibraryCommand::AddId:
    case QueueLibraryCommand::Insert: {
        if (request.uri.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A URI is required."));
        QStringList args = {request.uri};
        if (request.position >= 0)
            args.append(QString::number(request.position));
        runRecord(QStringLiteral("addid"), args, Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    }
    case QueueLibraryCommand::InsertId:
        return insertAfterId(request, finish);
    case QueueLibraryCommand::DeleteAt:
        runRecord(QStringLiteral("delete"), {QString::number(request.pos)}, Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    case QueueLibraryCommand::DeleteId:
        if (request.songId < 0)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A song id is required."));
        runRecord(QStringLiteral("deleteid"), {QString::number(request.songId)}, Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    case QueueLibraryCommand::MovePos:
        runRecord(QStringLiteral("move"), {QString::number(request.fromPos), QString::number(request.toPos)},
                  Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    case QueueLibraryCommand::MoveId:
        runRecord(QStringLiteral("moveid"), {QString::number(request.fromId), QString::number(request.toId)},
                  Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    case QueueLibraryCommand::SwapId:
        runRecord(QStringLiteral("swapid"), {QString::number(request.id1), QString::number(request.id2)},
                  Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    case QueueLibraryCommand::ClearQueue:
        runRecord(QStringLiteral("clear"), {}, Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    case QueueLibraryCommand::ShuffleQueue: {
        QStringList args;
        if (request.shuffleFrom >= 0)
            args = {buildRange(request.shuffleFrom, request.shuffleTo)};
        runRecord(QStringLiteral("shuffle"), args, Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    }
    case QueueLibraryCommand::AddTag: {
        if (request.tag.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A tag is required."));
        if (request.songId < 0)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A song id is required."));
        runRecord(QStringLiteral("addtagid"),
                  {QString::number(request.songId), request.tag, request.value},
                  Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    }
    case QueueLibraryCommand::ClearTag: {
        if (request.songId < 0)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A song id is required."));
        QStringList args = {QString::number(request.songId)};
        if (!request.tag.isEmpty())
            args.append(request.tag);
        runRecord(QStringLiteral("cleartagid"), args, Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    }
    case QueueLibraryCommand::AddMany:
        return addMany(request, finish);
    case QueueLibraryCommand::SearchAdd:
        return searchAdd(request, finish);

    // Library index commands.
    case QueueLibraryCommand::LibraryStatus: {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::LibraryStatus;
        reply.status = libraryStatus();
        return reply;
    }
    case QueueLibraryCommand::LibrarySearch:
        return librarySearch(request, finish);
    case QueueLibraryCommand::LibraryTracks: {
        if (!_index) {
            const int offset = qBound(0, request.offset, 1000000000);
            const int limit = limitFor(request, 200);
            runSongs(QStringLiteral("search"),
                     {QStringLiteral("(base '')"), QStringLiteral("window"),
                      buildRange(offset, offset + limit)},
                     Q, {QStringLiteral("file")}, request.replaceKey, finish);
            return QueueLibraryReply::pendingReply();
        }
        const int offset = qBound(0, request.offset, 1000000000);
        const int limit = limitFor(request, 200);
        QList<int> all = _index->allSongs();
        const LibraryIndex::Sort sort = LibraryIndex::parseSort(request.sort);
        _index->sortSongs(all, sort, request.desc);
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::SongsPage;
        reply.songs = _index->songRecords(all, offset, limit);
        reply.total = int(all.size());
        reply.hasTotal = true;
        reply.offset = offset;
        reply.hasOffset = true;
        reply.sorted = sort != LibraryIndex::Sort::None;
        reply.hasSorted = true;
        reply.hasSource = true;
        reply.source = QStringLiteral("index");
        return reply;
    }
    case QueueLibraryCommand::LibraryAlbums:
        return libraryAlbums(request, finish);
    case QueueLibraryCommand::LibraryArtists:
    case QueueLibraryCommand::LibraryGenres:
        return libraryNames(request, finish);
    case QueueLibraryCommand::Collection:
        return collection(request, finish);

    // Queue window and bulk mutations.
    case QueueLibraryCommand::QueueWindow: {
        const int offset = qBound(0, request.offset, 1000000000);
        const int limit = limitFor(request, 200);
        const QList<QStringList> batch = {
            {QStringLiteral("status")},
            {QStringLiteral("playlistinfo"), buildRange(offset, offset + limit)},
        };
        _client.execBatch(batch, [finish, offset](bool ok, const QList<Response> &results,
                                                  const Error &error) {
            if (!ok || results.size() < 2) {
                finish(QueueLibraryReply::failure(codeForError(error), error.describe()));
                return;
            }
            const Entries &status = results.at(0).entries;
            QueueLibraryReply reply;
            reply.kind = QueueLibraryReplyKind::QueueWindow;
            reply.songs = recordsFromEntries(results.at(1).entries, {QStringLiteral("file")});
            reply.offset = offset;
            reply.version = intValue(status, QStringLiteral("playlist"), -1);
            reply.length = intValue(status, QStringLiteral("playlistlength"), 0);
            reply.currentId = intValue(status, QStringLiteral("songid"), -1);
            reply.currentPos = intValue(status, QStringLiteral("song"), -1);
            finish(reply);
        }, Q, 8 * 1024 * 1024);
        return QueueLibraryReply::pendingReply();
    }
    case QueueLibraryCommand::QueueClear:
        if (request.keepCurrent)
            return clearAroundCurrent(finish);
        runThenRefresh(QStringLiteral("clear"), {}, FragMutationBasic, finish);
        return QueueLibraryReply::pendingReply();
    case QueueLibraryCommand::QueueRemove: {
        if (request.ids.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("Song ids are required."));
        if (request.ids.size() > 10000)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("Too many ids."));
        QList<QStringList> deletes;
        for (int songId : request.ids)
            deletes.append({QStringLiteral("deleteid"), QString::number(songId)});
        const int count = int(deletes.size());
        _client.execBatch(deletes, [this, finish, count](bool ok, const QList<Response> &,
                                                         const Error &error) {
            if (ok)
                requestRefresh(FragMutationBasic);
            if (!ok) {
                finish(QueueLibraryReply::failure(codeForError(error), error.describe()));
                return;
            }
            QueueLibraryReply reply = objectReply();
            mpdRecordAddNumber(reply.object, QStringLiteral("removed"), count);
            finish(reply);
        });
        return QueueLibraryReply::pendingReply();
    }
    case QueueLibraryCommand::QueueMove:
        if (request.songId < 0 || request.toPos < 0)
            return failNow(QStringLiteral("invalid-argument"),
                           QStringLiteral("A song id and target are required."));
        runThenRefresh(QStringLiteral("moveid"), {QString::number(request.songId), QString::number(request.toPos)},
                       FragMutationBasic, finish);
        return QueueLibraryReply::pendingReply();

    // Database search and browsing (Query lane).
    case QueueLibraryCommand::Search:
    case QueueLibraryCommand::Find: {
        const int offset = qBound(0, request.offset, 1000000000);
        const int limit = limitFor(request, 200);
        const QString tag = request.tag.isEmpty() ? QStringLiteral("any") : request.tag;
        const QString query = request.query;
        const QString op = request.command == QueueLibraryCommand::Find ? QStringLiteral("==")
                                                                         : QStringLiteral("contains");
        bool filterOk = false;
        const QStringList filterArgs = buildFilterArgs({{tag, query}}, op, &filterOk);
        if (!filterOk)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("Invalid search tag."));
        QStringList args = filterArgs;
        args.append(QStringLiteral("window"));
        args.append(buildRange(offset, offset + limit));
        runSongs(request.command == QueueLibraryCommand::Find ? QStringLiteral("find") : QStringLiteral("search"),
                 args, Q, {QStringLiteral("file")}, request.replaceKey, finish);
        return QueueLibraryReply::pendingReply();
    }
    case QueueLibraryCommand::SearchExpression: {
        if (request.expression.trimmed().isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A filter expression is required."));
        const int offset = qBound(0, request.offset, 1000000000);
        const int limit = limitFor(request, 200);
        runSongs(QStringLiteral("search"),
                 {request.expression, QStringLiteral("window"), buildRange(offset, offset + limit)},
                 Q, {QStringLiteral("file")}, request.replaceKey, finish);
        return QueueLibraryReply::pendingReply();
    }
    case QueueLibraryCommand::LibraryList: {
        const QString kind = request.kind;
        static const QRegularExpression tagRe(QStringLiteral("^[A-Za-z][A-Za-z0-9_]*$"));
        if (!tagRe.match(kind).hasMatch())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("Invalid list kind."));
        QStringList args = {kind};
        if (!request.group.isEmpty())
            args.append(request.group);
        _client.execQuery(QStringLiteral("list"), args, [finish, kind](const Response &response) {
            if (!response.ok) {
                finish(QueueLibraryReply::failure(codeForError(response.error), response.error.describe()));
                return;
            }
            QueueLibraryReply reply;
            reply.kind = QueueLibraryReplyKind::Values;
            for (const auto &pair : response.entries) {
                if (pair.first.compare(kind, Qt::CaseInsensitive) == 0)
                    reply.values.append(pair.second);
            }
            finish(reply);
        }, request.replaceKey);
        return QueueLibraryReply::pendingReply();
    }
    case QueueLibraryCommand::Lsinfo: {
        _client.execQuery(QStringLiteral("lsinfo"),
                          request.uri.isEmpty() ? QStringList{} : QStringList{request.uri},
                          [finish](const Response &response) {
                              if (!response.ok) {
                                  finish(QueueLibraryReply::failure(codeForError(response.error),
                                                                    response.error.describe()));
                                  return;
                              }
                              const QList<Entries> records = splitRecords(
                                  response.entries,
                                  {QStringLiteral("file"), QStringLiteral("directory"), QStringLiteral("playlist")});
                              QueueLibraryReply reply;
                              reply.kind = QueueLibraryReplyKind::Lsinfo;
                              for (const Entries &record : records) {
                                  const MpdRecord object = mpdRecordFromEntries(record);
                                  if (mpdRecordHasField(object, QStringLiteral("directory")))
                                      reply.directories.append(object);
                                  else if (mpdRecordHasField(object, QStringLiteral("playlist")))
                                      reply.lsinfoPlaylists.append(object);
                                  else
                                      reply.files.append(object);
                              }
                              finish(reply);
                          }, request.replaceKey);
        return QueueLibraryReply::pendingReply();
    }
    case QueueLibraryCommand::Count:
        if (request.tag.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A tag is required."));
        runRecord(QStringLiteral("count"), {request.tag, request.value}, Q, {}, finish);
        return QueueLibraryReply::pendingReply();
    case QueueLibraryCommand::UpdateDatabase:
        runRecord(QStringLiteral("update"),
                  request.uri.isEmpty() ? QStringList{} : QStringList{request.uri},
                  Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    case QueueLibraryCommand::RescanDatabase:
        runRecord(QStringLiteral("rescan"),
                  request.uri.isEmpty() ? QStringList{} : QStringList{request.uri},
                  Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();

    // Stored playlists.
    case QueueLibraryCommand::ListPlaylists:
        _client.execQuery(QStringLiteral("listplaylists"), {},
                          [finish](const Response &response) {
                              if (!response.ok) {
                                  finish(QueueLibraryReply::failure(codeForError(response.error),
                                                                    response.error.describe()));
                                  return;
                              }
                              QueueLibraryReply reply;
                              reply.kind = QueueLibraryReplyKind::Playlists;
                              for (const Entries &record : splitRecords(response.entries,
                                                                        {QStringLiteral("playlist")})) {
                                  MpdPlaylist playlist;
                                  playlist.name = firstValue(record, QStringLiteral("playlist"));
                                  playlist.lastModified = firstValue(record, QStringLiteral("last-modified"));
                                  reply.playlists.append(playlist);
                              }
                              finish(reply);
                          }, request.replaceKey);
        return QueueLibraryReply::pendingReply();
    case QueueLibraryCommand::ListPlaylist: {
        if (request.name.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A playlist name is required."));
        const int offset = qBound(0, request.offset, 1000000000);
        const int limit = limitFor(request, 200);
        runSongs(QStringLiteral("listplaylistinfo"), {request.name, buildRange(offset, offset + limit)}, Q,
                 {QStringLiteral("file")}, request.replaceKey, finish);
        return QueueLibraryReply::pendingReply();
    }
    case QueueLibraryCommand::LoadPlaylist:
        return loadPlaylist(request, finish);
    case QueueLibraryCommand::SavePlaylist:
        if (request.name.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A playlist name is required."));
        runRecord(QStringLiteral("save"), {request.name}, Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    case QueueLibraryCommand::RenamePlaylist:
        if (request.fromName.isEmpty() || request.toName.isEmpty())
            return failNow(QStringLiteral("invalid-argument"),
                           QStringLiteral("Both playlist names are required."));
        runRecord(QStringLiteral("rename"), {request.fromName, request.toName}, Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    case QueueLibraryCommand::DeletePlaylist:
        if (request.name.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A playlist name is required."));
        runRecord(QStringLiteral("rm"), {request.name}, Client::Lane::Control, {}, finish);
        return QueueLibraryReply::pendingReply();
    case QueueLibraryCommand::Unknown:
        break;
    }
    return failNow(QStringLiteral("unknown-command"),
                   QStringLiteral("Unknown command: %1").arg(request.rawCommand));
}

} // namespace vb::mpd
