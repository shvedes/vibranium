#include "shellbridge.h"

#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QJsonDocument>
#include <QStandardPaths>
#include <sys/stat.h>

namespace {

constexpr int protocolVersion = 1;

int environmentMs(const char *name, int fallback)
{
    const QString value = qEnvironmentVariable(name);
    if (value.isEmpty())
        return fallback;
    bool ok = false;
    const int parsed = value.toInt(&ok);
    return ok ? parsed : fallback;
}

} // namespace

ShellBridge::ShellBridge(QObject *parent)
    : QObject(parent)
{
    _idleTimer->setSingleShot(true);
    connect(_idleTimer, &QTimer::timeout, this, &ShellBridge::idleExpired);
    _idleMs = environmentMs("VB_FILE_PICKER_PORTAL_IDLE_MS", _idleMs);
}

QString ShellBridge::socketPath()
{
    const QString override = qEnvironmentVariable("VB_FILE_PICKER_PORTAL_SOCKET");
    if (!override.isEmpty())
        return override;
    QString runtime = QStandardPaths::writableLocation(QStandardPaths::RuntimeLocation);
    if (runtime.isEmpty())
        runtime = QDir::tempPath();
    return runtime + QStringLiteral("/vibranium/file-picker-portal.sock");
}

bool ShellBridge::listen()
{
    const QString path = socketPath();
    const QString directory = QFileInfo(path).absolutePath();
    QDir().mkpath(directory);
    if (QFile::exists(path)) {
        // A connectable socket means a live predecessor owns the path (a
        // second instance must never steal it); anything else is stale
        // debris from a dead process and is removed below.
        QLocalSocket probe;
        probe.connectToServer(path);
        if (probe.waitForConnected(300)) {
            qWarning("file-picker portal: socket %s is already served by a live instance",
                     qPrintable(path));
            return false;
        }
        QFile::remove(path);
    }
    _server = new QLocalServer(this);
    _server->setSocketOptions(QLocalServer::SocketOptions{});
    // The socket must never be reachable by other users, including in the
    // window between listen() and any later chmod: create it under a
    // owner-only umask. The runtime directory is already owner-only; this
    // keeps the socket itself 0600 even if it is not.
    const mode_t previousMask = ::umask(0077);
    const bool listening = _server->listen(path);
    ::umask(previousMask);
    if (!listening) {
        qWarning("file-picker portal: cannot listen on %s: %s",
                 qPrintable(path), qPrintable(_server->errorString()));
        delete _server;
        _server = nullptr;
        return false;
    }
    ::chmod(path.toUtf8().constData(), 0600);
    connect(_server, &QLocalServer::newConnection, this, &ShellBridge::onNewConnection);
    if (_idleMs > 0)
        _idleTimer->start(_idleMs);
    return true;
}

void ShellBridge::setIdleMs(int ms)
{
    _idleMs = ms;
    if (_idleMs > 0 && !_idleTimer->isActive())
        _idleTimer->start(_idleMs);
    else if (_idleMs <= 0)
        _idleTimer->stop();
}

void ShellBridge::noteActivity()
{
    if (_idleMs > 0)
        _idleTimer->start(_idleMs);
    else
        _idleTimer->stop();
}

void ShellBridge::onNewConnection()
{
    while (_server->hasPendingConnections()) {
        QLocalSocket *socket = _server->nextPendingConnection();
        // A pre-hello candidate (a ping probe, or a shell that has not
        // spoken yet) never displaces the registered shell. Only the most
        // recent candidate is kept.
        if (_candidate != nullptr && _candidate != socket) {
            QLocalSocket *stale = _candidate;
            _candidate = nullptr;
            _buffers.remove(stale);
            stale->abort();
            stale->deleteLater();
        }
        _candidate = socket;
        _buffers.insert(socket, QByteArray());
        connect(socket, &QLocalSocket::readyRead, this, [this, socket] { onReadyRead(socket); });
        connect(socket, &QLocalSocket::disconnected, this, [this, socket] { onDisconnected(socket); });
        noteActivity();
    }
}

void ShellBridge::promoteShell(QLocalSocket *socket)
{
    QLocalSocket *previous = _shell;
    _shell = socket;
    if (_candidate == socket)
        _candidate = nullptr;
    _shellReady = true;
    if (previous != nullptr && previous != socket) {
        // A restarted shell takes over from its predecessor. The old
        // connection's presented request belongs to a shell that no
        // longer exists, so fail it exactly like a disconnect.
        _buffers.remove(previous);
        previous->abort();
        previous->deleteLater();
        emit shellDisconnected();
    }
    emit shellReadyChanged();
    noteActivity();
}

