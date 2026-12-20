#pragma once

// Hyprland IPC client: the daemon's own back-and-forth with the
// compositor over its instance sockets
// ($XDG_RUNTIME_DIR/hypr/<instance>/.socket.sock for requests,
// .socket2.sock for the event stream). One request per connection:
// send the command, read the reply until the server closes.
// Requests are plain ("reload") or JSON-prefixed ("j/getoption X",
// "j/version"); replies to `j/` requests are JSON.
//
// The instance signature comes from HYPRLAND_INSTANCE_SIGNATURE when
// its socket exists; otherwise the newest instance directory with a
// request socket wins (a resident daemon outlives compositor
// restarts, and its inherited signature may be stale).

#include "core/json.h"

#include <string>
#include <vector>

namespace vb::hypr_ipc {

// Instance directory holding both sockets, "" when none is found.
std::string instanceDir();
std::string requestSocketPath();
std::string eventSocketPath();

// One request round trip. False with `error` filled when no instance
// answered (connect/read failure, timeout, empty reply).
bool request(const std::string &command, std::string *reply, std::string *error, int timeoutMs = 2000);

// `j/getoption <ctl>` parsed: false with `error` when the compositor
// refused (reply is not a JSON object, e.g. "no such option").
bool getOption(const std::string &ctl, json::Value *reply, std::string *error);

// All ctls in order, one connection each. `instanceOut` receives the
// signature actually used. False only when no instance answered at
// all; individual failures come back as null entries.
bool getOptions(const std::vector<std::string> &ctls, std::vector<json::Value> *replies,
                std::string *instanceOut, std::string *error);

// `reload` request (full config reload, like `hyprctl reload`).
bool reload(std::string *error);

// Opens the event stream socket (non-blocking fd, ownership to the
// caller) or returns -1. Lines arrive as "<event>><payload>".
int connectEvents();

} // namespace vb::hypr_ipc
