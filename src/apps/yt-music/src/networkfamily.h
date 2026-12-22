#pragma once

#include <QNetworkProxy>
#include <QTcpServer>

class QNetworkAccessManager;

namespace vb::ytmusic {

// QNetworkAccessManager does not expose a TCP address-family option.
// For direct connections, a private SOCKS tunnel selects the family
// while Qt continues to handle TLS, HTTP and redirects end to end.
class FamilyTunnel : public QTcpServer {
public:
    explicit FamilyTunnel(QAbstractSocket::NetworkLayerProtocol family);
    bool start();
    QNetworkProxy proxy() const;

private:
    const QAbstractSocket::NetworkLayerProtocol _family;
    QByteArray _password;
    int _connections = 0;
};

void setFamilyProxy(QNetworkAccessManager &network, const QNetworkProxy &proxy);

} // namespace vb::ytmusic
