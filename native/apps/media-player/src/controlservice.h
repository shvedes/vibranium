#pragma once

#include <QHash>
#include <QJsonObject>
#include <QObject>
#include <QString>
#include <QtGlobal>

#include <functional>

class QSocketNotifier;

// A user-private Unix socket answering whether a shell restart would
// discard work: an export or encode in flight, or unsaved edits the
// frontend reported. Same contract as the File Manager / Text Editor
// control sockets (`--ping` prints `busy: ...` or `idle`).
class ControlServer : public QObject {
public:
    ControlServer(QString path, std::function<QJsonObject()> status, QObject *parent = nullptr);
    ~ControlServer() override;

    ControlServer(const ControlServer &) = delete;
    ControlServer &operator=(const ControlServer &) = delete;

    static QString socketPath();
    static int ping();

private:
    struct Client;
    QString _path;
    std::function<QJsonObject()> _status;
    int _server = -1;
    QSocketNotifier *_notifier = nullptr;
    QHash<int, Client *> _clients;
    quint64 _device = 0;
    quint64 _inode = 0;
    bool _owned = false;

    void acceptClients();
    void readClient(Client *client);
    void answer(Client *client);
    void closeClient(Client *client);
    void removeSocket();
};
