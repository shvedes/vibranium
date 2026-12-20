#include <vb/cli/shellclient.h>

#include <cerrno>
#include <chrono>
#include <cstring>
#include <poll.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

namespace vb::cli {

namespace {

using Clock = std::chrono::steady_clock;

int remainingMs(Clock::time_point deadline)
{
    const auto now = Clock::now();
    if (now >= deadline)
        return 0;
    const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count();
    return ms > 0 ? static_cast<int>(ms) : 1;
}

void setError(std::string *error, std::string text)
{
    if (error)
        *error = std::move(text);
}

} // namespace

ShellClient::ShellClient(std::string socketPath)
    : socketPath_(std::move(socketPath))
{
}

ShellClient::~ShellClient()
{
    cancel();
}

void ShellClient::cancel()
{
    if (fd_ >= 0) {
        ::close(fd_);
        fd_ = -1;
    }
    buffer_.clear();
}

bool ShellClient::waitFor(short events, int timeoutMs, std::string *error)
{
    if (fd_ < 0) {
        setError(error, "not connected");
        return false;
    }
    const auto deadline = Clock::now() + std::chrono::milliseconds(timeoutMs);
    for (;;) {
        const int left = remainingMs(deadline);
        if (left <= 0) {
            setError(error, "timeout");
            return false;
        }
        pollfd pfd{fd_, events, 0};
        const int rc = ::poll(&pfd, 1, left);
        if (rc > 0) {
            if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) {
                if (!(pfd.revents & events)) {
                    setError(error, "connection closed");
                    return false;
                }
            }
            return true;
        }
        if (rc == 0) {
            setError(error, "timeout");
            return false;
        }
        if (errno != EINTR) {
            setError(error, std::string("poll: ") + std::strerror(errno));
            return false;
        }
    }
}

bool ShellClient::connect(int timeoutMs, std::string *error)
{
    cancel();
    if (socketPath_.empty()) {
        setError(error, "empty socket path");
        return false;
    }
    const int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        setError(error, std::string("socket: ") + std::strerror(errno));
        return false;
    }
    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    if (socketPath_.size() >= sizeof(address.sun_path)) {
        ::close(fd);
        setError(error, "socket path too long");
        return false;
    }
    std::memcpy(address.sun_path, socketPath_.c_str(), socketPath_.size() + 1);

    const auto deadline = Clock::now() + std::chrono::milliseconds(timeoutMs);
    int rc = ::connect(fd, reinterpret_cast<sockaddr *>(&address), sizeof(address));
    if (rc < 0 && errno == EINPROGRESS) {
        const int left = remainingMs(deadline);
        if (left <= 0) {
            ::close(fd);
            setError(error, "timeout");
            return false;
        }
        pollfd pfd{fd, POLLOUT, 0};
        do {
            rc = ::poll(&pfd, 1, left);
        } while (rc < 0 && errno == EINTR);
        if (rc <= 0) {
            ::close(fd);
            setError(error, rc == 0 ? "timeout" : std::string("poll: ") + std::strerror(errno));
            return false;
        }
        int soError = 0;
        socklen_t len = sizeof(soError);
        if (::getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) < 0 || soError != 0) {
            ::close(fd);
            setError(error, std::string("connect: ") + std::strerror(soError ? soError : errno));
            return false;
        }
        rc = 0;
    }
    if (rc < 0) {
        const int saved = errno;
        ::close(fd);
        setError(error, std::string("connect: ") + std::strerror(saved));
        return false;
    }
    fd_ = fd;
    buffer_.clear();
    return true;
}

bool ShellClient::sendAll(std::string_view data, int timeoutMs, std::string *error)
{
    if (fd_ < 0) {
        setError(error, "not connected");
        return false;
    }
    const auto deadline = Clock::now() + std::chrono::milliseconds(timeoutMs);
    std::size_t sent = 0;
    while (sent < data.size()) {
        const ssize_t n = ::send(fd_, data.data() + sent, data.size() - sent, MSG_NOSIGNAL);
        if (n > 0) {
            sent += static_cast<std::size_t>(n);
            continue;
        }
        if (n < 0 && errno == EINTR)
            continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            const int left = remainingMs(deadline);
            if (left <= 0) {
                setError(error, "timeout");
                return false;
            }
            pollfd pfd{fd_, POLLOUT, 0};
            const int rc = ::poll(&pfd, 1, left);
            if (rc > 0)
                continue;
            setError(error, rc == 0 ? "timeout" : std::string("poll: ") + std::strerror(errno));
            return false;
        }
        setError(error, std::string("send: ") + std::strerror(errno));
        return false;
    }
    return true;
}

