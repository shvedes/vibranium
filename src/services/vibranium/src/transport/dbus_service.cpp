#include "transport/dbus_service.h"

#include "core/json.h"
#include "store/store.h"

#include <dbus/dbus.h>
#include <poll.h>

namespace vb {
namespace {

constexpr const char *kBusName = "org.vibranium.Daemon";
constexpr const char *kObjectPath = "/org/vibranium/Daemon1";
constexpr const char *kIface = "org.vibranium.Daemon1";
constexpr const char *kPropsIface = "org.freedesktop.DBus.Properties";

std::string errorName(const std::string &code)
{
    const char *suffix = code == "invalid" ? "Invalid"
        : code == "conflict"               ? "Conflict"
        : code == "fault"                  ? "Fault"
                                           : "Unavailable";
    return std::string(kIface) + ".Error." + suffix;
}

std::string stringArg(DBusMessageIter *it)
{
    if (dbus_message_iter_get_arg_type(it) != DBUS_TYPE_STRING)
        return std::string();
    const char *value = nullptr;
    dbus_message_iter_get_basic(it, &value);
    return value != nullptr ? value : "";
}

void appendVariant(DBusMessageIter *parent, uint64_t u64, const std::string *str)
{
    DBusMessageIter variant;
    dbus_message_iter_open_container(parent, DBUS_TYPE_VARIANT, str == nullptr ? "t" : "s", &variant);
    if (str == nullptr) {
        const dbus_uint64_t v = u64;
        dbus_message_iter_append_basic(&variant, DBUS_TYPE_UINT64, &v);
    } else {
        const char *cstr = str->c_str();
        dbus_message_iter_append_basic(&variant, DBUS_TYPE_STRING, &cstr);
    }
    dbus_message_iter_close_container(parent, &variant);
}

void appendEntry(DBusMessageIter *array, const char *key, uint64_t u64, const std::string *str)
{
    DBusMessageIter entry;
    dbus_message_iter_open_container(array, DBUS_TYPE_DICT_ENTRY, nullptr, &entry);
    dbus_message_iter_append_basic(&entry, DBUS_TYPE_STRING, &key);
    appendVariant(&entry, u64, str);
    dbus_message_iter_close_container(array, &entry);
}

} // namespace

DbusService::DbusService(Loop &loop, Store &store, std::function<void()> onActivity)
    : loop_(loop)
    , store_(store)
    , onActivity_(std::move(onActivity))
{
}

DbusService::~DbusService()
{
    disconnect();
}

unsigned int DbusService::onAddWatch(DBusWatch *watch, void *data)
{
    auto *self = static_cast<DbusService *>(data);
    const int fd = dbus_watch_get_unix_fd(watch);
    const int id = self->loop_.watch(fd, 0, [self, watch](short revents) {
        unsigned flags = 0;
        if ((revents & POLLIN) != 0)
            flags |= DBUS_WATCH_READABLE;
        if ((revents & POLLOUT) != 0)
            flags |= DBUS_WATCH_WRITABLE;
        if ((revents & POLLHUP) != 0)
            flags |= DBUS_WATCH_HANGUP;
        if ((revents & POLLERR) != 0)
            flags |= DBUS_WATCH_ERROR;
        dbus_watch_handle(watch, flags);
        self->dispatch();
    });
    self->watches_[watch] = id;
    self->syncWatch(watch);
    return TRUE;
}

void DbusService::onRemoveWatch(DBusWatch *watch, void *data)
{
    auto *self = static_cast<DbusService *>(data);
    const auto it = self->watches_.find(watch);
    if (it == self->watches_.end())
        return;
    self->loop_.unwatch(it->second);
    self->watches_.erase(it);
}

void DbusService::onToggleWatch(DBusWatch *watch, void *data)
{
    static_cast<DbusService *>(data)->syncWatch(watch);
}

void DbusService::syncWatch(DBusWatch *watch)
{
    const auto it = watches_.find(watch);
    if (it == watches_.end())
        return;
    short events = 0;
    if (dbus_watch_get_enabled(watch)) {
        const unsigned flags = dbus_watch_get_flags(watch);
        if ((flags & DBUS_WATCH_READABLE) != 0)
            events |= POLLIN;
        if ((flags & DBUS_WATCH_WRITABLE) != 0)
            events |= POLLOUT;
    }
    loop_.setEvents(it->second, events);
}

DbusService::Connect DbusService::connect(std::string *error)
{
    DBusError err;
    dbus_error_init(&err);
    // A private connection: libdbus's shared connection would keep
    // process-global state alive after disconnect().
    conn_ = dbus_bus_get_private(DBUS_BUS_SESSION, &err);
    if (conn_ == nullptr) {
        dbus_error_free(&err);
        return Connect::NoBus;
    }
    dbus_connection_set_exit_on_disconnect(conn_, FALSE);
    static const DBusObjectPathVTable vtable = {
        nullptr, [](DBusConnection *c, DBusMessage *m, void *d) { return static_cast<DBusHandlerResult>(onMessage(c, m, d)); },
        nullptr, nullptr, nullptr, nullptr};
    if (!dbus_connection_register_object_path(conn_, kObjectPath, &vtable, this)) {
        *error = std::string("could not register ") + kObjectPath;
        disconnect();
        return Connect::Fatal;
    }
    const int rc = dbus_bus_request_name(conn_, kBusName, DBUS_NAME_FLAG_DO_NOT_QUEUE, &err);
    if (rc != DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER) {
        *error = std::string("D-Bus name ") + kBusName + " already owned, exiting";
        dbus_error_free(&err);
        disconnect();
        return Connect::Fatal;
    }
    dbus_connection_set_watch_functions(conn_, &onAddWatch, &onRemoveWatch, &onToggleWatch, this, nullptr);
    refreshCache();
    // The activating caller's message may already sit in libdbus's
    // queue (read during the blocking RequestName round trip), where
    // no fd readiness will announce it.
    loop_.after(0, [this] { dispatch(); });
    return Connect::Registered;
}

void DbusService::disconnect()
{
    if (conn_ == nullptr)
        return;
    dbus_connection_set_watch_functions(conn_, nullptr, nullptr, nullptr, nullptr, nullptr);
    for (const auto &[watch, id] : watches_) {
        (void)watch;
        loop_.unwatch(id);
    }
    watches_.clear();
    dbus_connection_unregister_object_path(conn_, kObjectPath);
    DBusError err;
    dbus_error_init(&err);
    dbus_bus_release_name(conn_, kBusName, &err);
    dbus_error_free(&err);
    dbus_connection_flush(conn_);
    dbus_connection_close(conn_);
    dbus_connection_unref(conn_);
    conn_ = nullptr;
}

void DbusService::dispatch()
{
    if (conn_ == nullptr)
        return;
    while (dbus_connection_get_dispatch_status(conn_) == DBUS_DISPATCH_DATA_REMAINS)
        dbus_connection_dispatch(conn_);
}

void DbusService::send(DBusMessage *message)
{
    if (conn_ == nullptr || message == nullptr)
        return;
    dbus_connection_send(conn_, message, nullptr);
    dbus_message_unref(message);
    dbus_connection_flush(conn_);
}

void DbusService::replyError(DBusMessage *message, const std::string &name, const std::string &text)
{
    send(dbus_message_new_error(message, name.c_str(), text.c_str()));
}

void DbusService::refreshCache()
{
    revision_ = store_.revision();
    epoch_ = store_.epoch();
    props_.clear();
    for (Domain *domain : store_.domains()) {
        if (const char *prop = domain->dbusProperty())
            props_.emplace_back(prop, json::dump(domain->propertyBody()));
    }
    props_.emplace_back("Faults", json::dump(store_.faultsBody()));
}

std::string DbusService::introspection() const
{
    std::string xml = "<!DOCTYPE node PUBLIC \"-//freedesktop//DTD D-BUS Object Introspection 1.0//EN\" "
                      "\"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd\">\n<node>"
                      "<interface name=\"org.vibranium.Daemon1\">"
                      "<property name=\"Revision\" type=\"t\" access=\"read\"/>"
                      "<property name=\"Epoch\" type=\"s\" access=\"read\"/>";
    for (const auto &[name, body] : props_) {
        (void)body;
        xml += "<property name=\"" + name + "\" type=\"s\" access=\"read\"/>";
    }
    xml += "<method name=\"Transact\">"
           "<arg name=\"expectedRevision\" type=\"t\" direction=\"in\"/>"
           "<arg name=\"domain\" type=\"s\" direction=\"in\"/>"
           "<arg name=\"opsJson\" type=\"s\" direction=\"in\"/>"
           "<arg name=\"revision\" type=\"t\" direction=\"out\"/>"
           "<arg name=\"resultJson\" type=\"s\" direction=\"out\"/>"
           "</method>"
           "<method name=\"Snapshot\">"
           "<arg name=\"revision\" type=\"t\" direction=\"out\"/>"
           "<arg name=\"epoch\" type=\"s\" direction=\"out\"/>"
           "<arg name=\"bodies\" type=\"a{ss}\" direction=\"out\"/>"
           "</method>"
           "<signal name=\"Committed\">"
           "<arg name=\"revision\" type=\"t\"/>"
           "<arg name=\"domains\" type=\"as\"/>"
           "</signal>"
           "</interface>"
           "<interface name=\"org.freedesktop.DBus.Properties\">"
           "<method name=\"Get\"><arg name=\"interface\" type=\"s\" direction=\"in\"/>"
           "<arg name=\"name\" type=\"s\" direction=\"in\"/><arg name=\"value\" type=\"v\" direction=\"out\"/></method>"
           "<method name=\"GetAll\"><arg name=\"interface\" type=\"s\" direction=\"in\"/>"
           "<arg name=\"properties\" type=\"a{sv}\" direction=\"out\"/></method>"
           "<method name=\"Set\"><arg name=\"interface\" type=\"s\" direction=\"in\"/>"
           "<arg name=\"name\" type=\"s\" direction=\"in\"/><arg name=\"value\" type=\"v\" direction=\"in\"/></method>"
           "<signal name=\"PropertiesChanged\"><arg name=\"interface\" type=\"s\"/>"
           "<arg name=\"changed\" type=\"a{sv}\"/><arg name=\"invalidated\" type=\"as\"/></signal>"
           "</interface>"
           "<interface name=\"org.freedesktop.DBus.Introspectable\">"
           "<method name=\"Introspect\"><arg name=\"xml\" type=\"s\" direction=\"out\"/></method>"
           "</interface>"
           "<interface name=\"org.freedesktop.DBus.Peer\">"
           "<method name=\"Ping\"/><method name=\"GetMachineId\"><arg name=\"uuid\" type=\"s\" direction=\"out\"/></method>"
           "</interface>"
           "</node>\n";
    return xml;
}

void DbusService::emitPropertiesChanged()
{
    refreshCache();
    if (conn_ == nullptr)
        return;
    DBusMessage *msg = dbus_message_new_signal(kObjectPath, kPropsIface, "PropertiesChanged");
    if (msg == nullptr)
        return;
    DBusMessageIter it;
    dbus_message_iter_init_append(msg, &it);
    const char *iface = kIface;
    dbus_message_iter_append_basic(&it, DBUS_TYPE_STRING, &iface);
    DBusMessageIter array;
    dbus_message_iter_open_container(&it, DBUS_TYPE_ARRAY, "{sv}", &array);
    appendEntry(&array, "Revision", revision_, nullptr);
    appendEntry(&array, "Epoch", 0, &epoch_);
    for (const auto &[name, body] : props_)
        appendEntry(&array, name.c_str(), 0, &body);
    dbus_message_iter_close_container(&it, &array);
    DBusMessageIter invalidated;
    dbus_message_iter_open_container(&it, DBUS_TYPE_ARRAY, "s", &invalidated);
    dbus_message_iter_close_container(&it, &invalidated);
    send(msg);
}

void DbusService::emitCommitted(uint64_t revision, const std::vector<std::string> &domains)
{
    if (conn_ != nullptr) {
        DBusMessage *msg = dbus_message_new_signal(kObjectPath, kIface, "Committed");
        if (msg != nullptr) {
            DBusMessageIter it;
            dbus_message_iter_init_append(msg, &it);
            const dbus_uint64_t rev = revision;
            dbus_message_iter_append_basic(&it, DBUS_TYPE_UINT64, &rev);
            DBusMessageIter array;
            dbus_message_iter_open_container(&it, DBUS_TYPE_ARRAY, "s", &array);
            for (const std::string &domain : domains) {
                const char *cstr = domain.c_str();
                dbus_message_iter_append_basic(&array, DBUS_TYPE_STRING, &cstr);
            }
            dbus_message_iter_close_container(&it, &array);
            send(msg);
        }
    }
    emitPropertiesChanged();
}

void DbusService::emitFor(const Reply &reply)
{
    if (reply.committed)
        emitCommitted(reply.revision, reply.committedDomains);
    else if (reply.propertiesChanged)
        emitPropertiesChanged();
}

int DbusService::onMessage(DBusConnection *, DBusMessage *message, void *data)
{
    return static_cast<DbusService *>(data)->handle(message);
}

int DbusService::handle(DBusMessage *message)
{
    if (dbus_message_get_type(message) != DBUS_MESSAGE_TYPE_METHOD_CALL)
        return DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
    onActivity_();
    const char *ifacePtr = dbus_message_get_interface(message);
    const char *memberPtr = dbus_message_get_member(message);
    const std::string iface = ifacePtr != nullptr ? ifacePtr : "";
    const std::string member = memberPtr != nullptr ? memberPtr : "";

    if (iface == kPropsIface && member == "GetAll") {
        DBusMessage *reply = dbus_message_new_method_return(message);
        if (reply == nullptr)
            return DBUS_HANDLER_RESULT_NEED_MEMORY;
        DBusMessageIter it;
        dbus_message_iter_init_append(reply, &it);
        DBusMessageIter array;
        dbus_message_iter_open_container(&it, DBUS_TYPE_ARRAY, "{sv}", &array);
        appendEntry(&array, "Revision", revision_, nullptr);
        appendEntry(&array, "Epoch", 0, &epoch_);
        for (const auto &[name, body] : props_)
            appendEntry(&array, name.c_str(), 0, &body);
        dbus_message_iter_close_container(&it, &array);
        send(reply);
        return DBUS_HANDLER_RESULT_HANDLED;
    }
    if (iface == kPropsIface && member == "Get") {
        DBusMessageIter it;
        std::string prop;
        if (dbus_message_iter_init(message, &it) && dbus_message_iter_next(&it))
            prop = stringArg(&it);
        const std::string *value = nullptr;
        if (prop == "Epoch")
            value = &epoch_;
        for (const auto &[name, body] : props_) {
            if (name == prop)
                value = &body;
        }
        if (prop != "Revision" && value == nullptr) {
            replyError(message, "org.freedesktop.DBus.Error.UnknownProperty", "unknown property " + prop);
            return DBUS_HANDLER_RESULT_HANDLED;
        }
        DBusMessage *reply = dbus_message_new_method_return(message);
        if (reply == nullptr)
            return DBUS_HANDLER_RESULT_NEED_MEMORY;
        DBusMessageIter rit;
        dbus_message_iter_init_append(reply, &rit);
        appendVariant(&rit, revision_, prop == "Revision" ? nullptr : value);
        send(reply);
        return DBUS_HANDLER_RESULT_HANDLED;
    }
    if (iface == kPropsIface && member == "Set") {
        replyError(message, "org.freedesktop.DBus.Error.PropertyReadOnly", "read-only property");
        return DBUS_HANDLER_RESULT_HANDLED;
    }
    if (iface == "org.freedesktop.DBus.Introspectable" && member == "Introspect") {
        DBusMessage *reply = dbus_message_new_method_return(message);
        const std::string xml = introspection();
        const char *cstr = xml.c_str();
        dbus_message_append_args(reply, DBUS_TYPE_STRING, &cstr, DBUS_TYPE_INVALID);
        send(reply);
        return DBUS_HANDLER_RESULT_HANDLED;
    }
    if (iface == "org.freedesktop.DBus.Peer" && member == "Ping") {
        send(dbus_message_new_method_return(message));
        return DBUS_HANDLER_RESULT_HANDLED;
    }
    if (iface == kIface || iface.empty()) {
        if (member == "Snapshot") {
            handleSnapshot(message);
            return DBUS_HANDLER_RESULT_HANDLED;
        }
        if (member == "Transact") {
            handleTransact(message);
            return DBUS_HANDLER_RESULT_HANDLED;
        }
    }
    if (iface.empty() || iface == kIface || iface == kPropsIface) {
        replyError(message, DBUS_ERROR_UNKNOWN_METHOD, "unknown method " + member);
        return DBUS_HANDLER_RESULT_HANDLED;
    }
    return DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
}

void DbusService::handleSnapshot(DBusMessage *message)
{
    // A snapshot is a read: refresh the cached properties without
    // emitting Committed.
    for (Domain *domain : store_.domains())
        domain->refresh();
    refreshCache();
    DBusMessage *reply = dbus_message_new_method_return(message);
    if (reply == nullptr)
        return;
    DBusMessageIter it;
    dbus_message_iter_init_append(reply, &it);
    const dbus_uint64_t rev = revision_;
    dbus_message_iter_append_basic(&it, DBUS_TYPE_UINT64, &rev);
    const char *epoch = epoch_.c_str();
    dbus_message_iter_append_basic(&it, DBUS_TYPE_STRING, &epoch);
    DBusMessageIter array;
    dbus_message_iter_open_container(&it, DBUS_TYPE_ARRAY, "{ss}", &array);
    std::vector<std::pair<std::string, std::string>> bodies;
    for (Domain *domain : store_.domains())
        bodies.emplace_back(domain->name(), json::dump(domain->propertyBody()));
    bodies.emplace_back("faults", json::dump(store_.faultsBody()));
    for (const auto &[key, body] : bodies) {
        DBusMessageIter entry;
        dbus_message_iter_open_container(&array, DBUS_TYPE_DICT_ENTRY, nullptr, &entry);
        const char *k = key.c_str();
        const char *v = body.c_str();
        dbus_message_iter_append_basic(&entry, DBUS_TYPE_STRING, &k);
        dbus_message_iter_append_basic(&entry, DBUS_TYPE_STRING, &v);
        dbus_message_iter_close_container(&array, &entry);
    }
    dbus_message_iter_close_container(&it, &array);
    send(reply);
}

void DbusService::handleTransact(DBusMessage *message)
{
    DBusMessageIter it;
    dbus_uint64_t expected = 0;
    std::string domain;
    std::string opsJson;
    if (dbus_message_iter_init(message, &it)) {
        if (dbus_message_iter_get_arg_type(&it) == DBUS_TYPE_UINT64)
            dbus_message_iter_get_basic(&it, &expected);
        if (dbus_message_iter_next(&it))
            domain = stringArg(&it);
        if (dbus_message_iter_next(&it))
            opsJson = stringArg(&it);
    }
    json::Value ops;
    if (!json::parse(opsJson, &ops) || (!ops.isArray() && !ops.isObject())) {
        replyError(message, errorName("invalid"), "opsJson must be valid JSON");
        return;
    }
    const Reply reply = store_.transactLocked(domain, expected, ops);
    if (!reply.ok) {
        replyError(message, errorName(reply.code), reply.error);
        // An observation from a new compositor instance refreshes
        // properties even when it is stale.
        emitFor(reply);
        return;
    }
    DBusMessage *response = dbus_message_new_method_return(message);
    if (response != nullptr) {
        const dbus_uint64_t rev = reply.revision;
        const std::string resultJson = json::dumpPretty(reply.result);
        const char *cstr = resultJson.c_str();
        dbus_message_append_args(response, DBUS_TYPE_UINT64, &rev, DBUS_TYPE_STRING, &cstr, DBUS_TYPE_INVALID);
        send(response);
    }
    emitFor(reply);
    if (reply.committed && onCommitted_)
        onCommitted_(reply);
}

} // namespace vb
