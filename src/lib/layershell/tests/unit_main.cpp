// layershell-unit: headless proof of the vb-layer-shell window
// contract. Pins
// clipboardOverlayConfig, the Config defaults, the configFromWindow
// clamping table, the C++ apply round-trip and the QML singleton
// apply on an offscreen QWindow.
//
// Output contract for tests/shell/wrappers/native-unit.py: FAIL lines per
// failed check and a final "<n> checks, <m> failed" summary. Exit status
// is nonzero when any check failed.
//
// Limits: apply only records dynamic properties on the QWindow. The
// plugin consuming them at platform-window creation (a real
// zwlr_layer_surface_v1) needs a compositor and stays with the nested
// proof harness (tests/run.sh); nothing here shows a window.

#include <vb/layershell/layershell.h>

#include <QGuiApplication>
#include <QQmlComponent>
#include <QQmlContext>
#include <QQmlEngine>
#include <QWindow>

#include <cstdio>
#include <optional>
#include <utility>

namespace {

using namespace vb::layershell;

// The dynamic-property names are the contract with the plugin
// (include/vb/layershell/layershell.h). Spelled out literally here so a
// rename in src/layershell.cpp fails this binary.
constexpr auto kNamespaceProp = "vbLayerShellNamespace";
constexpr auto kLayerProp = "vbLayerShellLayer";
constexpr auto kAnchorsProp = "vbLayerShellAnchors";
constexpr auto kKeyboardProp = "vbLayerShellKeyboardInteractivity";
constexpr auto kZoneProp = "vbLayerShellExclusiveZone";
constexpr auto kMarginTopProp = "vbLayerShellMarginTop";
constexpr auto kMarginRightProp = "vbLayerShellMarginRight";
constexpr auto kMarginBottomProp = "vbLayerShellMarginBottom";
constexpr auto kMarginLeftProp = "vbLayerShellMarginLeft";
constexpr auto kOutputProp = "vbLayerShellOutputName";
constexpr auto kInputRegionProp = "vbLayerShellInputRegion";
constexpr auto kSizeProp = "vbLayerShellSize";

int gChecks = 0;
int gFailed = 0;

void check(bool condition, const QString &label)
{
    gChecks++;
    if (!condition) {
        gFailed++;
        std::printf("FAIL %s\n", qPrintable(label));
    }
}

bool sameConfig(const Config &a, const Config &b)
{
    return a.surfaceNamespace == b.surfaceNamespace && a.layer == b.layer
        && a.anchors == b.anchors && a.keyboardInteractivity == b.keyboardInteractivity
        && a.exclusiveZone == b.exclusiveZone && a.margins == b.margins
        && a.outputName == b.outputName && a.inputRegion == b.inputRegion
        && a.size == b.size;
}

// A window carrying just a namespace: every other field absent, so the
// parser must fall back to the documented defaults without problems.
void initNamespace(QWindow &window, const QString &ns = QStringLiteral("test:ns"))
{
    window.setProperty(kNamespaceProp, ns);
}

// ---------------------------------------------------------------------------
// 1. The clipboard overlay contract, field by field.

void testClipboardOverlayConfig()
{
    const Config cfg = clipboardOverlayConfig();
    check(cfg.surfaceNamespace == QStringLiteral("vibranium:clipboard"),
          QStringLiteral("clipboard-overlay: namespace is vibranium:clipboard"));
    check(cfg.layer == Layer::Overlay && static_cast<int>(cfg.layer) == 3,
          QStringLiteral("clipboard-overlay: layer is OVERLAY (3)"));
    check(cfg.anchors == 15, QStringLiteral("clipboard-overlay: anchors are 15 (all edges)"));
    check(cfg.keyboardInteractivity == KeyboardInteractivity::Exclusive
              && static_cast<int>(cfg.keyboardInteractivity) == 1,
          QStringLiteral("clipboard-overlay: keyboard interactivity is exclusive (1)"));
    check(cfg.exclusiveZone == -1, QStringLiteral("clipboard-overlay: exclusive zone is -1"));
    check(cfg.margins == QMargins(0, 0, 0, 0) && cfg.margins.isNull(),
          QStringLiteral("clipboard-overlay: margins are all zero"));
    check(cfg.outputName.isEmpty(),
          QStringLiteral("clipboard-overlay: output name empty (pointer output)"));
    check(cfg.inputRegion == InputRegion::Full && static_cast<int>(cfg.inputRegion) == 0,
          QStringLiteral("clipboard-overlay: input region is full surface"));
    check(!cfg.size.isValid(), QStringLiteral("clipboard-overlay: size unset (window size)"));
}

// ---------------------------------------------------------------------------
// 2. Header defaults and enum numbers.

void testDefaultsAndEnums()
{
    const Config cfg;
    check(cfg.surfaceNamespace.isEmpty(), QStringLiteral("defaults: namespace empty"));
    check(cfg.layer == Layer::Overlay && static_cast<int>(cfg.layer) == 3,
          QStringLiteral("defaults: layer defaults to OVERLAY (3)"));
    check(cfg.anchors == 15, QStringLiteral("defaults: anchors default to 15"));
    check(cfg.keyboardInteractivity == KeyboardInteractivity::Exclusive
              && static_cast<int>(cfg.keyboardInteractivity) == 1,
          QStringLiteral("defaults: keyboard defaults to exclusive (1)"));
    check(cfg.exclusiveZone == -1, QStringLiteral("defaults: exclusive zone defaults to -1"));
    check(cfg.margins == QMargins(0, 0, 0, 0) && cfg.margins.isNull(),
          QStringLiteral("defaults: margins default to zero"));
    check(cfg.outputName.isEmpty(), QStringLiteral("defaults: output name empty"));
    check(cfg.inputRegion == InputRegion::Full && static_cast<int>(cfg.inputRegion) == 0,
          QStringLiteral("defaults: input region defaults to full"));
    check(!cfg.size.isValid(), QStringLiteral("defaults: size unset"));

    check(static_cast<int>(Layer::Background) == 0 && static_cast<int>(Layer::Bottom) == 1
              && static_cast<int>(Layer::Top) == 2 && static_cast<int>(Layer::Overlay) == 3,
          QStringLiteral("enums: Layer is 0 background, 1 bottom, 2 top, 3 overlay"));
    check(static_cast<int>(KeyboardInteractivity::None) == 0
              && static_cast<int>(KeyboardInteractivity::Exclusive) == 1
              && static_cast<int>(KeyboardInteractivity::OnDemand) == 2,
          QStringLiteral("enums: keyboard interactivity is 0 none, 1 exclusive, 2 on-demand"));
    check(static_cast<int>(InputRegion::Full) == 0 && static_cast<int>(InputRegion::Empty) == 1
              && static_cast<int>(InputRegion::WindowMask) == 2,
          QStringLiteral("enums: input region is 0 full, 1 empty, 2 window mask"));
}

// ---------------------------------------------------------------------------
// 3. configFromWindow: plain windows, defaults and the clamping table.
// Implemented semantics (src/layershell.cpp), not aspirations:
// out-of-range enum/anchor values reset to the documented default
// and append one problem string; nothing is clamped to the nearest
// bound and anchors are not masked. The exclusive zone has no range
// check at all. An empty namespace means "plain window" (nullopt),
// never a substituted default namespace.

void testConfigFromWindowPlainAndDefaults()
{
    check(!configFromWindow(nullptr).has_value(),
          QStringLiteral("parse: null window yields nullopt"));

    {
        QWindow window;
        check(!configFromWindow(&window).has_value(),
              QStringLiteral("parse: window without namespace property is plain"));
    }
    {
        QWindow window;
        initNamespace(window, QStringLiteral(""));
        check(!configFromWindow(&window).has_value(),
              QStringLiteral("parse: empty namespace stays plain (no default substituted)"));
    }
    {
        QWindow window;
        initNamespace(window);
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value(), QStringLiteral("parse: namespace-only window parses"));
        check(parsed.has_value() && parsed->problems.isEmpty(),
              QStringLiteral("parse: namespace-only window has no problems"));
        Config expected;
        expected.surfaceNamespace = QStringLiteral("test:ns");
        check(parsed.has_value() && sameConfig(parsed->config, expected),
              QStringLiteral("parse: namespace-only window takes every default"));
        check(parsed.has_value() && parsed->config.layer == Layer::Overlay
                  && parsed->config.anchors == 15
                  && parsed->config.keyboardInteractivity == KeyboardInteractivity::Exclusive
                  && parsed->config.exclusiveZone == -1
                  && parsed->config.margins.isNull() && parsed->config.outputName.isEmpty()
                  && parsed->config.inputRegion == InputRegion::Full
                  && !parsed->config.size.isValid(),
              QStringLiteral("parse: defaults are overlay/15/exclusive/-1/zero/empty/full/unset"));
    }
}

