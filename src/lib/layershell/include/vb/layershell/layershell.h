#pragma once

#include <QMargins>
#include <QObject>
#include <QSize>
#include <QString>

#include <optional>

class QWindow;

namespace vb::layershell {

// Contract between an application window and the vb-layer-shell
// QWaylandShellIntegration plugin. The plugin reads dynamic properties
// from the QWindow at platform
// window creation time (first show); apply below is the supported way to
// set them from C++. From QML, LayerShellQml::apply takes the same fields
// as a QVariantMap. Setting the properties directly also works; the names
// are the contract, this header is only a typed convenience:
//
// vbLayerShellNamespace QString required, non-empty
// vbLayerShellLayer int 0 background, 1 bottom, 2 top, 3 overlay
// vbLayerShellAnchors int bitmask: 1 top, 2 bottom, 4 left, 8 right
// vbLayerShellKeyboardInteractivity int 0 none, 1 exclusive, 2 on-demand
// vbLayerShellExclusiveZone int passed through verbatim (-1 = ignore)
// vbLayerShellMarginTop/Right/Bottom/Left int default 0
// vbLayerShellOutputName QString wl_output name; empty = pointer output
// vbLayerShellInputRegion int 0 full (default), 1 empty, 2 window mask
// vbLayerShellSize QSize desired size; empty = window size
//
// A window with no vbLayerShellNamespace is an ordinary toplevel. A window
// with one becomes a zwlr_layer_surface_v1 when the compositor advertises
// zwlr_layer_shell_v1; otherwise the plugin logs one "degraded: no-layer-shell"
// line per such window and delegates to the stock xdg-shell integration.
// Plain windows delegate to xdg-shell regardless, so loading this plugin in
// a process never changes non-layer windows.

enum class Layer {
    Background = 0,
    Bottom = 1,
    Top = 2,
    Overlay = 3,
};

enum class KeyboardInteractivity {
    None = 0,
    Exclusive = 1,
    OnDemand = 2,
};

enum class InputRegion {
    Full = 0,
    Empty = 1,
    WindowMask = 2,
};

struct Config {
    QString surfaceNamespace;
    Layer layer = Layer::Overlay;
    // Bitmask in zwlr_layer_surface_v1.anchor terms: 1 top, 2 bottom,
    // 4 left, 8 right. The clipboard overlay contract anchors all edges.
    int anchors = 1 | 2 | 4 | 8;
    KeyboardInteractivity keyboardInteractivity = KeyboardInteractivity::Exclusive;
    // Passed to set_exclusive_zone verbatim, including -1 (ignore zones).
    int exclusiveZone = -1;
    QMargins margins;
    // Empty means: the output containing the pointer at open time, else the
    // first output, else null (compositor decides).
    QString outputName;
    InputRegion inputRegion = InputRegion::Full;
    // Empty means: use the window content size, except that an axis anchored
    // to both opposite edges is sent as 0 so the compositor assigns it.
    QSize size;
};

// Sets the vbLayerShell* dynamic properties on window. Must be called
// before the window is first shown; the plugin reads them once, when Qt
// creates the platform window.
void apply(QWindow *window, const Config &config);

// Reads the contract back from a window. Nullopt when the window did not
// request a layer surface (no namespace property). Invalid enum values are
// clamped to the documented defaults and reported through the return of
// configFromWindowChecked; the plugin uses that path so a bad value can
// never reach the compositor as a protocol error.
struct ParsedConfig {
    Config config;
    QStringList problems;
};
std::optional<ParsedConfig> configFromWindow(const QWindow *window);

// The clipboard overlay contract: namespace
// vibranium:clipboard, OVERLAY, all anchors, exclusive keyboard, zone -1,
// full-surface input region.
Config clipboardOverlayConfig();

// QML face of the contract. Register once from the application main with
// registerQmlTypes, then call from QML before showing the window:
//
// import Vibranium.LayerShell 1.0
// LayerShell.apply(window, "vibranium:clipboard", 3, 15, 1, -1)
//
// The arguments are namespace, layer, anchors bitmask, keyboard
// interactivity and exclusive zone (the clipboard overlay contract). An
// empty namespace leaves the window plain. Margins, output selection and
// input-region mode use their defaults from QML; set them from C++ with
// apply above when needed.
class LayerShellQml : public QObject {
    Q_OBJECT
public:
    explicit LayerShellQml(QObject *parent = nullptr);
    ~LayerShellQml() override = default;

    static LayerShellQml *createSingleton();

    // QML passes QObject*: a QWindow* cannot be converted from a
    // QQuickWindow value reliably, so this casts back internally.
    Q_INVOKABLE void apply(QObject *object, const QString &surfaceNamespace, int layer,
                           int anchors, int keyboardInteractivity, int exclusiveZone);
};

// Registers the Vibranium.LayerShell 1.0 singleton type. Call before loading
// QML. Returns false when QML registration fails (the application may then
// fall back to the C++ apply).
bool registerQmlTypes();

} // namespace vb::layershell
