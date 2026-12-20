#pragma once

// JSON-lines transport over a local Unix socket. The owner and the
// presentation process share this framing, the 8 MiB request-line limit
// and the 4 MiB / 1 MiB high-water pressure hysteresis of JsonChannel.
// The socket is the protocol-1 carrier between the two processes; QML
// still sees only the existing protocol-1 messages.

#include <QByteArray>
#include <QJsonObject>
#include <QObject>
#include <QString>

#include <functional>

class QLocalSocket;

namespace vb::ytapp {

class SocketLineChannel : public QObject {
public:
    // Takes ownership of `socket` (which must be connected or connecting).
    explicit SocketLineChannel(QLocalSocket *socket, QObject *parent = nullptr);
    ~SocketLineChannel() override;

    // Create a client channel and connect it synchronously (local socket
    // only; the owner is already listening). Returns nullptr on failure.
    static SocketLineChannel *connectToServer(const QString &path, int timeoutMs = 3000,
                                              QObject *parent = nullptr,
                                              QString *error = nullptr);

    std::function<void(const QJsonObject &)> received;
    std::function<void()> disconnected;
    std::function<void(bool)> pressureChanged;

    bool isConnected() const;
    qint64 bufferedBytes() const;
    void sendLine(QByteArray line);
    bool sendEvent(const QJsonObject &event);
    void finish();
    bool flushAndWait(int timeoutMs = 500);
    void abort();

private:
    void onReadyRead();
    void onDisconnected();
    void updatePressure();
    void drain();

    QLocalSocket *_socket = nullptr;
    QByteArray _buffer;
    bool _discardLine = false;
    bool _blocked = false;
    bool _disconnected = false;
};

} // namespace vb::ytapp
