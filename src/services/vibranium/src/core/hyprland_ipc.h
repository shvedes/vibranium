#pragma once

// Hyprland request-socket client: one request per connection over
// $XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket.sock.
// Write the command, read until EOF with a 2 s deadline, then close.
// JSON requests carry the `j/` prefix (requestJson). A missing
// environment variable or socket returns Status::Unavailable.

#include <string>

namespace vb::hyprland_ipc {

enum class Status {
    Ok,
    Unavailable,
    Error,
};

struct Reply {
    Status status = Status::Error;
    std::string data;
    std::string error;

    bool ok() const { return status == Status::Ok; }
    bool unavailable() const { return status == Status::Unavailable; }
};

// Resolved socket path, or "" when XDG_RUNTIME_DIR or
// HYPRLAND_INSTANCE_SIGNATURE is missing (reason in `error`).
std::string socketPath(std::string *error = nullptr);

// One request/round trip; the command is sent as-is.
Reply request(const std::string &command, int timeoutMs = 2000);

// Same as request, with the `j/` JSON prefix.
Reply requestJson(const std::string &command, int timeoutMs = 2000);

} // namespace vb::hyprland_ipc
