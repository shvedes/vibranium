#include "library.h"
#include "mpdclient.h"
#include "service.h"

#include <QCoreApplication>
#include <QJSEngine>
#include <QLocalServer>
#include <QDir>
#include <QElapsedTimer>
#include <QEventLoop>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QRegularExpression>
#include <QTemporaryDir>
#include <QTcpServer>
#include <QTcpSocket>
#include <QTimer>

#include <cmath>
#include <iostream>

using namespace vb::mpd;

static int failures = 0;
static int checks = 0;

#define CHECK(cond, msg)                                                                                              \
    do {                                                                                                              \
        ++checks;                                                                                                     \
        if (!(cond)) {                                                                                                \
            ++failures;                                                                                               \
            std::cerr << "FAIL: " << msg << " (" << __FILE__ << ":" << __LINE__ << ")\n";                             \
        }                                                                                                             \
    } while (0)

static bool near(double a, double b)
{
    return std::fabs(a - b) < 0.001;
}

static bool waitUntil(const std::function<bool()> &cond, int timeoutMs = 8000)
{
    QElapsedTimer timer;
    timer.start();
    QEventLoop loop;
    QTimer poll;
    poll.setInterval(5);
    QObject::connect(&poll, &QTimer::timeout, &loop, [&] {
        if (cond() || timer.elapsed() > timeoutMs)
            loop.quit();
    });
    poll.start();
    loop.exec();
    return cond();
}

// --- a fake MPD server speaking just enough of the protocol -----------------

static QStringList parseWireArgs(const QString &line)
{
    QStringList args;
    int i = 0;
    while (i < line.size()) {
        while (i < line.size() && line.at(i) == QLatin1Char(' '))
            ++i;
        if (i >= line.size())
            break;
        if (line.at(i) == QLatin1Char('"')) {
            ++i;
            QString arg;
            while (i < line.size() && line.at(i) != QLatin1Char('"')) {
                if (line.at(i) == QLatin1Char('\\') && i + 1 < line.size())
                    ++i;
                arg += line.at(i);
                ++i;
            }
            ++i;
            args.append(arg);
        } else {
            const int start = i;
            while (i < line.size() && line.at(i) != QLatin1Char(' '))
                ++i;
            args.append(line.mid(start, i - start));
        }
    }
    return args;
}

static const QByteArray kFakeArtwork = "FAKEJPEGDATA"; // 12 bytes, served 5+5+2
static const unsigned char kTinyJpegBytes[] = {255,216,255,224,0,16,74,70,73,70,0,1,2,0,0,1,0,1,0,0,255,254,0,16,76,97,118,99,54,51,46,50,52,46,49,48,48,0,255,219,0,67,0,8,6,6,7,6,7,8,8,8,8,8,8,9,9,9,10,10,10,9,9,9,9,10,10,10,10,10,10,12,12,12,10,10,10,10,10,10,10,12,12,12,12,13,14,13,13,13,12,13,14,14,15,15,15,18,18,17,17,21,21,21,25,25,31,255,196,0,76,0,1,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,6,1,1,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,6,7,16,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,17,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,255,192,0,17,8,0,8,0,8,3,1,34,0,2,17,0,3,17,0,255,218,0,12,3,1,0,2,17,3,17,0,63,0,139,0,77,127,127,255,217};
static const QByteArray kTinyJpeg(reinterpret_cast<const char *>(kTinyJpegBytes),
                                  int(sizeof(kTinyJpegBytes)));
static const unsigned char kTinyJpegBlueBytes[] = {255,216,255,224,0,16,74,70,73,70,0,1,2,0,0,1,0,1,0,0,255,254,0,16,76,97,118,99,54,51,46,50,52,46,49,48,48,0,255,219,0,67,0,8,6,6,7,6,7,8,8,8,8,8,8,9,9,9,10,10,10,9,9,9,9,10,10,10,10,10,10,12,12,12,10,10,10,10,10,10,10,12,12,12,12,13,14,13,13,13,12,13,14,14,15,15,15,18,18,17,17,21,21,21,25,25,31,255,196,0,76,0,1,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,7,1,1,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,5,7,16,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,17,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,255,192,0,17,8,0,8,0,8,3,1,34,0,2,17,0,3,17,0,255,218,0,12,3,1,0,2,17,3,17,0,63,0,142,0,191,138,127,255,217};
static const QByteArray kTinyJpegBlue(reinterpret_cast<const char *>(kTinyJpegBlueBytes),
                                      int(sizeof(kTinyJpegBlueBytes)));
static const unsigned char kHugeJpegBytes[] = {255,216,255,224,0,16,74,70,73,70,0,1,2,0,0,1,0,1,0,0,255,254,0,16,76,97,118,99,54,51,46,50,52,46,49,48,48,0,255,219,0,67,0,8,6,6,7,6,7,8,8,8,8,8,8,9,9,9,10,10,10,9,9,9,9,10,10,10,10,10,10,12,12,12,10,10,10,10,10,10,10,12,12,12,12,13,14,13,13,13,12,13,14,14,15,15,15,18,18,17,17,21,21,21,25,25,31,255,196,0,76,0,1,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,6,1,1,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,6,7,16,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,17,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,255,192,0,17,8,31,64,31,64,3,1,34,0,2,17,0,3,17,0,255,218,0,12,3,1,0,2,17,3,17,0,63,0,139,0,77,127,127,255,217};
static const QByteArray kHugeJpeg(reinterpret_cast<const char *>(kHugeJpegBytes),
                                  int(sizeof(kHugeJpegBytes)));

struct FakeMpd {
    struct Conn {
        QByteArray rx;
        bool inBatch = false;
        QStringList batch;
        bool idleHeld = false;
        QString partition = QStringLiteral("default");
    };
    QTcpServer server;
    QHash<QTcpSocket *, Conn> conns;
    QByteArray artPayload = kTinyJpeg; // served by albumart/readpicture
    int albumartCalls = 0;
    int statusCalls = 0;
    int statusDelayMs = 0;
    int searchDelayMs = 0;
    int searchExecutions = 0;
    int artDelayMs = 0;
    int findCalls = 0;
    bool dropListOnce = false;
    double fakeElapsed = 12.25;
    QString currentFileOverride;
    bool queryDropped = false;
    QStringList verbLog;
    std::function<void()> batchHook;

    FakeMpd()
    {
        fakeQueue.append(QEntry{QStringLiteral("album/track one.flac"), 11, 3});
        fakeQueue.append(QEntry{QStringLiteral("album/track two.flac"), 12, 3});
        queueVersion = 3;
    }

    struct QEntry { QString file; int id = 0; int stamp = 0; };
    QList<QEntry> fakeQueue;
    int queueVersion = 3;

    void seedQueue(int n) {
        fakeQueue.clear();
        for (int i = 0; i < n; ++i)
            fakeQueue.append(QEntry{QStringLiteral("album/track%1.flac").arg(i), i + 1, 1});
        queueVersion = 100;
    }
    void mutateDelete(int pos) {
        if (pos < 0 || pos >= fakeQueue.size()) return;
        fakeQueue.removeAt(pos);
        queueVersion++;
        for (int i = pos; i < fakeQueue.size(); ++i) fakeQueue[i].stamp = queueVersion;
    }
    QString queueRecord(const QEntry &e, int pos) {
        return QStringLiteral("file: %1\nTitle: T%2\nPos: %3\nId: %4\n")
            .arg(e.file).arg(e.id).arg(pos).arg(e.id);
    }

    void broadcastIdle(const QString &partition)
    {
        for (auto it = conns.begin(); it != conns.end(); ++it) {
            if (it.value().idleHeld && it.value().partition == partition) {
                it.key()->write("changed: player\nOK\n");
                it.value().idleHeld = false;
            }
        }
    }

    bool listen()
    {
        QObject::connect(&server, &QTcpServer::newConnection, [this] {
            QTcpSocket *socket = server.nextPendingConnection();
            conns[socket] = Conn{};
            socket->write("OK MPD 0.25.2\n");
            QObject::connect(socket, &QTcpSocket::readyRead, [this, socket] { onData(socket); });
            QObject::connect(socket, &QTcpSocket::disconnected, [this, socket] {
                conns.remove(socket);
                socket->deleteLater();
            });
        });
        return server.listen(QHostAddress::LocalHost, 0);
    }
    int port() const { return server.serverPort(); }

    QString entriesFor(const QString &verb, const QStringList &args)
    {
        if (verb == QLatin1String("plchanges")) {
            const int since = args.value(0).toInt();
            QString out;
            int start = 0, end = fakeQueue.size();
            const QString range = args.value(1);
            if (range.contains(QLatin1Char(':'))) {
                start = range.split(QLatin1Char(':')).value(0).toInt();
                const QString e = range.split(QLatin1Char(':')).value(1);
                if (!e.isEmpty()) end = qMin(end, e.toInt());
            }
            for (int i = start; i < end && i < fakeQueue.size(); ++i)
                if (fakeQueue.at(i).stamp > since)
                    out += queueRecord(fakeQueue.at(i), i);
            return out;
        }
        if (verb == QLatin1String("playlistinfo")) {
            QString out;
            int start = 0, end = fakeQueue.size();
            const QString range = args.value(0);
            if (range.contains(QLatin1Char(':'))) {
                start = range.split(QLatin1Char(':')).value(0).toInt();
                const QString e = range.split(QLatin1Char(':')).value(1);
                if (!e.isEmpty()) end = qMin(end, e.toInt());
            }
            for (int i = start; i < end && i < fakeQueue.size(); ++i)
                out += queueRecord(fakeQueue.at(i), i);
            return out;
        }
        if (verb == QLatin1String("delete")) {
            mutateDelete(args.value(0).toInt());
            return QString();
        }
        if (verb == QLatin1String("status")) {
            statusCalls++;
            return QStringLiteral(
                "volume: 42\nrepeat: 1\nrandom: 0\nsingle: oneshot\nconsume: 0\n"
                "partition: default\nplaylist: %1\nplaylistlength: %2\nmixrampdb: -2.50\n"
                "state: play\nsong: 0\nsongid: 11\nnextsong: 1\nnextsongid: 12\n"
                "time: 12:200\nelapsed: %3\nduration: 200.5\nbitrate: 320\nxfade: 5\n"
                "audio: 44100:16:2\n").arg(queueVersion).arg(fakeQueue.size())
                .arg(QString::number(fakeElapsed, 'f', 3));
        }
        if (verb == QLatin1String("currentsong")) {
            if (!currentFileOverride.isEmpty()) {
                const QString title = currentFileOverride.contains(QStringLiteral("two"))
                    ? QStringLiteral("Track Two") : QStringLiteral("Track One");
                return QStringLiteral("file: %1\nTitle: %2\nArtist: The Artist\nAlbum: The Album\n"
                                      "AlbumArtist: The Artist\nduration: 200.5\nTime: 200\nId: 99\nPos: 0\n")
                    .arg(currentFileOverride, title);
            }
            return QStringLiteral(
                "file: album/track one.flac\nTitle: Track One\nArtist: The Artist\n"
                "Album: The Album\nAlbumArtist: The Artist\nduration: 200.5\nTime: 200\n"
                "Track: 01\nId: 11\nPos: 0\n");
        }
        if (verb == QLatin1String("playlistid")) {
            return QStringLiteral(
                "file: album/track two.flac\nTitle: Track Two\nArtist: The Artist\n"
                "Album: The Album\nduration: 180\nId: 12\nPos: 1\n");
        }
        if (verb == QLatin1String("crossfade"))
            return QStringLiteral("crossfade: 5\n");
        if (verb == QLatin1String("replay_gain_status"))
            return QStringLiteral("replay_gain_mode: album\nreplay_gain_preamp: 1.5\n"
                                  "replay_gain_missing_preamp: -2.5\n");
        if (verb == QLatin1String("outputs"))
            return QStringLiteral("outputid: 0\noutputname: Default\noutputenabled: 1\nplugin: alsa\n");
        if (verb == QLatin1String("stats"))
            return QStringLiteral("artists: 3\nalbums: 4\nsongs: 42\nuptime: 99\nplaytime: 1000\n"
                                  "db_update: 1700000000\ndb_playtime: 900\n");
        if (verb == QLatin1String("search")) {
            return QStringLiteral("file: album/track one.flac\nTitle: Track One\n");
        }
        if (verb == QLatin1String("count")) {
            return QStringLiteral("songs: 2\nplaytime: 123\n");
        }
        if (verb == QLatin1String("lsinfo")) {
            return QStringLiteral("file: album/track one.flac\nTitle: Track One\nArtist: The Artist\n"
                                  "directory: folder\nplaylist: favorites\nlast-modified: 2024-01-01T00:00:00Z\n");
        }
        if (verb == QLatin1String("listplaylists")) {
            return QStringLiteral("playlist: favorites\nlast-modified: 2024-01-01T00:00:00Z\n");
        }
        if (verb == QLatin1String("listplaylistinfo")) {
            return QStringLiteral("file: album/track one.flac\nTitle: Track One\nArtist: The Artist\n");
        }
        if (verb == QLatin1String("list")) {
            const QString kind = args.value(0);
            return QStringLiteral("%1: The %2\n").arg(kind, kind == QLatin1String("album") ? QStringLiteral("Album") : QStringLiteral("Artist"));
        }
        if (verb == QLatin1String("find")) {
            findCalls++;
            const QString filter = args.join(QStringLiteral(" "));
            if (filter.contains(QStringLiteral("file =="))) {
                if (!currentFileOverride.isEmpty())
                    return QStringLiteral("file: %1\nTitle: Track Two\nArtist: The Artist\nAlbum: The Album\nduration: 200.5\nId: 99\nPos: 0\n")
                        .arg(currentFileOverride);
                return QStringLiteral("file: album/track one.flac\nTitle: Track One\n"
                                      "Lyrics: [00:01.00]Hello lyric line\n");
            }
            return QStringLiteral("file: album/track one.flac\nTitle: Track One\n");
        }
        if (verb == QLatin1String("playlistinfo")) {
            return QStringLiteral(
                "file: album/track one.flac\nTitle: Track One\nArtist: The Artist\n"
                "Album: The Album\nduration: 200.5\nId: 11\nPos: 0\n");
        }
        if (verb == QLatin1String("addid"))
            return QStringLiteral("Id: 99\n");
        if (verb == QLatin1String("listpartitions"))
            return QStringLiteral("partition: default\n");
        if (verb == QLatin1String("readmessages") || verb == QLatin1String("setvol")
            || verb == QLatin1String("partition") || verb == QLatin1String("delpartition")
            || verb == QLatin1String("newpartition") || verb == QLatin1String("playid")
            || verb == QLatin1String("pause") || verb == QLatin1String("play"))
            return QString();
        return QStringLiteral("\x01");
    }

