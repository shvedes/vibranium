#pragma once

#include "common.h"

#include <QString>

#include <cstdint>
#include <functional>
#include <memory>
#include <vector>

struct wl_compositor;
struct wl_data_device_manager;
struct wl_display;
struct wl_output;
struct wl_seat;
struct wl_shm;
struct xdg_wm_base;
struct zwlr_screencopy_manager_v1;

namespace vb {

struct OutputInfo {
    wl_output *proxy = nullptr;
    uint32_t globalName = 0;
    int bindVersion = 0;

    QString name;
    QString description;
    QString make;
    QString model;
    int x = 0;
    int y = 0;
    int transform = 0;
    int scale = 1;
    int modeWidth = 0;
    int modeHeight = 0;
    bool removed = false;

    QString displayName(int index) const;
};

// One Wayland connection plus the small registry surface needed by direct
// capture.
class WaylandClient {
public:
    WaylandClient();
    ~WaylandClient();

    WaylandClient(const WaylandClient &) = delete;
    WaylandClient &operator=(const WaylandClient &) = delete;

    bool connect(QString *error);
    bool discover(QString *error);
    void disconnect();

    wl_display *display() const;
    wl_compositor *compositor() const;
    wl_shm *shm() const;
    wl_seat *seat() const;
    wl_data_device_manager *dataDeviceManager() const;
    xdg_wm_base *xdgWmBase() const;
    zwlr_screencopy_manager_v1 *screencopyManager() const;
    uint32_t seatCapabilities() const;
    int seatVersion() const;

    std::vector<OutputInfo *> outputs() const;
    OutputInfo *firstOutput() const;
    OutputInfo *findOutput(const QString &query, QString *error) const;

private:
    struct Impl;
    std::unique_ptr<Impl> d_;
};

enum class PumpResult {
    Completed,
    Timeout,
    Error,
};

// Dispatches Wayland events until done is true, the absolute monotonic
// deadline passes, or the connection fails. Single-threaded by design.
PumpResult pumpWayland(wl_display *display, const std::function<bool()> &done,
                       qint64 deadlineMs, QString *error);

} // namespace vb
