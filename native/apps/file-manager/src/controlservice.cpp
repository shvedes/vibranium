#include "controlservice.h"
#include "reply.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QSocketNotifier>
#include <QTimer>

#include <cerrno>
#include <cstring>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>
#include <utility>

namespace {

constexpr int maximumClients = 8;
constexpr int maximumRequest = 8192;
constexpr int clientTimeoutMs = 1000;

sockaddr_un addressFor(const QByteArray &path)
{
    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    std::memcpy(address.sun_path, path.constData(), size_t(path.size() + 1));
    return address;
}

} // namespace

struct ControlServer::Client : QObject {
    int fd = -1;
    QByteArray buffer;
    QSocketNotifier *notifier = nullptr;
    QTimer *timer = nullptr;
};

ControlServer::ControlServer(QString path, std::function<QJsonObject()> status, QObject *parent)
    : QObject(parent), _path(std::move(path)), _status(std::move(status))
{
    if (_path.isEmpty() || !_status)
        return;

    const QByteArray encoded = QFile::encodeName(_path);
    if (encoded.size() >= int(sizeof(sockaddr_un::sun_path))) {
        qWarning("file-manager control path is too long: %s", qPrintable(_path));
        return;
    }

    const QString directory = QFileInfo(_path).absolutePath();
    if (!QDir(directory).exists()) {
        const QByteArray parentPath = QFile::encodeName(directory);
        if (::mkdir(parentPath.constData(), 0700) != 0 && errno != EEXIST) {
            qWarning("cannot create the file-manager control directory: %s", qPrintable(directory));
            return;
        }
    }

    const sockaddr_un address = addressFor(encoded);

    // A socket left behind by a dead process is stale. A successful connect
    // means another live backend owns the path, so this process must not
    // steal the pings for operations that backend is still running.
    const int probe = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (probe >= 0) {
        const bool live = ::connect(probe, reinterpret_cast<const sockaddr *>(&address),
                                    sizeof(address)) == 0;
        ::close(probe);
        if (live) {
            qWarning("file-manager control socket is already in use: %s", qPrintable(_path));
            return;
        }
    }
    ::unlink(encoded.constData());

    _server = ::socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (_server < 0)
        return;

    if (::bind(_server, reinterpret_cast<const sockaddr *>(&address), sizeof(address)) != 0
        || ::listen(_server, maximumClients) != 0) {
        qWarning("cannot listen on the file-manager control socket: %s", qPrintable(_path));
        ::close(_server);
        _server = -1;
        return;
    }
    ::chmod(encoded.constData(), 0600);

    struct stat identity {};
    if (::lstat(encoded.constData(), &identity) == 0) {
        _device = quint64(identity.st_dev);
        _inode = quint64(identity.st_ino);
    }
    _owned = true;

    _notifier = new QSocketNotifier(_server, QSocketNotifier::Read, this);
    QObject::connect(_notifier, &QSocketNotifier::activated, this, [this] { acceptClients(); });
}

ControlServer::~ControlServer()
{
    const auto clients = _clients;
    _clients.clear();
    for (Client *client : clients) {
        if (client->notifier)
            client->notifier->setEnabled(false);
        if (client->fd >= 0)
            ::close(client->fd);
        delete client;
    }

    if (_server >= 0) {
        ::close(_server);
        _server = -1;
    }
    removeSocket();
}

QString ControlServer::socketPath()
{
    QString runtime = qEnvironmentVariable("VIBRANIUM_RUNTIME");
    if (runtime.isEmpty()) {
        const QString base = qEnvironmentVariable("XDG_RUNTIME_DIR");
        if (base.isEmpty())
            return {};
        runtime = base + QStringLiteral("/vibranium");
    }

    while (runtime.endsWith(QLatin1Char('/')))
        runtime.chop(1);

    return runtime + QStringLiteral("/file-manager.sock");
}

void ControlServer::acceptClients()
{
    for (;;) {
        const int fd = ::accept4(_server, nullptr, nullptr, SOCK_NONBLOCK | SOCK_CLOEXEC);
        if (fd < 0) {
            if (errno == EINTR)
                continue;
            return;
        }

        if (_clients.size() >= maximumClients) {
            ::close(fd);
            continue;
        }

        auto *client = new Client;
        client->fd = fd;
        client->notifier = new QSocketNotifier(fd, QSocketNotifier::Read, client);
        QObject::connect(client->notifier, &QSocketNotifier::activated, client,
                         [this, client] { readClient(client); });
        client->timer = new QTimer(client);
        client->timer->setSingleShot(true);
        QObject::connect(client->timer, &QTimer::timeout, client,
                         [this, client] { closeClient(client); });
        client->timer->start(clientTimeoutMs);
        _clients.insert(fd, client);
    }
}

