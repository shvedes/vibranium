#include "wayland_client.h"

#include "wlr-screencopy-unstable-v1-client-protocol.h"
#include "xdg-shell-client-protocol.h"

#include <QByteArray>

#include <wayland-client.h>

#include <algorithm>
#include <cerrno>
#include <climits>
#include <cstring>
#include <poll.h>
#include <unistd.h>
#include <utility>

namespace vb {

namespace {

QString displayErrorText(wl_display *display, const QString &prefix)
{
    if (!display)
        return prefix + QStringLiteral(": no Wayland display");
    const int err = wl_display_get_error(display);
    if (err == EPIPE) {
        const wl_interface *iface = nullptr;
        uint32_t id = 0;
        const uint32_t code = wl_display_get_protocol_error(display, &iface, &id);
        return QStringLiteral("%1: protocol error %2 on %3@%4")
            .arg(prefix)
            .arg(code)
            .arg(iface && iface->name ? QString::fromLatin1(iface->name) : QStringLiteral("unknown"))
            .arg(id);
    }
    if (err != 0)
        return QStringLiteral("%1: %2").arg(prefix, QString::fromLocal8Bit(std::strerror(err)));
    return prefix + QStringLiteral(": Wayland connection closed");
}

} // namespace

struct WaylandClient::Impl {
    struct OutputRecord {
        OutputInfo info;
        wl_output_listener listener{};
        bool listenerAdded = false;
    };

    wl_display *display = nullptr;
    wl_registry *registry = nullptr;
    wl_registry_listener registryListener{};

    wl_compositor *compositor = nullptr;
    uint32_t compositorGlobal = 0;
    int compositorVersion = 0;

    wl_shm *shm = nullptr;
    uint32_t shmGlobal = 0;

    wl_seat *seat = nullptr;
    uint32_t seatGlobal = 0;
    int seatVersion = 0;
    uint32_t seatCaps = 0;

    wl_data_device_manager *dataDeviceManager = nullptr;
    uint32_t dataDeviceManagerGlobal = 0;
    int dataDeviceManagerVersion = 0;

    xdg_wm_base *xdgWmBase = nullptr;
    uint32_t xdgWmBaseGlobal = 0;
    int xdgWmBaseVersion = 0;

    zwlr_screencopy_manager_v1 *screencopy = nullptr;
    uint32_t screencopyGlobal = 0;
    int screencopyVersion = 0;

    std::vector<std::unique_ptr<OutputRecord>> outputs;

    static void outputGeometry(void *data, wl_output *, int32_t x, int32_t y, int32_t, int32_t,
                               int32_t, const char *make, const char *model, int32_t transform)
    {
        auto *rec = static_cast<OutputRecord *>(data);
        rec->info.x = x;
        rec->info.y = y;
        rec->info.make = QString::fromUtf8(make ? make : "");
        rec->info.model = QString::fromUtf8(model ? model : "");
        rec->info.transform = transform;
    }

    static void outputMode(void *data, wl_output *, uint32_t flags, int32_t width, int32_t height,
                           int32_t)
    {
        auto *rec = static_cast<OutputRecord *>(data);
        if (flags & WL_OUTPUT_MODE_CURRENT) {
            rec->info.modeWidth = width;
            rec->info.modeHeight = height;
        }
    }

    static void outputDone(void *, wl_output *) {}

    static void outputScale(void *data, wl_output *, int32_t factor)
    {
        auto *rec = static_cast<OutputRecord *>(data);
        if (factor > 0)
            rec->info.scale = factor;
    }

    static void outputName(void *data, wl_output *, const char *name)
    {
        static_cast<OutputRecord *>(data)->info.name = QString::fromUtf8(name ? name : "");
    }

    static void outputDescription(void *data, wl_output *, const char *description)
    {
        static_cast<OutputRecord *>(data)->info.description = QString::fromUtf8(description ? description : "");
    }

