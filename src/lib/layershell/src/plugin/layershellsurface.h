#pragma once

#include <vb/layershell/layershell.h>

#include <QtWaylandClient/private/qwaylandshellsurface_p.h>

#include <QSize>

struct wl_output;
struct zwlr_layer_shell_v1;
struct zwlr_layer_surface_v1;
struct zwlr_layer_surface_v1_listener;

namespace QtWaylandClient {

class QWaylandWindow;

// One zwlr_layer_surface_v1 for one QWaylandWindow. Created by
// VbLayerShellIntegration only for windows that requested a layer surface
// through the vbLayerShell* properties. The wl_surface itself is owned by
// QWaylandWindow; this object owns the layer role object and destroys it in
// its destructor, which Qt runs before destroying the wl_surface.
class VbLayerShellSurface : public QWaylandShellSurface {
    Q_OBJECT
public:
    VbLayerShellSurface(QWaylandWindow *window, struct ::zwlr_layer_shell_v1 *shell,
                        ::wl_output *output, const vb::layershell::Config &config);
    ~VbLayerShellSurface() override;

    bool isExposed() const override { return _configured; }
    void applyConfigure() override;
    void propagateSizeHints() override;
    void setWindowSize(const QSize &size) override;
    std::any surfaceRole() const override;

    struct ::zwlr_layer_surface_v1 *layerSurface() const { return _layerSurface; }
    bool isClosed() const { return _closed; }

private:
    static void handleConfigure(void *data, struct ::zwlr_layer_surface_v1 *surface,
                                uint32_t serial, uint32_t width, uint32_t height);
    static void handleClosed(void *data, struct ::zwlr_layer_surface_v1 *surface);
    static const struct ::zwlr_layer_surface_v1_listener listener;

    void sendSize(const QSize &size);

    vb::layershell::Config _config;
    struct ::zwlr_layer_surface_v1 *_layerSurface = nullptr;
    uint32_t _pendingSerial = 0;
    uint32_t _appliedSerial = 0;
    QSize _pendingSize;
    bool _configured = false;
    bool _closed = false;
};

} // namespace QtWaylandClient
