// Transport tests for the owner <-> presentation JSON-lines socket:
// split/combined line framing, malformed JSON and 8 MiB line errors,
// 4 MiB / 1 MiB pressure hysteresis with reads blocked until drained,
// and disconnect notification. Owner-level stale-socket cleanup,
// second-client fencing and disconnect cancellation run in
// qml/yt-music-transport.

#include "ytmusicsocket.h"

#include <QCoreApplication>
#include <QElapsedTimer>
#include <QJsonObject>
#include <QLocalServer>
#include <QLocalSocket>
#include <QTemporaryDir>
#include <QThread>

#include <cstdio>
#include <functional>

#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>

using vb::ytapp::SocketLineChannel;

namespace {

int failures = 0;
int checks = 0;

#define CHECK(cond)                                                       \
    do {                                                                  \
        ++checks;                                                         \
        if (!(cond)) {                                                    \
            ++failures;                                                   \
            std::printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #cond);    \
        }                                                                 \
    } while (0)

void pump(int ms)
{
    QElapsedTimer timer;
    timer.start();
    while (timer.elapsed() < ms) {
        QCoreApplication::processEvents(QEventLoop::AllEvents, 10);
        QThread::msleep(1);
    }
}

bool waitFor(const std::function<bool()> &done, int timeoutMs = 3000)
{
    QElapsedTimer timer;
    timer.start();
    while (timer.elapsed() < timeoutMs) {
        QCoreApplication::processEvents(QEventLoop::AllEvents, 10);
        if (done())
            return true;
        QThread::msleep(1);
    }
    return done();
}

} // namespace

