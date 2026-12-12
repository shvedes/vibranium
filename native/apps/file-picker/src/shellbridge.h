#pragma once

#include <QJsonObject>
#include <QLocalServer>
#include <QLocalSocket>
#include <QObject>
#include <QTimer>
#include <functional>

// The bridge between the D-Bus portal service and the running Vibranium
// shell. This process hosts a private Unix socket and the shell connects to
// it (see FilePicker.qml). Hosting here means a portal request that arrives
// before the shell is ready can wait for the shell's reconnect instead of
// failing on a socket nobody owns yet, and a shell reload is just a
// disconnect/reconnect of one client.
//
// Only a connection that completes the hello handshake becomes "the shell";
// other connections (notably --ping probes from vb-update's busy guard) are
// answered and dropped without displacing it.
//
// Wire protocol (JSON Lines, UTF-8):
//   shell -> backend  {"type":"hello","protocol":1}
//   backend -> shell  {"type":"request","id":N,...}   (one at a time)
//   backend -> shell  {"type":"cancel","id":N}
//   shell -> backend  {"type":"result",...}
//   any -> backend    {"type":"ping"}
//   backend -> any    {"type":"pong","pending":bool}
class ShellBridge : public QObject {
    Q_OBJECT
public:
    explicit ShellBridge(QObject *parent = nullptr);

    static QString socketPath();
    bool listen();
    bool shellReady() const { return _shellReady; }
    bool hasShell() const { return _shell != nullptr; }

    void sendLine(const QJsonObject &message);
    // Restart the idle countdown. Called on every portal interaction; when
    // it fires with nothing pending and no shell connected the process
    // exits and D-Bus activation will start a fresh one for the next call.
    void noteActivity();
    void setIdleMs(int ms);
    void setPendingQuery(std::function<bool()> query) { _pendingQuery = std::move(query); }

    // Client side of --ping: connect, ask, print idle/busy. Returns the
    // process exit code (0 when the service answered, 1 when it did not).
    static int pingService();

signals:
    void shellReadyChanged();
    void shellDisconnected();
    void messageReceived(const QJsonObject &message);
    void idleExpired();

private:
    void onNewConnection();
    void onReadyRead(QLocalSocket *socket);
    void onDisconnected(QLocalSocket *socket);
    void promoteShell(QLocalSocket *socket);
    void answerPing(QLocalSocket *socket);

    QLocalServer *_server = nullptr;
    QLocalSocket *_shell = nullptr;
    QLocalSocket *_candidate = nullptr;
    QMap<QLocalSocket *, QByteArray> _buffers;
    bool _shellReady = false;
    QTimer *_idleTimer = new QTimer(this);
    int _idleMs = 10000;
    std::function<bool()> _pendingQuery;
};
