#include "transport/socket_server.h"

#include "core/env.h"
#include "core/fs.h"

#include <cerrno>
#include <cstring>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

namespace vb {
namespace {

constexpr std::size_t kMaxLine = 16 * 1024 * 1024;

bool fillAddress(const std::string &path, sockaddr_un *addr)
{
    std::memset(addr, 0, sizeof(*addr));
    addr->sun_family = AF_UNIX;
    if (path.size() >= sizeof(addr->sun_path))
        return false;
    std::memcpy(addr->sun_path, path.c_str(), path.size() + 1);
    return true;
}

bool trimEmpty(const std::string &line)
{
    return line.find_first_not_of(" \t\r") == std::string::npos;
}

} // namespace

SocketServer::SocketServer(Loop &loop, std::string path, Handler handler, std::function<void()> onActivity)
    : loop_(loop)
    , path_(std::move(path))
    , handler_(std::move(handler))
    , onActivity_(std::move(onActivity))
{
}

SocketServer::~SocketServer()
{
    stop();
}

bool SocketServer::start(std::string *error)
{
    fs::makePath(fs::parentDir(fs::absolute(path_)));
    ::unlink(path_.c_str());
    sockaddr_un addr {};
    if (!fillAddress(path_, &addr)) {
        *error = "socket path too long";
        return false;
    }
    listenFd_ = ::socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (listenFd_ < 0) {
        *error = std::string("socket create failed: ") + std::strerror(errno);
        return false;
    }
    // umask covers the window between bind and chmod.
    const mode_t old = ::umask(0177);
    const int rc = ::bind(listenFd_, reinterpret_cast<sockaddr *>(&addr), sizeof(addr));
    ::umask(old);
    if (rc != 0) {
        *error = std::string("socket bind failed: ") + std::strerror(errno);
        ::close(listenFd_);
        listenFd_ = -1;
        return false;
    }
    ::chmod(path_.c_str(), 0600);
    if (::listen(listenFd_, 16) != 0) {
        *error = "socket listen failed";
        ::close(listenFd_);
        listenFd_ = -1;
        ::unlink(path_.c_str());
        return false;
    }
    listenWatch_ = loop_.watch(listenFd_, POLLIN, [this](short) { accept(); });
    return true;
}

void SocketServer::stop()
{
    while (!clients_.empty())
        drop(clients_.begin()->first);
    if (listenWatch_ >= 0) {
        loop_.unwatch(listenWatch_);
        listenWatch_ = -1;
    }
    if (listenFd_ >= 0) {
        ::close(listenFd_);
        listenFd_ = -1;
        ::unlink(path_.c_str());
    }
}

void SocketServer::accept()
{
    for (;;) {
        const int fd = ::accept4(listenFd_, nullptr, nullptr, SOCK_NONBLOCK | SOCK_CLOEXEC);
        if (fd < 0)
            break;
        onActivity_();
        Client &client = clients_[fd];
        client.watchId = loop_.watch(fd, POLLIN, [this, fd](short revents) { onClient(fd, revents); });
    }
}

void SocketServer::drop(int fd)
{
    const auto it = clients_.find(fd);
    if (it == clients_.end())
        return;
    loop_.unwatch(it->second.watchId);
    ::close(fd);
    clients_.erase(it);
}

void SocketServer::flush(int fd, Client &client)
{
    while (!client.out.empty()) {
        const ssize_t n = ::send(fd, client.out.data(), client.out.size(), MSG_NOSIGNAL | MSG_DONTWAIT);
        if (n > 0) {
            client.out.erase(0, static_cast<std::size_t>(n));
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
            break;
        drop(fd);
        return;
    }
    loop_.setEvents(client.watchId, static_cast<short>(POLLIN | (client.out.empty() ? 0 : POLLOUT)));
}

void SocketServer::onClient(int fd, short revents)
{
    auto it = clients_.find(fd);
    if (it == clients_.end())
        return;
    bool dead = false;
    if ((revents & POLLOUT) != 0) {
        flush(fd, it->second);
        it = clients_.find(fd);
        if (it == clients_.end())
            return;
    }
    if ((revents & (POLLIN | POLLHUP | POLLERR)) != 0) {
        char chunk[16384];
        for (;;) {
            const ssize_t n = ::recv(fd, chunk, sizeof(chunk), MSG_DONTWAIT);
            if (n > 0) {
                onActivity_();
                it->second.in.append(chunk, static_cast<std::size_t>(n));
                if (it->second.in.size() > kMaxLine) {
                    dead = true;
                    break;
                }
                continue;
            }
            if (n == 0)
                dead = true;
            else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
                dead = true;
            break;
        }
        std::size_t nl = 0;
        while (!dead && (nl = it->second.in.find('\n')) != std::string::npos) {
            const std::string line = it->second.in.substr(0, nl);
            it->second.in.erase(0, nl + 1);
            if (trimEmpty(line))
                continue;
            onActivity_();
            it->second.out += handler_(line);
            it->second.out += '\n';
            flush(fd, it->second);
            it = clients_.find(fd);
            if (it == clients_.end())
                return;
        }
    }
    if (dead) {
        // Deliver what is queued before closing a half-closed peer.
        if (!it->second.out.empty())
            flush(fd, it->second);
        drop(fd);
    }
}

bool socketRequest(const std::string &socketPath, const std::string &line, std::string *reply, int deadlineMs)
{
    sockaddr_un addr {};
    if (!fillAddress(socketPath, &addr))
        return false;
    const int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0)
        return false;
    if (::connect(fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) != 0) {
        ::close(fd);
        return false;
    }
    const std::string payload = line + "\n";
    std::size_t sent = 0;
    while (sent < payload.size()) {
        const ssize_t n = ::send(fd, payload.data() + sent, payload.size() - sent, MSG_NOSIGNAL);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0) {
            ::close(fd);
            return false;
        }
        sent += static_cast<std::size_t>(n);
    }
    std::string buffer;
    const int64_t deadline = env::nowMs() + deadlineMs;
    while (buffer.find('\n') == std::string::npos) {
        const int64_t remain = deadline - env::nowMs();
        if (remain <= 0) {
            ::close(fd);
            return false;
        }
        pollfd pfd {fd, POLLIN, 0};
        const int ready = ::poll(&pfd, 1, static_cast<int>(remain));
        if (ready < 0 && errno == EINTR)
            continue;
        if (ready <= 0) {
            ::close(fd);
            return false;
        }
        char chunk[16384];
        const ssize_t n = ::recv(fd, chunk, sizeof(chunk), 0);
        if (n <= 0) {
            ::close(fd);
            return false;
        }
        buffer.append(chunk, static_cast<std::size_t>(n));
    }
    ::close(fd);
    *reply = buffer.substr(0, buffer.find('\n'));
    return true;
}

bool socketReachable(const std::string &socketPath, int timeoutMs)
{
    sockaddr_un addr {};
    if (!fillAddress(socketPath, &addr))
        return false;
    const int64_t deadline = env::nowMs() + timeoutMs;
    for (;;) {
        const int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (fd < 0)
            return false;
        const int rc = ::connect(fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr));
        ::close(fd);
        if (rc == 0)
            return true;
        if (env::nowMs() >= deadline)
            return false;
        env::sleepMs(20);
    }
}

} // namespace vb
