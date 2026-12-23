#include "core/hyprland_ipc.h"

#include "core/env.h"

#include <cerrno>
#include <cstring>
#include <poll.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

namespace vb::hyprland_ipc {
namespace {

constexpr int kDefaultTimeoutMs = 2000;
constexpr std::size_t kMaxReplyBytes = 1u << 20;

Reply unavailable(std::string error)
{
    Reply reply;
    reply.status = Status::Unavailable;
    reply.error = std::move(error);
    return reply;
}

Reply failure(std::string error)
{
    Reply reply;
    reply.status = Status::Error;
    reply.error = std::move(error);
    return reply;
}

int pollUntil(int fd, short events, int64_t deadline)
{
    for (;;) {
        const int64_t remain = deadline - env::nowMs();
        if (remain <= 0)
            return 0;
        pollfd pfd{};
        pfd.fd = fd;
        pfd.events = events;
        const int rc = ::poll(&pfd, 1, static_cast<int>(remain > 1000000 ? 1000000 : remain));
        if (rc > 0)
            return 1;
        if (rc == 0)
            return 0;
        if (errno != EINTR)
            return -1;
    }
}

} // namespace

std::string socketPath(std::string *error)
{
    const std::string runtime = env::get("XDG_RUNTIME_DIR");
    if (runtime.empty()) {
        if (error != nullptr)
            *error = "XDG_RUNTIME_DIR is not set";
        return {};
    }
    const std::string signature = env::get("HYPRLAND_INSTANCE_SIGNATURE");
    if (signature.empty()) {
        if (error != nullptr)
            *error = "HYPRLAND_INSTANCE_SIGNATURE is not set";
        return {};
    }
    return runtime + "/hypr/" + signature + "/.socket.sock";
}

Reply request(const std::string &command, int timeoutMs)
{
    const int timeout = timeoutMs > 0 ? timeoutMs : kDefaultTimeoutMs;
    const int64_t deadline = env::nowMs() + timeout;

    std::string error;
    const std::string path = socketPath(&error);
    if (path.empty())
        return unavailable(error);

    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    if (path.size() >= sizeof(addr.sun_path))
        return failure("Hyprland socket path is too long");
    std::memcpy(addr.sun_path, path.c_str(), path.size() + 1);

    const int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0)
        return failure(std::string("Hyprland socket failed: ") + std::strerror(errno));

    const auto closeFd = [&] { ::close(fd); };

    if (::connect(fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) != 0) {
        // The socket never blocks, so wait for the connection here. One
        // deadline covers connect, send and receive.
        if (errno == EINPROGRESS) {
            const int ready = pollUntil(fd, POLLOUT, deadline);
            if (ready <= 0) {
                const int saved = errno;
                closeFd();
                if (ready == 0)
                    return failure("Hyprland connect timed out");
                return failure(std::string("Hyprland connect failed: ") + std::strerror(saved));
            }
            int soError = 0;
            socklen_t len = sizeof(soError);
            if (::getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) != 0 || soError != 0) {
                const int saved = soError != 0 ? soError : errno;
                closeFd();
                // Nothing is listening, so report Hyprland as unavailable, not as failed.
                if (saved == ECONNREFUSED || saved == ENOENT || saved == ENOTDIR)
                    return unavailable("Hyprland socket is unavailable");
                return failure(std::string("Hyprland connect failed: ") + std::strerror(saved));
            }
        } else {
            const int saved = errno;
            closeFd();
            if (saved == ECONNREFUSED || saved == ENOENT || saved == ENOTDIR)
                return unavailable("Hyprland socket is unavailable");
            return failure(std::string("Hyprland connect failed: ") + std::strerror(saved));
        }
    }

    std::size_t sent = 0;
    while (sent < command.size()) {
        const ssize_t n = ::send(fd, command.data() + sent, command.size() - sent, MSG_NOSIGNAL);
        if (n > 0) {
            sent += static_cast<std::size_t>(n);
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            const int ready = pollUntil(fd, POLLOUT, deadline);
            if (ready > 0)
                continue;
            const int saved = errno;
            closeFd();
            if (ready == 0)
                return failure("Hyprland request timed out");
            return failure(std::string("Hyprland request failed: ") + std::strerror(saved));
        }
        const int saved = errno;
        closeFd();
        return failure(std::string("Hyprland request failed: ") + std::strerror(saved));
    }

    std::string collected;
    char buf[16384];
    for (;;) {
        const ssize_t n = ::recv(fd, buf, sizeof(buf), 0);
        if (n > 0) {
            collected.append(buf, static_cast<std::size_t>(n));
            if (collected.size() > kMaxReplyBytes) {
                closeFd();
                return failure("Hyprland reply too large");
            }
            continue;
        }
        // Hyprland closes the connection at the end of its reply.
        if (n == 0)
            break;
        if (errno == EINTR)
            continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            const int ready = pollUntil(fd, POLLIN, deadline);
            if (ready > 0)
                continue;
            const int saved = errno;
            closeFd();
            if (ready == 0)
                return failure("Hyprland request timed out");
            return failure(std::string("Hyprland reply failed: ") + std::strerror(saved));
        }
        const int saved = errno;
        closeFd();
        return failure(std::string("Hyprland reply failed: ") + std::strerror(saved));
    }
    closeFd();

    Reply reply;
    reply.status = Status::Ok;
    reply.data = std::move(collected);
    return reply;
}

Reply requestJson(const std::string &command, int timeoutMs)
{
    return request("j/" + command, timeoutMs);
}

} // namespace vb::hyprland_ipc