void ShellBridge::answerPing(QLocalSocket *socket)
{
    QJsonObject reply;
    reply.insert(QStringLiteral("type"), QStringLiteral("pong"));
    reply.insert(QStringLiteral("pending"), _pendingQuery ? _pendingQuery() : false);
    const QByteArray line = QJsonDocument(reply).toJson(QJsonDocument::Compact) + '\n';
    socket->write(line);
    socket->flush();
    if (socket != _shell) {
        socket->waitForBytesWritten(200);
        socket->disconnectFromServer();
    }
}

void ShellBridge::onDisconnected(QLocalSocket *socket)
{
    _buffers.remove(socket);
    if (socket == _candidate) {
        _candidate = nullptr;
        socket->deleteLater();
        return;
    }
    if (socket != _shell) {
        socket->deleteLater();
        return;
    }
    _shell = nullptr;
    _shellReady = false;
    emit shellReadyChanged();
    emit shellDisconnected();
    // Start the idle countdown so a shell-less service exits promptly
    // instead of lingering until the next arbitrary activity.
    noteActivity();
    socket->deleteLater();
}

void ShellBridge::onReadyRead(QLocalSocket *socket)
{
    if (socket != _shell && socket != _candidate)
        return;
    QByteArray &buffer = _buffers[socket];
    buffer.append(socket->readAll());
    if (buffer.size() > 8 * 1024 * 1024) {
        qWarning("file-picker portal: oversized shell line, dropping connection");
        socket->abort();
        return;
    }
    int at;
    while ((at = buffer.indexOf('\n')) >= 0) {
        const QByteArray line = buffer.left(at).trimmed();
        buffer.remove(0, at + 1);
        if (line.isEmpty())
            continue;
        QJsonParseError error;
        const QJsonDocument document = QJsonDocument::fromJson(line, &error);
        if (error.error != QJsonParseError::NoError || !document.isObject()) {
            qWarning("file-picker portal: unreadable shell line");
            continue;
        }
        const QJsonObject message = document.object();
        const QString type = message.value(QStringLiteral("type")).toString();
        if (type == QLatin1String("ping")) {
            answerPing(socket);
            if (socket != _shell)
                return;
            continue;
        }
        if (type == QLatin1String("hello")) {
            if (message.value(QStringLiteral("protocol")).toInt() != protocolVersion) {
                qWarning("file-picker portal: shell protocol mismatch, disconnecting");
                socket->abort();
                return;
            }
            // Stable ownership: the first helloed shell owns presentation
            // until its connection actually drops. A second hello (a stray
            // test instance, a misdirected client) must not displace the
            // legitimate shell or complete its presented request; a real
            // shell restart always comes after the old connection closed,
            // so promotion still happens then.
            if (_shell != nullptr && socket != _shell) {
                qWarning("file-picker portal: ignoring hello from competing connection");
                continue;
            }
            promoteShell(socket);
            continue;
        }
        if (socket != _shell)
            continue;
        emit messageReceived(message);
    }
}

void ShellBridge::sendLine(const QJsonObject &message)
{
    if (_shell == nullptr) {
        qWarning("file-picker portal: not sending %s, no shell connected",
                 qPrintable(message.value(QStringLiteral("type")).toString()));
        return;
    }
    if (!qEnvironmentVariableIsEmpty("VB_FILE_PICKER_PORTAL_DEBUG"))
        qWarning("file-picker portal: sending %s", qPrintable(QJsonDocument(message).toJson(QJsonDocument::Compact).constData()));
    _shell->write(QJsonDocument(message).toJson(QJsonDocument::Compact));
    _shell->write("\n");
    _shell->flush();
}

int ShellBridge::pingService()
{
    QLocalSocket socket;
    socket.connectToServer(socketPath());
    if (!socket.waitForConnected(2000))
        return 1;
    socket.write("{\"type\":\"ping\"}\n");
    socket.flush();
    if (!socket.waitForReadyRead(2000))
        return 1;
    const QByteArray data = socket.readAll();
    QJsonParseError error;
    const QJsonDocument document = QJsonDocument::fromJson(data.trimmed(), &error);
    if (error.error != QJsonParseError::NoError || !document.isObject())
        return 1;
    const QJsonObject reply = document.object();
    if (reply.value(QStringLiteral("type")).toString() != QLatin1String("pong"))
        return 1;
    if (reply.value(QStringLiteral("pending")).toBool())
        printf("busy: file picker request pending\n");
    else
        printf("idle\n");
    return 0;
}
