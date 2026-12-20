#include "vb/host/vsocket.h"

#include "vb/host/vprocess.h"

namespace vb::host {

VbSocket::VbSocket(QObject *parent)
    : QObject(parent)
    , _socket(this)
{
    connect(&_socket, &QLocalSocket::connected, this, [this] {
        _wasConnected = true;
        _decoder = QStringDecoder(QStringDecoder::Utf8);
        _lineBuffer.clear();
        Q_EMIT connectionStateChanged();
    });
    connect(&_socket, &QLocalSocket::disconnected, this, [this] {
        flushPartialLine();
        if (_parser != nullptr)
            _parser->finishStream();
        _wasConnected = false;
        Q_EMIT connectionStateChanged();
        Q_EMIT disconnected();
    });
    connect(&_socket, &QLocalSocket::readyRead, this, [this] {
        const QByteArray bytes = _socket.readAll();
        if (_parser != nullptr)
            _parser->feedBytes(bytes);
        _lineBuffer += _decoder(bytes);
        int at = _lineBuffer.indexOf(QLatin1Char('\n'));
        while (at >= 0) {
            const QString line = _lineBuffer.left(at);
            _lineBuffer = _lineBuffer.mid(at + 1);
            Q_EMIT lineRead(line);
            at = _lineBuffer.indexOf(QLatin1Char('\n'));
        }
    });
    connect(&_socket, qOverload<QLocalSocket::LocalSocketError>(&QLocalSocket::errorOccurred),
            this, [this](QLocalSocket::LocalSocketError error) {
                Q_EMIT this->error(int(error));
                if (!isConnected())
                    Q_EMIT connectionStateChanged();
            });
}

void VbSocket::flushPartialLine()
{
    if (!_lineBuffer.isEmpty()) {
        const QString rest = _lineBuffer;
        _lineBuffer.clear();
        Q_EMIT lineRead(rest);
    }
}

void VbSocket::setPath(const QString &path)
{
    if (_path == path)
        return;
    const bool wasConnected = isConnected()
        || _socket.state() == QLocalSocket::ConnectingState;
    _path = path;
    Q_EMIT pathChanged();
    if (wasConnected) {
        _socket.disconnectFromServer();
        if (!_path.isEmpty())
            _socket.connectToServer(_path);
    }
}

void VbSocket::setParser(VbDataStreamParser *parser)
{
    if (_parser == parser)
        return;
    _parser = parser;
    Q_EMIT parserChanged();
}

void VbSocket::setConnected(bool connected)
{
    if (connected)
        connectSocket();
    else
        disconnectSocket();
}

void VbSocket::connectSocket()
{
    if (_path.isEmpty())
        return;
    if (_socket.state() == QLocalSocket::ConnectedState
        || _socket.state() == QLocalSocket::ConnectingState)
        return;
    _socket.connectToServer(_path);
}

void VbSocket::disconnectSocket()
{
    if (_socket.state() == QLocalSocket::ConnectedState)
        _socket.disconnectFromServer();
    else if (_socket.state() == QLocalSocket::ConnectingState)
        _socket.abort();
}

qint64 VbSocket::write(const QString &data)
{
    if (!isConnected())
        return -1;
    return _socket.write(data.toUtf8());
}

void VbSocket::flush()
{
    _socket.flush();
}

} // namespace vb::host
