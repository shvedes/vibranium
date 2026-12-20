#pragma once

// Blocking client for the Vibranium shell command socket.
//
// The wire is the shell's JSON-lines protocol: a hello line, then one
// `v1:` request per line with an `id`. Progress lines are plain JSON and
// the final line is a `v1:` envelope carrying the same `id`. The client has
// no Qt dependency; callers parse the final envelope with their own JSON
// library.

#include <functional>
#include <string>
#include <string_view>

namespace vb::cli {

class ShellClient {
public:
    explicit ShellClient(std::string socketPath);
    ~ShellClient();

    ShellClient(const ShellClient &) = delete;
    ShellClient &operator=(const ShellClient &) = delete;

    // Connect to the Unix socket within timeoutMs. On failure returns false
    // and, when error is non-null, stores a short diagnostic.
    bool connect(int timeoutMs, std::string *error = nullptr);

    // Send the hello line and read the shell's hello reply.
    bool hello(std::string_view clientName, int timeoutMs, std::string *error = nullptr);

    // Send one `v1:` request (without an id) and wait for its final reply.
    // Progress lines call onProgress with the full line. finalReply receives
    // the final `v1:` line, including the server's id.
    bool request(std::string_view kind, std::string_view requestText, int timeoutMs,
                 const std::function<void(std::string_view)> &onProgress,
                 std::string *finalReply, std::string *error = nullptr);

    // Close the socket. Any pending operation is cancelled by the server.
    void cancel();

    bool isConnected() const { return fd_ >= 0; }
    const std::string &socketPath() const { return socketPath_; }

private:
    bool sendAll(std::string_view data, int timeoutMs, std::string *error);
    bool readLine(int timeoutMs, std::string *line, std::string *error);
    bool waitFor(short events, int timeoutMs, std::string *error);

    std::string socketPath_;
    int fd_ = -1;
    int nextId_ = 1;
    std::string buffer_;
};

} // namespace vb::cli