void ControlServer::readClient(Client *client)
{
    char chunk[4096];
    for (;;) {
        const ssize_t count = ::read(client->fd, chunk, sizeof(chunk));
        if (count < 0 && errno == EINTR)
            continue;
        if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
            return;
        if (count <= 0) {
            closeClient(client);
            return;
        }

        client->buffer.append(chunk, int(count));
        if (client->buffer.size() > maximumRequest) {
            closeClient(client);
            return;
        }
        if (client->buffer.contains('\n')) {
            answer(client);
            return;
        }

        // Wait for the rest of the line rather than spinning on readability.
        return;
    }
}

void ControlServer::answer(Client *client)
{
    const qsizetype newline = client->buffer.indexOf('\n');
    const QJsonDocument document = QJsonDocument::fromJson(
        newline >= 0 ? client->buffer.left(newline) : client->buffer);

    QByteArray line;
    if (!document.isObject()) {
        line = R"({"ok":false,"error":{"code":"invalid-request","message":"Malformed request"}})";
    } else if (document.object().value(QStringLiteral("cmd")).toString()
               != QLatin1String("ping")) {
        line = R"({"ok":false,"error":{"code":"unknown-command","message":"Unknown command"}})";
    } else {
        line = Reply::ok(_status()).body();
    }
    line += '\n';

    // A ping reply is tiny. The descriptor is nonblocking, so a peer that
    // stopped reading is dropped instead of blocking the event thread.
    const ssize_t written = ::write(client->fd, line.constData(), size_t(line.size()));
    Q_UNUSED(written)
    closeClient(client);
}

void ControlServer::closeClient(Client *client)
{
    if (!client || client->fd < 0)
        return;

    const int fd = client->fd;
    client->fd = -1;
    _clients.remove(fd);
    if (client->notifier)
        client->notifier->setEnabled(false);
    ::close(fd);
    client->deleteLater();
}

void ControlServer::removeSocket()
{
    if (!_owned || _path.isEmpty())
        return;

    const QByteArray encoded = QFile::encodeName(_path);
    struct stat current {};
    if (::lstat(encoded.constData(), &current) == 0
        && quint64(current.st_dev) == _device && quint64(current.st_ino) == _inode)
        ::unlink(encoded.constData());
}

int ControlServer::ping()
{
    const QString path = socketPath();
    if (path.isEmpty())
        return 1;

    const QByteArray encoded = QFile::encodeName(path);
    if (encoded.size() >= int(sizeof(sockaddr_un::sun_path)))
        return 1;

    const sockaddr_un address = addressFor(encoded);
    const int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0)
        return 1;

    if (::connect(fd, reinterpret_cast<const sockaddr *>(&address), sizeof(address)) != 0) {
        ::close(fd);
        return 1;
    }

    // A backend that is stopping can accept and never answer. Do not hold an
    // update on a descriptor that is already going away.
    timeval timeout{};
    timeout.tv_sec = 1;
    ::setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    ::setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));

    const QByteArray request = "{\"cmd\":\"ping\"}\n";
    if (::write(fd, request.constData(), size_t(request.size())) != request.size()) {
        ::close(fd);
        return 1;
    }

    QByteArray reply;
    char chunk[4096];
    while (!reply.contains('\n') && reply.size() < 64 * 1024) {
        const ssize_t count = ::read(fd, chunk, sizeof(chunk));
        if (count < 0 && errno == EINTR)
            continue;
        if (count <= 0)
            break;
        reply.append(chunk, int(count));
    }
    ::close(fd);

    const qsizetype newline = reply.indexOf('\n');
    const QJsonDocument document = QJsonDocument::fromJson(
        newline >= 0 ? reply.left(newline) : reply);
    if (!document.isObject())
        return 1;

    const QJsonObject object = document.object();
    if (!object.value(QStringLiteral("ok")).toBool())
        return 1;

    const QJsonObject result = object.value(QStringLiteral("result")).toObject();
    QByteArray line;
    if (result.value(QStringLiteral("busy")).toBool()) {
        line = "busy";
        QByteArray descriptions;
        const QJsonArray operations = result.value(QStringLiteral("operations")).toArray();
        for (const QJsonValue &value : operations) {
            const QString description = value.toObject()
                .value(QStringLiteral("description")).toString();
            if (description.isEmpty())
                continue;
            if (!descriptions.isEmpty())
                descriptions += "; ";
            descriptions += description.toUtf8();
        }
        if (!descriptions.isEmpty()) {
            line += ": ";
            line += descriptions;
        }
    } else {
        line = "idle";
    }
    line += '\n';

    const ssize_t written = ::write(STDOUT_FILENO, line.constData(), size_t(line.size()));
    Q_UNUSED(written)
    return 0;
}