void testClampingTable()
{
    // Layer: valid passthrough, out-of-range and non-integer reset.
    for (int layer = 0; layer <= 3; layer++) {
        QWindow window;
        initNamespace(window);
        window.setProperty(kLayerProp, layer);
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && static_cast<int>(parsed->config.layer) == layer
                  && parsed->problems.isEmpty(),
              QStringLiteral("clamp layer=%1: valid value passes through").arg(layer));
    }
    for (int layer : {4, -1, 100}) {
        QWindow window;
        initNamespace(window);
        window.setProperty(kLayerProp, layer);
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->config.layer == Layer::Overlay,
              QStringLiteral("clamp layer=%1: out of range resets to overlay").arg(layer));
        check(parsed.has_value() && parsed->problems.size() == 1
                  && parsed->problems.first().contains(QLatin1String(kLayerProp)),
              QStringLiteral("clamp layer=%1: one problem naming the property").arg(layer));
    }
    {
        QWindow window;
        initNamespace(window);
        window.setProperty(kLayerProp, QStringLiteral("abc"));
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->config.layer == Layer::Overlay
                  && parsed->problems.size() == 1,
              QStringLiteral("clamp layer=non-integer: resets to overlay with one problem"));
    }
    {
        // QVariant coercion: a numeric string converts, no problem.
        QWindow window;
        initNamespace(window);
        window.setProperty(kLayerProp, QStringLiteral("2"));
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->config.layer == Layer::Top
                  && parsed->problems.isEmpty(),
              QStringLiteral("clamp layer=\"2\": numeric string converts (QVariant toInt)"));
    }

    // Anchors: bitmask by contract, range-checked by code. 0 is in
    // range; anything outside 0..15 resets to all anchors (15), it is
    // NOT masked down.
    for (int anchors : {0, 1, 5, 7, 15}) {
        QWindow window;
        initNamespace(window);
        window.setProperty(kAnchorsProp, anchors);
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->config.anchors == anchors
                  && parsed->problems.isEmpty(),
              QStringLiteral("clamp anchors=%1: valid value passes through").arg(anchors));
    }
    for (int anchors : {16, -1, 255}) {
        QWindow window;
        initNamespace(window);
        window.setProperty(kAnchorsProp, anchors);
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->config.anchors == 15 && parsed->problems.size() == 1,
              QStringLiteral("clamp anchors=%1: out of range resets to 15 (not masked)").arg(anchors));
    }
    {
        QWindow window;
        initNamespace(window);
        window.setProperty(kAnchorsProp, QStringLiteral("wide"));
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->config.anchors == 15 && parsed->problems.size() == 1,
              QStringLiteral("clamp anchors=non-integer: resets to 15 with one problem"));
    }

    // Keyboard interactivity: 0..2 passthrough, else exclusive.
    for (int kb = 0; kb <= 2; kb++) {
        QWindow window;
        initNamespace(window);
        window.setProperty(kKeyboardProp, kb);
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && static_cast<int>(parsed->config.keyboardInteractivity) == kb
                  && parsed->problems.isEmpty(),
              QStringLiteral("clamp keyboard=%1: valid value passes through").arg(kb));
    }
    for (int kb : {3, -1}) {
        QWindow window;
        initNamespace(window);
        window.setProperty(kKeyboardProp, kb);
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value()
                  && parsed->config.keyboardInteractivity == KeyboardInteractivity::Exclusive
                  && parsed->problems.size() == 1,
              QStringLiteral("clamp keyboard=%1: out of range resets to exclusive").arg(kb));
    }
    {
        QWindow window;
        initNamespace(window);
        window.setProperty(kKeyboardProp, QStringLiteral("loud"));
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value()
                  && parsed->config.keyboardInteractivity == KeyboardInteractivity::Exclusive
                  && parsed->problems.size() == 1,
              QStringLiteral("clamp keyboard=non-integer: resets to exclusive with one problem"));
    }

    // Exclusive zone: deliberately unclamped. -1, 0, positive and any
    // other negative pass through verbatim with no problem; only a
    // non-integer value falls back to -1 (with a problem).
    for (int zone : {-1, 0, 250, -42}) {
        QWindow window;
        initNamespace(window);
        window.setProperty(kZoneProp, zone);
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->config.exclusiveZone == zone
                  && parsed->problems.isEmpty(),
              QStringLiteral("clamp zone=%1: passes through verbatim, no problem").arg(zone));
    }
    {
        QWindow window;
        initNamespace(window);
        window.setProperty(kZoneProp, QStringLiteral("deep"));
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->config.exclusiveZone == -1
                  && parsed->problems.size() == 1,
              QStringLiteral("clamp zone=non-integer: falls back to -1 with one problem"));
    }

    // Input region: 0..2 passthrough, else full.
    for (int region = 0; region <= 2; region++) {
        QWindow window;
        initNamespace(window);
        window.setProperty(kInputRegionProp, region);
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && static_cast<int>(parsed->config.inputRegion) == region
                  && parsed->problems.isEmpty(),
              QStringLiteral("clamp input-region=%1: valid value passes through").arg(region));
    }
    for (int region : {3, -1}) {
        QWindow window;
        initNamespace(window);
        window.setProperty(kInputRegionProp, region);
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->config.inputRegion == InputRegion::Full
                  && parsed->problems.size() == 1,
              QStringLiteral("clamp input-region=%1: out of range resets to full").arg(region));
    }
    {
        QWindow window;
        initNamespace(window);
        window.setProperty(kInputRegionProp, QStringLiteral("all"));
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->config.inputRegion == InputRegion::Full
                  && parsed->problems.size() == 1,
              QStringLiteral("clamp input-region=non-integer: resets to full with one problem"));
    }

    // Problems accumulate: four bad fields, four problems, defaults.
    {
        QWindow window;
        initNamespace(window);
        window.setProperty(kLayerProp, 9);
        window.setProperty(kAnchorsProp, 99);
        window.setProperty(kKeyboardProp, 9);
        window.setProperty(kInputRegionProp, 9);
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->problems.size() == 4,
              QStringLiteral("clamp combined: one problem per bad field"));
        check(parsed.has_value() && parsed->config.surfaceNamespace == QStringLiteral("test:ns"),
              QStringLiteral("clamp combined: namespace survives the resets"));
    }
}

