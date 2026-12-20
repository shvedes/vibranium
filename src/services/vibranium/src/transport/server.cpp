#include "transport/server.h"

#include "core/env.h"
#include "core/fs.h"
#include "core/hypr_ipc.h"
#include "core/json.h"
#include "core/memory.h"
#include "store/store.h"

#include <cerrno>
#include <poll.h>
#include <unistd.h>

namespace vb {

Server::Server(Store &store)
    : store_(store)
{
    // No idle exit by default: a daemon stays resident (clients hold
    // subscriptions and the Hyprland event stream against it). The env
    // override remains for tests that want a bounded lifetime.
    idleMs_ = env::getInt({"VB_VIBRANIUM_IDLE_EXIT_MS"}, 0);
}

Server::~Server()
{
    stop();
}

// Transient JSON trees (publication bodies, the font list) leave free
// chunks scattered through the heap, and every code path a request
// touched stays mapped; once a burst settles both are returned.
void Server::noteActivity()
{
    lastActivityMs_ = env::nowMs();
    if (trimTimer_ >= 0)
        loop_.cancel(trimTimer_);
    trimTimer_ = loop_.after(1000, [this] {
        trimTimer_ = -1;
        memory::trimResident();
    });
}

// Idle exit is a deadline re-checked when it fires: open socket
// clients or recent activity push it out again.
void Server::armIdle()
{
    if (idleMs_ <= 0)
        return;
    idleTimer_ = loop_.at(lastActivityMs_ + idleMs_ + 1, [this] {
        idleTimer_ = -1;
        if (socket_ != nullptr && socket_->clientCount() == 0 && env::nowMs() - lastActivityMs_ > idleMs_) {
            loop_.quit();
            return;
        }
        if (socket_ != nullptr && socket_->clientCount() > 0)
            noteActivity();
        armIdle();
    });
}

// Signals follow the reply: the socket reply is flushed in the current
// turn, the deferred emission runs after it.
void Server::emitLater(const Reply &reply)
{
    scheduleHyprReload(reply);
    if (dbus_ == nullptr || (!reply.committed && !reply.propertiesChanged))
        return;
    loop_.after(0, [this, reply] { dbus_->emitFor(reply); });
}

void Server::scheduleHyprReload(const Reply &reply)
{
    if (!reply.committed)
        return;
    bool hypr = false;
    for (const std::string &domain : reply.committedDomains)
        hypr = hypr || domain == "hypr";
    if (!hypr || hyprReloadTimer_ >= 0)
        return;
    const int64_t now = env::nowMs();
    constexpr int64_t kReloadIntervalMs = 80;
    if (now - lastHyprReloadMs_ >= kReloadIntervalMs) {
        hyprReloadTimer_ = loop_.after(0, [this] { doHyprReload(); });
    } else {
        hyprReloadTimer_ = loop_.at(lastHyprReloadMs_ + kReloadIntervalMs, [this] { doHyprReload(); });
    }
}

void Server::doHyprReload()
{
    hyprReloadTimer_ = -1;
    lastHyprReloadMs_ = env::nowMs();
    noteActivity();
    (void)store_.dispatchLocked("hypr", "reload", json::Value::object());
    scheduleHyprFetch();
}

std::string Server::handleLine(const std::string &line)
{
    json::Value frame;
    Reply reply;
    json::Value id = 0;
    if (!json::parse(line, &frame) || !frame.isObject()) {
        reply = invalidReply("malformed frame");
    } else {
        id = frame["id"];
        const json::Value &body = frame["body"];
        reply = store_.dispatchLocked(frame["group"].toString(), frame["verb"].toString(),
                                      body.isObject() ? body : json::Value::object());
    }
    emitLater(reply);
    return json::dump(replyToFrame(reply, id));
}

bool Server::start(int signalReadFd)
{
    const Paths &paths = store_.paths();
    noteActivity();
    loop_.watch(signalReadFd, POLLIN, [this, signalReadFd](short) {
        char buf[64];
        const ssize_t ignored = ::read(signalReadFd, buf, sizeof(buf));
        (void)ignored;
        loop_.quit();
    });

    socket_ = std::make_unique<SocketServer>(
        loop_, paths.socketFile, [this](const std::string &line) { return handleLine(line); },
        [this] { noteActivity(); });
    std::string error;
    if (!socket_->start(&error)) {
        env::log(error);
        return false;
    }

    // Shadow residents serve only the pub-shadow socket: claiming the
    // production bus name would steal real clients.
    if (store_.isShadow()) {
        env::log("shadow mode: private socket only, no D-Bus name");
    } else {
        dbus_ = std::make_unique<DbusService>(loop_, store_, [this] { noteActivity(); });
        dbus_->setCommittedCallback([this](const Reply &reply) { scheduleHyprReload(reply); });
        switch (dbus_->connect(&error)) {
        case DbusService::Connect::Registered:
            dbus_->emitCommitted(store_.revision(), {});
            break;
        case DbusService::Connect::NoBus:
            env::log("no session bus; serving the private socket only");
            dbus_.reset();
            break;
        case DbusService::Connect::Fatal:
            env::log(error);
            dbus_.reset();
            socket_->stop();
            return false;
        }
    }

    if (!store_.isShadow()) {
        connectHyprEvents();
        fs::makePath(fs::parentDir(paths.settingsFile));
        fs::makePath(paths.hyprDir);
        fs::makePath(paths.stateDir);
        watcher_ = std::make_unique<Watcher>(loop_, [this](const std::vector<Domain *> &domains) {
            noteActivity();
            const AdoptOutcome outcome = store_.adoptLocked(domains);
            if (dbus_ == nullptr)
                return;
            if (!outcome.committedDomains.empty())
                dbus_->emitCommitted(store_.revision(), outcome.committedDomains);
            else if (outcome.propertiesChanged)
                dbus_->emitPropertiesChanged();
        });
        if (!watcher_->start(store_.domains()))
            watcher_.reset();
    }
    armIdle();
    return true;
}

void Server::closeHyprEvents()
{
    if (hyprFetchTimer_ >= 0) {
        loop_.cancel(hyprFetchTimer_);
        hyprFetchTimer_ = -1;
    }
    if (hyprReconnectTimer_ >= 0) {
        loop_.cancel(hyprReconnectTimer_);
        hyprReconnectTimer_ = -1;
    }
    if (hyprEventWatch_ >= 0) {
        loop_.unwatch(hyprEventWatch_);
        hyprEventWatch_ = -1;
    }
    if (hyprEventFd_ >= 0) {
        ::close(hyprEventFd_);
        hyprEventFd_ = -1;
    }
    hyprEventBuffer_.clear();
}

void Server::scheduleHyprFetch()
{
    if (hyprFetchTimer_ >= 0)
        loop_.cancel(hyprFetchTimer_);
    hyprFetchTimer_ = loop_.after(250, [this] {
        hyprFetchTimer_ = -1;
        noteActivity();
        const Reply reply = store_.dispatchLocked("hypr", "observe", json::Value::object());
        emitLater(reply);
    });
}

void Server::connectHyprEvents()
{
    if (stopped_ || hyprEventFd_ >= 0)
        return;
    hyprEventFd_ = hypr_ipc::connectEvents();
    if (hyprEventFd_ < 0) {
        if (hyprReconnectTimer_ < 0) {
            hyprReconnectTimer_ = loop_.after(2000, [this] {
                hyprReconnectTimer_ = -1;
                connectHyprEvents();
            });
        }
        return;
    }
    hyprEventWatch_ = loop_.watch(hyprEventFd_, POLLIN, [this](short revents) {
        bool dead = (revents & (POLLHUP | POLLERR)) != 0;
        if ((revents & POLLIN) != 0) {
            char buf[8192];
            for (;;) {
                const ssize_t n = ::read(hyprEventFd_, buf, sizeof(buf));
                if (n > 0) {
                    hyprEventBuffer_.append(buf, static_cast<std::size_t>(n));
                    continue;
                }
                if (n == 0)
                    dead = true;
                else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
                    dead = true;
                break;
            }
            std::size_t nl = 0;
            while ((nl = hyprEventBuffer_.find('\n')) != std::string::npos) {
                const std::string line = hyprEventBuffer_.substr(0, nl);
                hyprEventBuffer_.erase(0, nl + 1);
                const std::size_t sep = line.find(">>");
                const std::string event = sep == std::string::npos ? line : line.substr(0, sep);
                if (event == "configreloaded")
                    scheduleHyprFetch();
            }
        }
        if (dead) {
            closeHyprEvents();
            if (!stopped_) {
                hyprReconnectTimer_ = loop_.after(2000, [this] {
                    hyprReconnectTimer_ = -1;
                    connectHyprEvents();
                });
            }
        }
    });
    // A fresh connection (startup, or a restarted compositor) owes one
    // observation for the instance it attached to.
    scheduleHyprFetch();
}

void Server::stop()
{
    if (stopped_)
        return;
    stopped_ = true;
    if (hyprReloadTimer_ >= 0) {
        loop_.cancel(hyprReloadTimer_);
        hyprReloadTimer_ = -1;
    }
    closeHyprEvents();
    watcher_.reset();
    if (dbus_ != nullptr) {
        dbus_->disconnect();
        dbus_.reset();
    }
    if (socket_ != nullptr) {
        socket_->stop();
        socket_.reset();
    }
}

} // namespace vb
