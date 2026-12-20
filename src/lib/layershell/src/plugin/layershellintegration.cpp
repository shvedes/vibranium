#include "layershellintegration.h"

#include "layershellsurface.h"
#include "wlr-layer-shell-unstable-v1-client-protocol.h"

#include <QtWaylandClient/private/qwaylanddisplay_p.h>
#include <QtWaylandClient/private/qwaylandscreen_p.h>
#include <QtWaylandClient/private/qwaylandshellintegrationfactory_p.h>
#include <QtWaylandClient/private/qwaylandwindow_p.h>

#include <QCursor>
#include <QGuiApplication>
#include <QLoggingCategory>
#include <QScreen>
#include <QWindow>

#include <wayland-client.h>

Q_LOGGING_CATEGORY(lcVbLayerShell, "vb.layershell")

namespace QtWaylandClient {
namespace {

// Highest zwlr_layer_shell_v1 version this plugin binds. Version 4 adds
// on-demand keyboard interactivity; version 5 (set_exclusive_edge) is not
// needed by the contract and stays unrequested.
constexpr int maxBoundVersion = 4;

wl_output *outputForName(QWaylandDisplay *display, const QString &name)
{
    for (QWaylandScreen *screen : display->screens()) {
        if (screen->name() == name)
            return screen->output();
    }
    return nullptr;
}

wl_output *pointerOutput(QWaylandDisplay *display)
{
    if (QScreen *screen = QGuiApplication::screenAt(QCursor::pos())) {
        if (auto *waylandScreen = static_cast<QWaylandScreen *>(screen->handle()))
            return waylandScreen->output();
    }
    const auto screens = display->screens();
    return screens.isEmpty() ? nullptr : screens.first()->output();
}

} // namespace

const wl_interface *VbLayerShellIntegration::interface()
{
    return &zwlr_layer_shell_v1_interface;
}

void VbLayerShellIntegration::init(wl_registry *registry, uint32_t id, int version)
{
    const int bound = qMin(version, maxBoundVersion);
    _boundVersion = static_cast<uint32_t>(bound);
    _layerShell = static_cast<zwlr_layer_shell_v1 *>(
        wl_registry_bind(registry, id, &zwlr_layer_shell_v1_interface, bound));
}

VbLayerShellIntegration::VbLayerShellIntegration()
    : QWaylandShellIntegrationTemplate(maxBoundVersion)
{
    connect(this, &QWaylandShellIntegrationTemplate::activeChanged, this, [this] {
        if (!isActive() && _layerShell) {
            // The global went away (output hotplug of the compositor side
            // is not expected mid-session, but the proxy must not leak or
            // be used after removal).
            if (_boundVersion >= 3)
                zwlr_layer_shell_v1_destroy(_layerShell);
            else
                wl_proxy_destroy(reinterpret_cast<wl_proxy *>(_layerShell));
            _layerShell = nullptr;
            _boundVersion = 0;
        }
    });
}

VbLayerShellIntegration::~VbLayerShellIntegration()
{
    if (_layerShell) {
        if (_boundVersion >= 3)
            zwlr_layer_shell_v1_destroy(_layerShell);
        else
            wl_proxy_destroy(reinterpret_cast<wl_proxy *>(_layerShell));
        _layerShell = nullptr;
    }
}

bool VbLayerShellIntegration::initialize(QWaylandDisplay *display)
{
    _display = display;
    // Bind zwlr_layer_shell_v1 when advertised. The template reports
    // isActive from that binding; this override deliberately returns
    // true either way (see the class comment).
    QWaylandShellIntegrationTemplate::initialize(display);
    if (_layerShell) {
        qCInfo(lcVbLayerShell) << "zwlr_layer_shell_v1 bound at version" << _boundVersion;
    } else {
        qCWarning(lcVbLayerShell)
            << "degraded: no-layer-shell (zwlr_layer_shell_v1 not advertised); "
               "layer windows will open as plain toplevels";
    }
    return true;
}

QWaylandShellSurface *VbLayerShellIntegration::createFallbackShellSurface(QWaylandWindow *window)
{
    if (!_xdgFallback && !_xdgFallbackTried) {
        _xdgFallbackTried = true;
        _xdgFallback.reset(QWaylandShellIntegrationFactory::create(QStringLiteral("xdg-shell"), _display));
        if (!_xdgFallback) {
            qCWarning(lcVbLayerShell)
                << "could not create the xdg-shell fallback integration; "
                   "plain windows get a role-less surface and will not map";
        }
    }
    if (_xdgFallback)
        return _xdgFallback->createShellSurface(window);
    return new QWaylandShellSurface(window);
}

QWaylandShellSurface *VbLayerShellIntegration::createLayerShellSurface(QWaylandWindow *window,
                                                                       const vb::layershell::Config &config)
{
    wl_output *output = nullptr;
    if (!config.outputName.isEmpty()) {
        output = outputForName(_display, config.outputName);
        if (!output) {
            qCWarning(lcVbLayerShell) << "output" << config.outputName
                                      << "not found; using the pointer output";
            output = pointerOutput(_display);
        }
    } else {
        output = pointerOutput(_display);
    }
    return new VbLayerShellSurface(window, _layerShell, output, config);
}

QWaylandShellSurface *VbLayerShellIntegration::createShellSurface(QWaylandWindow *window)
{
    QWindow *qwindow = window->window();
    const auto parsed = vb::layershell::configFromWindow(qwindow);

    // Popups and tooltips get the xdg treatment even on a layer-requesting
    // window: an xdg_popup parented to a layer surface needs the
    // zwlr_layer_surface_v1.get_popup handoff, which this proof does not
    // implement. Delegating keeps the popup on the xdg path with a warning
    // instead of silently dropping it (documented limitation).
    const Qt::WindowType type = static_cast<Qt::WindowType>(int(window->windowFlags() & Qt::WindowType_Mask));
    const bool isPopupLike = type == Qt::Popup || type == Qt::ToolTip;
    if (isPopupLike && parsed) {
        qCWarning(lcVbLayerShell) << "popup window" << qwindow
                                  << "requested a layer surface; delegating to xdg-shell "
                                     "(layer-anchored popups are not implemented)";
        return createFallbackShellSurface(window);
    }

    if (!parsed)
        return createFallbackShellSurface(window);

    for (const QString &problem : parsed->problems)
        qCWarning(lcVbLayerShell) << problem << "for window" << qwindow;

    if (!_layerShell) {
        if (!_degradedLogged) {
            _degradedLogged = true;
            qCWarning(lcVbLayerShell)
                << "degraded: no-layer-shell; window" << qwindow
                << "namespace" << parsed->config.surfaceNamespace
                << "opens as a plain toplevel";
        }
        return createFallbackShellSurface(window);
    }

    qCInfo(lcVbLayerShell) << "layer surface for window" << qwindow
                           << "namespace" << parsed->config.surfaceNamespace
                           << "layer" << static_cast<int>(parsed->config.layer)
                           << "anchors" << parsed->config.anchors
                           << "keyboard" << static_cast<int>(parsed->config.keyboardInteractivity)
                           << "exclusiveZone" << parsed->config.exclusiveZone;
    return createLayerShellSurface(window, parsed->config);
}

void *VbLayerShellIntegration::nativeResourceForWindow(const QByteArray &resource, QWindow *window)
{
    if (auto *waylandWindow = static_cast<QWaylandWindow *>(window->handle())) {
        if (auto *layerSurface = qobject_cast<VbLayerShellSurface *>(waylandWindow->shellSurface())) {
            const QByteArray lower = resource.toLower();
            if (lower == "zwlr_layer_surface_v1" || lower == "layer_surface")
                return layerSurface->layerSurface();
            return nullptr;
        }
    }
    if (_xdgFallback)
        return _xdgFallback->nativeResourceForWindow(resource, window);
    return nullptr;
}

} // namespace QtWaylandClient