    static void seatCapabilities(void *data, wl_seat *, uint32_t capabilities)
    {
        static_cast<Impl *>(data)->seatCaps = capabilities;
    }

    static void seatName(void *, wl_seat *, const char *) {}

    void handleGlobal(wl_registry *reg, uint32_t name, const char *iface, uint32_t version)
    {
        if (!iface)
            return;
        if (std::strcmp(iface, wl_compositor_interface.name) == 0 && !compositor) {
            compositorVersion = static_cast<int>(std::min<uint32_t>(version, 4));
            compositor = static_cast<wl_compositor *>(
                wl_registry_bind(reg, name, &wl_compositor_interface, static_cast<uint32_t>(compositorVersion)));
            compositorGlobal = name;
        } else if (std::strcmp(iface, wl_shm_interface.name) == 0 && !shm) {
            shm = static_cast<wl_shm *>(wl_registry_bind(reg, name, &wl_shm_interface, 1));
            shmGlobal = name;
        } else if (std::strcmp(iface, wl_seat_interface.name) == 0 && !seat) {
            seatVersion = static_cast<int>(std::min<uint32_t>(version, 5));
            if (seatVersion < 1)
                seatVersion = 1;
            seat = static_cast<wl_seat *>(
                wl_registry_bind(reg, name, &wl_seat_interface, static_cast<uint32_t>(seatVersion)));
            seatGlobal = name;
            static const wl_seat_listener listener = {seatCapabilities, seatName};
            wl_seat_add_listener(seat, &listener, this);
        } else if (std::strcmp(iface, wl_data_device_manager_interface.name) == 0 && !dataDeviceManager) {
            dataDeviceManagerVersion = static_cast<int>(std::min<uint32_t>(version, 3));
            if (dataDeviceManagerVersion < 1)
                dataDeviceManagerVersion = 1;
            dataDeviceManager = static_cast<wl_data_device_manager *>(wl_registry_bind(
                reg, name, &wl_data_device_manager_interface, static_cast<uint32_t>(dataDeviceManagerVersion)));
            dataDeviceManagerGlobal = name;
        } else if (std::strcmp(iface, xdg_wm_base_interface.name) == 0 && !xdgWmBase) {
            xdgWmBaseVersion = static_cast<int>(std::min<uint32_t>(version, 1));
            if (xdgWmBaseVersion < 1)
                xdgWmBaseVersion = 1;
            xdgWmBase = static_cast<xdg_wm_base *>(wl_registry_bind(
                reg, name, &xdg_wm_base_interface, static_cast<uint32_t>(xdgWmBaseVersion)));
            xdgWmBaseGlobal = name;
        } else if (std::strcmp(iface, zwlr_screencopy_manager_v1_interface.name) == 0 && !screencopy) {
            screencopyVersion = static_cast<int>(std::min<uint32_t>(version, 3));
            if (screencopyVersion < 1)
                screencopyVersion = 1;
            screencopy = static_cast<zwlr_screencopy_manager_v1 *>(wl_registry_bind(
                reg, name, &zwlr_screencopy_manager_v1_interface, static_cast<uint32_t>(screencopyVersion)));
            screencopyGlobal = name;
        } else if (std::strcmp(iface, wl_output_interface.name) == 0) {
            auto rec = std::make_unique<OutputRecord>();
            rec->info.globalName = name;
            rec->info.bindVersion = static_cast<int>(std::min<uint32_t>(version, 4));
            if (rec->info.bindVersion < 1)
                rec->info.bindVersion = 1;
            rec->info.proxy = static_cast<wl_output *>(wl_registry_bind(
                reg, name, &wl_output_interface, static_cast<uint32_t>(rec->info.bindVersion)));
            rec->listener.geometry = outputGeometry;
            rec->listener.mode = outputMode;
            rec->listener.done = outputDone;
            rec->listener.scale = outputScale;
            rec->listener.name = outputName;
            rec->listener.description = outputDescription;
            wl_output_add_listener(rec->info.proxy, &rec->listener, rec.get());
            rec->listenerAdded = true;
            outputs.push_back(std::move(rec));
        }
    }