    void onData(QTcpSocket *socket)
    {
        Conn &conn = conns[socket];
        conn.rx += socket->readAll();
        while (true) {
            const int newline = conn.rx.indexOf('\n');
            if (newline < 0)
                return;
            QString line = QString::fromUtf8(conn.rx.left(newline));
            conn.rx.remove(0, newline + 1);
            if (line.endsWith(QLatin1Char('\r')))
                line.chop(1);
            handleLine(socket, conn, line);
            if (!conns.contains(socket))
                return;
        }
    }

    void handleLine(QTcpSocket *socket, Conn &conn, const QString &line)
    {
        {
            const QStringList probe = parseWireArgs(line);
            if (!probe.isEmpty())
                verbLog.append(probe.first()
                                   + (probe.size() > 1 ? QStringLiteral(" ") + probe.mid(1).join(QStringLiteral(" "))
                                                       : QString()));
        }
        if (line.startsWith(QLatin1String("command_list_ok_begin"))) {
            conn.inBatch = true;
            conn.batch.clear();
            return;
        }
        if (line.startsWith(QLatin1String("command_list_end"))) {
            conn.inBatch = false;
            QString out;
            for (const QString &command : conn.batch) {
                const QStringList parts = parseWireArgs(command);
                verbLog.append(parts.value(0)
                                   + (parts.size() > 1 ? QStringLiteral(" ") + parts.mid(1).join(QStringLiteral(" "))
                                                       : QString()));
                if (parts.value(0) == QLatin1String("plchanges") && batchHook) {
                    auto hook = batchHook;
                    batchHook = nullptr;
                    hook();
                }
                const QString body = entriesFor(parts.value(0), parts.mid(1));
                if (body == QLatin1String("\x01")) {
                    out += QStringLiteral("ACK [2@0] {%1} Unknown command\n").arg(parts.value(0));
                    socket->write(out.toUtf8());
                    return;
                }
                out += body + QStringLiteral("list_OK\n");
            }
            out += QStringLiteral("OK\n");
            if (statusDelayMs > 0 && conn.batch.join(QStringLiteral(" ")).contains(QStringLiteral("status"))) {
                QTimer::singleShot(statusDelayMs, socket, [this, socket, out] {
                    if (conns.contains(socket))
                        socket->write(out.toUtf8());
                });
            } else {
                socket->write(out.toUtf8());
            }
            return;
        }
        if (conn.inBatch) {
            conn.batch.append(line);
            return;
        }

        const QStringList parts = parseWireArgs(line);
        const QString verb = parts.value(0);
        if (verb == QLatin1String("password")) {
            socket->write("OK\n");
            return;
        }
        if (verb == QLatin1String("partition")) {
            if (parts.value(1) == QLatin1String("bogus")) {
                socket->write(QStringLiteral("ACK [2@0] {partition} Unknown partition\n").toUtf8());
                return;
            }
            conn.partition = parts.value(1);
            socket->write("OK\n");
            return;
        }
        if (verb == QLatin1String("list") && dropListOnce) {
            dropListOnce = false;
            queryDropped = true;
            socket->close();
            return;
        }
        if (verb == QLatin1String("search")) {
            if (line.contains(QStringLiteral("bigline"))) {
                socket->write(QByteArray(20 * 1024 * 1024, 'x'));
                return;
            }
            searchExecutions++;
            const QString body = entriesFor(verb, parts.mid(1));
            const QByteArray out = (body + QStringLiteral("OK\n")).toUtf8();
            if (searchDelayMs > 0) {
                QTimer::singleShot(searchDelayMs, socket, [this, socket, out] {
                    if (conns.contains(socket))
                        socket->write(out);
                });
            } else {
                socket->write(out);
            }
            return;
        }
        if (verb == QLatin1String("search") && line.contains(QStringLiteral("bigline"))) {
            socket->write(QByteArray(20 * 1024 * 1024, 'x'));
            return; // held open, never terminated: client must bound + drop
        }
        if (verb == QLatin1String("play") || verb == QLatin1String("pause")
            || verb == QLatin1String("next") || verb == QLatin1String("stop")) {
            const QString actorPartition = conn.partition;
            const QString body = entriesFor(verb, parts.mid(1));
            socket->write((body + QStringLiteral("OK\n")).toUtf8());
            broadcastIdle(actorPartition);
            return;
        }
        if (verb == QLatin1String("idle")) {
            if (!conn.idleHeld) {
                conn.idleHeld = true;
                socket->write("changed: player\nOK\n");
            }
            return;
        }
        if (verb == QLatin1String("albumart") || verb == QLatin1String("readpicture")) {
            if (parts.value(1).contains(QStringLiteral("noart"))) {
                socket->write(QStringLiteral("ACK [2@0] {%1} no picture\n").arg(verb).toUtf8());
                return;
            }
            albumartCalls++;
            const int offset = parts.value(2).toInt();
            const int chunk = 5;
            const QByteArray slice = artPayload.mid(offset, chunk);
            QByteArray out = QStringLiteral("size: %1\ntype: image/jpeg\nbinary: %2\n")
                                 .arg(artPayload.size()).arg(slice.size()).toUtf8();
            out += slice;
            out += "\nOK\n";
            if (artDelayMs > 0) {
                QTimer::singleShot(artDelayMs, socket, [this, socket, out] {
                    if (conns.contains(socket))
                        socket->write(out);
                });
            } else {
                socket->write(out);
            }
            return;
        }
        const QString body = entriesFor(verb, parts.mid(1));
        if (body == QLatin1String("\x01")) {
            socket->write(QStringLiteral("ACK [2@0] {%1} Unknown command\n").arg(verb).toUtf8());
            return;
        }
        socket->write((body + QStringLiteral("OK\n")).toUtf8());
    }
};


// --- isolated HTTP fixture for the banner provider ---------------------------

struct FakeHttp {
    QTcpServer server;
    QHash<QString, int> hits;
    QByteArray mbBody;
    int mbStatus = 200;
    QByteArray fanartBody;
    int fanartStatus = 200;
    QString fanart429Mbid;
    bool fanart429Done = false;
    QByteArray imageBody;
    QByteArray audiodbMbidBody;
    QByteArray audiodbSearchBody;
    int fanartDelayMs = 0;

    bool listen()
    {
        QObject::connect(&server, &QTcpServer::newConnection, [this] {
            QTcpSocket *socket = server.nextPendingConnection();
            auto buffer = std::make_shared<QByteArray>();
            QObject::connect(socket, &QTcpSocket::readyRead, [this, socket, buffer] {
                *buffer += socket->readAll();
                if (!buffer->contains("\r\n\r\n"))
                    return;
                const QString request = QString::fromUtf8(*buffer);
                const QString path = request.split(QLatin1Char(' ')).value(1);
                QString route;
                int status = 200;
                QByteArray body;
                QString extra;
                if (path.startsWith(QStringLiteral("/ws/2/artist"))) {
                    route = QStringLiteral("mb");
                    status = mbStatus;
                    body = mbBody;
                } else if (path.contains(QStringLiteral("/v3.2/music/"))) {
                    const QString mbid = path.split(QLatin1Char('/')).last().split(QLatin1Char('?')).first();
                    route = QStringLiteral("fanart:") + mbid;
                    if (mbid == fanart429Mbid && !fanart429Done) {
                        fanart429Done = true;
                        status = 429;
                        extra = QStringLiteral("Retry-After: 1\r\n");
                        body = QByteArrayLiteral("{}");
                    } else {
                        status = fanartStatus;
                        body = fanartBody;
                    }
                } else if (path.contains(QStringLiteral("/artist-mb.php"))) {
                    route = QStringLiteral("audiodbMbid");
                    body = audiodbMbidBody;
                } else if (path.contains(QStringLiteral("/search.php"))) {
                    route = QStringLiteral("audiodbSearch");
                    body = audiodbSearchBody;
                } else if (path.startsWith(QStringLiteral("/img"))) {
                    route = QStringLiteral("img");
                    body = imageBody;
                } else {
                    route = QStringLiteral("other");
                    status = 404;
                }
                hits[route]++;
                const QByteArray response = QStringLiteral("HTTP/1.1 %1 X\r\nContent-Length: %2\r\n%3Connection: close\r\n\r\n")
                                                .arg(status).arg(body.size()).arg(extra)
                                                .toUtf8() + body;
                if (route.startsWith(QStringLiteral("fanart:")) && fanartDelayMs > 0) {
                    const QPointer<QTcpSocket> guard(socket);
                    QTimer::singleShot(fanartDelayMs, socket, [guard, response] {
                        if (guard) {
                            guard->write(response);
                            guard->disconnectFromHost();
                        }
                    });
                } else {
                    socket->write(response);
                    socket->disconnectFromHost();
                }
            });
        });
        return server.listen(QHostAddress::LocalHost, 0);
    }
    int port() const { return server.serverPort(); }
    int totalHits() const
    {
        int n = 0;
        for (int v : hits) n += v;
        return n;
    }
};

static void testPureHelpers()
{
    CHECK(quoteArg(QStringLiteral("plain")) == QLatin1String("\"plain\""), "quote plain");
    CHECK(quoteArg(QStringLiteral("a \"b\" \\ c")) == QLatin1String("\"a \\\"b\\\" \\\\ c\""), "quote escapes");
    CHECK(quoteArg(QStringLiteral("a\nb\rc")) == QLatin1String("\"a b c\""), "quote folds newlines");
    CHECK(formatNumber(5.0) == QLatin1String("5"), "format int");
    CHECK(formatNumber(-2.5) == QLatin1String("-2.5"), "format negative");
    CHECK(formatNumber(0.125) == QLatin1String("0.125"), "format fraction");

    Error error;
    CHECK(parseAckLine(QStringLiteral("ACK [2@0] {bogus} Unknown command"), &error), "ack parses");
    CHECK(error.code == 2 && error.command == QLatin1String("bogus"), "ack fields");
    CHECK(!parseAckLine(QStringLiteral("volume: 3"), &error), "non-ack rejected");

    bool ok = false;
    const QStringList filterArgs = buildFilterArgs(
        {{QStringLiteral("artist"), QStringLiteral("The Artist")},
         {QStringLiteral("album"), QStringLiteral("It's")}},
        QStringLiteral("contains"), &ok);
    CHECK(ok, "filter ok");
    // Real MPD ANDs multiple filter arguments; a single argument carries
    // one condition. (The old "(a) and (b)" form is ACKed by real servers.)
    CHECK(filterArgs == QStringList({QStringLiteral("(artist contains 'The Artist')"),
                                     QStringLiteral("(album contains 'It\\'s')")}),
          "filter shape: separate ANDed arguments");
    buildFilterArgs({{QStringLiteral("bad tag)"), QStringLiteral("x")}}, QStringLiteral("=="), &ok);
    CHECK(!ok, "bad tag rejected");
    buildFilterArgs({{QStringLiteral("title"), QStringLiteral("x")}}, QStringLiteral("~~"), &ok);
    CHECK(!ok, "bad op rejected");
    CHECK(buildRange(0, 200) == QLatin1String("0:200"), "range closed");
    CHECK(buildRange(5, -1) == QLatin1String("5:"), "range open");

    CHECK(canonicalKey(QStringLiteral("AlbumArtist")) == QLatin1String("albumArtist"), "canonical albumArtist");
    CHECK(canonicalKey(QStringLiteral("Last-Modified")) == QLatin1String("lastModified"), "canonical modified");
    CHECK(canonicalKey(QStringLiteral("MUSICBRAINZ_TRACKID")) == QLatin1String("musicbrainzTrackid"),
          "canonical musicbrainz");

    const Entries entries = {
        {QStringLiteral("file"), QStringLiteral("a.flac")},
        {QStringLiteral("duration"), QStringLiteral("12.5")},
        {QStringLiteral("Artist"), QStringLiteral("One")},
        {QStringLiteral("Artist"), QStringLiteral("Two")},
        {QStringLiteral("Title"), QStringLiteral("Song")},
        {QStringLiteral("file"), QStringLiteral("b.flac")},
        {QStringLiteral("Title"), QStringLiteral("Other")},
    };
    const QList<Entries> records = splitRecords(entries, {QStringLiteral("file")});
    CHECK(records.size() == 2, "records split");
    const QJsonObject first = entriesToObject(records.first());
    CHECK(first.value(QStringLiteral("duration")).toDouble() == 12.5, "numeric duration");
    CHECK(first.value(QStringLiteral("artist")).toArray().size() == 2, "repeated artist array");
    CHECK(first.value(QStringLiteral("title")).toString() == QLatin1String("Song"), "title value");
    CHECK(near(doubleValue(entries, QStringLiteral("duration")), 12.5), "doubleValue");
    // One-pass recordsToJson must equal splitRecords+entriesToObject output.
    {
        const QJsonArray viaSplit = [&] {
            QJsonArray arr;
            for (const Entries &record : splitRecords(entries, {QStringLiteral("file")}))
                arr.append(entriesToObject(record));
            return arr;
        }();
        const QJsonArray onePass = recordsToJson(entries, {QStringLiteral("file")});
        CHECK(QJsonDocument(onePass).toJson() == QJsonDocument(viaSplit).toJson(),
              "recordsToJson one-pass equals split+convert");
    }
    CHECK(boolValue(Entries{{QStringLiteral("repeat"), QStringLiteral("1")}}, QStringLiteral("repeat")),
          "boolValue");
}