void testParsePassthroughFields()
{
    // Margins, output name and size pass through as set.
    {
        QWindow window;
        initNamespace(window);
        window.setProperty(kMarginTopProp, 1);
        window.setProperty(kMarginRightProp, 2);
        window.setProperty(kMarginBottomProp, 3);
        window.setProperty(kMarginLeftProp, 4);
        window.setProperty(kOutputProp, QStringLiteral("HDMI-A-1"));
        window.setProperty(kSizeProp, QSize(640, 480));
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value()
                  && parsed->config.margins.top() == 1 && parsed->config.margins.right() == 2
                  && parsed->config.margins.bottom() == 3 && parsed->config.margins.left() == 4,
              QStringLiteral("parse margins: each side passes through"));
        check(parsed.has_value() && parsed->config.outputName == QStringLiteral("HDMI-A-1"),
              QStringLiteral("parse output: name passes through"));
        check(parsed.has_value() && parsed->config.size == QSize(640, 480),
              QStringLiteral("parse size: valid size passes through"));
        check(parsed.has_value() && parsed->problems.isEmpty(),
              QStringLiteral("parse passthrough: no problems"));
    }
    {
        // Implemented quirk: a non-integer margin becomes 0 silently;
        // unlike the enum fields it appends no problem string.
        QWindow window;
        initNamespace(window);
        window.setProperty(kMarginTopProp, QStringLiteral("wide"));
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->config.margins.top() == 0,
              QStringLiteral("parse margin=non-integer: becomes 0"));
        check(parsed.has_value() && parsed->problems.isEmpty(),
              QStringLiteral("parse margin=non-integer: records no problem (implemented)"));
    }
    {
        QWindow window;
        initNamespace(window);
        window.setProperty(kSizeProp, 5);
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && !parsed->config.size.isValid(),
              QStringLiteral("parse size=non-size: stays unset"));
    }
}

