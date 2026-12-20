#include "backendtypes.h"

#include <QJSEngine>
#include <QJsonArray>
#include <QMetaType>
#include <QSet>

#include <cmath>

namespace vb::mpd {

namespace {

int defaultLimit(QueueLibraryCommand command)
{
    if (command == QueueLibraryCommand::RecentTracks || command == QueueLibraryCommand::RecentlyPlayed)
        return 8;
    if (command == QueueLibraryCommand::Collection)
        return 2000;
    if (command == QueueLibraryCommand::LoadPlaylist)
        return -1;
    return 200;
}

QString stringField(const QJsonObject &object, const QString &key, const QString &fallback = {})
{
    return object.value(key).toString(fallback);
}

int intField(const QJsonObject &object, const QString &key, int fallback = 0)
{
    return int(qRound(object.value(key).toDouble(fallback)));
}

QString stringField(const QVariantMap &args, const QString &key, const QString &fallback = {})
{
    const auto it = args.constFind(key);
    if (it == args.constEnd())
        return fallback;
    if (it.value().typeId() != QMetaType::QString)
        return fallback;
    return it.value().toString();
}

int intField(const QVariantMap &args, const QString &key, int fallback = 0)
{
    const auto it = args.constFind(key);
    if (it == args.constEnd())
        return fallback;
    bool numeric = false;
    switch (it.value().typeId()) {
    case QMetaType::Int:
    case QMetaType::UInt:
    case QMetaType::LongLong:
    case QMetaType::ULongLong:
    case QMetaType::Double:
    case QMetaType::Float:
        numeric = true;
        break;
    default:
        break;
    }
    return numeric ? int(qRound(it.value().toDouble())) : fallback;
}

bool boolField(const QJsonObject &object, const QString &key, bool fallback = false)
{
    return object.value(key).toBool(fallback);
}

bool boolField(const QVariantMap &args, const QString &key, bool fallback = false)
{
    const auto it = args.constFind(key);
    if (it == args.constEnd() || it.value().typeId() != QMetaType::Bool)
        return fallback;
    return it.value().toBool();
}

QStringList stringListFromJson(const QJsonValue &value)
{
    QStringList out;
    for (const QJsonValue &entry : value.toArray())
        out.append(entry.toString());
    return out;
}

QStringList stringListFromVariant(const QVariant &value)
{
    QStringList out;
    if (value.typeId() != QMetaType::QVariantList)
        return out;
    for (const QVariant &entry : value.toList())
        out.append(entry.toString());
    return out;
}

QVector<int> intListFromJson(const QJsonValue &value)
{
    QVector<int> out;
    for (const QJsonValue &entry : value.toArray()) {
        const int id = int(qRound(entry.toDouble(-1)));
        if (id >= 0)
            out.append(id);
    }
    return out;
}

QVector<int> intListFromVariant(const QVariant &value)
{
    QVector<int> out;
    if (value.typeId() != QMetaType::QVariantList)
        return out;
    for (const QVariant &entry : value.toList()) {
        const int id = int(qRound(entry.toDouble()));
        if (id >= 0)
            out.append(id);
    }
    return out;
}

void readCommonFields(QueueLibraryRequest &r, const QJsonObject &object)
{
    r.replaceKey = stringField(object, QStringLiteral("replaceKey"));
    r.uri = stringField(object, QStringLiteral("uri"));
    r.tag = stringField(object, QStringLiteral("tag"));
    r.value = stringField(object, QStringLiteral("value"));
    r.query = stringField(object, QStringLiteral("query"));
    r.expression = stringField(object, QStringLiteral("expression"));
    r.kind = stringField(object, QStringLiteral("kind"));
    r.name = stringField(object, QStringLiteral("name"));
    r.artist = stringField(object, QStringLiteral("artist"));
    r.key = stringField(object, QStringLiteral("key"));
    r.filter = stringField(object, QStringLiteral("filter"));
    r.sort = stringField(object, QStringLiteral("sort"));
    r.group = stringField(object, QStringLiteral("group"));
    r.mode = stringField(object, QStringLiteral("mode"));
    r.fromName = stringField(object, QStringLiteral("from"));
    r.toName = stringField(object, QStringLiteral("to"));

    r.offset = intField(object, QStringLiteral("offset"),
                        r.command == QueueLibraryCommand::LoadPlaylist ? -1 : 0);
    r.hasLimit = object.contains(QStringLiteral("limit"));
    r.limit = intField(object, QStringLiteral("limit"), defaultLimit(r.command));
    r.version = intField(object, QStringLiteral("version"), 0);
    r.songId = intField(object, QStringLiteral("songId"), -1);
    r.position = intField(object, QStringLiteral("position"), -1);
    r.afterId = intField(object, QStringLiteral("afterId"), -1);
    r.pos = intField(object, QStringLiteral("pos"), -1);
    r.fromPos = intField(object, QStringLiteral("from"), -1);
    r.toPos = intField(object, QStringLiteral("to"), -1);
    r.fromId = intField(object, QStringLiteral("fromId"), -1);
    r.toId = intField(object, QStringLiteral("toId"), -1);
    r.id1 = intField(object, QStringLiteral("id1"), -1);
    r.id2 = intField(object, QStringLiteral("id2"), -1);
    if (r.command == QueueLibraryCommand::ShuffleQueue) {
        r.shuffleFrom = intField(object, QStringLiteral("from"), -1);
        r.shuffleTo = intField(object, QStringLiteral("to"), -1);
    }

    if (r.command == QueueLibraryCommand::AddMany)
        r.uris = stringListFromJson(object.value(QStringLiteral("uris")));
    if (r.command == QueueLibraryCommand::QueueRemove)
        r.ids = intListFromJson(object.value(QStringLiteral("ids")));
    r.playFirst = boolField(object, QStringLiteral("playFirst"), false);
    r.desc = boolField(object, QStringLiteral("desc"), false);
    r.keepCurrent = boolField(object, QStringLiteral("keepCurrent"), false);
}

void readCommonFields(QueueLibraryRequest &r, const QVariantMap &args)
{
    r.replaceKey = stringField(args, QStringLiteral("replaceKey"));
    r.uri = stringField(args, QStringLiteral("uri"));
    r.tag = stringField(args, QStringLiteral("tag"));
    r.value = stringField(args, QStringLiteral("value"));
    r.query = stringField(args, QStringLiteral("query"));
    r.expression = stringField(args, QStringLiteral("expression"));
    r.kind = stringField(args, QStringLiteral("kind"));
    r.name = stringField(args, QStringLiteral("name"));
    r.artist = stringField(args, QStringLiteral("artist"));
    r.key = stringField(args, QStringLiteral("key"));
    r.filter = stringField(args, QStringLiteral("filter"));
    r.sort = stringField(args, QStringLiteral("sort"));
    r.group = stringField(args, QStringLiteral("group"));
    r.mode = stringField(args, QStringLiteral("mode"));
    r.fromName = stringField(args, QStringLiteral("from"));
    r.toName = stringField(args, QStringLiteral("to"));

    r.offset = intField(args, QStringLiteral("offset"),
                        r.command == QueueLibraryCommand::LoadPlaylist ? -1 : 0);
    r.hasLimit = args.contains(QStringLiteral("limit"));
    r.limit = intField(args, QStringLiteral("limit"), defaultLimit(r.command));
    r.version = intField(args, QStringLiteral("version"), 0);
    r.songId = intField(args, QStringLiteral("songId"), -1);
    r.position = intField(args, QStringLiteral("position"), -1);
    r.afterId = intField(args, QStringLiteral("afterId"), -1);
    r.pos = intField(args, QStringLiteral("pos"), -1);
    r.fromPos = intField(args, QStringLiteral("from"), -1);
    r.toPos = intField(args, QStringLiteral("to"), -1);
    r.fromId = intField(args, QStringLiteral("fromId"), -1);
    r.toId = intField(args, QStringLiteral("toId"), -1);
    r.id1 = intField(args, QStringLiteral("id1"), -1);
    r.id2 = intField(args, QStringLiteral("id2"), -1);
    if (r.command == QueueLibraryCommand::ShuffleQueue) {
        r.shuffleFrom = intField(args, QStringLiteral("from"), -1);
        r.shuffleTo = intField(args, QStringLiteral("to"), -1);
    }

    if (r.command == QueueLibraryCommand::AddMany) {
        const auto it = args.constFind(QStringLiteral("uris"));
        if (it != args.constEnd())
            r.uris = stringListFromVariant(it.value());
    }
    if (r.command == QueueLibraryCommand::QueueRemove) {
        const auto it = args.constFind(QStringLiteral("ids"));
        if (it != args.constEnd())
            r.ids = intListFromVariant(it.value());
    }
    r.playFirst = boolField(args, QStringLiteral("playFirst"), false);
    r.desc = boolField(args, QStringLiteral("desc"), false);
    r.keepCurrent = boolField(args, QStringLiteral("keepCurrent"), false);
}

QJsonValue valueToJson(const MpdValue &value)
{
    return value.number ? QJsonValue(value.numeric) : QJsonValue(value.text);
}

QJSValue valueToJs(QJSEngine *engine, const MpdValue &value)
{
    return value.number ? QJSValue(value.numeric) : QJSValue(value.text);
}

QJsonArray recordsToJsonArray(const QVector<MpdRecord> &records)
{
    QJsonArray out;
    for (const MpdRecord &record : records)
        out.append(mpdRecordToJsonObject(record));
    return out;
}

QJSValue recordsToJsArray(QJSEngine *engine, const QVector<MpdRecord> &records)
{
    QJSValue out = engine->newArray(static_cast<uint>(records.size()));
    for (qsizetype i = 0; i < records.size(); ++i)
        out.setProperty(static_cast<quint32>(i), mpdRecordToJsValue(engine, records.at(i)));
    return out;
}

QJsonObject albumToJson(const MpdAlbum &album)
{
    QJsonObject out;
    out.insert(QStringLiteral("key"), album.key);
    out.insert(QStringLiteral("album"), album.album);
    if (album.hasArtist)
        out.insert(QStringLiteral("artist"), album.artist);
    if (album.hasDetails) {
        out.insert(QStringLiteral("year"), album.year);
        out.insert(QStringLiteral("tracks"), album.tracks);
        out.insert(QStringLiteral("duration"), album.duration);
        out.insert(QStringLiteral("addedMs"), double(album.addedMs));
        out.insert(QStringLiteral("uri"), album.uri);
    }
    return out;
}

QJSValue albumToJs(QJSEngine *engine, const MpdAlbum &album)
{
    QJSValue out = engine->newObject();
    out.setProperty(QStringLiteral("key"), QJSValue(album.key));
    out.setProperty(QStringLiteral("album"), QJSValue(album.album));
    if (album.hasArtist)
        out.setProperty(QStringLiteral("artist"), QJSValue(album.artist));
    if (album.hasDetails) {
        out.setProperty(QStringLiteral("year"), QJSValue(album.year));
        out.setProperty(QStringLiteral("tracks"), QJSValue(album.tracks));
        out.setProperty(QStringLiteral("duration"), QJSValue(album.duration));
        out.setProperty(QStringLiteral("addedMs"), QJSValue(double(album.addedMs)));
        out.setProperty(QStringLiteral("uri"), QJSValue(album.uri));
    }
    return out;
}

QJsonArray albumsToJsonArray(const QVector<MpdAlbum> &albums)
{
    QJsonArray out;
    for (const MpdAlbum &album : albums)
        out.append(albumToJson(album));
    return out;
}

QJSValue albumsToJsArray(QJSEngine *engine, const QVector<MpdAlbum> &albums)
{
    QJSValue out = engine->newArray(static_cast<uint>(albums.size()));
    for (qsizetype i = 0; i < albums.size(); ++i)
        out.setProperty(static_cast<quint32>(i), albumToJs(engine, albums.at(i)));
    return out;
}

QJsonObject namedToJson(const MpdNamed &named)
{
    QJsonObject out;
    out.insert(QStringLiteral("name"), named.name);
    if (named.hasCounts) {
        out.insert(QStringLiteral("tracks"), named.tracks);
        out.insert(QStringLiteral("albums"), named.albums);
    }
    return out;
}

QJSValue namedToJs(QJSEngine *engine, const MpdNamed &named)
{
    QJSValue out = engine->newObject();
    out.setProperty(QStringLiteral("name"), QJSValue(named.name));
    if (named.hasCounts) {
        out.setProperty(QStringLiteral("tracks"), QJSValue(named.tracks));
        out.setProperty(QStringLiteral("albums"), QJSValue(named.albums));
    }
    return out;
}

QJsonObject playlistToJson(const MpdPlaylist &playlist)
{
    QJsonObject out;
    out.insert(QStringLiteral("name"), playlist.name);
    out.insert(QStringLiteral("lastModified"), playlist.lastModified);
    return out;
}

QJSValue playlistToJs(QJSEngine *engine, const MpdPlaylist &playlist)
{
    QJSValue out = engine->newObject();
    out.setProperty(QStringLiteral("name"), QJSValue(playlist.name));
    out.setProperty(QStringLiteral("lastModified"), QJSValue(playlist.lastModified));
    return out;
}

} // namespace

bool isQueueLibraryCommand(const QString &command)
{
    static const QSet<QString> commands = {
        QStringLiteral("playlist"), QStringLiteral("playlistChanges"), QStringLiteral("playlistId"),
        QStringLiteral("recentTracks"), QStringLiteral("recentlyPlayed"),
        QStringLiteral("add"), QStringLiteral("addId"), QStringLiteral("insert"), QStringLiteral("insertId"),
        QStringLiteral("deleteAt"), QStringLiteral("deleteId"), QStringLiteral("movePos"),
        QStringLiteral("moveId"), QStringLiteral("swapId"), QStringLiteral("clearQueue"),
        QStringLiteral("shuffleQueue"), QStringLiteral("addTag"), QStringLiteral("clearTag"),
        QStringLiteral("addMany"), QStringLiteral("searchAdd"),
        QStringLiteral("libraryStatus"), QStringLiteral("librarySearch"), QStringLiteral("libraryTracks"),
        QStringLiteral("libraryAlbums"), QStringLiteral("libraryArtists"), QStringLiteral("libraryGenres"),
        QStringLiteral("collection"), QStringLiteral("queueWindow"), QStringLiteral("queueClear"),
        QStringLiteral("queueRemove"), QStringLiteral("queueMove"),
        QStringLiteral("search"), QStringLiteral("find"), QStringLiteral("searchExpression"),
        QStringLiteral("libraryList"), QStringLiteral("lsinfo"), QStringLiteral("count"),
        QStringLiteral("updateDatabase"), QStringLiteral("rescanDatabase"),
        QStringLiteral("listPlaylists"), QStringLiteral("listPlaylist"), QStringLiteral("loadPlaylist"),
        QStringLiteral("savePlaylist"), QStringLiteral("renamePlaylist"), QStringLiteral("deletePlaylist"),
    };
    return commands.contains(command);
}

QueueLibraryCommand lookupCommand(const QString &command)
{
    static const QHash<QString, QueueLibraryCommand> map = {
        {QStringLiteral("playlist"), QueueLibraryCommand::Playlist},
        {QStringLiteral("playlistChanges"), QueueLibraryCommand::PlaylistChanges},
        {QStringLiteral("playlistId"), QueueLibraryCommand::PlaylistId},
        {QStringLiteral("recentTracks"), QueueLibraryCommand::RecentTracks},
        {QStringLiteral("recentlyPlayed"), QueueLibraryCommand::RecentlyPlayed},
        {QStringLiteral("add"), QueueLibraryCommand::Add},
        {QStringLiteral("addId"), QueueLibraryCommand::AddId},
        {QStringLiteral("insert"), QueueLibraryCommand::Insert},
        {QStringLiteral("insertId"), QueueLibraryCommand::InsertId},
        {QStringLiteral("deleteAt"), QueueLibraryCommand::DeleteAt},
        {QStringLiteral("deleteId"), QueueLibraryCommand::DeleteId},
        {QStringLiteral("movePos"), QueueLibraryCommand::MovePos},
        {QStringLiteral("moveId"), QueueLibraryCommand::MoveId},
        {QStringLiteral("swapId"), QueueLibraryCommand::SwapId},
        {QStringLiteral("clearQueue"), QueueLibraryCommand::ClearQueue},
        {QStringLiteral("shuffleQueue"), QueueLibraryCommand::ShuffleQueue},
        {QStringLiteral("addTag"), QueueLibraryCommand::AddTag},
        {QStringLiteral("clearTag"), QueueLibraryCommand::ClearTag},
        {QStringLiteral("addMany"), QueueLibraryCommand::AddMany},
        {QStringLiteral("searchAdd"), QueueLibraryCommand::SearchAdd},
        {QStringLiteral("libraryStatus"), QueueLibraryCommand::LibraryStatus},
        {QStringLiteral("librarySearch"), QueueLibraryCommand::LibrarySearch},
        {QStringLiteral("libraryTracks"), QueueLibraryCommand::LibraryTracks},
        {QStringLiteral("libraryAlbums"), QueueLibraryCommand::LibraryAlbums},
        {QStringLiteral("libraryArtists"), QueueLibraryCommand::LibraryArtists},
        {QStringLiteral("libraryGenres"), QueueLibraryCommand::LibraryGenres},
        {QStringLiteral("collection"), QueueLibraryCommand::Collection},
        {QStringLiteral("queueWindow"), QueueLibraryCommand::QueueWindow},
        {QStringLiteral("queueClear"), QueueLibraryCommand::QueueClear},
        {QStringLiteral("queueRemove"), QueueLibraryCommand::QueueRemove},
        {QStringLiteral("queueMove"), QueueLibraryCommand::QueueMove},
        {QStringLiteral("search"), QueueLibraryCommand::Search},
        {QStringLiteral("find"), QueueLibraryCommand::Find},
        {QStringLiteral("searchExpression"), QueueLibraryCommand::SearchExpression},
        {QStringLiteral("libraryList"), QueueLibraryCommand::LibraryList},
        {QStringLiteral("lsinfo"), QueueLibraryCommand::Lsinfo},
        {QStringLiteral("count"), QueueLibraryCommand::Count},
        {QStringLiteral("updateDatabase"), QueueLibraryCommand::UpdateDatabase},
        {QStringLiteral("rescanDatabase"), QueueLibraryCommand::RescanDatabase},
        {QStringLiteral("listPlaylists"), QueueLibraryCommand::ListPlaylists},
        {QStringLiteral("listPlaylist"), QueueLibraryCommand::ListPlaylist},
        {QStringLiteral("loadPlaylist"), QueueLibraryCommand::LoadPlaylist},
        {QStringLiteral("savePlaylist"), QueueLibraryCommand::SavePlaylist},
        {QStringLiteral("renamePlaylist"), QueueLibraryCommand::RenamePlaylist},
        {QStringLiteral("deletePlaylist"), QueueLibraryCommand::DeletePlaylist},
    };
    return map.value(command, QueueLibraryCommand::Unknown);
}

QueueLibraryRequest queueLibraryRequestFromJson(const QJsonObject &request)
{
    QueueLibraryRequest r;
    r.rawCommand = request.value(QStringLiteral("cmd")).toString();
    r.command = lookupCommand(r.rawCommand);
    r.id = request.value(QStringLiteral("id"));
    readCommonFields(r, request);
    return r;
}

QueueLibraryRequest queueLibraryRequestFromVariant(const QString &command, const QVariantMap &args)
{
    QueueLibraryRequest r;
    r.rawCommand = command;
    r.command = lookupCommand(command);
    readCommonFields(r, args);
    return r;
}

MpdRecord mpdRecordFromEntries(const Entries &entries)
{
    MpdRecord record;
    for (const auto &pair : entries) {
        const QString key = canonicalKey(pair.first);
        MpdValue value;
        if (isNumericEntryKey(key, pair.first)) {
            bool ok = false;
            const double number = pair.second.toDouble(&ok);
            if (ok) {
                value.number = true;
                value.numeric = number;
            } else {
                value.text = pair.second;
            }
        } else {
            value.text = pair.second;
        }
        int index = -1;
        for (int i = 0; i < record.fields.size(); ++i) {
            if (record.fields.at(i).key == key) {
                index = i;
                break;
            }
        }
        if (index < 0) {
            MpdField field;
            field.key = key;
            field.rawKeys.append(pair.first);
            field.values.append(value);
            record.fields.append(field);
        } else {
            record.fields[index].rawKeys.append(pair.first);
            record.fields[index].values.append(value);
        }
    }
    return record;
}

bool mpdRecordHasField(const MpdRecord &record, const QString &key)
{
    for (const MpdField &field : record.fields) {
        if (field.key == key)
            return true;
    }
    return false;
}

static void addFieldValue(MpdRecord &record, const QString &key, const MpdValue &value)
{
    for (MpdField &field : record.fields) {
        if (field.key == key) {
            field.values.append(value);
            return;
        }
    }
    MpdField field;
    field.key = key;
    field.values.append(value);
    record.fields.append(field);
}

void mpdRecordAddString(MpdRecord &record, const QString &key, const QString &value)
{
    MpdValue entry;
    entry.text = value;
    addFieldValue(record, key, entry);
}

void mpdRecordAddNumber(MpdRecord &record, const QString &key, double value)
{
    MpdValue entry;
    entry.number = true;
    entry.numeric = value;
    addFieldValue(record, key, entry);
}

QJsonObject mpdRecordToJsonObject(const MpdRecord &record)
{
    QJsonObject out;
    for (const MpdField &field : record.fields) {
        QJsonValue value;
        if (field.values.size() == 1) {
            value = valueToJson(field.values.first());
        } else {
            QJsonArray array;
            for (const MpdValue &entry : field.values)
                array.append(valueToJson(entry));
            value = array;
        }
        out.insert(field.key, value);
    }
    return out;
}

QJSValue mpdRecordToJsValue(QJSEngine *engine, const MpdRecord &record)
{
    if (engine == nullptr)
        return QJSValue();
    QJSValue out = engine->newObject();
    for (const MpdField &field : record.fields) {
        if (field.values.size() == 1) {
            out.setProperty(field.key, valueToJs(engine, field.values.first()));
            continue;
        }
        QJSValue array = engine->newArray(static_cast<uint>(field.values.size()));
        for (qsizetype i = 0; i < field.values.size(); ++i)
            array.setProperty(static_cast<quint32>(i), valueToJs(engine, field.values.at(i)));
        out.setProperty(field.key, array);
    }
    return out;
}

QJsonObject libraryStatusToJsonObject(const MpdLibraryStatus &status)
{
    QJsonObject out;
    out.insert(QStringLiteral("ready"), status.ready);
    out.insert(QStringLiteral("building"), status.building);
    out.insert(QStringLiteral("revision"), status.revision);
    if (status.hasCounts) {
        out.insert(QStringLiteral("songs"), status.songs);
        out.insert(QStringLiteral("albums"), status.albums);
        out.insert(QStringLiteral("artists"), status.artists);
        out.insert(QStringLiteral("genres"), status.genres);
        out.insert(QStringLiteral("buildMs"), status.buildMs);
    }
    if (!status.error.isEmpty())
        out.insert(QStringLiteral("error"), status.error);
    return out;
}

QJsonObject libraryEventToJsonObject(const MpdLibraryStatus &status)
{
    QJsonObject out = libraryStatusToJsonObject(status);
    out.insert(QStringLiteral("event"), QStringLiteral("library"));
    return out;
}

QJSValue libraryStatusToJsValue(QJSEngine *engine, const MpdLibraryStatus &status)
{
    if (engine == nullptr)
        return QJSValue();
    QJSValue out = engine->newObject();
    out.setProperty(QStringLiteral("ready"), QJSValue(status.ready));
    out.setProperty(QStringLiteral("building"), QJSValue(status.building));
    out.setProperty(QStringLiteral("revision"), QJSValue(status.revision));
    if (status.hasCounts) {
        out.setProperty(QStringLiteral("songs"), QJSValue(status.songs));
        out.setProperty(QStringLiteral("albums"), QJSValue(status.albums));
        out.setProperty(QStringLiteral("artists"), QJSValue(status.artists));
        out.setProperty(QStringLiteral("genres"), QJSValue(status.genres));
        out.setProperty(QStringLiteral("buildMs"), QJSValue(status.buildMs));
    }
    if (!status.error.isEmpty())
        out.setProperty(QStringLiteral("error"), QJSValue(status.error));
    return out;
}

QJSValue libraryEventToJsValue(QJSEngine *engine, const MpdLibraryStatus &status)
{
    if (engine == nullptr)
        return QJSValue();
    QJSValue out = libraryStatusToJsValue(engine, status);
    out.setProperty(QStringLiteral("event"), QJSValue(QStringLiteral("library")));
    return out;
}

QJsonObject queueLibraryReplyToJsonObject(const QueueLibraryReply &reply)
{
    QJsonObject out;
    switch (reply.kind) {
    case QueueLibraryReplyKind::Empty:
        return out;
    case QueueLibraryReplyKind::Object:
        return mpdRecordToJsonObject(reply.object);
    case QueueLibraryReplyKind::Songs:
        out.insert(QStringLiteral("songs"), recordsToJsonArray(reply.songs));
        return out;
    case QueueLibraryReplyKind::PlaylistChanges:
        out.insert(QStringLiteral("songs"), recordsToJsonArray(reply.songs));
        out.insert(QStringLiteral("version"), reply.version);
        out.insert(QStringLiteral("length"), reply.length);
        return out;
    case QueueLibraryReplyKind::RecentTracks:
        out.insert(QStringLiteral("songs"), recordsToJsonArray(reply.songs));
        out.insert(QStringLiteral("sorted"), reply.sorted);
        if (reply.hasSource)
            out.insert(QStringLiteral("source"), reply.source);
        return out;
    case QueueLibraryReplyKind::RecentlyPlayed:
        out.insert(QStringLiteral("songs"), recordsToJsonArray(reply.songs));
        out.insert(QStringLiteral("tracked"), reply.tracked);
        if (reply.hasComplete)
            out.insert(QStringLiteral("complete"), reply.complete);
        return out;
    case QueueLibraryReplyKind::LibraryStatus:
        return libraryStatusToJsonObject(reply.status);
    case QueueLibraryReplyKind::SongsPage:
        out.insert(QStringLiteral("songs"), recordsToJsonArray(reply.songs));
        if (reply.hasTotal)
            out.insert(QStringLiteral("total"), reply.total);
        if (reply.hasOffset)
            out.insert(QStringLiteral("offset"), reply.offset);
        if (reply.hasSorted)
            out.insert(QStringLiteral("sorted"), reply.sorted);
        if (reply.hasSource)
            out.insert(QStringLiteral("source"), reply.source);
        if (reply.hasAlbums)
            out.insert(QStringLiteral("albums"), albumsToJsonArray(reply.albums));
        return out;
    case QueueLibraryReplyKind::QueueWindow:
        out.insert(QStringLiteral("songs"), recordsToJsonArray(reply.songs));
        out.insert(QStringLiteral("offset"), reply.offset);
        out.insert(QStringLiteral("version"), reply.version);
        out.insert(QStringLiteral("length"), reply.length);
        out.insert(QStringLiteral("currentId"), reply.currentId);
        out.insert(QStringLiteral("currentPos"), reply.currentPos);
        return out;
    case QueueLibraryReplyKind::Albums:
        out.insert(QStringLiteral("albums"), albumsToJsonArray(reply.albums));
        out.insert(QStringLiteral("source"), reply.source);
        return out;
    case QueueLibraryReplyKind::Named: {
        QJsonArray array;
        for (const MpdNamed &named : reply.named)
            array.append(namedToJson(named));
        out.insert(reply.namedGenres ? QStringLiteral("genres") : QStringLiteral("artists"), array);
        out.insert(QStringLiteral("source"), reply.source);
        return out;
    }
    case QueueLibraryReplyKind::Values: {
        QJsonArray array;
        for (const QString &value : reply.values)
            array.append(value);
        out.insert(QStringLiteral("values"), array);
        return out;
    }
    case QueueLibraryReplyKind::Lsinfo:
        out.insert(QStringLiteral("files"), recordsToJsonArray(reply.files));
        out.insert(QStringLiteral("directories"), recordsToJsonArray(reply.directories));
        out.insert(QStringLiteral("playlists"), recordsToJsonArray(reply.lsinfoPlaylists));
        return out;
    case QueueLibraryReplyKind::Playlists: {
        QJsonArray array;
        for (const MpdPlaylist &playlist : reply.playlists)
            array.append(playlistToJson(playlist));
        out.insert(QStringLiteral("playlists"), array);
        return out;
    }
    }
    return out;
}

QJSValue queueLibraryReplyToJsValue(QJSEngine *engine, const QueueLibraryReply &reply)
{
    if (engine == nullptr)
        return QJSValue();
    QJSValue out = engine->newObject();
    switch (reply.kind) {
    case QueueLibraryReplyKind::Empty:
        return out;
    case QueueLibraryReplyKind::Object:
        return mpdRecordToJsValue(engine, reply.object);
    case QueueLibraryReplyKind::Songs:
        out.setProperty(QStringLiteral("songs"), recordsToJsArray(engine, reply.songs));
        return out;
    case QueueLibraryReplyKind::PlaylistChanges:
        out.setProperty(QStringLiteral("songs"), recordsToJsArray(engine, reply.songs));
        out.setProperty(QStringLiteral("version"), QJSValue(reply.version));
        out.setProperty(QStringLiteral("length"), QJSValue(reply.length));
        return out;
    case QueueLibraryReplyKind::RecentTracks:
        out.setProperty(QStringLiteral("songs"), recordsToJsArray(engine, reply.songs));
        out.setProperty(QStringLiteral("sorted"), QJSValue(reply.sorted));
        if (reply.hasSource)
            out.setProperty(QStringLiteral("source"), QJSValue(reply.source));
        return out;
    case QueueLibraryReplyKind::RecentlyPlayed:
        out.setProperty(QStringLiteral("songs"), recordsToJsArray(engine, reply.songs));
        out.setProperty(QStringLiteral("tracked"), QJSValue(reply.tracked));
        if (reply.hasComplete)
            out.setProperty(QStringLiteral("complete"), QJSValue(reply.complete));
        return out;
    case QueueLibraryReplyKind::LibraryStatus:
        return libraryStatusToJsValue(engine, reply.status);
    case QueueLibraryReplyKind::SongsPage:
        out.setProperty(QStringLiteral("songs"), recordsToJsArray(engine, reply.songs));
        if (reply.hasTotal)
            out.setProperty(QStringLiteral("total"), QJSValue(reply.total));
        if (reply.hasOffset)
            out.setProperty(QStringLiteral("offset"), QJSValue(reply.offset));
        if (reply.hasSorted)
            out.setProperty(QStringLiteral("sorted"), QJSValue(reply.sorted));
        if (reply.hasSource)
            out.setProperty(QStringLiteral("source"), QJSValue(reply.source));
        if (reply.hasAlbums)
            out.setProperty(QStringLiteral("albums"), albumsToJsArray(engine, reply.albums));
        return out;
    case QueueLibraryReplyKind::QueueWindow:
        out.setProperty(QStringLiteral("songs"), recordsToJsArray(engine, reply.songs));
        out.setProperty(QStringLiteral("offset"), QJSValue(reply.offset));
        out.setProperty(QStringLiteral("version"), QJSValue(reply.version));
        out.setProperty(QStringLiteral("length"), QJSValue(reply.length));
        out.setProperty(QStringLiteral("currentId"), QJSValue(reply.currentId));
        out.setProperty(QStringLiteral("currentPos"), QJSValue(reply.currentPos));
        return out;
    case QueueLibraryReplyKind::Albums:
        out.setProperty(QStringLiteral("albums"), albumsToJsArray(engine, reply.albums));
        out.setProperty(QStringLiteral("source"), QJSValue(reply.source));
        return out;
    case QueueLibraryReplyKind::Named: {
        QJSValue array = engine->newArray(static_cast<uint>(reply.named.size()));
        for (qsizetype i = 0; i < reply.named.size(); ++i)
            array.setProperty(static_cast<quint32>(i), namedToJs(engine, reply.named.at(i)));
        out.setProperty(reply.namedGenres ? QStringLiteral("genres") : QStringLiteral("artists"), array);
        out.setProperty(QStringLiteral("source"), QJSValue(reply.source));
        return out;
    }
    case QueueLibraryReplyKind::Values: {
        QJSValue array = engine->newArray(static_cast<uint>(reply.values.size()));
        for (qsizetype i = 0; i < reply.values.size(); ++i)
            array.setProperty(static_cast<quint32>(i), QJSValue(reply.values.at(i)));
        out.setProperty(QStringLiteral("values"), array);
        return out;
    }
    case QueueLibraryReplyKind::Lsinfo:
        out.setProperty(QStringLiteral("files"), recordsToJsArray(engine, reply.files));
        out.setProperty(QStringLiteral("directories"), recordsToJsArray(engine, reply.directories));
        out.setProperty(QStringLiteral("playlists"), recordsToJsArray(engine, reply.lsinfoPlaylists));
        return out;
    case QueueLibraryReplyKind::Playlists: {
        QJSValue array = engine->newArray(static_cast<uint>(reply.playlists.size()));
        for (qsizetype i = 0; i < reply.playlists.size(); ++i)
            array.setProperty(static_cast<quint32>(i), playlistToJs(engine, reply.playlists.at(i)));
        out.setProperty(QStringLiteral("playlists"), array);
        return out;
    }
    }
    return out;
}

vb::ipc::Reply queueLibraryReplyToReply(const QueueLibraryReply &reply)
{
    if (reply.pending)
        return vb::ipc::Reply{};
    if (!reply.ok)
        return vb::ipc::Reply::fail(reply.error.code, reply.error.message);
    return vb::ipc::Reply::ok(queueLibraryReplyToJsonObject(reply));
}

} // namespace vb::mpd
