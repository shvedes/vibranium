#pragma once

// The private unix socket (mode 0600): JSON lines, one request frame
// {"id","group","verb","body"} per line, one reply line each. Only the
// lifetime-lock holder binds it and unlinks a stale path.

#include "transport/loop.h"

#include <functional>
#include <map>
#include <string>

namespace vb {

class SocketServer {
public:
    // Handles one complete request line, returns the reply line
    // (without newline).
    using Handler = std::function<std::string(const std::string &line)>;

    SocketServer(Loop &loop, std::string path, Handler handler, std::function<void()> onActivity);
    ~SocketServer();

    bool start(std::string *error);
    void stop();
    std::size_t clientCount() const { return clients_.size(); }

private:
    struct Client {
        int watchId = -1;
        std::string in;
        std::string out;
    };
    void accept();
    void onClient(int fd, short revents);
    void flush(int fd, Client &client);
    void drop(int fd);

    Loop &loop_;
    std::string path_;
    Handler handler_;
    std::function<void()> onActivity_;
    int listenFd_ = -1;
    int listenWatch_ = -1;
    std::map<int, Client> clients_;
};

// CLI side: one request line, one reply line, within the deadline.
// False when no daemon answered (absent socket, refused, timeout, EOF).
bool socketRequest(const std::string &socketPath, const std::string &line, std::string *reply, int deadlineMs);
bool socketReachable(const std::string &socketPath, int timeoutMs);

} // namespace vb