bool ShellClient::readLine(int timeoutMs, std::string *line, std::string *error)
{
    if (fd_ < 0) {
        setError(error, "not connected");
        return false;
    }
    const auto deadline = Clock::now() + std::chrono::milliseconds(timeoutMs);
    for (;;) {
        const std::size_t newline = buffer_.find('\n');
        if (newline != std::string::npos) {
            std::string out = buffer_.substr(0, newline);
            buffer_.erase(0, newline + 1);
            if (!out.empty() && out.back() == '\r')
                out.pop_back();
            *line = std::move(out);
            return true;
        }
        if (buffer_.size() > 16u * 1024u * 1024u) {
            setError(error, "reply line too large");
            return false;
        }
        const int left = remainingMs(deadline);
        if (left <= 0) {
            setError(error, "timeout");
            return false;
        }
        pollfd pfd{fd_, POLLIN, 0};
        const int rc = ::poll(&pfd, 1, left);
        if (rc == 0) {
            setError(error, "timeout");
            return false;
        }
        if (rc < 0) {
            if (errno == EINTR)
                continue;
            setError(error, std::string("poll: ") + std::strerror(errno));
            return false;
        }
        char chunk[65536];
        const ssize_t n = ::recv(fd_, chunk, sizeof(chunk), 0);
        if (n == 0) {
            setError(error, "connection closed");
            return false;
        }
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)
                continue;
            setError(error, std::string("recv: ") + std::strerror(errno));
            return false;
        }
        buffer_.append(chunk, static_cast<std::size_t>(n));
    }
}

bool ShellClient::hello(std::string_view clientName, int timeoutMs, std::string *error)
{
    if (clientName.empty()) {
        setError(error, "empty client name");
        return false;
    }
    std::string line = "{\"hello\":1,\"client\":\"";
    for (const char c : clientName) {
        if (c == '"' || c == '\\') {
            setError(error, "client name needs JSON escaping");
            return false;
        }
        line.push_back(c);
    }
    line += "\"}\n";
    if (!sendAll(line, timeoutMs, error))
        return false;
    std::string reply;
    if (!readLine(timeoutMs, &reply, error))
        return false;
    if (reply.find("\"hello\":1") == std::string::npos
        || reply.find("\"shell\"") == std::string::npos) {
        setError(error, "invalid hello reply");
        return false;
    }
    return true;
}

bool ShellClient::request(std::string_view kind, std::string_view requestText, int timeoutMs,
                          const std::function<void(std::string_view)> &onProgress,
                          std::string *finalReply, std::string *error)
{
    (void)kind;
    if (fd_ < 0) {
        setError(error, "not connected");
        return false;
    }
    if (requestText.size() < 4 || requestText.substr(0, 4) != "v1:{") {
        setError(error, "request must be a v1 object");
        return false;
    }
    const int id = nextId_++;
    std::string line = "v1:{\"id\":" + std::to_string(id) + ",";
    line.append(requestText.substr(4));
    line.push_back('\n');
    if (!sendAll(line, timeoutMs, error))
        return false;

    const auto deadline = Clock::now() + std::chrono::milliseconds(timeoutMs);
    for (;;) {
        const int left = remainingMs(deadline);
        if (left <= 0) {
            setError(error, "timeout");
            return false;
        }
        std::string reply;
        if (!readLine(left, &reply, error))
            return false;
        if (reply.rfind("v1:", 0) == 0) {
            const std::string needle = "\"id\":" + std::to_string(id);
            if (reply.find(needle) == std::string::npos) {
                setError(error, "reply id mismatch");
                return false;
            }
            if (finalReply)
                *finalReply = std::move(reply);
            return true;
        }
        if (reply.find("\"progress\"") != std::string::npos) {
            if (onProgress)
                onProgress(reply);
            continue;
        }
        setError(error, "unexpected reply line");
        return false;
    }
}

} // namespace vb::cli
