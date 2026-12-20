#pragma once

// org.vibranium.Daemon on the session bus over raw libdbus.
//
// Object /org/vibranium/Daemon1, interface org.vibranium.Daemon1:
//   properties  Revision (t), Epoch (s), one string per domain that
//               declares dbusProperty() (Settings, Hypr, Theme,
//               Wallpaper), Faults (s)
//   Transact(t expectedRevision, s domain, s opsJson) -> (t, s)
//   Snapshot() -> (t revision, s epoch, a{ss} bodies)
//   signal Committed(t revision, as domains)
// plus org.freedesktop.DBus.Properties Get/GetAll/Set (read-only) and
// PropertiesChanged, Introspectable.Introspect and Peer.Ping. Errors
// map reply codes to org.vibranium.Daemon1.Error.{Invalid,Conflict,
// Fault,Unavailable}. The bus name is requested with DO_NOT_QUEUE so a
// second resident fails cleanly.

#include "store/reply.h"
#include "transport/loop.h"

#include <cstdint>
#include <functional>
#include <map>
#include <string>
#include <vector>

struct DBusConnection;
struct DBusMessage;
struct DBusWatch;

namespace vb {

class Store;

class DbusService {
public:
    DbusService(Loop &loop, Store &store, std::function<void()> onActivity);
    ~DbusService();

    enum class Connect { Registered, NoBus, Fatal };
    Connect connect(std::string *error);
    void disconnect();
    bool connected() const { return conn_ != nullptr; }

    // Re-read every property body from the store.
    void refreshCache();
    void emitCommitted(uint64_t revision, const std::vector<std::string> &domains);
    void emitPropertiesChanged();
    // Committed/PropertiesChanged for a dispatch outcome.
    void emitFor(const Reply &reply);
    // Optional post-commit hook (server-side reload scheduling);
    // invoked after emitFor for committed Transact replies.
    void setCommittedCallback(std::function<void(const Reply &)> callback)
    {
        onCommitted_ = std::move(callback);
    }

private:
    static unsigned int onAddWatch(DBusWatch *watch, void *data);
    static void onRemoveWatch(DBusWatch *watch, void *data);
    static void onToggleWatch(DBusWatch *watch, void *data);
    static int onMessage(DBusConnection *conn, DBusMessage *message, void *data);

    void syncWatch(DBusWatch *watch);
    void dispatch();
    int handle(DBusMessage *message);
    void send(DBusMessage *message);
    void replyError(DBusMessage *message, const std::string &name, const std::string &text);
    void handleTransact(DBusMessage *message);
    void handleSnapshot(DBusMessage *message);
    std::string introspection() const;

    Loop &loop_;
    Store &store_;
    std::function<void()> onActivity_;
    std::function<void(const Reply &)> onCommitted_;
    DBusConnection *conn_ = nullptr;
    std::map<DBusWatch *, int> watches_; // libdbus watch -> loop watch id
    // Property name -> cached compact JSON body.
    std::vector<std::pair<std::string, std::string>> props_;
    uint64_t revision_ = 0;
    std::string epoch_;
};

} // namespace vb
