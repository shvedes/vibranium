#pragma once

// The resident daemon: one poll loop over the signal pipe, the private
// socket, the D-Bus connection and inotify, with deadline timers for
// debounced adoption. It stays resident until signalled (no idle
// exit by default). The caller holds the lifetime lock
// for the server's whole life; teardown runs D-Bus, then the socket,
// then the caller releases the lock.

#include "store/reply.h"
#include "transport/dbus_service.h"
#include "transport/loop.h"
#include "transport/socket_server.h"
#include "transport/watcher.h"

#include <memory>
#include <string>

namespace vb {

class Store;

class Server {
public:
    explicit Server(Store &store);
    ~Server();

    bool start(int signalReadFd);
    void stop();
    void run() { loop_.run(); }

private:
    std::string handleLine(const std::string &line);
    void noteActivity();
    void armIdle();
    void emitLater(const Reply &reply);
    // Hyprland event stream (.socket2.sock): a configreloaded event
    // schedules a debounced self-fetch observation; disconnects
    // (compositor restart) reconnect with backoff.
    void connectHyprEvents();
    void scheduleHyprFetch();
    void closeHyprEvents();
    // Post-commit compositor reload, throttled leading+trailing
    // (80 ms): a burst reloads at once, collapses inside the window,
    // and the last value always lands via the trailing edge.
    void scheduleHyprReload(const Reply &reply);
    void doHyprReload();

    Store &store_;
    Loop loop_;
    std::unique_ptr<SocketServer> socket_;
    std::unique_ptr<DbusService> dbus_;
    std::unique_ptr<Watcher> watcher_;
    int64_t idleMs_ = 0;
    int64_t lastActivityMs_ = 0;
    int idleTimer_ = -1;
    int trimTimer_ = -1;
    int hyprEventFd_ = -1;
    int hyprEventWatch_ = -1;
    int hyprFetchTimer_ = -1;
    int hyprReconnectTimer_ = -1;
    int hyprReloadTimer_ = -1;
    int64_t lastHyprReloadMs_ = 0;
    std::string hyprEventBuffer_;
    bool stopped_ = false;
};

} // namespace vb
