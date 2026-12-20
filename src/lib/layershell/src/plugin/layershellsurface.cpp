#include "layershellsurface.h"

#include "wlr-layer-shell-unstable-v1-client-protocol.h"

#include <QtWaylandClient/private/qwaylanddisplay_p.h>
#include <QtWaylandClient/private/qwaylandwindow_p.h>

#include <QLoggingCategory>
#include <qpa/qwindowsysteminterface.h>

#include <wayland-client.h>

Q_LOGGING_CATEGORY(lcVbLayerShellSurface, "vb.layershell.surface")

namespace QtWaylandClient {

const ::zwlr_layer_surface_v1_listener VbLayerShellSurface::listener = {
    &VbLayerShellSurface::handleConfigure,
    &VbLayerShellSurface::handleClosed,
};

void VbLayerShellSurface::handleConfigure(void *data, zwlr_layer_surface_v1 *surface,
                                          uint32_t serial, uint32_t width, uint32_t height)
{
    Q_UNUSED(surface);
    auto *self = static_cast<VbLayerShellSurface *>(data);
    if (!self || self->_closed)
        return;
    self->_pendingSerial = serial;
    self->_pendingSize = QSize(static_cast<int>(width), static_cast<int>(height));
    if (!self->_configured) {
        // The first configure is the exposure event: Qt must not attach a
        // buffer before it, and isExposed stays false until applyConfigure
        // runs. Applying it inline here mirrors QWaylandXdgSurface.
        self->applyConfigure();
    } else {
        self->applyConfigureWhenPossible();
    }
}

void VbLayerShellSurface::handleClosed(void *data, zwlr_layer_surface_v1 *surface)
{
    Q_UNUSED(surface);
    auto *self = static_cast<VbLayerShellSurface *>(data);
    if (!self || self->_closed)
        return;
    self->_closed = true;
    qCInfo(lcVbLayerShellSurface) << "layer surface closed by compositor, closing window";
    if (self->window() && self->window()->window())
        QWindowSystemInterface::handleCloseEvent<QWindowSystemInterface::AsynchronousDelivery>(
            self->window()->window());
}

VbLayerShellSurface::VbLayerShellSurface(QWaylandWindow *window, zwlr_layer_shell_v1 *shell,
                                         wl_output *output, const vb::layershell::Config &config)
    : QWaylandShellSurface(window)
    , _config(config)
{
    _layerSurface = zwlr_layer_shell_v1_get_layer_surface(
        shell, window->wlSurface(), output, static_cast<uint32_t>(config.layer),
        config.surfaceNamespace.toUtf8().constData());
    zwlr_layer_surface_v1_add_listener(_layerSurface, &listener, this);

    zwlr_layer_surface_v1_set_anchor(_layerSurface, static_cast<uint32_t>(config.anchors));
    zwlr_layer_surface_v1_set_exclusive_zone(_layerSurface, config.exclusiveZone);
    zwlr_layer_surface_v1_set_margin(_layerSurface, config.margins.top(), config.margins.right(),
                                     config.margins.bottom(), config.margins.left());

    uint32_t keyboard = static_cast<uint32_t>(config.keyboardInteractivity);
    // on-demand needs protocol version 4. The integration binds at most
    // version 4, so an older compositor arrives here with version < 4 and
    // exclusive is the closest legal request.
    const uint32_t boundVersion = wl_proxy_get_version(reinterpret_cast<wl_proxy *>(_layerSurface));
    if (keyboard == 2 && boundVersion < 4) {
        qCWarning(lcVbLayerShellSurface)
            << "keyboard interactivity on-demand needs zwlr_layer_shell_v1 version 4, bound"
            << boundVersion << "; requesting exclusive instead";
        keyboard = 1;
    }
    zwlr_layer_surface_v1_set_keyboard_interactivity(_layerSurface, keyboard);

    sendSize(_config.size.isValid() ? _config.size : window->windowContentGeometry().size());

    if (config.inputRegion == vb::layershell::InputRegion::Full) {
        // Null region inherits the whole surface. Qt's own updateInputRegion
        // leaves this alone while the window mask stays empty, because its
        // cached region already equals the empty default.
        wl_surface_set_input_region(window->wlSurface(), nullptr);
    } else if (config.inputRegion == vb::layershell::InputRegion::Empty) {
        // An empty region receives no pointer, touch or tablet events.
        if (auto *compositor = window->display()->compositor()) {
            wl_region *region = wl_compositor_create_region(compositor->object());
            wl_surface_set_input_region(window->wlSurface(), region);
            wl_region_destroy(region);
        }
    }
    // WindowMask needs nothing here: Qt applies the QWindow mask through
    // QWaylandWindow::setMask during initWindow, after this constructor.
}

VbLayerShellSurface::~VbLayerShellSurface()
{
    if (_layerSurface) {
        zwlr_layer_surface_v1_destroy(_layerSurface);
        _layerSurface = nullptr;
    }
}

void VbLayerShellSurface::sendSize(const QSize &size)
{
    if (!_layerSurface || _closed)
        return;
    // An axis anchored to both opposite edges takes its size from the
    // compositor: sending 0 there is the protocol way to ask for the full
    // anchored span. The other axis keeps the client size.
    uint32_t width = static_cast<uint32_t>(qMax(0, size.width()));
    uint32_t height = static_cast<uint32_t>(qMax(0, size.height()));
    if ((_config.anchors & 1) && (_config.anchors & 2))
        height = 0;
    if ((_config.anchors & 4) && (_config.anchors & 8))
        width = 0;
    zwlr_layer_surface_v1_set_size(_layerSurface, width, height);
}

void VbLayerShellSurface::applyConfigure()
{
    if (_pendingSerial == _appliedSerial || _closed)
        return;
    _appliedSerial = _pendingSerial;
    zwlr_layer_surface_v1_ack_configure(_layerSurface, _appliedSerial);
    _configured = true;

    QSize size = _pendingSize;
    if (size.width() <= 0 || size.height() <= 0) {
        // A zero dimension means the client decides; keep the current
        // window size for that axis.
        const QSize current = window()->windowContentGeometry().size();
        if (size.width() <= 0)
            size.setWidth(current.width());
        if (size.height() <= 0)
            size.setHeight(current.height());
    }
    if (!size.isEmpty())
        resizeFromApplyConfigure(size.grownBy(window()->windowContentMargins()));
    window()->updateExposure();
}

void VbLayerShellSurface::propagateSizeHints()
{
    sendSize(_config.size.isValid() ? _config.size : window()->windowContentGeometry().size());
}

void VbLayerShellSurface::setWindowSize(const QSize &size)
{
    Q_UNUSED(size);
    // Layer surfaces have no client-driven resize mapping like a toplevel
    // geometry; a size change is a new requested size plus a commit, which
    // Qt performs on the next frame. Re-sending the size here is enough.
    propagateSizeHints();
}

std::any VbLayerShellSurface::surfaceRole() const
{
    return _layerSurface;
}

} // namespace QtWaylandClient