// ---------------------------------------------------------------------------
// 4. C++ apply: properties recorded on the window, round-trip parse.

void testApplyRoundTrip()
{
    apply(nullptr, clipboardOverlayConfig());
    check(true, QStringLiteral("apply: null window tolerated without crash"));

    {
        QWindow window;
        apply(&window, clipboardOverlayConfig());
        check(window.property(kNamespaceProp).toString() == QStringLiteral("vibranium:clipboard"),
              QStringLiteral("apply clipboard: namespace property set"));
        check(window.property(kLayerProp).toInt() == 3,
              QStringLiteral("apply clipboard: layer property is 3"));
        check(window.property(kAnchorsProp).toInt() == 15,
              QStringLiteral("apply clipboard: anchors property is 15"));
        check(window.property(kKeyboardProp).toInt() == 1,
              QStringLiteral("apply clipboard: keyboard property is 1"));
        check(window.property(kZoneProp).toInt() == -1,
              QStringLiteral("apply clipboard: zone property is -1"));
        check(window.property(kMarginTopProp).toInt() == 0
                  && window.property(kMarginRightProp).toInt() == 0
                  && window.property(kMarginBottomProp).toInt() == 0
                  && window.property(kMarginLeftProp).toInt() == 0,
              QStringLiteral("apply clipboard: margin properties are 0"));
        check(window.property(kOutputProp).isValid()
                  && window.property(kOutputProp).toString().isEmpty(),
              QStringLiteral("apply clipboard: output property set even when empty"));
        check(window.property(kInputRegionProp).toInt() == 0,
              QStringLiteral("apply clipboard: input-region property is 0 (full)"));
        check(!window.property(kSizeProp).isValid(),
              QStringLiteral("apply clipboard: unset size leaves no size property"));

        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->problems.isEmpty(),
              QStringLiteral("round-trip clipboard: parses clean"));
        check(parsed.has_value() && sameConfig(parsed->config, clipboardOverlayConfig()),
              QStringLiteral("round-trip clipboard: every field survives"));
    }
    {
        Config custom;
        custom.surfaceNamespace = QStringLiteral("test:custom");
        custom.layer = Layer::Top;
        custom.anchors = 1 | 4;
        custom.keyboardInteractivity = KeyboardInteractivity::OnDemand;
        custom.exclusiveZone = 42;
        custom.margins.setTop(1);
        custom.margins.setRight(2);
        custom.margins.setBottom(3);
        custom.margins.setLeft(4);
        custom.outputName = QStringLiteral("DP-1");
        custom.inputRegion = InputRegion::WindowMask;
        custom.size = QSize(320, 200);

        QWindow window;
        apply(&window, custom);
        check(window.property(kSizeProp).toSize() == QSize(320, 200),
              QStringLiteral("apply custom: valid size property set"));
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->problems.isEmpty(),
              QStringLiteral("round-trip custom: parses clean"));
        check(parsed.has_value() && sameConfig(parsed->config, custom),
              QStringLiteral("round-trip custom: every field survives"));
    }
    {
        // Default Config carries an empty namespace: apply records it
        // and the window stays a plain toplevel on read-back.
        QWindow window;
        apply(&window, Config());
        check(!configFromWindow(&window).has_value(),
              QStringLiteral("apply empty namespace: window stays plain"));
    }
}

