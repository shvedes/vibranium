#include "core/hypr_ipc.h"

#include "core/env.h"
#include "core/fs.h"
#include "core/text.h"

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <unistd.h>

namespace vb::hypr_ipc {
namespace {

std::string envOr(const char *name)
{
    const char *v = std::getenv(name);
    return v != nullptr ? v : std::string();
}

std::string runtimeBase()
{
    std::string base = envOr("XDG_RUNTIME_DIR");
    if (!base.empty())
        return base;
    return "/run/user/" + std::to_string(static_cast<long>(::getuid()));
}

int connectUnix(const std::string &path, int timeoutMs)
{
    const int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0)
        return -1;
    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    if (path.size() >= sizeof(addr.sun_path)) {
        ::close(fd);
        return -1;
    }
    std::memcpy(addr.sun_path, path.c_str(), path.size() + 1);
    if (::connect(fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) != 0) {
        if (errno != EINPROGRESS) {
            ::close(fd);
            return -1;
        }
        pollfd pfd {};
        pfd.fd = fd;
        pfd.events = POLLOUT;
        if (::poll(&pfd, 1, timeoutMs) <= 0) {
            ::close(fd);
            return -1;
        }
        int soError = 0;
        socklen_t len = sizeof(soError);
        if (::getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) != 0 || soError != 0) {
            ::close(fd);
            return -1;
        }
    }
    return fd;
}

// Sends all bytes within the deadline, then reads until EOF (the
// server closes after one reply) or the deadline. False on timeout
// or transport error; `error` carries the reason.
bool exchange(int fd, const std::string &payload, std::string *reply, std::string *error, int timeoutMs)
{
    const int64_t deadline = env::nowMs() + timeoutMs;
    std::size_t sent = 0;
    while (sent < payload.size()) {
        const ssize_t n = ::send(fd, payload.data() + sent, payload.size() - sent, MSG_NOSIGNAL);
        if (n > 0) {
            sent += static_cast<std::size_t>(n);
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            const int64_t remain = deadline - env::nowMs();
            if (remain <= 0)
                break;
            pollfd pfd {};
            pfd.fd = fd;
            pfd.events = POLLOUT;
            ::poll(&pfd, 1, static_cast<int>(remain));
            continue;
        }
        break;
    }
    if (sent < payload.size()) {
        *error = "cannot send request to Hyprland";
        return false;
    }
    std::string collected;
    char buf[16384];
    for (;;) {
        const ssize_t n = ::recv(fd, buf, sizeof(buf), 0);
        if (n > 0) {
            collected.append(buf, static_cast<std::size_t>(n));
            if (collected.size() > (1u << 20)) {
                *error = "Hyprland reply too large";
                return false;
            }
            continue;
        }
        if (n == 0)
            break; // server closed after its one reply
        if (errno == EINTR)
            continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            const int64_t remain = deadline - env::nowMs();
            if (remain <= 0) {
                *error = "Hyprland did not answer";
                return false;
            }
            pollfd pfd {};
            pfd.fd = fd;
            pfd.events = POLLIN;
            if (::poll(&pfd, 1, static_cast<int>(remain)) <= 0) {
                *error = "Hyprland did not answer";
                return false;
            }
            continue;
        }
        *error = std::string("Hyprland reply failed: ") + std::strerror(errno);
        return false;
    }
    *reply = std::move(collected);
    return true;
}

} // namespace

std::string instanceDir()
{
    const std::string base = runtimeBase() + "/hypr";
    const std::string signature = envOr("HYPRLAND_INSTANCE_SIGNATURE");
    if (!signature.empty()) {
        const std::string candidate = base + "/" + signature;
        if (fs::exists(candidate + "/.socket.sock"))
            return candidate;
    }
    std::string best;
    int64_t bestMtime = -1;
    std::error_code ec;
    for (const auto &entry : std::filesystem::directory_iterator(base, ec)) {
        std::error_code tec;
        if (!entry.is_directory(tec))
            continue;
        const std::string dir = entry.path().string();
        if (!fs::exists(dir + "/.socket.sock"))
            continue;
        struct stat st {};
        const int64_t mtime = ::stat(dir.c_str(), &st) == 0 ? static_cast<int64_t>(st.st_mtime) : 0;
        if (mtime > bestMtime || (mtime == bestMtime && dir > best)) {
            best = dir;
            bestMtime = mtime;
        }
    }
    return best;
}

std::string requestSocketPath()
{
    const std::string dir = instanceDir();
    return dir.empty() ? std::string() : dir + "/.socket.sock";
}

std::string eventSocketPath()
{
    const std::string dir = instanceDir();
    return dir.empty() ? std::string() : dir + "/.socket2.sock";
}

bool request(const std::string &command, std::string *reply, std::string *error, int timeoutMs)
{
    const std::string path = requestSocketPath();
    if (path.empty()) {
        *error = "no Hyprland instance found";
        return false;
    }
    const int fd = connectUnix(path, timeoutMs);
    if (fd < 0) {
        *error = "cannot connect to Hyprland";
        return false;
    }
    const bool ok = exchange(fd, command, reply, error, timeoutMs);
    ::close(fd);
    return ok;
}

bool getOption(const std::string &ctl, json::Value *reply, std::string *error)
{
    std::string raw;
    if (!request("j/getoption " + ctl, &raw, error))
        return false;
    const std::string trimmed = text::trimmed(raw);
    json::Value parsed;
    if (!json::parse(trimmed, &parsed) || !parsed.isObject()) {
        *error = trimmed.empty() ? "empty getoption reply" : trimmed.substr(0, trimmed.find('\n'));
        return false;
    }
    *reply = std::move(parsed);
    return true;
}

bool getOptions(const std::vector<std::string> &ctls, std::vector<json::Value> *replies,
                std::string *instanceOut, std::string *error)
{
    const std::string dir = instanceDir();
    if (dir.empty()) {
        *error = "no Hyprland instance found";
        return false;
    }
    if (instanceOut != nullptr)
        *instanceOut = fs::fileName(dir);
    replies->clear();
    bool anyOk = false;
    for (const std::string &ctl : ctls) {
        json::Value reply;
        std::string itemError;
        if (getOption(ctl, &reply, &itemError)) {
            anyOk = true;
            replies->push_back(std::move(reply));
        } else {
            replies->push_back(json::Value());
        }
    }
    if (!anyOk)
        *error = "Hyprland answered no getoption";
    return anyOk;
}

bool reload(std::string *error)
{
    std::string raw;
    if (!request("reload", &raw, error))
        return false;
    const std::string trimmed = text::trimmed(raw);
    if (trimmed == "ok" || trimmed.rfind("ok", 0) == 0)
        return true;
    *error = trimmed.empty() ? "empty reload reply" : trimmed.substr(0, trimmed.find('\n'));
    return false;
}

int connectEvents()
{
    const std::string path = eventSocketPath();
    if (path.empty())
        return -1;
    return connectUnix(path, 1000);
}

} // namespace vb::hypr_ipc
