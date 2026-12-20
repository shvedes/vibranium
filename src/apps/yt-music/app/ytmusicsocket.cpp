#include "ytmusicsocket.h"

#include <QElapsedTimer>
#include <QJsonDocument>
#include <QLocalSocket>
#include <QTimer>

namespace vb::ytapp {

namespace {

constexpr qsizetype kMaxLineBytes = 8 * 1024 * 1024;
constexpr qint64 kHighWaterBytes = 4 * 1024 * 1024;
constexpr qint64 kLowWaterBytes = 1024 * 1024;

} // namespace

SocketLineChannel::SocketLineChannel(QLocalSocket *socket, QObject *parent)
    : QObject(parent)
    , _socket(socket)
{
    if (_socket == nullptr)
        return;
    _socket->setParent(this);
    connect(_socket, &QLocalSocket::readyRead, this, [this] { onReadyRead(); });
    connect(_socket, &QLocalSocket::disconnected, this, [this] { onDisconnected(); });
    connect(_socket, &QLocalSocket::bytesWritten, this, [this](qint64) { updatePressure(); });
    // Bytes may already be queued before this channel attached its signal.
    if (_socket->bytesAvailable() > 0)
        QTimer::singleShot(0, this, [this] { drain(); });
}

SocketLineChannel::~SocketLineChannel()
{
    if (_socket != nullptr) {
        _socket->disconnect(this);
        _socket->abort();
    }
}

SocketLineChannel *SocketLineChannel::connectToServer(const QString &path, int timeoutMs,
                                                      QObject *parent, QString *error)
{
    auto *socket = new QLocalSocket;
    auto *channel = new SocketLineChannel(socket, parent);
    socket->connectToServer(path);
    if (!socket->waitForConnected(timeoutMs)) {
        if (error != nullptr)
            *error = socket->errorString();
        delete channel;
        return nullptr;
    }
    return channel;
}

bool SocketLineChannel::isConnected() const
{
    return _socket != nullptr && _socket->state() == QLocalSocket::ConnectedState;
}

qint64 SocketLineChannel::bufferedBytes() const
{
    return _socket != nullptr ? _socket->bytesToWrite() : 0;
}

void SocketLineChannel::sendLine(QByteArray line)
{
    if (_socket == nullptr || _socket->state() != QLocalSocket::ConnectedState || line.isEmpty())
        return;
    if (!line.endsWith('\n'))
        line.append('\n');
    _socket->write(line);
    _socket->flush();
    updatePressure();
}

bool SocketLineChannel::sendEvent(const QJsonObject &event)
{
    sendLine(QJsonDocument(event).toJson(QJsonDocument::Compact) + '\n');
    return isConnected();
}

void SocketLineChannel::finish()
{
    if (_socket == nullptr)
        return;
    _socket->flush();
    _socket->disconnectFromServer();
}

bool SocketLineChannel::flushAndWait(int timeoutMs)
{
    if (_socket == nullptr)
        return false;
    _socket->flush();
    QElapsedTimer timer;
    timer.start();
    while (_socket->state() == QLocalSocket::ConnectedState
           && _socket->bytesToWrite() > 0 && timer.elapsed() < timeoutMs) {
        const int remain = qMax(1, timeoutMs - int(timer.elapsed()));
        if (!_socket->waitForBytesWritten(remain))
            break;
    }
    const bool flushed = _socket->bytesToWrite() == 0;
    if (_socket->state() == QLocalSocket::ConnectedState)
        _socket->disconnectFromServer();
    return flushed;
}

void SocketLineChannel::abort()
{
    if (_socket == nullptr)
        return;
    _socket->abort();
    onDisconnected();
}

void SocketLineChannel::updatePressure()
{
    if (_socket == nullptr)
        return;
    const qint64 bytes = _socket->bytesToWrite();
    if (!_blocked && bytes >= kHighWaterBytes) {
        _blocked = true;
        if (pressureChanged)
            pressureChanged(true);
    } else if (_blocked && bytes < kLowWaterBytes) {
        _blocked = false;
        if (pressureChanged)
            pressureChanged(false);
        drain();
    }
}

void SocketLineChannel::onReadyRead()
{
    if (_blocked || _socket == nullptr)
        return;
    QByteArray chunk = _socket->readAll();
    if (_discardLine) {
        const qsizetype newline = chunk.indexOf('\n');
        if (newline < 0)
            return; // still inside the oversized line; drop the chunk
        _discardLine = false;
        chunk.remove(0, newline + 1);
    }
    _buffer.append(chunk);
    while (true) {
        const qsizetype newline = _buffer.indexOf('\n');
        if (newline < 0) {
            if (_buffer.size() > kMaxLineBytes) {
                _buffer.clear();
                _discardLine = true;
                sendEvent({{QStringLiteral("event"), QStringLiteral("error")},
                           {QStringLiteral("message"),
                            QStringLiteral("Request line is too long")}});
            }
            break;
        }
        if (newline > kMaxLineBytes) {
            _buffer.remove(0, newline + 1);
            sendEvent({{QStringLiteral("event"), QStringLiteral("error")},
                       {QStringLiteral("message"),
                        QStringLiteral("Request line is too long")}});
            continue;
        }
        QByteArray line = _buffer.left(newline);
        _buffer.remove(0, newline + 1);
        if (line.endsWith('\r'))
            line.chop(1);
        if (line.trimmed().isEmpty())
            continue;
        const QJsonDocument doc = QJsonDocument::fromJson(line);
        if (!doc.isObject()) {
            sendEvent({{QStringLiteral("event"), QStringLiteral("error")},
                       {QStringLiteral("message"), QStringLiteral("Malformed request")}});
            continue;
        }
        if (received)
            received(doc.object());
    }
    if (!_blocked && _socket->bytesAvailable() > 0)
        drain();
}

void SocketLineChannel::drain()
{
    if (_socket == nullptr || _socket->state() != QLocalSocket::ConnectedState)
        return;
    if (_socket->bytesAvailable() > 0)
        onReadyRead();
}

void SocketLineChannel::onDisconnected()
{
    if (_disconnected)
        return;
    _disconnected = true;
    if (disconnected)
        disconnected();
}

} // namespace vb::ytapp