    void handleGlobalRemove(uint32_t name)
    {
        for (auto &rec : outputs) {
            if (rec->info.globalName == name)
                rec->info.removed = true;
        }
        if (name == compositorGlobal)
            compositor = nullptr;
        if (name == shmGlobal)
            shm = nullptr;
        if (name == dataDeviceManagerGlobal)
            dataDeviceManager = nullptr;
        if (name == xdgWmBaseGlobal)
            xdgWmBase = nullptr;
        if (name == screencopyGlobal)
            screencopy = nullptr;
        if (name == seatGlobal) {
            seat = nullptr;
            seatCaps = 0;
        }
    }

    static void registryGlobal(void *data, wl_registry *reg, uint32_t name, const char *iface,
                               uint32_t version)
    {
        static_cast<Impl *>(data)->handleGlobal(reg, name, iface, version);
    }

    static void registryGlobalRemove(void *data, wl_registry *, uint32_t name)
    {
        static_cast<Impl *>(data)->handleGlobalRemove(name);
    }
};

QString OutputInfo::displayName(int index) const
{
    if (!name.isEmpty())
        return name;
    return QStringLiteral("output-%1").arg(index);
}

WaylandClient::WaylandClient()
    : d_(std::make_unique<Impl>())
{
}

WaylandClient::~WaylandClient()
{
    disconnect();
}

bool WaylandClient::connect(QString *error)
{
    if (d_->display) {
        if (error)
            error->clear();
        return true;
    }
    d_->display = wl_display_connect(nullptr);
    if (!d_->display) {
        if (error) {
            const QString waylandDisplay = qEnvironmentVariable("WAYLAND_DISPLAY");
            const QString runtime = qEnvironmentVariable("XDG_RUNTIME_DIR");
            *error = QStringLiteral("cannot connect to Wayland display%1: %2")
                         .arg(waylandDisplay.isEmpty() ? QString() : QStringLiteral(" '%1'").arg(waylandDisplay),
                              QString::fromLocal8Bit(std::strerror(errno)));
            if (runtime.isEmpty())
                error->append(QStringLiteral(" (XDG_RUNTIME_DIR is unset)"));
        }
        return false;
    }
    return true;
}

bool WaylandClient::discover(QString *error)
{
    if (!d_->display) {
        if (error)
            *error = QStringLiteral("Wayland display is not connected");
        return false;
    }
    if (d_->registry) {
        if (error)
            error->clear();
        return true;
    }
    d_->registry = wl_display_get_registry(d_->display);
    if (!d_->registry) {
        if (error)
            *error = QStringLiteral("wl_display_get_registry failed");
        return false;
    }
    d_->registryListener.global = Impl::registryGlobal;
    d_->registryListener.global_remove = Impl::registryGlobalRemove;
    wl_registry_add_listener(d_->registry, &d_->registryListener, d_.get());
    if (wl_display_roundtrip(d_->display) < 0 || wl_display_roundtrip(d_->display) < 0) {
        if (error)
            *error = displayErrorText(d_->display, QStringLiteral("Wayland registry discovery failed"));
        return false;
    }
    return true;
}

void WaylandClient::disconnect()
{
    if (d_->display) {
        wl_display_disconnect(d_->display);
        d_->display = nullptr;
    }
    d_->registry = nullptr;
    d_->compositor = nullptr;
    d_->shm = nullptr;
    d_->seat = nullptr;
    d_->dataDeviceManager = nullptr;
    d_->xdgWmBase = nullptr;
    d_->screencopy = nullptr;
    d_->seatCaps = 0;
    d_->outputs.clear();
}

wl_display *WaylandClient::display() const { return d_->display; }
wl_compositor *WaylandClient::compositor() const { return d_->compositor; }
wl_shm *WaylandClient::shm() const { return d_->shm; }
wl_seat *WaylandClient::seat() const { return d_->seat; }
wl_data_device_manager *WaylandClient::dataDeviceManager() const { return d_->dataDeviceManager; }
xdg_wm_base *WaylandClient::xdgWmBase() const { return d_->xdgWmBase; }
zwlr_screencopy_manager_v1 *WaylandClient::screencopyManager() const { return d_->screencopy; }
uint32_t WaylandClient::seatCapabilities() const { return d_->seatCaps; }
int WaylandClient::seatVersion() const { return d_->seatVersion; }

std::vector<OutputInfo *> WaylandClient::outputs() const
{
    std::vector<OutputInfo *> list;
    for (const auto &rec : d_->outputs) {
        if (!rec->info.removed)
            list.push_back(&rec->info);
    }
    return list;
}

OutputInfo *WaylandClient::firstOutput() const
{
    for (const auto &rec : d_->outputs) {
        if (!rec->info.removed)
            return &rec->info;
    }
    return nullptr;
}

OutputInfo *WaylandClient::findOutput(const QString &query, QString *error) const
{
    if (query.isEmpty()) {
        OutputInfo *first = firstOutput();
        if (!first && error)
            *error = QStringLiteral("the compositor advertises no active wl_output");
        return first;
    }
    QStringList available;
    for (std::size_t i = 0; i < d_->outputs.size(); ++i) {
        OutputInfo &info = d_->outputs[i]->info;
        if (info.removed)
            continue;
        const QString fallback = info.displayName(static_cast<int>(i));
        available.push_back(fallback);
        if (info.name == query || fallback == query || info.description == query)
            return &info;
    }
    if (error) {
        *error = QStringLiteral("output '%1' was not found (available: %2)")
                     .arg(query, available.isEmpty() ? QStringLiteral("none") : available.join(QStringLiteral(", ")));
    }
    return nullptr;
}

PumpResult pumpWayland(wl_display *display, const std::function<bool()> &done, qint64 deadlineMs,
                       QString *error)
{
    if (!display) {
        if (error)
            *error = QStringLiteral("Wayland display is not connected");
        return PumpResult::Error;
    }
    for (;;) {
        if (done && done())
            return PumpResult::Completed;
        if (wl_display_dispatch_pending(display) < 0) {
            if (error)
                *error = displayErrorText(display, QStringLiteral("Wayland dispatch failed"));
            return PumpResult::Error;
        }
        if (done && done())
            return PumpResult::Completed;
        if (wl_display_flush(display) < 0 && errno != EAGAIN) {
            if (error)
                *error = displayErrorText(display, QStringLiteral("Wayland flush failed"));
            return PumpResult::Error;
        }
        const qint64 remaining = deadlineMs - monotonicMs();
        if (remaining <= 0)
            return PumpResult::Timeout;
        pollfd pfd{};
        pfd.fd = wl_display_get_fd(display);
        pfd.events = POLLIN;
        const int timeout = remaining > INT_MAX ? INT_MAX : static_cast<int>(remaining);
        const int ready = ::poll(&pfd, 1, timeout);
        if (ready < 0) {
            if (errno == EINTR)
                continue;
            if (error)
                *error = QStringLiteral("poll on Wayland display failed: %1")
                             .arg(QString::fromLocal8Bit(std::strerror(errno)));
            return PumpResult::Error;
        }
        if (ready == 0)
            return PumpResult::Timeout;
        if (pfd.revents & POLLIN) {
            if (wl_display_dispatch(display) < 0) {
                if (error)
                    *error = displayErrorText(display, QStringLiteral("Wayland dispatch failed"));
                return PumpResult::Error;
            }
            continue;
        }
        if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) {
            if (error)
                *error = displayErrorText(display, QStringLiteral("Wayland connection closed"));
            return PumpResult::Error;
        }
    }
}

} // namespace vb