int main(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    QTemporaryDir dir;
    CHECK(dir.isValid());
    const QString path = dir.filePath(QStringLiteral("transport.sock"));

    QLocalServer server;
    CHECK(server.listen(path));
    SocketLineChannel *client = SocketLineChannel::connectToServer(path, 2000);
    CHECK(client != nullptr);
    QLocalSocket *serverSocket = nullptr;
    if (server.waitForNewConnection(2000))
        serverSocket = server.nextPendingConnection();
    CHECK(serverSocket != nullptr);
    if (client == nullptr || serverSocket == nullptr)
        return 1;
    auto *serverChannel = new SocketLineChannel(serverSocket);
    QList<QJsonObject> serverReceived;
    int serverDisconnected = 0;
    serverChannel->received = [&](const QJsonObject &message) {
        serverReceived.append(message);
    };
    serverChannel->disconnected = [&] { ++serverDisconnected; };
    QList<QJsonObject> clientReceived;
    client->received = [&](const QJsonObject &message) {
        clientReceived.append(message);
    };

    // Framing: two lines in one write.
    client->sendLine(QByteArrayLiteral("{\"a\":1}\n{\"a\":2}"));
    CHECK(waitFor([&] { return serverReceived.size() == 2; }));
    CHECK(serverReceived.value(0).value(QStringLiteral("a")).toInt() == 1);
    CHECK(serverReceived.value(1).value(QStringLiteral("a")).toInt() == 2);
    serverReceived.clear();

    // Framing: one line split across two raw writes.
    {
        const QString splitPath = dir.filePath(QStringLiteral("split.sock"));
        QLocalServer splitServer;
        CHECK(splitServer.listen(splitPath));
        QLocalSocket raw;
        raw.connectToServer(splitPath);
        CHECK(raw.waitForConnected(2000));
        CHECK(splitServer.waitForNewConnection(2000));
        QLocalSocket *splitSocket = splitServer.nextPendingConnection();
        CHECK(splitSocket != nullptr);
        if (splitSocket != nullptr) {
            auto *splitChannel = new SocketLineChannel(splitSocket);
            QList<QJsonObject> splitReceived;
            splitChannel->received = [&](const QJsonObject &message) {
                splitReceived.append(message);
            };
            raw.write("{\"spl", 5);
            raw.flush();
            pump(60);
            CHECK(splitReceived.isEmpty());
            raw.write("it\":true}\n", 10);
            raw.flush();
            CHECK(waitFor([&] { return splitReceived.size() == 1; }));
            CHECK(splitReceived.value(0).value(QStringLiteral("split")).toBool());
            raw.abort();
            delete splitChannel;
        }
        splitServer.close();
    }

    // Malformed JSON gets one error event and the connection continues.
    clientReceived.clear();
    client->sendLine(QByteArrayLiteral("{bad"));
    CHECK(waitFor([&] { return clientReceived.size() >= 1; }));
    CHECK(clientReceived.value(0).value(QStringLiteral("event")).toString()
          == QLatin1String("error"));
    CHECK(clientReceived.value(0).value(QStringLiteral("message")).toString()
          == QLatin1String("Malformed request"));
    clientReceived.clear();

    // A line over 8 MiB is discarded with an error; the next request works.
    QByteArray huge(8 * 1024 * 1024 + 64, 'a');
    huge.append('\n');
    client->sendLine(huge);
    CHECK(waitFor([&] { return clientReceived.size() >= 1; }));
    CHECK(clientReceived.value(0).value(QStringLiteral("event")).toString()
          == QLatin1String("error"));
    CHECK(clientReceived.value(0).value(QStringLiteral("message")).toString()
          == QLatin1String("Request line is too long"));
    clientReceived.clear();
    client->sendLine(QByteArrayLiteral("{\"after\":true}"));
    CHECK(waitFor([&] { return serverReceived.size() == 1; }));
    CHECK(serverReceived.value(0).value(QStringLiteral("after")).toBool());
    serverReceived.clear();

    // Pressure: a raw unread peer makes replies over 4 MiB queue; reads
    // stop until the buffer drains below 1 MiB.
    int fds[2] = {-1, -1};
    CHECK(::socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
    if (fds[0] >= 0) {
        auto *pressureSocket = new QLocalSocket;
        CHECK(pressureSocket->setSocketDescriptor(fds[0]));
        auto *pressureChannel = new SocketLineChannel(pressureSocket);
        QList<QJsonObject> pressureReceived;
        pressureChannel->received = [&](const QJsonObject &message) {
            pressureReceived.append(message);
        };
        bool highSeen = false;
        bool lowSeen = false;
        bool blockedNow = false;
        pressureChannel->pressureChanged = [&](bool blocked) {
            blockedNow = blocked;
            if (blocked)
                highSeen = true;
            else
                lowSeen = true;
        };
        const QString pad(64 * 1024, QLatin1Char('x'));
        for (int i = 0; i < 80; ++i) {
            pressureChannel->sendEvent({{QStringLiteral("event"), QStringLiteral("pressure")},
                                        {QStringLiteral("i"), i},
                                        {QStringLiteral("pad"), pad}});
        }
        CHECK(pressureChannel->bufferedBytes() >= 4 * 1024 * 1024);
        CHECK(highSeen && blockedNow);
        const QByteArray late = QByteArrayLiteral("{\"late\":true}\n");
        CHECK(::send(fds[1], late.constData(), late.size(), 0) == late.size());
        pump(100);
        CHECK(pressureReceived.isEmpty());
        const int flags = ::fcntl(fds[1], F_GETFL, 0);
        ::fcntl(fds[1], F_SETFL, flags | O_NONBLOCK);
        QByteArray drained;
        char buf[65536];
        QElapsedTimer drainTimer;
        drainTimer.start();
        while (drainTimer.elapsed() < 5000 && blockedNow) {
            const ssize_t n = ::recv(fds[1], buf, sizeof(buf), 0);
            if (n > 0) {
                drained.append(buf, static_cast<qsizetype>(n));
                QCoreApplication::processEvents(QEventLoop::AllEvents, 5);
            } else {
                QCoreApplication::processEvents(QEventLoop::AllEvents, 5);
                QThread::msleep(1);
            }
        }
        CHECK(lowSeen && !blockedNow);
        CHECK(waitFor([&] { return !pressureReceived.isEmpty(); }, 5000));
        CHECK(!pressureReceived.isEmpty()
              && pressureReceived.last().value(QStringLiteral("late")).toBool());
        CHECK(drained.contains("\"pressure\""));
        ::close(fds[1]);
        delete pressureChannel;
    }

    // Disconnect notification.
    client->abort();
    CHECK(waitFor([&] { return serverDisconnected == 1; }, 2000));

    delete serverChannel;
    delete client;
    server.close();
    std::printf("pressure hysteresis / framing transport checks\n");
    std::printf("%d checks, %d failures\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