// ---------------------------------------------------------------------------
// 5. QML face. LayerShellQml::apply needs no platform window: it casts
// the QObject* to QWindow* and records the same dynamic properties
// apply sets, so the whole face is testable offscreen. What is NOT
// covered here is the plugin reading those properties when Qt creates
// the platform window on a real Wayland connection (tests/run.sh).

void testQmlFaceDirect()
{
    check(registerQmlTypes(), QStringLiteral("qml: registerQmlTypes succeeds"));
    check(registerQmlTypes(), QStringLiteral("qml: registerQmlTypes is idempotent"));

    LayerShellQml *singleton = LayerShellQml::createSingleton();
    check(singleton != nullptr, QStringLiteral("qml: createSingleton returns an instance"));
    delete singleton;

    LayerShellQml qml;
    {
        QWindow window;
        qml.apply(&window, QStringLiteral("vibranium:clipboard"), 3, 15, 1, -1);
        check(window.property(kNamespaceProp).toString() == QStringLiteral("vibranium:clipboard"),
              QStringLiteral("qml apply: namespace property set"));
        check(window.property(kLayerProp).toInt() == 3
                  && window.property(kAnchorsProp).toInt() == 15
                  && window.property(kKeyboardProp).toInt() == 1
                  && window.property(kZoneProp).toInt() == -1,
              QStringLiteral("qml apply: layer/anchors/keyboard/zone properties set"));
        check(window.property(kMarginTopProp).isValid()
                  && window.property(kMarginTopProp).toInt() == 0
                  && window.property(kInputRegionProp).toInt() == 0,
              QStringLiteral("qml apply: margins and input region take C++ defaults"));
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->problems.isEmpty()
                  && sameConfig(parsed->config, clipboardOverlayConfig()),
              QStringLiteral("qml apply: read-back equals the clipboard overlay config"));
    }
    {
        QWindow window;
        qml.apply(&window, QString(), 3, 15, 1, -1);
        check(!window.property(kNamespaceProp).isValid(),
              QStringLiteral("qml apply empty namespace: no properties recorded"));
        check(!configFromWindow(&window).has_value(),
              QStringLiteral("qml apply empty namespace: window stays plain"));
    }
    {
        QObject plain;
        qml.apply(&plain, QStringLiteral("vibranium:clipboard"), 3, 15, 1, -1);
        check(!plain.property(kNamespaceProp).isValid(),
              QStringLiteral("qml apply non-QWindow: object untouched, no crash"));
    }
    {
        qml.apply(nullptr, QStringLiteral("vibranium:clipboard"), 3, 15, 1, -1);
        check(true, QStringLiteral("qml apply null object: tolerated without crash"));
    }
    {
        // Implemented: the QML face stores raw ints; clamping happens
        // in configFromWindow, not at apply time. Zone stays verbatim.
        QWindow window;
        qml.apply(&window, QStringLiteral("test:ns"), 9, 99, 7, -42);
        check(window.property(kLayerProp).toInt() == 9
                  && window.property(kAnchorsProp).toInt() == 99
                  && window.property(kKeyboardProp).toInt() == 7,
              QStringLiteral("qml apply out-of-range: raw values stored unclamped"));
        const auto parsed = configFromWindow(&window);
        check(parsed.has_value() && parsed->config.layer == Layer::Overlay
                  && parsed->config.anchors == 15
                  && parsed->config.keyboardInteractivity == KeyboardInteractivity::Exclusive,
              QStringLiteral("qml apply out-of-range: parse resets to overlay/15/exclusive"));
        check(parsed.has_value() && parsed->config.exclusiveZone == -42
                  && parsed->problems.size() == 3,
              QStringLiteral("qml apply out-of-range: zone verbatim, three problems"));
    }
}

