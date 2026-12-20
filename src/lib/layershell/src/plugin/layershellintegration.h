#pragma once

#include <vb/layershell/layershell.h>

#include <QtWaylandClient/private/qwaylandshellintegration_p.h>

#include <memory>

struct zwlr_layer_shell_v1;

namespace QtWaylandClient {

class VbLayerShellSurface;

// Shell integration that puts windows requesting a layer surface (see
// vb/layershell/layershell.h) on zwlr_layer_surface_v1 and delegates every
// other window to the stock xdg-shell integration. The delegation goes
// through QWaylandShellIntegrationFactory::create("xdg-shell"), so plain
// windows in the same process keep full xdg toplevel behaviour (popups,
// activation, decorations) without this plugin reimplementing xdg-shell.
//
// initialize returns true even when zwlr_layer_shell_v1 is absent: the
// factory then keeps this integration selected, createShellSurface logs
// "degraded: no-layer-shell" for layer-requesting windows, and everything
// falls through to xdg-shell. Returning false would leave the process with
// no shell integration at all when the launcher sets only
// QT_WAYLAND_SHELL_INTEGRATION=vb-layer-shell.
class VbLayerShellIntegration : public QWaylandShellIntegrationTemplate<VbLayerShellIntegration> {
public:
    VbLayerShellIntegration();
    ~VbLayerShellIntegration() override;

    bool initialize(QWaylandDisplay *display) override;
    QWaylandShellSurface *createShellSurface(QWaylandWindow *window) override;
    void *nativeResourceForWindow(const QByteArray &resource, QWindow *window) override;

    // QWaylandShellIntegrationTemplate glue: the raw protocol object is
    // bound by init instead of a qtwaylandscanner-generated wrapper.
    static const struct wl_interface *interface();
    void init(struct wl_registry *registry, uint32_t id, int version);

    struct ::zwlr_layer_shell_v1 *layerShell() const { return _layerShell; }
    uint32_t boundVersion() const { return _boundVersion; }

private:
    QWaylandShellSurface *createFallbackShellSurface(QWaylandWindow *window);
    QWaylandShellSurface *createLayerShellSurface(QWaylandWindow *window,
                                                  const vb::layershell::Config &config);

    QWaylandDisplay *_display = nullptr;
    struct ::zwlr_layer_shell_v1 *_layerShell = nullptr;
    uint32_t _boundVersion = 0;
    std::unique_ptr<QWaylandShellIntegration> _xdgFallback;
    bool _xdgFallbackTried = false;
    bool _degradedLogged = false;
};

} // namespace QtWaylandClient
