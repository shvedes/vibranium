#pragma once

// Typed requests, results and events for the MPD Player queue and library
// family. The Service fills these values from MPD responses and the library
// index; only the external JSON harness converts them at its boundary, and
// the app bridge builds QJSValue from them.

#include "mpdclient.h"

#include <vb/ipc/reply.h>

#include <QJsonObject>
#include <QJsonValue>
#include <QJSValue>
#include <QString>
#include <QStringList>
#include <QVariantMap>
#include <QVector>

class QJSEngine;

namespace vb::mpd {

struct BackendError {
    QString code;
    QString message;
};

struct MpdValue {
    bool number = false;
    double numeric = 0;
    QString text;
};

struct MpdField {
    QString key;
    QStringList rawKeys;
    QVector<MpdValue> values;
};

// One MPD response record (song, directory entry, count/update object) with
// the same canonical keys, numeric conversion and repeated-key arrays the
// QML protocol exposes. Built directly from ordered MPD entries.
struct MpdRecord {
    QVector<MpdField> fields;
};

MpdRecord mpdRecordFromEntries(const Entries &entries);
bool mpdRecordHasField(const MpdRecord &record, const QString &key);
void mpdRecordAddString(MpdRecord &record, const QString &key, const QString &value);
void mpdRecordAddNumber(MpdRecord &record, const QString &key, double value);

QJsonObject mpdRecordToJsonObject(const MpdRecord &record);
QJSValue mpdRecordToJsValue(QJSEngine *engine, const MpdRecord &record);

struct MpdAlbum {
    QString key;
    QString album;
    QString artist;
    bool hasArtist = false;
    bool hasDetails = false;
    int year = 0;
    int tracks = 0;
    double duration = 0;
    qint64 addedMs = 0;
    QString uri;
};

struct MpdNamed {
    QString name;
    bool hasCounts = false;
    int tracks = 0;
    int albums = 0;
};

struct MpdPlaylist {
    QString name;
    QString lastModified;
};

struct MpdLibraryStatus {
    bool ready = false;
    bool building = false;
    double revision = 0;
    bool hasCounts = false;
    int songs = 0;
    int albums = 0;
    int artists = 0;
    int genres = 0;
    double buildMs = 0;
    QString error;
};

QJsonObject libraryStatusToJsonObject(const MpdLibraryStatus &status);
QJsonObject libraryEventToJsonObject(const MpdLibraryStatus &status);
QJSValue libraryStatusToJsValue(QJSEngine *engine, const MpdLibraryStatus &status);
QJSValue libraryEventToJsValue(QJSEngine *engine, const MpdLibraryStatus &status);

enum class QueueLibraryCommand {
    Unknown,
    Playlist,
    PlaylistChanges,
    PlaylistId,
    RecentTracks,
    RecentlyPlayed,
    Add,
    AddId,
    Insert,
    InsertId,
    DeleteAt,
    DeleteId,
    MovePos,
    MoveId,
    SwapId,
    ClearQueue,
    ShuffleQueue,
    AddTag,
    ClearTag,
    AddMany,
    SearchAdd,
    LibraryStatus,
    LibrarySearch,
    LibraryTracks,
    LibraryAlbums,
    LibraryArtists,
    LibraryGenres,
    Collection,
    QueueWindow,
    QueueClear,
    QueueRemove,
    QueueMove,
    Search,
    Find,
    SearchExpression,
    LibraryList,
    Lsinfo,
    Count,
    UpdateDatabase,
    RescanDatabase,
    ListPlaylists,
    ListPlaylist,
    LoadPlaylist,
    SavePlaylist,
    RenamePlaylist,
    DeletePlaylist,
};

bool isQueueLibraryCommand(const QString &command);

struct QueueLibraryRequest {
    QString rawCommand;
    QueueLibraryCommand command = QueueLibraryCommand::Unknown;
    QJsonValue id;
    QString replaceKey;

    QString uri;
    QString tag;
    QString value;
    QString query;
    QString expression;
    QString kind;
    QString name;
    QString artist;
    QString key;
    QString filter;
    QString sort;
    QString group;
    QString mode;
    QString fromName;
    QString toName;

    int offset = 0;
    int limit = 0;
    bool hasLimit = false;
    int version = 0;
    int songId = -1;
    int position = -1;
    int afterId = -1;
    int pos = -1;
    int fromPos = -1;
    int toPos = -1;
    int fromId = -1;
    int toId = -1;
    int id1 = -1;
    int id2 = -1;
    int shuffleFrom = -1;
    int shuffleTo = -1;

    QStringList uris;
    QVector<int> ids;
    bool playFirst = false;
    bool desc = false;
    bool keepCurrent = false;
};

QueueLibraryRequest queueLibraryRequestFromJson(const QJsonObject &request);
QueueLibraryRequest queueLibraryRequestFromVariant(const QString &command, const QVariantMap &args);

enum class QueueLibraryReplyKind {
    Empty,
    Object,
    Songs,
    PlaylistChanges,
    RecentTracks,
    RecentlyPlayed,
    LibraryStatus,
    SongsPage,
    QueueWindow,
    Albums,
    Named,
    Values,
    Lsinfo,
    Playlists,
};

struct QueueLibraryReply {
    bool ok = true;
    bool pending = false;
    BackendError error;
    QueueLibraryReplyKind kind = QueueLibraryReplyKind::Empty;

    MpdRecord object;
    QVector<MpdRecord> songs;
    QVector<MpdRecord> files;
    QVector<MpdRecord> directories;
    QVector<MpdRecord> lsinfoPlaylists;
    QVector<MpdAlbum> albums;
    QVector<MpdNamed> named;
    bool namedGenres = false;
    QStringList values;
    QVector<MpdPlaylist> playlists;
    MpdLibraryStatus status;

    bool hasSorted = false;
    bool sorted = false;
    bool hasSource = false;
    QString source;
    bool hasOffset = false;
    int offset = 0;
    bool hasTotal = false;
    int total = 0;
    bool hasAlbums = false;
    bool hasVersion = false;
    int version = 0;
    bool hasLength = false;
    int length = 0;
    bool hasCurrentId = false;
    int currentId = -1;
    bool hasCurrentPos = false;
    int currentPos = -1;
    bool hasTracked = false;
    bool tracked = false;
    bool hasComplete = false;
    bool complete = false;

    static QueueLibraryReply pendingReply()
    {
        QueueLibraryReply reply;
        reply.pending = true;
        return reply;
    }
    static QueueLibraryReply failure(const QString &code, const QString &message)
    {
        QueueLibraryReply reply;
        reply.ok = false;
        reply.error.code = code.isEmpty() ? QStringLiteral("failed") : code;
        reply.error.message = message.isEmpty() ? QStringLiteral("The operation failed.") : message;
        return reply;
    }
};

QJsonObject queueLibraryReplyToJsonObject(const QueueLibraryReply &reply);
QJSValue queueLibraryReplyToJsValue(QJSEngine *engine, const QueueLibraryReply &reply);
vb::ipc::Reply queueLibraryReplyToReply(const QueueLibraryReply &reply);

} // namespace vb::mpd