void testQmlFaceEngine()
{
    QWindow window;
    QQmlEngine engine;
    engine.rootContext()->setContextProperty(QStringLiteral("testWindow"), &window);
    QQmlComponent component(&engine);
    const QByteArray source =
        "import QtQml\n"
        "import Vibranium.LayerShell 1.0\n"
        "QtObject {\n"
        "    Component.onCompleted: LayerShell.apply(testWindow, \"vibranium:clipboard\", 3, 15, 1, -1)\n"
        "}\n";
    component.setData(source, QUrl(QStringLiteral("qrc:/layershell-unit/qml-apply.qml")));
    check(component.errors().isEmpty(),
          QStringLiteral("qml-engine: Vibranium.LayerShell 1.0 imports: %1")
              .arg(component.errorString()));
    QObject *created = component.create();
    check(created != nullptr,
          QStringLiteral("qml-engine: component creates its object: %1")
              .arg(component.errorString()));
    check(window.property(kNamespaceProp).toString() == QStringLiteral("vibranium:clipboard")
              && window.property(kLayerProp).toInt() == 3
              && window.property(kAnchorsProp).toInt() == 15
              && window.property(kKeyboardProp).toInt() == 1
              && window.property(kZoneProp).toInt() == -1,
          QStringLiteral("qml-engine: LayerShell.apply records the clipboard contract"));
    const auto parsed = configFromWindow(&window);
    check(parsed.has_value() && parsed->problems.isEmpty()
              && sameConfig(parsed->config, clipboardOverlayConfig()),
          QStringLiteral("qml-engine: read-back equals the clipboard overlay config"));
    delete created;
}

} // namespace

int main(int argc, char **argv)
{
    // Fully headless: default to the offscreen platform when the caller
    // did not pin one (the shell test runner pins offscreen itself).
    if (qEnvironmentVariableIsEmpty("QT_QPA_PLATFORM"))
        qputenv("QT_QPA_PLATFORM", "offscreen");
    QGuiApplication app(argc, argv);

    testClipboardOverlayConfig();
    testDefaultsAndEnums();
    testConfigFromWindowPlainAndDefaults();
    testClampingTable();
    testParsePassthroughFields();
    testApplyRoundTrip();
    testQmlFaceDirect();
    testQmlFaceEngine();

    std::printf("%d checks, %d failed\n", gChecks, gFailed);
    std::fflush(stdout);
    return gFailed == 0 ? 0 : 1;
}
