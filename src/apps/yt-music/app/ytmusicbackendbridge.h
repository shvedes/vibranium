#pragma once

// Socket client for the standalone GUI's presentation process. It speaks
// protocol 1 JSON Lines to the headless owner and converts messages to
// the QJSValue signal shape the QML facade already consumes. The
// presentation owns no Service, decoder, MPRIS or queue state.

#include <QJSValue>
#include <QJsonObject>
#include <QJsonValue>
#include <QObject>
#include <QString>
#include <QVariantMap>

#include <QList>

class QQmlEngine;

namespace vb::ytapp {

class SocketLineChannel;

class YtMusicBackendBridge : public QObject {
    Q_OBJECT
public:
    explicit YtMusicBackendBridge(QString socketPath, QObject *parent = nullptr);
    ~YtMusicBackendBridge() override;

    void setEngine(QQmlEngine *engine);

    Q_INVOKABLE bool start();
    Q_INVOKABLE void request(const QVariantMap &request);
    Q_INVOKABLE void reclaimMemory();
    bool ready() const { return _ready; }
    bool connected() const;

    // Internal presentation/owner control frames (not QML protocol frames).
    void sendInternal(const QJsonObject &object);
    void flushAndClose();

signals:
    void message(const QJSValue &message);
    void internalEvent(const QJsonObject &event);
    void connectionClosed();

private:
    void deliverMessage(const QJsonObject &message);
    void onClientMessage(const QJsonObject &message);
    void onDisconnected();

    QString _socketPath;
    QQmlEngine *_engine = nullptr;
    SocketLineChannel *_channel = nullptr;
    QList<QJsonValue> _pendingMessages;
    bool _ready = false;
};

} // namespace vb::ytapp
