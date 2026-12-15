#pragma once

#include <QJsonObject>
#include <QLocalSocket>
#include <QStringList>
#include <QTimer>

namespace vb::ytmusic {

class DiscordPresence : public QObject {
public:
    explicit DiscordPresence(QObject *parent = nullptr);

    void setEnabled(bool enabled);
    void publish(const QJsonObject &snapshot);

private:
    void connectNext();
    void resetConnection();
    void readFrames();
    void sendFrame(quint32 opcode, const QByteArray &payload);
    void sendActivity();

    QLocalSocket _socket;
    QTimer _retry;
    bool _enabled = false;
    QStringList _paths;
    qsizetype _nextPath = 0;
    bool _ready = false;
    quint64 _nonce = 0;
    double _generation = 0;
    qint64 _startTimestamp = 0;
    QJsonObject _activity;
    QJsonObject _sentActivity;
};

} // namespace vb::ytmusic
