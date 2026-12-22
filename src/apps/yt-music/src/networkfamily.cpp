#include "networkfamily.h"

#include <QFutureWatcher>
#include <QNetworkAccessManager>
#include <QTcpSocket>
#include <QTimer>
#include <QtConcurrentRun>
#include <QUuid>
#include <QtEndian>

#include <algorithm>
#include <netdb.h>

namespace vb::ytmusic {
namespace {

constexpr qint64 kRelayBuffer = 64 * 1024;
constexpr int kMaxConnections = 128;
constexpr int kConnectTimeoutMs = 5000;
constexpr QLatin1StringView kUser("vibranium");

QList<QHostAddress> resolveFamily(const QByteArray &host, int family)
{
    // An unspecified lookup can omit a family due to the system resolver's
    // address policy. Ask the same resolver for the family the user selected.
    addrinfo hints{};
    hints.ai_family = family;
    hints.ai_socktype = SOCK_STREAM;
    addrinfo *addresses = nullptr;
    if (::getaddrinfo(host.constData(), nullptr, &hints, &addresses) != 0)
        return {};
    QList<QHostAddress> results;
    for (const addrinfo *entry = addresses; entry != nullptr; entry = entry->ai_next)
        results.append(QHostAddress(entry->ai_addr));
    ::freeaddrinfo(addresses);
    return results;
}

// Only serve authenticated SOCKS5 CONNECT on the process's loopback listener.
class TunnelConnection : public QObject {
public:
    TunnelConnection(QTcpSocket *client, QAbstractSocket::NetworkLayerProtocol family,
                     const QByteArray &password, QObject *parent)
        : QObject(parent), _client(client), _family(family), _password(password)
    {
        _client->setParent(this);
        _client->setReadBufferSize(kRelayBuffer);
        _remote.setReadBufferSize(kRelayBuffer);
        _remote.setProxy(QNetworkProxy::NoProxy);
        _deadline.setSingleShot(true);
        connect(&_deadline, &QTimer::timeout, this, [this] {
            if (_stage == Stage::Connecting)
                replyAndClose(4);
            else
                _client->abort();
        });
        connect(_client, &QTcpSocket::readyRead, this, &TunnelConnection::readClient);
        connect(_client, &QTcpSocket::bytesWritten, this, &TunnelConnection::readRemote);
        connect(_client, &QTcpSocket::disconnected, this, &QObject::deleteLater);
        connect(&_remote, &QTcpSocket::readyRead, this, &TunnelConnection::readRemote);
        connect(&_remote, &QTcpSocket::bytesWritten, this, &TunnelConnection::readClient);
        connect(&_remote, &QTcpSocket::connected, this, [this] {
            _deadline.stop();
            _stage = Stage::Relay;
            _client->write(socksReply(0));
            readClient();
        });
        connect(&_remote, &QTcpSocket::errorOccurred, this, [this](QAbstractSocket::SocketError error) {
            if (_stage != Stage::Connecting)
                return;
            if (_addresses.isEmpty())
                replyAndClose(error == QAbstractSocket::ConnectionRefusedError ? 5 : 4);
            else
                QMetaObject::invokeMethod(this, &TunnelConnection::connectNext, Qt::QueuedConnection);
        });
        connect(&_remote, &QTcpSocket::disconnected, this, &TunnelConnection::readRemote);
        connect(&_lookup, &QFutureWatcherBase::finished, this, [this] {
            if (_stage == Stage::Connecting) {
                _addresses = _lookup.result();
                connectNext();
            }
        });
        _deadline.start(kConnectTimeoutMs);
    }

    void readClient()
    {
        if (_stage == Stage::Relay) {
            if (_remote.state() == QAbstractSocket::ConnectedState)
                pump(_client, &_remote);
            return;
        }
        bool advanced = true;
        while (advanced) {
            switch (_stage) {
            case Stage::Greeting: advanced = readGreeting(); break;
            case Stage::Auth: advanced = readAuth(); break;
            case Stage::Request: readRequest(); return;
            default: return;
            }
        }
    }

private:
    enum class Stage { Greeting, Auth, Request, Connecting, Relay, Closed };

    static int octet(const QByteArray &bytes, int index) { return uchar(bytes.at(index)); }

    static QByteArray socksReply(char result)
    {
        QByteArray reply(10, '\0');
        reply[0] = 5;
        reply[1] = result;
        reply[3] = 1;
        return reply;
    }

    void closeWith(const QByteArray &reply)
    {
        _stage = Stage::Closed;
        _deadline.stop();
        _remote.abort();
        _client->write(reply);
        _client->disconnectFromHost();
    }

    void replyAndClose(char result) { closeWith(socksReply(result)); }

    bool readGreeting()
    {
        const QByteArray bytes = _client->peek(257);
        if (bytes.size() < 2)
            return false;
        const int length = 2 + octet(bytes, 1);
        if (bytes.size() < length)
            return false;
        if (bytes.at(0) != 5 || !bytes.sliced(2, length - 2).contains('\x02')) {
            closeWith(QByteArray::fromHex("05ff"));
            return false;
        }
        _client->skip(length);
        _stage = Stage::Auth;
        _client->write(QByteArray::fromHex("0502"));
        return true;
    }

