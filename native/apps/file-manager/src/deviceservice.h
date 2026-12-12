#pragma once

#include "cancel.h"
#include "reply.h"

#include <QJsonObject>
#include <QString>
#include <functional>
#include <memory>

// Device inventory and the privileged mounts that back "Browse as Root".
//
// This is the only part of the backend with process-lifetime state (a GIO
// volume monitor and, when root browsing starts, a MountPerClient admin
// mount). It is confined to the scheduler's Devices lane, except for `places`,
// which is stateless and runs on its own Inventory lane so a polkit prompt can
// never stall the sidebar poll.
class DeviceService {
public:
    using EventSink = std::function<void(const QJsonObject &)>;

    explicit DeviceService(EventSink events);
    ~DeviceService();

    DeviceService(const DeviceService &) = delete;
    DeviceService &operator=(const DeviceService &) = delete;

    // `trashHasEntries` lets the Files lane answer whether the Trash holds
    // anything without duplicating its XDG trash-path rules here. The sidebar
    // uses it to dim an empty Trash row and follows mutations, not disk scans.
    using TrashProbe = std::function<bool()>;
    Reply places(const CancelToken &cancel, const TrashProbe &trashHasEntries = {});
    Reply locations(const CancelToken &cancel, const TrashProbe &trashHasEntries = {});
    Reply networks(const CancelToken &cancel);
    // Runtime health of the optional daemons and libraries the window uses.
    Reply diagnostics(const CancelToken &cancel);
    Reply deviceInfo(const QJsonObject &request, const CancelToken &cancel);
    Reply mount(const QJsonObject &request, const CancelToken &cancel);
    Reply unlock(const QJsonObject &request, const CancelToken &cancel);
    Reply unmount(const QJsonObject &request, const CancelToken &cancel);

    Reply adminList(const QString &path, bool showHidden, const CancelToken &cancel);
    Reply adminStat(const QString &path, const CancelToken &cancel);
    // The same capability shape the local and remote answers carry, asked of
    // the admin mount: root can write unless the filesystem itself is
    // read-only, which `filesystem::readonly` reports truthfully.
    Reply adminCapabilities(const QString &path, const CancelToken &cancel);
    Reply adminUsage(const QString &path, const CancelToken &cancel);
    Reply adminSearch(const QString &path, const QString &query, bool showHidden, int limit,
                      const CancelToken &cancel);
    Reply adminOpen(const QString &path, const CancelToken &cancel);

    // Mutations on the admin mount. They keep the window's existing protocol:
    // replies name the created/renamed entry, or carry the same failed[] and
    // summary fields the unprivileged copy/delete handlers return.
    Reply adminMkdir(const QJsonObject &request, const CancelToken &cancel);
    Reply adminNewFile(const QJsonObject &request, const CancelToken &cancel);
    Reply adminRename(const QJsonObject &request, const CancelToken &cancel);
    Reply adminSetExecutable(const QJsonObject &request, const CancelToken &cancel);
    Reply adminRemove(const QJsonObject &request, const CancelToken &cancel);
    Reply adminCopy(const QJsonObject &request, const CancelToken &cancel);

    // True for the virtual /run/vibranium/admin tree.
    static bool isAdminPath(const QString &path);
    static bool usesAdminSession(const QString &command, const QJsonObject &request);

private:
    struct Impl;
    std::unique_ptr<Impl> _impl;
};