static QJsonObject frameResult(const QByteArray &frame, bool *okOut)
{
    const QJsonDocument doc = QJsonDocument::fromJson(frame);
    const QJsonObject object = doc.object();
    if (okOut != nullptr)
        *okOut = object.value(QStringLiteral("ok")).toBool(false);
    return object.value(QStringLiteral("result")).toObject();
}

static void testServiceIntegration()
{
    QTemporaryDir cacheDir;
    CHECK(cacheDir.isValid(), "temp cache dir");

    FakeMpd fake;
    CHECK(fake.listen(), "fake mpd listens");

    QCoreApplication *app = QCoreApplication::instance();
    Q_UNUSED(app);

    Service service;
    service.setCacheDir(cacheDir.path() + QStringLiteral("/artwork"));
    QList<QJsonObject> events;
    QHash<int, QByteArray> frames;
    QHash<int, int> replyCounts;
    service.setEventSink([&events](const QJsonObject &event) { events.append(event); });
    service.setResponder([&frames, &replyCounts](QJsonValue id, vb::ipc::Reply reply) {
        replyCounts[int(id.toDouble())]++;
        frames.insert(int(id.toDouble()), reply.frame(id));
    });
    service.setQueueLibraryResponder([&frames, &replyCounts](QJsonValue id, QueueLibraryReply reply) {
        replyCounts[int(id.toDouble())]++;
        frames.insert(int(id.toDouble()), queueLibraryReplyToReply(reply).frame(id));
    });

    auto send = [&service, &frames](int id, const QJsonObject &fields) {
        QJsonObject request = fields;
        request.insert(QStringLiteral("id"), id);
        if (isQueueLibraryCommand(fields.value(QStringLiteral("cmd")).toString())) {
            const QueueLibraryRequest typed = queueLibraryRequestFromJson(request);
            const QueueLibraryReply reply = service.handleQueueLibrary(typed, QJsonValue(id));
            if (!reply.pending)
                frames.insert(id, queueLibraryReplyToReply(reply).frame(QJsonValue(id)));
            return;
        }
        const vb::ipc::Reply reply = service.handle(request);
        if (!reply.isEmpty())
            frames.insert(id, reply.frame(request.value(QStringLiteral("id"))));
    };

    send(1, QJsonObject{
                {QStringLiteral("cmd"), QStringLiteral("configure")},
                {QStringLiteral("host"), QStringLiteral("127.0.0.1")},
                {QStringLiteral("port"), fake.port()},
                {QStringLiteral("password"), QStringLiteral("secret")},
                {QStringLiteral("timeoutMs"), 3000},
            });

    const bool gotSnapshot = waitUntil([&] {
        for (const QJsonObject &event : events) {
            if (event.value(QStringLiteral("event")).toString() == QLatin1String("changed")) {
                const QJsonObject snapshot = event.value(QStringLiteral("snapshot")).toObject();
                if (snapshot.value(QStringLiteral("connected")).toBool(false))
                    return true;
            }
        }
        return false;
    });
    CHECK(gotSnapshot, "snapshot after connect");

    QJsonObject snapshot;
    for (const QJsonObject &event : events) {
        if (event.value(QStringLiteral("event")).toString() == QLatin1String("changed")) {
            const QJsonObject candidate = event.value(QStringLiteral("snapshot")).toObject();
            if (candidate.value(QStringLiteral("connected")).toBool(false))
                snapshot = candidate;
        }
    }
    if (!snapshot.isEmpty()) {
        const QJsonObject status = snapshot.value(QStringLiteral("status")).toObject();
        CHECK(status.value(QStringLiteral("volume")).toInt() == 42, "status volume");
        CHECK(status.value(QStringLiteral("repeat")).toBool(false), "status repeat");
        CHECK(status.value(QStringLiteral("singleMode")).toString() == QLatin1String("oneshot"),
              "status single oneshot");
        CHECK(near(status.value(QStringLiteral("elapsed")).toDouble(), 12.25), "status elapsed");
        CHECK(status.value(QStringLiteral("crossfadeSec")).toInt() == 5, "status crossfade");
        CHECK(status.value(QStringLiteral("replayGainMode")).toString() == QLatin1String("album"),
              "status replay gain mode");
        const QJsonObject current = snapshot.value(QStringLiteral("currentSong")).toObject();
        CHECK(current.value(QStringLiteral("title")).toString() == QLatin1String("Track One"),
              "current song title");
        const QJsonObject next = snapshot.value(QStringLiteral("nextSong")).toObject();
        CHECK(next.value(QStringLiteral("title")).toString() == QLatin1String("Track Two"),
              "next song title");
        const QJsonArray outputs = snapshot.value(QStringLiteral("outputs")).toArray();
        CHECK(outputs.size() == 1 && outputs.first().toObject().value(QStringLiteral("name")).toString()
                  == QLatin1String("Default"), "outputs in snapshot");
    }

    // Artwork: three binary chunks assemble into the cache file.
    send(7, QJsonObject{
                {QStringLiteral("cmd"), QStringLiteral("artwork")},
                {QStringLiteral("uri"), QStringLiteral("album/track one.flac")},
            });
    CHECK(waitUntil([&] { return frames.contains(7); }), "artwork reply arrived");
    bool ok7 = false;
    const QJsonObject art = frameResult(frames.value(7), &ok7);
    CHECK(ok7, "artwork ok");
    const QString artPath = art.value(QStringLiteral("path")).toString();
    CHECK(!artPath.isEmpty() && QFileInfo::exists(artPath), "artwork cached file exists");
    QFile artFile(artPath);
    CHECK(artFile.open(QIODevice::ReadOnly) && artFile.readAll() == kTinyJpeg,
          "artwork bytes assembled across chunks");
    CHECK(art.value(QStringLiteral("source")).toString() == QLatin1String("albumart"), "artwork source");

    // Lyrics: embedded tag found through the file find.
    send(8, QJsonObject{
                {QStringLiteral("cmd"), QStringLiteral("lyrics")},
                {QStringLiteral("uri"), QStringLiteral("album/track one.flac")},
                {QStringLiteral("title"), QStringLiteral("Track One")},
                {QStringLiteral("duration"), 200.5},
            });
    CHECK(waitUntil([&] { return frames.contains(8); }), "lyrics reply arrived");
    bool ok8 = false;
    const QJsonObject lyricResult = frameResult(frames.value(8), &ok8);
    CHECK(ok8, "lyrics ok");
    CHECK(lyricResult.value(QStringLiteral("source")).toString() == QLatin1String("embedded"),
          "lyrics embedded source");
    CHECK(lyricResult.value(QStringLiteral("synced")).toBool(false), "lyrics synced");
    const QJsonArray lyricLines = lyricResult.value(QStringLiteral("lines")).toArray();
    CHECK(lyricLines.size() == 1
              && lyricLines.first().toObject().value(QStringLiteral("x")).toString()
                  == QLatin1String("Hello lyric line"),
          "lyrics line text");

    // Raw passthrough surfaces a server ACK as an mpd-error.
    send(9, QJsonObject{
                {QStringLiteral("cmd"), QStringLiteral("rawCommand")},
                {QStringLiteral("line"), QStringLiteral("boguscmd")},
            });
    CHECK(waitUntil([&] { return frames.contains(9); }), "raw reply arrived");
    bool ok9 = true;
    frameResult(frames.value(9), &ok9);
    CHECK(!ok9, "raw unknown command failed");
    CHECK(QString::fromUtf8(frames.value(9)).contains(QStringLiteral("mpd-error")), "raw error code");

    // Raw passthrough refuses binary verbs outright.
    send(10, QJsonObject{
                 {QStringLiteral("cmd"), QStringLiteral("rawCommand")},
                 {QStringLiteral("line"), QStringLiteral("albumart \"x\" 0")},
             });
    bool ok10 = true;
    frameResult(frames.value(10), &ok10);
    CHECK(frames.contains(10) && !ok10, "raw albumart refused");

    // playPos resolves position -> id -> playid (no playpos verb exists).
    send(12, QJsonObject{
                 {QStringLiteral("cmd"), QStringLiteral("playPos")},
                 {QStringLiteral("pos"), 0},
             });
    CHECK(waitUntil([&] { return frames.contains(12); }), "playPos reply arrived");
    bool ok12 = false;
    frameResult(frames.value(12), &ok12);
    CHECK(ok12, "playPos resolved through playlistinfo");

    // insertId resolves the anchor position, then addid one past it.
    send(13, QJsonObject{
                 {QStringLiteral("cmd"), QStringLiteral("insertId")},
                 {QStringLiteral("uri"), QStringLiteral("album/track two.flac")},
                 {QStringLiteral("afterId"), 12},
             });
    CHECK(waitUntil([&] { return frames.contains(13); }), "insertId reply arrived");
    bool ok13 = false;
    const QJsonObject inserted = frameResult(frames.value(13), &ok13);
    CHECK(ok13 && inserted.value(QStringLiteral("id")).toInt() == 99, "insertId via addid");

    // Partitions use the real 0.25 verbs (listpartitions/partition/delpartition).
    send(14, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("partitions")}});
    CHECK(waitUntil([&] { return frames.contains(14); }), "partitions reply arrived");
    bool ok14 = false;
    const QJsonObject parts = frameResult(frames.value(14), &ok14);
    const QJsonArray partList = parts.value(QStringLiteral("partitions")).toArray();
    CHECK(ok14 && partList.size() == 1
              && partList.first().toObject().value(QStringLiteral("name")).toString()
                  == QLatin1String("default"),
          "listpartitions parsed");

    // Idle subsystems arrive normalized (real MPD sends "changed: player").
    bool sawNormalizedIdle = false;
    bool sawRawPrefix = false;
    for (const QJsonObject &event : events) {
        if (event.value(QStringLiteral("event")).toString() != QLatin1String("changed"))
            continue;
        for (const QJsonValue &sub : event.value(QStringLiteral("subsystems")).toArray()) {
            if (sub.toString() == QLatin1String("player"))
                sawNormalizedIdle = true;
            if (sub.toString().startsWith(QStringLiteral("changed:")))
                sawRawPrefix = true;
        }
    }
    CHECK(sawNormalizedIdle, "idle subsystems normalized to bare names");
    CHECK(!sawRawPrefix, "no raw changed: prefix forwarded");
    CHECK(snapshot.value(QStringLiteral("revs")).toObject().value(QStringLiteral("status")).toInt() >= 1,
          "snapshot carries fragment revisions");

    // artworkForAlbum with albumArtist exercises the multi-filter form
    // against the (corrected) fake.
    send(15, QJsonObject{
                 {QStringLiteral("cmd"), QStringLiteral("artworkForAlbum")},
                 {QStringLiteral("album"), QStringLiteral("The Album")},
                 {QStringLiteral("albumArtist"), QStringLiteral("The Artist")},
             });
    CHECK(waitUntil([&] { return frames.contains(15); }), "artworkForAlbum reply arrived");
    bool ok15 = false;
    frameResult(frames.value(15), &ok15);
    CHECK(ok15, "artworkForAlbum with artist succeeds");

    // Missing artwork settles exactly once with an error.
    send(16, QJsonObject{
                 {QStringLiteral("cmd"), QStringLiteral("artwork")},
                 {QStringLiteral("uri"), QStringLiteral("noart/missing.flac")},
             });
    CHECK(waitUntil([&] { return frames.contains(16); }), "missing artwork reply arrived");
    bool ok16 = true;
    frameResult(frames.value(16), &ok16);
    CHECK(!ok16, "missing artwork fails");


    // --- discriminating regressions (v2 architecture) ---

    // Artwork transfer state is destroyed after completion (no cycle):
    // the registry holds only weak pointers, so live count returns to 0.
    CHECK(waitUntil([&] { return service.debugLiveArtStates() == 0; }),
          "artwork transfer states destroyed after completion");

    // Shared original acquisition across thumbnail sizes: two concurrent
    // requests (edge 0 and 96) for one URI fetch the bytes once.
    fake.albumartCalls = 0;
    send(30, QJsonObject{
                 {QStringLiteral("cmd"), QStringLiteral("artwork")},
                 {QStringLiteral("uri"), QStringLiteral("shared/track.flac")},
                 {QStringLiteral("edge"), 0},
             });
    send(31, QJsonObject{
                 {QStringLiteral("cmd"), QStringLiteral("artwork")},
                 {QStringLiteral("uri"), QStringLiteral("shared/track.flac")},
                 {QStringLiteral("edge"), 96},
             });
    CHECK(waitUntil([&] { return frames.contains(30) && frames.contains(31); }),
          "shared-fetch replies arrived");
    CHECK(fake.albumartCalls == 45, "one shared fetch across edges (45 chunk calls for 225-byte jpeg)");

    // Corrupt thumbnail recovery: garbage at the thumb path is probed,
    // rejected, and regenerated.
    fake.artPayload = kTinyJpeg;
    send(32, QJsonObject{
                 {QStringLiteral("cmd"), QStringLiteral("artwork")},
                 {QStringLiteral("uri"), QStringLiteral("corrupt/track.flac")},
                 {QStringLiteral("edge"), 96},
             });
    CHECK(waitUntil([&] { return frames.contains(32); }), "thumb seed reply arrived");
    bool ok32 = false;
    const QJsonObject art32 = frameResult(frames.value(32), &ok32);
    const QString thumbPath32 = art32.value(QStringLiteral("thumbPath")).toString();
    CHECK(ok32 && !thumbPath32.isEmpty() && QFileInfo::exists(thumbPath32), "thumbnail created");
    {
        QFile corrupt(thumbPath32);
        CHECK(corrupt.open(QIODevice::WriteOnly), "thumb writable for corruption");
        corrupt.write("GARBAGE-NOT-A-JPEG");
        corrupt.close();
    }
    send(33, QJsonObject{
                 {QStringLiteral("cmd"), QStringLiteral("artwork")},
                 {QStringLiteral("uri"), QStringLiteral("corrupt/track.flac")},
                 {QStringLiteral("edge"), 96},
             });
    CHECK(waitUntil([&] { return frames.contains(33); }), "thumb recovery reply arrived");
    bool ok33 = false;
    const QJsonObject art33 = frameResult(frames.value(33), &ok33);
    bool regenerated = false;
    {
        QFile check(art33.value(QStringLiteral("thumbPath")).toString());
        if (check.open(QIODevice::ReadOnly)) {
            const QByteArray head = check.read(2);
            regenerated = head.size() == 2 && static_cast<unsigned char>(head[0]) == 0xFF
                && static_cast<unsigned char>(head[1]) == 0xD8;
        }
    }
    CHECK(ok33 && regenerated, "corrupt thumbnail regenerated");
    fake.artPayload = kTinyJpeg;

    // Endpoint-specific artwork identity: a second server serving
    // different bytes for the same URI must not collide with the cache.
    FakeMpd fake2;
    CHECK(fake2.listen(), "second fake listens");
    fake2.artPayload = kTinyJpegBlue;
    send(40, QJsonObject{
                 {QStringLiteral("cmd"), QStringLiteral("configure")},
                 {QStringLiteral("host"), QStringLiteral("127.0.0.1")},
                 {QStringLiteral("port"), fake.port()},
                 {QStringLiteral("timeoutMs"), 3000},
             });
    CHECK(waitUntil([&] { return frames.contains(40); }), "reconfigure reply arrived");
    send(41, QJsonObject{
                 {QStringLiteral("cmd"), QStringLiteral("configure")},
                 {QStringLiteral("host"), QStringLiteral("127.0.0.1")},
                 {QStringLiteral("port"), fake2.port()},
                 {QStringLiteral("timeoutMs"), 3000},
             });
    CHECK(waitUntil([&] { return frames.contains(41); }), "second endpoint reply arrived");
    // wait for a connected snapshot from the new endpoint
    CHECK(waitUntil([&] {
              int connected = 0;
              for (const QJsonObject &event : events)
                  if (event.value(QStringLiteral("event")).toString() == QLatin1String("changed")
                      && event.value(QStringLiteral("snapshot")).toObject().value(QStringLiteral("connected")).toBool(false))
                      connected++;
              return connected >= 2;
          }),
          "second endpoint connected snapshot");
    send(42, QJsonObject{
                 {QStringLiteral("cmd"), QStringLiteral("artwork")},
                 {QStringLiteral("uri"), QStringLiteral("album/track one.flac")},
                 {QStringLiteral("edge"), 0},
             });
    CHECK(waitUntil([&] { return frames.contains(42); }), "second endpoint artwork reply arrived");
    bool ok42 = false;
    const QJsonObject art42 = frameResult(frames.value(42), &ok42);
    bool otherBytes = false;
    {
        QFile f2(art42.value(QStringLiteral("path")).toString());
        otherBytes = f2.open(QIODevice::ReadOnly) && f2.readAll() == fake2.artPayload;
    }
    CHECK(ok42 && otherBytes, "endpoint identity separates artwork cache");
    send(43, QJsonObject{
                 {QStringLiteral("cmd"), QStringLiteral("configure")},
                 {QStringLiteral("host"), QStringLiteral("127.0.0.1")},
                 {QStringLiteral("port"), fake.port()},
                 {QStringLiteral("timeoutMs"), 3000},
             });
    CHECK(waitUntil([&] { return frames.contains(43); }), "back to first endpoint");
    CHECK(waitUntil([&] {
              int connected = 0;
              for (const QJsonObject &event : events)
                  if (event.value(QStringLiteral("event")).toString() == QLatin1String("changed")
                      && event.value(QStringLiteral("snapshot")).toObject().value(QStringLiteral("connected")).toBool(false))
                      connected++;
              return connected >= 3;
          }),
          "first endpoint reconnected snapshot");

    // Partition: idle lets only same-partition wakeups through.
    {
        int playerEvents = 0;
        auto countPlayerEvents = [&] {
            int n = 0;
            for (const QJsonObject &event : events)
                if (event.value(QStringLiteral("event")).toString() == QLatin1String("changed"))
                    for (const QJsonValue &sub : event.value(QStringLiteral("subsystems")).toArray())
                        if (sub.toString() == QLatin1String("player"))
                            n++;
            return n;
        };
        playerEvents = countPlayerEvents();
        fake.broadcastIdle(QStringLiteral("other"));
        // Negative: settle briefly, count must not move.
        {
            QElapsedTimer settleTimer;
            settleTimer.start();
            QEventLoop loop;
            QTimer poll;
            poll.setInterval(10);
            QObject::connect(&poll, &QTimer::timeout, &loop, [&] {
                if (settleTimer.elapsed() > 350)
                    loop.quit();
            });
            poll.start();
            loop.exec();
        }
        CHECK(countPlayerEvents() == playerEvents, "other-partition idle wakeup not delivered");
        send(50, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("switchPartition")},
                             {QStringLiteral("name"), QStringLiteral("other")}});
        CHECK(waitUntil([&] { return frames.contains(50); }), "switchPartition reply arrived");
        bool ok50 = false;
        frameResult(frames.value(50), &ok50);
        CHECK(ok50, "switchPartition succeeds");
        fake.broadcastIdle(QStringLiteral("other"));
        CHECK(waitUntil([&] { return countPlayerEvents() > playerEvents; }),
              "selected-partition idle wakeup delivered after switch");
        send(51, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("switchPartition")},
                             {QStringLiteral("name"), QStringLiteral("default")}});
        CHECK(waitUntil([&] { return frames.contains(51); }), "switch back reply arrived");
    }

    // Snapshot single-flight: a mutation during a delayed batch produces
    // exactly one follow-up batch, not a pile-up.
    {
        fake.statusDelayMs = 150;
        const int statusBefore = fake.statusCalls;
        send(60, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("setVolume")},
                             {QStringLiteral("volume"), 50}});
        CHECK(waitUntil([&] { return fake.statusCalls >= statusBefore + 1; }),
              "first delayed batch reached server");
        send(61, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("pause")},
                             {QStringLiteral("mode"), QStringLiteral("toggle")}});
        CHECK(waitUntil([&] { return fake.statusCalls >= statusBefore + 2; }),
              "follow-up batch after dirty-during-flight");
        fake.statusDelayMs = 0;
        {
            QElapsedTimer settleTimer;
            settleTimer.start();
            QEventLoop loop;
            QTimer poll;
            poll.setInterval(10);
            QObject::connect(&poll, &QTimer::timeout, &loop, [&] {
                if (settleTimer.elapsed() > 400)
                    loop.quit();
            });
            poll.start();
            loop.exec();
        }
        CHECK(fake.statusCalls == statusBefore + 2, "exactly one follow-up batch (single-flight)");
    }

    // Oversized raw response: bounded rejection, settled once, lane recovers.
    send(70, QJsonObject{
                 {QStringLiteral("cmd"), QStringLiteral("rawCommand")},
                 {QStringLiteral("line"), QStringLiteral("search \"(file contains 'bigline')\"")},
             });
    CHECK(waitUntil([&] { return frames.contains(70); }, 15000), "oversized raw reply arrived");
    CHECK(QString::fromUtf8(frames.value(70)).contains(QStringLiteral("response-too-large")),
          "oversized raw response rejected with response-too-large");
    CHECK(replyCounts.value(70) == 1, "oversized raw settled exactly once");
    CHECK(waitUntil([&] {
              for (const QJsonObject &event : events)
                  if (event.value(QStringLiteral("event")).toString() == QLatin1String("changed")
                      && event.value(QStringLiteral("snapshot")).toObject().value(QStringLiteral("connected")).toBool(false))
                      return true;
              return false;
          }, 15000),
          "lane recovered after oversized response");
    CHECK(replyCounts.value(70) == 1, "oversized raw still settled once after recovery");


    // --- closure regressions ---
    {
        // Search supersession under the real replaceKey contract: with an
        // 80 ms server delay, 10 rapid searches carrying one key execute
        // at most twice (active drains, latest transmits); all settle once.
        fake.searchDelayMs = 80;
        fake.searchExecutions = 0;
        for (int k = 0; k < 10; ++k) {
            send(200 + k, QJsonObject{
                              {QStringLiteral("cmd"), QStringLiteral("search")},
                              {QStringLiteral("tag"), QStringLiteral("title")},
                              {QStringLiteral("query"), QStringLiteral("Track")},
                              {QStringLiteral("offset"), 0},
                              {QStringLiteral("limit"), 10},
                              {QStringLiteral("replaceKey"), QStringLiteral("search:any")},
                          });
        }
        CHECK(waitUntil([&] { return frames.contains(209); }, 15000), "supersession latest reply arrived");
        bool ok209 = false;
        frameResult(frames.value(209), &ok209);
        CHECK(ok209, "latest superseding search succeeds");
        CHECK(fake.searchExecutions <= 2, "supersession executes at most 2 searches");
        bool allOnce = true;
        for (int k = 0; k < 10; ++k)
            allOnce = allOnce && replyCounts.value(200 + k) == 1;
        CHECK(allOnce, "superseded searches settle exactly once");
        fake.searchDelayMs = 0;
    }
    {
        // Partial lane failure: Query drop does not take Control down.
        fake.dropListOnce = true;
        send(220, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("libraryList")},
                              {QStringLiteral("kind"), QStringLiteral("album")}});
        CHECK(waitUntil([&] { return frames.contains(220); }), "dropped list reply settled");
        bool ok220 = true;
        frameResult(frames.value(220), &ok220);
        CHECK(!ok220, "dropped query lane list fails");
        send(221, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("pause")},
                              {QStringLiteral("mode"), QStringLiteral("toggle")}});
        CHECK(waitUntil([&] { return frames.contains(221); }), "control still answers during query outage");
        bool ok221 = false;
        frameResult(frames.value(221), &ok221);
        CHECK(ok221, "control usable while query lane down");
        send(222, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("libraryList")},
                              {QStringLiteral("kind"), QStringLiteral("album")}});
        CHECK(waitUntil([&] { return frames.contains(222); }, 15000), "query lane recovers");
        bool ok222 = false;
        frameResult(frames.value(222), &ok222);
        CHECK(ok222, "query lane usable after reconnect");
    }
    {
        // Failed partition selection leaves a coherent known state.
        send(230, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("switchPartition")},
                              {QStringLiteral("name"), QStringLiteral("bogus")}});
        CHECK(waitUntil([&] { return frames.contains(230); }), "failed switch reply arrived");
        bool ok230 = true;
        frameResult(frames.value(230), &ok230);
        CHECK(!ok230, "bogus partition switch fails");
        send(231, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("snapshot")}});
        CHECK(waitUntil([&] { return frames.contains(231); }), "post-failure snapshot arrived");
        bool ok231 = false;
        const QJsonObject snap231 = frameResult(frames.value(231), &ok231);
        // snapshot cmd returns last published snapshot (stale-flagged while
        // refreshing); the partition must still be the selected default.
        const QString part = snap231.value(QStringLiteral("snapshot"))
                                 .toObject().value(QStringLiteral("status"))
                                 .toObject().value(QStringLiteral("partition")).toString();
        CHECK(ok231 && (part == QLatin1String("default") || part.isEmpty()),
              "known partition retained after failed switch");
    }
    {
        // Dependent-chain ordering: playPos resolves to an id; an unrelated
        // delete queued behind the lookup must execute before playid, and
        // playid still targets the resolved stable id.
        fake.seedQueue(10);
        fake.verbLog.clear();
        send(240, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("playPos")},
                              {QStringLiteral("pos"), 3}});
        send(241, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("deleteAt")},
                              {QStringLiteral("pos"), 0}});
        CHECK(waitUntil([&] { return frames.contains(240); }), "playPos reply arrived");
        bool ok240 = false;
        frameResult(frames.value(240), &ok240);
        CHECK(ok240, "playPos succeeds across interleaved delete");
        auto idxHasPrefix = [&fake](const QString &prefix) {
            for (int i = 0; i < fake.verbLog.size(); ++i)
                if (fake.verbLog.at(i).startsWith(prefix))
                    return i;
            return -1;
        };
        const int idxInfo = idxHasPrefix(QStringLiteral("playlistinfo"));
        const int idxDel = idxHasPrefix(QStringLiteral("delete"));
        const int idxPlay = idxHasPrefix(QStringLiteral("playid 4"));
        CHECK(idxInfo >= 0 && idxDel > idxInfo && idxPlay > idxDel,
              "chain order: lookup, interleaved delete, playid by stable id");
    }
    {
        // Queue version bracket: [status, plchanges] in one batch.
        fake.seedQueue(100);
        send(250, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("playlistChanges")},
                              {QStringLiteral("version"), 100},
                              {QStringLiteral("offset"), 0},
                              {QStringLiteral("limit"), 50}});
        CHECK(waitUntil([&] { return frames.contains(250); }), "plchanges reply arrived");
        bool ok250 = false;
        const QJsonObject res250 = frameResult(frames.value(250), &ok250);
        CHECK(ok250 && res250.value(QStringLiteral("version")).toInt() == 100
                  && res250.value(QStringLiteral("length")).toInt() == 100
                  && res250.value(QStringLiteral("songs")).toArray().isEmpty(),
              "plchanges at current version returns no changes");
        fake.mutateDelete(5);
        send(251, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("playlistChanges")},
                              {QStringLiteral("version"), 100},
                              {QStringLiteral("offset"), 0},
                              {QStringLiteral("limit"), 200}});
        CHECK(waitUntil([&] { return frames.contains(251); }), "plchanges after delete arrived");
        bool ok251 = false;
        const QJsonObject res251 = frameResult(frames.value(251), &ok251);
        CHECK(ok251 && res251.value(QStringLiteral("version")).toInt() == 101
                  && res251.value(QStringLiteral("length")).toInt() == 99
                  && res251.value(QStringLiteral("songs")).toArray().size() == 94,
              "plchanges bracket consistent after external delete");
        // Mutation between status and plchanges inside the batch: the
        // committed label must never be fresher than the data.
        fake.seedQueue(50);
        fake.batchHook = [&fake] { fake.mutateDelete(0); };
        send(252, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("playlistChanges")},
                              {QStringLiteral("version"), 100},
                              {QStringLiteral("offset"), 0},
                              {QStringLiteral("limit"), 200}});
        CHECK(waitUntil([&] { return frames.contains(252); }), "midpoint-interleaved plchanges arrived");
        bool ok252 = false;
        const QJsonObject res252 = frameResult(frames.value(252), &ok252);
        CHECK(ok252 && res252.value(QStringLiteral("version")).toInt() == 100
                  && res252.value(QStringLiteral("length")).toInt() == 50,
              "mid-batch mutation: label stays at-or-before data freshness");
        fake.batchHook = nullptr;
    }
    {
        // Worker/transfer cancellation is observable: cancel during a
        // delayed fetch stops chunk calls and settles once as cancelled.
        fake.artDelayMs = 80;
        const int callsBefore = fake.albumartCalls;
        send(260, QJsonObject{
                      {QStringLiteral("cmd"), QStringLiteral("artwork")},
                      {QStringLiteral("uri"), QStringLiteral("slow/track.flac")},
                      {QStringLiteral("edge"), 96},
                      {QStringLiteral("requestKey"), QStringLiteral("u:slow/track.flac@96")},
                  });
        send(261, QJsonObject{
                      {QStringLiteral("cmd"), QStringLiteral("cancelRead")},
                      {QStringLiteral("replaceKey"), QStringLiteral("art:u:slow/track.flac@96")},
                  });
        CHECK(waitUntil([&] { return frames.contains(260); }), "cancelled artwork settled");
        CHECK(QString::fromUtf8(frames.value(260)).contains(QStringLiteral("cancelled")),
              "cancelled artwork reports cancelled");
        CHECK(replyCounts.value(260) == 1, "cancelled artwork settled exactly once");
        CHECK(fake.albumartCalls - callsBefore <= 2, "chunk loop stopped after cancellation");
        fake.artDelayMs = 0;
        CHECK(waitUntil([&] { return service.debugLiveArtStates() == 0; }),
              "transfer state destroyed after cancellation");
    }
    {
        // Oversized dimensions: bounded error, never a frontend-bound path.
        fake.artPayload = kHugeJpeg;
        send(270, QJsonObject{
                      {QStringLiteral("cmd"), QStringLiteral("artwork")},
                      {QStringLiteral("uri"), QStringLiteral("huge/track.flac")},
                      {QStringLiteral("edge"), 96},
                  });
        CHECK(waitUntil([&] { return frames.contains(270); }), "oversized artwork settled");
        bool ok270 = true;
        const QJsonObject res270 = frameResult(frames.value(270), &ok270);
        CHECK(!ok270 && res270.value(QStringLiteral("path")).toString().isEmpty(),
              "oversized artwork yields no frontend path");
        send(271, QJsonObject{
                      {QStringLiteral("cmd"), QStringLiteral("artwork")},
                      {QStringLiteral("uri"), QStringLiteral("huge/track.flac")},
                      {QStringLiteral("edge"), 0},
                  });
        CHECK(waitUntil([&] { return frames.contains(271); }), "oversized edge0 settled");
        bool ok271 = true;
        frameResult(frames.value(271), &ok271);
        CHECK(!ok271, "oversized edge0 also rejected");
        fake.artPayload = kTinyJpeg;
    }
    {
        // Cache maintenance under continued growth (reduced budgets):
        // file count converges back under the budget after publications.
        service.debugSetCacheBudgets(1024, 3, 2);
        for (int k = 0; k < 6; ++k) {
            send(280 + k, QJsonObject{
                              {QStringLiteral("cmd"), QStringLiteral("artwork")},
                              {QStringLiteral("uri"), QStringLiteral("maint/track%1.flac").arg(k)},
                              {QStringLiteral("edge"), 0},
                          });
        }
        const QString v2dir = cacheDir.path() + QStringLiteral("/artwork/v2");
        CHECK(waitUntil([&] {
                  QDir d(v2dir);
                  return d.entryList(QDir::Files).size() <= 6;
              }, 15000),
              "maintenance boundscontinued growth");
        service.debugSetCacheBudgets(512 * 1024 * 1024, 20000, 2000);
    }
    {
        // Duplicate lyrics acquisition prevention: two concurrent identical
        // requests share one find leg and settle with the same result.
        fake.findCalls = 0;
        const QJsonObject lyricsReq{
            {QStringLiteral("cmd"), QStringLiteral("lyrics")},
            {QStringLiteral("uri"), QStringLiteral("album/track one.flac")},
            {QStringLiteral("title"), QStringLiteral("Track One")},
            {QStringLiteral("duration"), 200.5},
            {QStringLiteral("sourceMode"), QStringLiteral("embedded")},
        };
        send(290, lyricsReq);
        send(291, lyricsReq);
        CHECK(waitUntil([&] { return frames.contains(290) && frames.contains(291); }),
              "duplicate lyrics replies arrived");
        bool ok290 = false, ok291 = false;
        const QJsonObject r290 = frameResult(frames.value(290), &ok290);
        const QJsonObject r291 = frameResult(frames.value(291), &ok291);
        CHECK(ok290 && ok291 && r290 == r291, "duplicate lyrics settle identically");
        CHECK(fake.findCalls == 1, "duplicate lyrics share one acquisition");
    }


    {
        // Recently played: backend-observed play starts, deduped by file,
        // persisted across service instances.
        auto queryRecent = [&](int id) {
            send(id, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("recentlyPlayed")},
                                 {QStringLiteral("limit"), 8}});
        };
        auto recentSongs = [&](int id) {
            bool ok = false;
            return frameResult(frames.value(id), &ok).value(QStringLiteral("songs")).toArray();
        };
        fake.fakeElapsed = 0.5;
        fake.currentFileOverride = QStringLiteral("album/track one.flac");
        send(300, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("play")}});
        CHECK(waitUntil([&] { return frames.contains(300); }), "play reply arrived");
        int qid = 310;
        queryRecent(qid);
        bool gotOne = waitUntil([&] {
            if (!frames.contains(qid)) return false;
            if (recentSongs(qid).size() == 1) return true;
            queryRecent(++qid);
            return false;
        }, 10000);
        CHECK(gotOne, "play start recorded");
        // Mid-song snapshot (elapsed large) does not duplicate.
        fake.fakeElapsed = 42.0;
        send(301, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("pause")},
                              {QStringLiteral("mode"), QStringLiteral("toggle")}});
        CHECK(waitUntil([&] { return frames.contains(301); }), "toggle reply arrived");
        queryRecent(311);
        CHECK(waitUntil([&] { return frames.contains(311); }), "recent query reply arrived");
        CHECK(recentSongs(311).size() == 1, "mid-song snapshot does not duplicate play");
        // Second track starts: newest first.
        fake.currentFileOverride = QStringLiteral("album/track two.flac");
        fake.fakeElapsed = 0.2;
        send(302, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("next")}});
        CHECK(waitUntil([&] { return frames.contains(302); }), "next reply arrived");
        int qid2 = 320;
        queryRecent(qid2);
        bool gotTwo = waitUntil([&] {
            if (!frames.contains(qid2)) return false;
            const QJsonArray songs = recentSongs(qid2);
            if (songs.size() == 2
                && songs.first().toObject().value(QStringLiteral("file")).toString()
                       == QLatin1String("album/track two.flac"))
                return true;
            queryRecent(++qid2);
            return false;
        }, 10000);
        CHECK(gotTwo, "second play start recorded newest-first");
        fake.currentFileOverride.clear();
        fake.fakeElapsed = 12.25;
    }


    {
        // --- artist banners (fanart.tv via isolated HTTP fixture) ---
        FakeHttp http;
        CHECK(http.listen(), "banner http fixture listens");
        qputenv("VB_FANART_BASE_URL",
                QByteArrayLiteral("http://127.0.0.1:") + QByteArray::number(http.port()) + "/v3.2");
        qputenv("VB_MB_BASE_URL",
                QByteArrayLiteral("http://127.0.0.1:") + QByteArray::number(http.port()) + "/ws/2");
        qputenv("VB_AUDIODB_BASE_URL",
                QByteArrayLiteral("http://127.0.0.1:") + QByteArray::number(http.port()) + "/api");
        QTemporaryDir bannerCache;
        Service bs;
        bs.setCacheDir(bannerCache.path() + QStringLiteral("/artwork"));
        QHash<int, QByteArray> bframes;
        QHash<int, int> bcounts;
        bs.setResponder([&bframes, &bcounts](QJsonValue id, vb::ipc::Reply reply) {
            bcounts[int(id.toDouble())]++;
            bframes.insert(int(id.toDouble()), reply.frame(id));
        });
        bs.setEventSink([](const QJsonObject &) {});
        auto sendB = [&bs, &bframes](int id, const QJsonObject &fields) {
            QJsonObject request = fields;
            request.insert(QStringLiteral("id"), id);
            const vb::ipc::Reply reply = bs.handle(request);
            if (!reply.isEmpty())
                bframes.insert(id, reply.frame(request.value(QStringLiteral("id"))));
        };
        auto configureBanners = [&](bool enabled, const QString &key) {
            sendB(900, QJsonObject{
                           {QStringLiteral("cmd"), QStringLiteral("configure")},
                           {QStringLiteral("host"), QStringLiteral("127.0.0.1")},
                           {QStringLiteral("port"), fake.port()},
                           {QStringLiteral("timeoutMs"), 3000},
                           {QStringLiteral("artistBanners"), enabled},
                           {QStringLiteral("fanartApiKey"), key},
                       });
        };
        auto bannerReq = [&](int id, const QString &artist, const QString &mbid) {
            sendB(id, QJsonObject{
                          {QStringLiteral("cmd"), QStringLiteral("artistBanner")},
                          {QStringLiteral("artist"), artist},
                          {QStringLiteral("mbid"), mbid},
                          {QStringLiteral("edge"), 96},
                      });
        };
        const QString nirvanaMbid = QStringLiteral("f4a31f0a-51dd-4fa7-986d-3095c40c5ed9");
        auto fanartOkFor = [&](const QString &mbid) {
            const QString imgUrl = QStringLiteral("http://127.0.0.1:%1/img.jpg").arg(http.port());
            return QStringLiteral(R"({"name":"Nirvana","artistbackground":[{"url":"%1","likes":"5","width":"1920","height":"1080"}]})")
                .arg(imgUrl).toUtf8();
        };

        // Disabled: zero external requests.
        configureBanners(false, QStringLiteral("testkey"));
        bannerReq(901, QStringLiteral("Nirvana"), nirvanaMbid);
        CHECK(waitUntil([&] { return bframes.contains(901); }), "disabled banner settled");
        CHECK(http.totalHits() == 0, "disabled feature makes no external requests");

        // Enabled without a fanart key: TheAudioDB public-key fallback,
        // still zero fanart.tv requests.
        configureBanners(true, QStringLiteral(""));
        http.audiodbMbidBody = QStringLiteral(R"({"artists":[{"strArtist":"Nirvana","strMusicBrainzID":"%1","strArtistFanart":"http://127.0.0.1:%2/img.jpg","strArtistWideThumb":""}]})")
                                       .arg(nirvanaMbid).arg(http.port()).toUtf8();
        http.imageBody = kTinyJpeg;
        bannerReq(902, QStringLiteral("Nirvana"), nirvanaMbid);
        CHECK(waitUntil([&] { return bframes.contains(902); }), "keyless banner settled");
        bool ok902 = false;
        const QJsonObject res902 = frameResult(bframes.value(902), &ok902);
        CHECK(ok902 && res902.value(QStringLiteral("provider")).toString() == QLatin1String("theaudiodb"),
              "keyless fallback serves banner via TheAudioDB");
        CHECK(http.hits.value(QStringLiteral("audiodbMbid")) == 1
                  && http.hits.value(QStringLiteral("fanart:") + nirvanaMbid) == 0,
              "keyless path hits only TheAudioDB");

        // Keyless name-only resolution via TheAudioDB search (exact match).
        configureBanners(true, QStringLiteral(""));
        http.audiodbSearchBody = QStringLiteral(R"({"artists":[{"strArtist":"Name Band","strMusicBrainzID":"88888888-9999-aaaa-bbbb-cccccccccccc","strArtistFanart":"http://127.0.0.1:%1/img.jpg"}]})")
                                       .arg(http.port()).toUtf8();
        http.imageBody = kTinyJpeg;
        bannerReq(915, QStringLiteral("Name Band"), QString());
        CHECK(waitUntil([&] { return bframes.contains(915); }), "audiodb name-search banner arrived");
        bool ok915 = false;
        frameResult(bframes.value(915), &ok915);
        CHECK(ok915 && http.hits.value(QStringLiteral("audiodbSearch")) == 1,
              "name-only keyless banner resolves via TheAudioDB search");
        configureBanners(true, QStringLiteral("testkey"));

        // MBID direct path + disk cache reuse.
        configureBanners(true, QStringLiteral("testkey"));
        http.fanartBody = fanartOkFor(nirvanaMbid);
        http.imageBody = kTinyJpeg;
        bannerReq(903, nirvanaMbid.isEmpty() ? QString() : QStringLiteral("Nirvana"), nirvanaMbid);
        CHECK(waitUntil([&] { return bframes.contains(903); }), "mbid banner reply arrived");
        bool ok903 = false;
        const QJsonObject res903 = frameResult(bframes.value(903), &ok903);
        CHECK(ok903 && QFileInfo::exists(res903.value(QStringLiteral("path")).toString()),
              "mbid banner downloaded and cached");
        const int fanartHitsAfterFirst = http.hits.value(QStringLiteral("fanart:") + nirvanaMbid);
        bannerReq(904, QStringLiteral("Nirvana"), nirvanaMbid);
        CHECK(waitUntil([&] { return bframes.contains(904); }), "cached banner reply arrived");
        CHECK(http.hits.value(QStringLiteral("fanart:") + nirvanaMbid) == fanartHitsAfterFirst,
              "cached banner does not re-query provider");

        // Name-only exact match via MusicBrainz.
        const QString dedupeMbid = QStringLiteral("11111111-2222-3333-4444-555555555555");
        http.mbBody = QStringLiteral(R"({"artists":[{"name":"Deduped Band","id":"%1","score":100}]})")
                          .arg(dedupeMbid).toUtf8();
        http.fanartBody = fanartOkFor(dedupeMbid);
        bannerReq(905, QStringLiteral("Deduped Band"), QString());
        CHECK(waitUntil([&] { return bframes.contains(905); }), "name-resolved banner arrived");
        bool ok905 = false;
        frameResult(bframes.value(905), &ok905);
        CHECK(ok905, "exact name match resolves via MusicBrainz");

        // Ambiguous name: two exact matches -> no banner, no fanart call.
        http.mbBody = QStringLiteral(R"({"artists":[{"name":"Ambiguous","id":"11111111-2222-3333-4444-555555555555"},{"name":"Ambiguous","id":"22222222-3333-4444-5555-666666666666"}]})").toUtf8();
        const int fanartBeforeAmbiguous = http.hits.value(QStringLiteral("fanart:") + dedupeMbid);
        bannerReq(906, QStringLiteral("Ambiguous"), QString());
        CHECK(waitUntil([&] { return bframes.contains(906); }), "ambiguous banner settled");
        bool ok906 = true;
        frameResult(bframes.value(906), &ok906);
        CHECK(!ok906 && http.hits.value(QStringLiteral("fanart:") + dedupeMbid) == fanartBeforeAmbiguous,
              "ambiguous name yields no banner and no provider call");

        // Concurrent dedupe: two requests, one provider fetch.
        const QString raceMbid = QStringLiteral("33333333-4444-5555-6666-777777777777");
        http.fanartBody = fanartOkFor(raceMbid);
        bannerReq(907, QStringLiteral("Race Band"), raceMbid);
        bannerReq(908, QStringLiteral("Race Band"), raceMbid);
        CHECK(waitUntil([&] { return bframes.contains(907) && bframes.contains(908); }),
              "deduped banner replies arrived");
        CHECK(http.hits.value(QStringLiteral("fanart:") + raceMbid) == 1,
              "concurrent banner requests share one fetch");

        // 429 with Retry-After: bounded retry then success.
        const QString limitedMbid = QStringLiteral("44444444-5555-6666-7777-888888888888");
        http.fanartBody = fanartOkFor(limitedMbid);
        http.fanart429Mbid = limitedMbid;
        http.fanart429Done = false;
        bannerReq(909, QStringLiteral("Limited Band"), limitedMbid);
        CHECK(waitUntil([&] { return bframes.contains(909); }, 15000), "429 retried reply arrived");
        bool ok909 = false;
        frameResult(bframes.value(909), &ok909);
        CHECK(ok909 && http.hits.value(QStringLiteral("fanart:") + limitedMbid) == 2,
              "429 honoured with bounded retry");

        // Oversized dimensions: bounded error, no frontend path, negatively cached.
        const QString hugeMbid = QStringLiteral("55555555-6666-7777-8888-999999999999");
        http.fanartBody = fanartOkFor(hugeMbid);
        http.imageBody = kHugeJpeg;
        bannerReq(910, QStringLiteral("Huge Band"), hugeMbid);
        CHECK(waitUntil([&] { return bframes.contains(910); }), "oversized banner settled");
        bool ok910 = true;
        const QJsonObject res910 = frameResult(bframes.value(910), &ok910);
        CHECK(!ok910 && res910.value(QStringLiteral("path")).toString().isEmpty(),
              "oversized banner yields no path");
        const int hugeHits = http.hits.value(QStringLiteral("fanart:") + hugeMbid);
        bannerReq(911, QStringLiteral("Huge Band"), hugeMbid);
        CHECK(waitUntil([&] { return bframes.contains(911); }), "oversized repeat settled");
        CHECK(http.hits.value(QStringLiteral("fanart:") + hugeMbid) == hugeHits,
              "oversized absence negatively cached");

        // Corrupt image: error, not negatively cached (retry reaches provider).
        const QString corruptMbid = QStringLiteral("66666666-7777-8888-9999-aaaaaaaaaaaa");
        http.fanartBody = fanartOkFor(corruptMbid);
        http.imageBody = QByteArrayLiteral("definitely not an image");
        bannerReq(912, QStringLiteral("Corrupt Band"), corruptMbid);
        CHECK(waitUntil([&] { return bframes.contains(912); }), "corrupt banner settled");
        bool ok912 = true;
        frameResult(bframes.value(912), &ok912);
        CHECK(!ok912, "corrupt banner rejected");
        const int corruptHits = http.hits.value(QStringLiteral("fanart:") + corruptMbid);
        bannerReq(913, QStringLiteral("Corrupt Band"), corruptMbid);
        CHECK(waitUntil([&] { return bframes.contains(913); }), "corrupt retry settled");
        CHECK(http.hits.value(QStringLiteral("fanart:") + corruptMbid) == corruptHits + 1,
              "corrupt failure not negatively cached");

        // Disabling mid-acquisition settles the flight as cancelled.
        http.imageBody = kTinyJpeg;
        const QString cancelMbid = QStringLiteral("77777777-8888-9999-aaaa-bbbbbbbbbbbb");
        http.fanartBody = fanartOkFor(cancelMbid);
        bannerReq(914, QStringLiteral("Cancel Band"), cancelMbid);
        configureBanners(false, QStringLiteral("testkey"));
        CHECK(waitUntil([&] { return bframes.contains(914); }), "disable settles in-flight banner");
        CHECK(QString::fromUtf8(bframes.value(914)).contains(QStringLiteral("cancelled")),
              "disable during acquisition settles cancelled");
        configureBanners(true, QStringLiteral("testkey"));

        {
            // Cancel while the provider request is in flight: settles once
            // as cancelled, and a later request for the same identity
            // starts a fresh flight (no dead-flight trap).
            const QString cancelMbid2 = QStringLiteral("88888888-9999-aaaa-bbbb-cccccccccccc");
            http.fanartBody = fanartOkFor(cancelMbid2);
            http.imageBody = kTinyJpeg;
            http.fanartDelayMs = 400;
            sendB(922, QJsonObject{
                           {QStringLiteral("cmd"), QStringLiteral("artistBanner")},
                           {QStringLiteral("artist"), QStringLiteral("Slow Band")},
                           {QStringLiteral("mbid"), cancelMbid2},
                           {QStringLiteral("edge"), 96},
                           {QStringLiteral("requestKey"), QStringLiteral("banner:current")},
                       });
            sendB(923, QJsonObject{
                           {QStringLiteral("cmd"), QStringLiteral("cancelRead")},
                           {QStringLiteral("replaceKey"), QStringLiteral("banner:banner:current")},
                       });
            CHECK(waitUntil([&] { return bframes.contains(922); }), "in-flight banner cancel settled");
            CHECK(QString::fromUtf8(bframes.value(922)).contains(QStringLiteral("cancelled")),
                  "in-flight banner settles cancelled");
            http.fanartDelayMs = 0;
            bannerReq(924, QStringLiteral("Slow Band"), cancelMbid2);
            CHECK(waitUntil([&] { return bframes.contains(924); }, 15000), "post-cancel banner settled");
            bool ok924 = false;
            frameResult(bframes.value(924), &ok924);
            CHECK(ok924, "same identity succeeds after cancellation");
            CHECK(bcounts.value(922) == 1, "cancelled banner settled exactly once");
        }

        qunsetenv("VB_FANART_BASE_URL");
        qunsetenv("VB_MB_BASE_URL");
        qunsetenv("VB_AUDIODB_BASE_URL");
    }

    send(11, QJsonObject{{QStringLiteral("cmd"), QStringLiteral("disconnect")}});
    CHECK(waitUntil([&] {
        for (const QJsonObject &event : events) {
            if (event.value(QStringLiteral("event")).toString() == QLatin1String("changed")) {
                const QJsonObject snap = event.value(QStringLiteral("snapshot")).toObject();
                if (!snap.value(QStringLiteral("connected")).toBool(true)
                    && snap.value(QStringLiteral("error")).toString() == QLatin1String("Disconnected"))
                    return true;
            }
        }
        return false;
    }), "disconnect event");
}


// --- library index ----------------------------------------------------------

static Entries songRecord(const QString &file, const QList<QPair<QString, QString>> &tags)
{
    Entries e{{QStringLiteral("file"), file}};
    e.append(tags);
    return e;
}

static void testLibraryIndex()
{
    CHECK(foldForSearch(QStringLiteral("Björk")) == QLatin1String("bjork"), "fold strips diacritics");
    CHECK(foldForSearch(QStringLiteral("DØVES")) == QLatin1String("doves"), "fold transliterates ø");
    CHECK(foldForSearch(QStringLiteral("Straße")) == QLatin1String("strasse"), "fold case-folds ß");
    CHECK(foldForSearch(QStringLiteral("AC/DC")) == QLatin1String("ac/dc"), "ascii fast path lowers");

    LibraryIndex index;
    Entries page;
    auto add = [&page](const Entries &record) { page.append(record); };
    // Album with AlbumArtist, tracks out of order on disk.
    add(songRecord(QStringLiteral("Pink Floyd/DSOTM/02 Money.flac"),
                   {{QStringLiteral("Title"), QStringLiteral("Money")},
                    {QStringLiteral("Artist"), QStringLiteral("Pink Floyd")},
                    {QStringLiteral("AlbumArtist"), QStringLiteral("Pink Floyd")},
                    {QStringLiteral("Album"), QStringLiteral("The Dark Side of the Moon")},
                    {QStringLiteral("Track"), QStringLiteral("6/10")},
                    {QStringLiteral("Date"), QStringLiteral("1973-03-01")},
                    {QStringLiteral("duration"), QStringLiteral("382.5")},
                    {QStringLiteral("Added"), QStringLiteral("2024-01-02T00:00:00Z")}}));
    add(songRecord(QStringLiteral("Pink Floyd/DSOTM/01 Speak.flac"),
                   {{QStringLiteral("Title"), QStringLiteral("Speak to Me")},
                    {QStringLiteral("Artist"), QStringLiteral("Pink Floyd")},
                    {QStringLiteral("AlbumArtist"), QStringLiteral("Pink Floyd")},
                    {QStringLiteral("Album"), QStringLiteral("The Dark Side of the Moon")},
                    {QStringLiteral("Track"), QStringLiteral("1")},
                    {QStringLiteral("Date"), QStringLiteral("1973")},
                    {QStringLiteral("duration"), QStringLiteral("68")},
                    {QStringLiteral("Added"), QStringLiteral("2024-01-01T00:00:00Z")}}));
    // Untagged compilation (no AlbumArtist): one album by directory,
    // credited to "Various Artists".
    add(songRecord(QStringLiteral("Comp/a.mp3"),
                   {{QStringLiteral("Title"), QStringLiteral("Lovely Day")},
                    {QStringLiteral("Artist"), QStringLiteral("Bill Withers")},
                    {QStringLiteral("Album"), QStringLiteral("Greatest Hits")},
                    {QStringLiteral("Track"), QStringLiteral("2")},
                    {QStringLiteral("Added"), QStringLiteral("2025-05-05T00:00:00Z")}}));
    add(songRecord(QStringLiteral("Comp/b.mp3"),
                   {{QStringLiteral("Title"), QStringLiteral("Jóga")},
                    {QStringLiteral("Artist"), QStringLiteral("Björk")},
                    {QStringLiteral("Album"), QStringLiteral("Greatest Hits")},
                    {QStringLiteral("Track"), QStringLiteral("1")},
                    {QStringLiteral("Genre"), QStringLiteral("Electronic")}}));
    // Same album name, different artist and directory: a different album.
    add(songRecord(QStringLiteral("Queen/GH/01.mp3"),
                   {{QStringLiteral("Title"), QStringLiteral("Bohemian Rhapsody")},
                    {QStringLiteral("Artist"), QStringLiteral("Queen")},
                    {QStringLiteral("AlbumArtist"), QStringLiteral("Queen")},
                    {QStringLiteral("Album"), QStringLiteral("Greatest Hits")},
                    {QStringLiteral("Composer"), QStringLiteral("Freddie Mercury")}}));
    // No tags at all: title from the file name.
    add(songRecord(QStringLiteral("loose/Untitled Demo.ogg"), {}));

    CHECK(index.addRecords(page, 0) == 6, "index parses six records");
    CHECK(index.addRecords(page, 8) == -1, "index refuses past the song cap");

    // Fresh index without the over-cap partial page for exact counts.
    LibraryIndex lib;
    lib.addRecords(page, 0);
    lib.finalize();
    CHECK(lib.songCount() == 6, "six songs");
    CHECK(lib.albumCount() == 3, "greatest hits splits by artist/dir: 3 albums");
    CHECK(lib.song(5).title == QLatin1String("Untitled Demo"), "untagged title from file name");

    // Search: multi-token across fields, diacritics, ranking.
    auto titles = [&lib](const QList<int> &hits) {
        QStringList out;
        for (int i : hits)
            out.append(lib.song(i).title);
        return out;
    };
    std::optional<QList<int>> hits = lib.search(QStringLiteral("pink money"), QStringLiteral("any"));
    CHECK(hits && titles(*hits) == QStringList{QStringLiteral("Money")}, "tokens AND across artist+title");
    hits = lib.search(QStringLiteral("BJORK"), QStringLiteral("any"));
    CHECK(hits && titles(*hits) == QStringList{QStringLiteral("Jóga")}, "diacritic-insensitive artist match");
    hits = lib.search(QStringLiteral("joga"), QStringLiteral("title"));
    CHECK(hits && hits->size() == 1, "title scope folds too");
    hits = lib.search(QStringLiteral("greatest"), QStringLiteral("artist"));
    CHECK(hits && hits->isEmpty(), "artist scope ignores album text");
    hits = lib.search(QStringLiteral("mercury"), QStringLiteral("composer"));
    CHECK(hits && titles(*hits) == QStringList{QStringLiteral("Bohemian Rhapsody")}, "composer scope");
    hits = lib.search(QStringLiteral("demo"), QStringLiteral("any"));
    CHECK(hits && hits->size() == 1, "file path is searchable under any");
    hits = lib.search(QStringLiteral("x"), QStringLiteral("nonsense"));
    CHECK(!hits.has_value(), "unknown scope defers to MPD");
    hits = lib.search(QStringLiteral("lo"), QStringLiteral("any"));
    // "Lovely Day" (title prefix) ranks before "Pink Floyd" / "Greatest
    // Hits" style matches and file-path-only matches.
    CHECK(hits && !hits->isEmpty() && lib.song(hits->first()).title == QLatin1String("Lovely Day"),
          "title prefix ranks first");

    // Albums: track order, artist attribution, representative URI.
    const QList<int> dsotm = lib.albumSongs({}, QStringLiteral("the dark side of the moon"), {});
    CHECK(titles(dsotm) == QStringList({QStringLiteral("Speak to Me"), QStringLiteral("Money")}),
          "album songs in track order");
    const QList<int> queenGh = lib.albumSongs({}, QStringLiteral("Greatest Hits"), QStringLiteral("queen"));
    CHECK(titles(queenGh) == QStringList{QStringLiteral("Bohemian Rhapsody")}, "album narrowed by artist");
    const QList<int> anyGh = lib.albumSongs({}, QStringLiteral("Greatest Hits"), {});
    CHECK(anyGh.size() == 3, "album by name spans same-named albums");
    const QVector<MpdAlbum> albums = lib.albumList({});
    bool sawVarious = false;
    QString compKey;
    for (const MpdAlbum &a : albums) {
        if (a.artist == QLatin1String("Various Artists")) {
            sawVarious = true;
            compKey = a.key;
            CHECK(a.tracks == 2, "compilation has both tracks");
            CHECK(a.uri == QLatin1String("Comp/b.mp3"), "compilation uri is track 1");
        }
    }
    CHECK(sawVarious, "mixed-artist untagged album is Various Artists");
    CHECK(lib.albumSongs(compKey, {}, {}).size() == 2, "album by key");
    CHECK(lib.albumUri(QStringLiteral("The Dark Side of the Moon"), QStringLiteral("Pink Floyd"))
              == QLatin1String("Pink Floyd/DSOTM/01 Speak.flac"), "albumUri picks first track");
    CHECK(lib.albumList(QStringLiteral("queen")).size() == 1, "album filter matches artist");

    // Artists include album-artist credits; artist albums newest first.
    CHECK(lib.artistSongs(QStringLiteral("PINK FLOYD")).size() == 2, "artist lookup folds case");
    CHECK(lib.namedList(true, {}).size() == 4, "four artists");
    CHECK(lib.namedList(false, {}).size() == 1, "one genre");
    CHECK(lib.genreSongs(QStringLiteral("electronic")).size() == 1, "genre lookup");

    // Sorting: descending primary key, ascending album order within.
    QList<int> all = lib.allSongs();
    lib.sortSongs(all, LibraryIndex::Sort::Album, true);
    CHECK(titles(all).indexOf(QStringLiteral("Speak to Me")) + 1
              == titles(all).indexOf(QStringLiteral("Money")), "desc album sort keeps track order");
    all = lib.allSongs();
    lib.sortSongs(all, LibraryIndex::Sort::Duration, true);
    CHECK(lib.song(all.first()).title == QLatin1String("Money"), "duration desc");
    const QList<int> recent = lib.recentlyAdded(2);
    CHECK(titles(recent) == QStringList({QStringLiteral("Lovely Day"), QStringLiteral("Money")}),
          "recently added newest first");
    CHECK(LibraryIndex::parseSort(QStringLiteral("year")) == LibraryIndex::Sort::Date, "year alias");

    // Indexed records equal the direct MPD conversion.
    const QJsonArray direct = recordsToJson(page, {QStringLiteral("file")});
    QJsonArray indexed;
    for (const MpdRecord &record : lib.songRecords(lib.allSongs(), 0, -1))
        indexed.append(mpdRecordToJsonObject(record));
    CHECK(indexed == direct, "indexed song records match recordsToJson");

    LibraryIndex refreshed;
    Entries updated = page;
    updated.replace(1, {QStringLiteral("Title"), QStringLiteral("Money (remastered)")});
    CHECK(refreshed.addRecords(updated, 0, &lib) == 6, "refresh accepts changed and unchanged songs");
    refreshed.finalize();
    CHECK(refreshed.song(0).title == QLatin1String("Money (remastered)")
              && lib.song(0).title == QLatin1String("Money"), "refresh leaves the published index intact");
    CHECK(refreshed.song(1).title.constData() == lib.song(1).title.constData(),
          "refresh shares unchanged song text storage");
    CHECK(refreshed.albumSongs({}, QStringLiteral("the dark side of the moon"), {}) == dsotm,
          "refresh rebuilds collection membership");

    // Sharing tag layouts must preserve repeated keys and arbitrary MPD tags
    // across pages and through a refresh with a different tag order.
    const Entries tagged = {
        {QStringLiteral("file"), QStringLiteral("multi.flac")},
        {QStringLiteral("Artist"), QStringLiteral("First")},
        {QStringLiteral("Artist"), QStringLiteral("Second")},
        {QStringLiteral("X-Tag"), QStringLiteral("value")},
    };
    LibraryIndex multi;
    multi.addRecords(tagged, 0);
    Entries second = tagged;
    second[0].second = QStringLiteral("another.flac");
    multi.addRecords(second, 0);
    multi.finalize();
    CHECK(multi.artistSongs(QStringLiteral("Second")) == QList<int>({0, 1}),
          "shared layout retains every artist credit");
    second.swapItemsAt(1, 2);
    LibraryIndex reordered;
    reordered.addRecords(tagged, 0, &multi);
    reordered.addRecords(second, 0, &multi);
    reordered.finalize();
    const auto records = reordered.songRecords(reordered.allSongs(), 1, 1);
    CHECK(records.size() == 1
              && mpdRecordToJsonObject(records.first()) == entriesToObject(second),
          "changed tag order and unknown fields survive indexed paging");
}

// Regression: a response longer than the per-turn line budget, delivered in
// one burst, must arrive complete (the yield used to drop one line).
static void testLongResponseYield()
{
    QTcpServer server;
    CHECK(server.listen(QHostAddress::LocalHost), "yield server listens");
    // Tiny lines so one socket read carries far more than the 8192-line
    // turn budget (the condition that used to drop a line).
    const int songs = 8000; // 4 lines each: 32k lines in ~200 KiB
    QObject::connect(&server, &QTcpServer::newConnection, [&server, songs] {
        while (QTcpSocket *sock = server.nextPendingConnection()) {
            sock->write("OK MPD 0.25.0\n");
            auto buffer = std::make_shared<QByteArray>();
            QObject::connect(sock, &QTcpSocket::readyRead, sock, [sock, buffer, songs] {
                buffer->append(sock->readAll());
                int nl;
                while ((nl = buffer->indexOf('\n')) >= 0) {
                    const QByteArray line = buffer->left(nl);
                    buffer->remove(0, nl + 1);
                    if (line.startsWith("idle")) {
                        continue; // hold
                    } else if (line.startsWith("noidle")) {
                        sock->write("OK\n");
                    } else if (line.startsWith("commands")) {
                        sock->write("command: search\nOK\n");
                    } else if (line.startsWith("search")) {
                        QByteArray out;
                        out.reserve(songs * 64);
                        for (int i = 0; i < songs; ++i) {
                            out += "file: " + QByteArray::number(i) + "\n";
                            out += "Title: t\nArtist: a\nduration: 1\n";
                        }
                        out += "OK\n";
                        sock->write(out);
                    } else {
                        sock->write("OK\n");
                    }
                }
            });
        }
    });
    Client client;
    Config config;
    config.host = QStringLiteral("127.0.0.1");
    config.port = server.serverPort();
    config.timeoutMs = 5000;
    client.configure(config);
    bool done = false;
    Response got;
    client.execQuery(QStringLiteral("search"), {QStringLiteral("(base '')")},
                     [&](const Response &response) {
                         got = response;
                         done = true;
                     });
    CHECK(waitUntil([&] { return done; }), "long response settles");
    CHECK(got.ok, "long response ok");
    CHECK(got.entries.size() == songs * 4, "long response keeps every line across yields");
    int files = 0;
    for (const auto &pair : got.entries)
        if (pair.first == QLatin1String("file"))
            ++files;
    CHECK(files == songs, "every record boundary survives");
    client.shutdown();
}

static QString canonicalJsonObject(const QJsonObject &object)
{
    return QString::fromUtf8(QJsonDocument(object).toJson(QJsonDocument::Compact));
}

static bool sameQueueLibraryRequest(const QueueLibraryRequest &a, const QueueLibraryRequest &b)
{
    return a.command == b.command && a.replaceKey == b.replaceKey && a.uri == b.uri
        && a.tag == b.tag && a.value == b.value && a.query == b.query
        && a.expression == b.expression && a.kind == b.kind && a.name == b.name
        && a.artist == b.artist && a.key == b.key && a.filter == b.filter
        && a.sort == b.sort && a.group == b.group && a.mode == b.mode
        && a.fromName == b.fromName && a.toName == b.toName && a.offset == b.offset
        && a.limit == b.limit && a.hasLimit == b.hasLimit && a.version == b.version
        && a.songId == b.songId && a.position == b.position && a.afterId == b.afterId
        && a.pos == b.pos && a.fromPos == b.fromPos && a.toPos == b.toPos
        && a.fromId == b.fromId && a.toId == b.toId && a.id1 == b.id1 && a.id2 == b.id2
        && a.shuffleFrom == b.shuffleFrom && a.shuffleTo == b.shuffleTo
        && a.uris == b.uris && a.ids == b.ids && a.playFirst == b.playFirst
        && a.desc == b.desc && a.keepCurrent == b.keepCurrent;
}

static void testQueueLibraryParity()
{
    QJSEngine engine;
    auto checkAdapters = [&engine](const QueueLibraryReply &reply, const char *label) {
        const QJsonObject external = queueLibraryReplyToJsonObject(reply);
        const QJsonValue fromJs = QJsonValue::fromVariant(queueLibraryReplyToJsValue(&engine, reply).toVariant());
        const QString expected = canonicalJsonObject(external);
        CHECK(expected == canonicalJsonObject(fromJs.toObject()),
              std::string(label) + " bridge QJSValue parity");
    };

    const MpdRecord songA = mpdRecordFromEntries({
        {QStringLiteral("file"), QStringLiteral("a.flac")},
        {QStringLiteral("Title"), QStringLiteral("A")},
        {QStringLiteral("Artist"), QStringLiteral("One")},
        {QStringLiteral("Artist"), QStringLiteral("Two")},
        {QStringLiteral("duration"), QStringLiteral("12.5")},
    });
    const MpdRecord songB = mpdRecordFromEntries({{"file", QStringLiteral("b.flac")}});

    {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::SongsPage;
        reply.songs = {songA};
        reply.hasTotal = true;
        reply.total = 1;
        reply.hasOffset = true;
        reply.offset = 0;
        reply.hasSorted = true;
        reply.sorted = true;
        reply.hasSource = true;
        reply.source = QStringLiteral("index");
        reply.hasAlbums = true;
        MpdAlbum album;
        album.key = QStringLiteral("k");
        album.album = QStringLiteral("Album");
        album.artist = QStringLiteral("Artist");
        album.hasArtist = true;
        album.hasDetails = true;
        album.year = 2020;
        album.tracks = 2;
        album.duration = 300;
        album.addedMs = 1700000000000LL;
        album.uri = QStringLiteral("a.flac");
        reply.albums = {album};
        checkAdapters(reply, "songs page / album details");
    }
    {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::QueueWindow;
        reply.songs = {songA, songB};
        reply.offset = 4;
        reply.version = 100;
        reply.length = 120;
        reply.currentId = 11;
        reply.currentPos = 0;
        checkAdapters(reply, "queue window");
    }
    {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::PlaylistChanges;
        reply.songs = {songB};
        reply.version = 101;
        reply.length = 99;
        checkAdapters(reply, "playlist changes");
    }
    {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::RecentTracks;
        reply.songs = {songA};
        reply.sorted = true;
        reply.hasSource = true;
        reply.source = QStringLiteral("index");
        checkAdapters(reply, "recent tracks");
    }
    {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::RecentlyPlayed;
        reply.tracked = false;
        checkAdapters(reply, "recently played empty");
        reply.tracked = true;
        reply.hasComplete = true;
        reply.complete = true;
        reply.songs = {songA};
        checkAdapters(reply, "recently played complete");
    }
    {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::Albums;
        reply.source = QStringLiteral("mpd");
        MpdAlbum partial;
        partial.album = QStringLiteral("Album");
        partial.artist = QStringLiteral("Artist");
        partial.hasArtist = true;
        partial.hasDetails = false;
        MpdAlbum minimal;
        minimal.album = QStringLiteral("Only Album");
        minimal.hasArtist = false;
        minimal.hasDetails = false;
        reply.albums = {partial, minimal};
        checkAdapters(reply, "albums partial");
    }
    {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::Named;
        reply.source = QStringLiteral("index");
        MpdNamed artist;
        artist.name = QStringLiteral("Artist");
        artist.hasCounts = true;
        artist.tracks = 5;
        artist.albums = 2;
        MpdNamed bare;
        bare.name = QStringLiteral("Bare");
        reply.named = {artist, bare};
        checkAdapters(reply, "artists");
        reply.kind = QueueLibraryReplyKind::Named;
        reply.namedGenres = true;
        reply.source = QStringLiteral("mpd");
        checkAdapters(reply, "genres");
    }
    {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::Values;
        reply.values = {QStringLiteral("Rock"), QStringLiteral("Jazz")};
        checkAdapters(reply, "list values");
    }
    {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::Lsinfo;
        reply.files = {songA};
        reply.directories = {mpdRecordFromEntries({{{"directory", QStringLiteral("folder")}}})};
        reply.lsinfoPlaylists = {mpdRecordFromEntries(
            {{"playlist", QStringLiteral("favorites")}, {"last-modified", QStringLiteral("2024-01-01")}})};
        checkAdapters(reply, "lsinfo");
    }
    {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::Playlists;
        reply.playlists = {MpdPlaylist{QStringLiteral("favorites"), QStringLiteral("2024-01-01")}};
        checkAdapters(reply, "stored playlists");
    }
    {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::Object;
        mpdRecordAddNumber(reply.object, QStringLiteral("id"), 99);
        mpdRecordAddString(reply.object, QStringLiteral("state"), QStringLiteral("play"));
        checkAdapters(reply, "generic object");
    }
    {
        QueueLibraryReply reply;
        reply.kind = QueueLibraryReplyKind::LibraryStatus;
        reply.status.ready = true;
        reply.status.building = false;
        reply.status.revision = 1700000000000.0;
        reply.status.hasCounts = true;
        reply.status.songs = 10;
        reply.status.albums = 2;
        reply.status.artists = 3;
        reply.status.genres = 1;
        reply.status.buildMs = 12.5;
        reply.status.error = QStringLiteral("none");
        checkAdapters(reply, "library status");
        const QJsonObject statusJson = libraryEventToJsonObject(reply.status);
        const QJsonObject statusJs = QJsonValue::fromVariant(libraryEventToJsValue(&engine, reply.status).toVariant()).toObject();
        CHECK(canonicalJsonObject(statusJson) == canonicalJsonObject(statusJs), "library event adapters");
    }

    QTemporaryDir cacheDir;
    CHECK(cacheDir.isValid(), "parity cache dir");
    FakeMpd fake;
    CHECK(fake.listen(), "parity fake mpd listens");
    fake.seedQueue(100);
    Service service;
    service.setCacheDir(cacheDir.path() + QStringLiteral("/artwork"));
    service.setEventSink([](const QJsonObject &) {});
    QueueLibraryReply lastReply;
    bool got = false;
    service.setQueueLibraryResponder([&lastReply, &got](QJsonValue, QueueLibraryReply reply) {
        lastReply = reply;
        got = true;
    });
    QJsonObject config{
        {QStringLiteral("cmd"), QStringLiteral("configure")},
        {QStringLiteral("host"), QStringLiteral("127.0.0.1")},
        {QStringLiteral("port"), fake.port()},
        {QStringLiteral("timeoutMs"), 3000},
    };
    service.handle(config);
    CHECK(waitUntil([&] {
        const vb::ipc::Reply reply = service.handle(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("ping")}});
        return reply.isOk() && reply.resultObject().value(QStringLiteral("connected")).toBool();
    }, 5000), "parity service connected");

    auto run = [&](const QueueLibraryRequest &request) {
        got = false;
        lastReply = QueueLibraryReply();
        const QueueLibraryReply immediate = service.handleQueueLibrary(request, QJsonValue(77));
        if (!immediate.pending)
            return immediate;
        CHECK(waitUntil([&] { return got; }, 5000), "parity reply settled");
        return lastReply;
    };
    auto checkFixture = [&](const QJsonObject &fields, const char *label) {
        QJsonObject request = fields;
        request.insert(QStringLiteral("id"), 77);
        const QString cmd = fields.value(QStringLiteral("cmd")).toString();
        const QueueLibraryRequest fromJson = queueLibraryRequestFromJson(request);
        const QueueLibraryRequest fromVariant = queueLibraryRequestFromVariant(cmd, fields.toVariantMap());
        CHECK(sameQueueLibraryRequest(fromJson, fromVariant),
              std::string(label) + " request JSON/variant parity");
        const QueueLibraryReply reply = run(fromJson);
        CHECK(reply.ok, std::string(label) + " reply ok");
        const QJsonObject external = queueLibraryReplyToJsonObject(reply);
        const QJsonValue fromJs = QJsonValue::fromVariant(queueLibraryReplyToJsValue(&engine, reply).toVariant());
        CHECK(canonicalJsonObject(external) == canonicalJsonObject(fromJs.toObject()),
              std::string(label) + " reply adapter parity");
    };

    checkFixture(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("queueWindow")},
                             {QStringLiteral("offset"), 0}, {QStringLiteral("limit"), 5}},
                 "queueWindow fixture");
    checkFixture(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("playlist")},
                             {QStringLiteral("offset"), 0}, {QStringLiteral("limit"), 3}},
                 "playlist fixture");
    checkFixture(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("playlistChanges")},
                             {QStringLiteral("version"), 100}, {QStringLiteral("offset"), 0},
                             {QStringLiteral("limit"), 50}},
                 "playlistChanges fixture");
    checkFixture(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("playlistId")},
                             {QStringLiteral("songId"), 12}},
                 "playlistId fixture");
    checkFixture(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("libraryStatus")}},
                 "libraryStatus fixture");
    checkFixture(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("libraryAlbums")}},
                 "libraryAlbums fixture");
    checkFixture(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("libraryArtists")}},
                 "libraryArtists fixture");
    checkFixture(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("search")},
                             {QStringLiteral("query"), QStringLiteral("one")},
                             {QStringLiteral("tag"), QStringLiteral("any")},
                             {QStringLiteral("offset"), 0}, {QStringLiteral("limit"), 5}},
                 "search fixture");
    checkFixture(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("find")},
                             {QStringLiteral("query"), QStringLiteral("one")},
                             {QStringLiteral("tag"), QStringLiteral("file")}},
                 "find fixture");
    checkFixture(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("count")},
                             {QStringLiteral("tag"), QStringLiteral("artist")},
                             {QStringLiteral("value"), QStringLiteral("The Artist")}},
                 "count fixture");
    checkFixture(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("lsinfo")}},
                 "lsinfo fixture");
    checkFixture(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("listPlaylists")}},
                 "listPlaylists fixture");
    checkFixture(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("listPlaylist")},
                             {QStringLiteral("name"), QStringLiteral("favorites")}},
                 "listPlaylist fixture");
    checkFixture(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("addId")},
                             {QStringLiteral("uri"), QStringLiteral("new.flac")},
                             {QStringLiteral("position"), 1}},
                 "addId fixture");
    checkFixture(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("deleteAt")},
                             {QStringLiteral("pos"), 1}},
                 "deleteAt fixture");

    // The deterministic immediate request also runs through both request paths.
    {
        QJsonObject fields{{QStringLiteral("cmd"), QStringLiteral("libraryStatus")}};
        const QueueLibraryRequest jsonRequest = queueLibraryRequestFromJson(fields);
        const QueueLibraryRequest variantRequest =
            queueLibraryRequestFromVariant(QStringLiteral("libraryStatus"), fields.toVariantMap());
        const QString first = canonicalJsonObject(queueLibraryReplyToJsonObject(run(jsonRequest)));
        const QString second = canonicalJsonObject(queueLibraryReplyToJsonObject(run(variantRequest)));
        CHECK(first == second, "libraryStatus runs identically through both request paths");
    }
    service.handle(QJsonObject{{QStringLiteral("cmd"), QStringLiteral("disconnect")}});
    CHECK(waitUntil([&] { return fake.conns.isEmpty(); }), "parity fake connection closed");
}

int main(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    testPureHelpers();
    testLibraryIndex();
    testLongResponseYield();
    testServiceIntegration();
    testQueueLibraryParity();
    std::cout << "mpd-unit: " << checks << " checks, " << failures << " failures\n";
    return failures == 0 ? 0 : 1;
}