    bool readAuth()
    {
        const QByteArray bytes = _client->peek(513);
        if (bytes.size() < 2)
            return false;
        const int passwordOffset = 2 + octet(bytes, 1);
        if (bytes.size() <= passwordOffset)
            return false;
        const int passwordLength = octet(bytes, passwordOffset);
        const int length = passwordOffset + 1 + passwordLength;
        if (bytes.size() < length)
            return false;
        if (bytes.at(0) != 1 || bytes.sliced(2, passwordOffset - 2) != kUser.latin1()
            || bytes.sliced(passwordOffset + 1, passwordLength) != _password) {
            closeWith(QByteArray::fromHex("0101"));
            return false;
        }
        _client->skip(length);
        _stage = Stage::Request;
        _client->write(QByteArray::fromHex("0100"));
        return true;
    }

    void readRequest()
    {
        const QByteArray bytes = _client->peek(262);
        if (bytes.size() < 5)
            return;
        if (bytes.at(0) != 5 || bytes.at(1) != 1 || bytes.at(2) != 0) {
            replyAndClose(7);
            return;
        }
        const char type = bytes.at(3);
        int portOffset = 0;
        switch (type) {
        case 1: portOffset = 8; break;
        case 3: portOffset = 5 + octet(bytes, 4); break;
        case 4: portOffset = 20; break;
        default: replyAndClose(8); return;
        }
        if (bytes.size() < portOffset + 2)
            return;
        QString host;
        if (type == 3) {
            host = QString::fromLatin1(bytes.constData() + 5, portOffset - 5);
        } else if (type == 1) {
            host = QHostAddress(qFromBigEndian<quint32>(bytes.constData() + 4)).toString();
        } else {
            Q_IPV6ADDR address;
            std::copy_n(bytes.constData() + 4, 16, address.c);
            host = QHostAddress(address).toString();
        }
        _remotePort = qFromBigEndian<quint16>(bytes.constData() + portOffset);
        const QHostAddress literal(host);
        if (host.isEmpty() || _remotePort == 0
            || (literal.protocol() == QAbstractSocket::IPv6Protocol
                && literal.isInSubnet(QHostAddress(QStringLiteral("::ffff:0:0")), 96))
            || (!literal.isNull() && literal.protocol() != _family)) {
            replyAndClose(8);
            return;
        }
        _client->skip(portOffset + 2);
        _stage = Stage::Connecting;
        if (literal.isNull()) {
            const int family = _family == QAbstractSocket::IPv4Protocol ? AF_INET : AF_INET6;
            _lookup.setFuture(QtConcurrent::run(resolveFamily, QUrl::toAce(host), family));
        } else {
            _addresses.append(literal);
            connectNext();
        }
    }

    void connectNext()
    {
        if (_stage != Stage::Connecting)
            return;
        if (_addresses.isEmpty()) {
            replyAndClose(4);
            return;
        }
        _remote.connectToHost(_addresses.takeFirst(), _remotePort);
    }

    static void pump(QTcpSocket *from, QTcpSocket *to)
    {
        const qint64 count = qMin(from->bytesAvailable(), kRelayBuffer - to->bytesToWrite());
        if (count > 0)
            to->write(from->read(count));
    }

    void readRemote()
    {
        if (_stage != Stage::Relay)
            return;
        pump(&_remote, _client);
        if (_remote.state() == QAbstractSocket::UnconnectedState && _remote.bytesAvailable() == 0)
            _client->disconnectFromHost();
    }

    QTcpSocket *_client;
    QTcpSocket _remote;
    QTimer _deadline;
    QFutureWatcher<QList<QHostAddress>> _lookup;
    QList<QHostAddress> _addresses;
    quint16 _remotePort = 0;
    const QAbstractSocket::NetworkLayerProtocol _family;
    const QByteArray _password;
    Stage _stage = Stage::Greeting;
};

class FamilyProxyFactory : public QNetworkProxyFactory {
public:
    explicit FamilyProxyFactory(QNetworkProxy proxy) : _proxy(std::move(proxy)) {}

    QList<QNetworkProxy> queryProxy(const QNetworkProxyQuery &query) override
    {
        // A system proxy owns its own route and DNS. Use the tunnel for
        // the direct entries in Qt's usual proxy selection.
        auto proxies = QNetworkProxyFactory::proxyForQuery(query);
        for (auto &proxy : proxies) {
            if (proxy.type() == QNetworkProxy::NoProxy)
                proxy = _proxy;
        }
        return proxies;
    }

private:
    const QNetworkProxy _proxy;
};

} // namespace

FamilyTunnel::FamilyTunnel(QAbstractSocket::NetworkLayerProtocol family) : _family(family)
{
    setProxy(QNetworkProxy::NoProxy);
    connect(this, &QTcpServer::newConnection, this, [this] {
        while (auto *client = nextPendingConnection()) {
            if (_connections >= kMaxConnections) {
                client->abort();
                client->deleteLater();
                continue;
            }
            auto *connection = new TunnelConnection(client, _family, _password, this);
            ++_connections;
            connect(connection, &QObject::destroyed, this, [this] { --_connections; });
            connection->readClient();
        }
    });
}

bool FamilyTunnel::start()
{
    if (isListening())
        return true;
    _password = QUuid::createUuid().toByteArray(QUuid::WithoutBraces);
    return listen(QHostAddress::LocalHost) || listen(QHostAddress::LocalHostIPv6);
}

QNetworkProxy FamilyTunnel::proxy() const
{
    return {QNetworkProxy::Socks5Proxy, serverAddress().toString(), serverPort(),
            kUser.toString(), QString::fromLatin1(_password)};
}

void setFamilyProxy(QNetworkAccessManager &network, const QNetworkProxy &proxy)
{
    if (proxy.type() == QNetworkProxy::DefaultProxy)
        network.setProxyFactory(nullptr);
    else
        network.setProxyFactory(new FamilyProxyFactory(proxy));
}

} // namespace vb::ytmusic
