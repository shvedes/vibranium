#pragma once

#include <QHash>
#include <QJsonObject>
#include <QObject>
#include <QString>
#include <QtGlobal>

#include <functional>

class QSocketNotifier;

// A user-private Unix socket for answering control queries about the running
// backend. The shell owns stdin/stdout; this socket lets a CLI ask whether a
// mutation is still in flight before an update restarts the process.
class ControlServer : public QObject {
public:
    ControlServer(QString path, std::function<QJsonObject()> status, QObject *parent = nullptr);
    ~ControlServer() override;

    ControlServer(const ControlServer &) = delete;
    ControlServer &operator=(const ControlServer &) = delete;

    static QString socketPath();

    // Print `idle` or `busy: ...` for the running backend. Returns 0 when a
    // backend answered and 1 when none is reachable.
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
