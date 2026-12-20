#include <vb/layershell/layershell.h>

#include <QVariant>
#include <QWindow>

namespace vb::layershell {
namespace {

constexpr auto namespaceProperty = "vbLayerShellNamespace";
constexpr auto layerProperty = "vbLayerShellLayer";
constexpr auto anchorsProperty = "vbLayerShellAnchors";
constexpr auto keyboardProperty = "vbLayerShellKeyboardInteractivity";
constexpr auto exclusiveZoneProperty = "vbLayerShellExclusiveZone";
constexpr auto marginTopProperty = "vbLayerShellMarginTop";
constexpr auto marginRightProperty = "vbLayerShellMarginRight";
constexpr auto marginBottomProperty = "vbLayerShellMarginBottom";
constexpr auto marginLeftProperty = "vbLayerShellMarginLeft";
constexpr auto outputNameProperty = "vbLayerShellOutputName";
constexpr auto inputRegionProperty = "vbLayerShellInputRegion";
constexpr auto sizeProperty = "vbLayerShellSize";

int intProperty(const QWindow *window, const char *name, int fallback, bool *ok)
{
    const QVariant value = window->property(name);
    if (!value.isValid()) {
        *ok = true;
        return fallback;
    }
    bool converted = false;
    const int result = value.toInt(&converted);
    *ok = converted;
    return converted ? result : fallback;
}

} // namespace

void apply(QWindow *window, const Config &config)
{
    if (!window)
        return;
    window->setProperty(namespaceProperty, config.surfaceNamespace);
    window->setProperty(layerProperty, static_cast<int>(config.layer));
    window->setProperty(anchorsProperty, config.anchors);
    window->setProperty(keyboardProperty, static_cast<int>(config.keyboardInteractivity));
    window->setProperty(exclusiveZoneProperty, config.exclusiveZone);
    window->setProperty(marginTopProperty, config.margins.top());
    window->setProperty(marginRightProperty, config.margins.right());
    window->setProperty(marginBottomProperty, config.margins.bottom());
    window->setProperty(marginLeftProperty, config.margins.left());
    window->setProperty(outputNameProperty, config.outputName);
    window->setProperty(inputRegionProperty, static_cast<int>(config.inputRegion));
    if (config.size.isValid())
        window->setProperty(sizeProperty, config.size);
}

std::optional<ParsedConfig> configFromWindow(const QWindow *window)
{
    if (!window)
        return std::nullopt;
    const QString surfaceNamespace = window->property(namespaceProperty).toString();
    if (surfaceNamespace.isEmpty())
        return std::nullopt;

    ParsedConfig parsed;
    Config &config = parsed.config;
    config.surfaceNamespace = surfaceNamespace;

    bool ok = true;
    int layer = intProperty(window, layerProperty, static_cast<int>(config.layer), &ok);
    if (!ok || layer < 0 || layer > 3) {
        parsed.problems.append(QStringLiteral("%1 out of range, using overlay").arg(QLatin1String(layerProperty)));
        layer = static_cast<int>(Layer::Overlay);
    }
    config.layer = static_cast<Layer>(layer);

    int anchors = intProperty(window, anchorsProperty, config.anchors, &ok);
    if (!ok || anchors < 0 || anchors > 15) {
        parsed.problems.append(QStringLiteral("%1 out of range, using all anchors").arg(QLatin1String(anchorsProperty)));
        anchors = 15;
    }
    config.anchors = anchors;

    int keyboard = intProperty(window, keyboardProperty,
                                 static_cast<int>(config.keyboardInteractivity), &ok);
    if (!ok || keyboard < 0 || keyboard > 2) {
        parsed.problems.append(QStringLiteral("%1 out of range, using exclusive").arg(QLatin1String(keyboardProperty)));
        keyboard = static_cast<int>(KeyboardInteractivity::Exclusive);
    }
    config.keyboardInteractivity = static_cast<KeyboardInteractivity>(keyboard);

    config.exclusiveZone = intProperty(window, exclusiveZoneProperty, config.exclusiveZone, &ok);
    if (!ok) {
        parsed.problems.append(QStringLiteral("%1 not an integer, using -1").arg(QLatin1String(exclusiveZoneProperty)));
        config.exclusiveZone = -1;
    }
    // No range clamp on the exclusive zone: -1 (ignore) and any positive
    // value are meaningful to the compositor and pass through verbatim.

    config.margins.setTop(intProperty(window, marginTopProperty, 0, &ok));
    config.margins.setRight(intProperty(window, marginRightProperty, 0, &ok));
    config.margins.setBottom(intProperty(window, marginBottomProperty, 0, &ok));
    config.margins.setLeft(intProperty(window, marginLeftProperty, 0, &ok));

    config.outputName = window->property(outputNameProperty).toString();

    int inputRegion = intProperty(window, inputRegionProperty,
                                    static_cast<int>(config.inputRegion), &ok);
    if (!ok || inputRegion < 0 || inputRegion > 2) {
        parsed.problems.append(QStringLiteral("%1 out of range, using full").arg(QLatin1String(inputRegionProperty)));
        inputRegion = static_cast<int>(InputRegion::Full);
    }
    config.inputRegion = static_cast<InputRegion>(inputRegion);

    const QVariant size = window->property(sizeProperty);
    if (size.isValid())
        config.size = size.toSize();

    return parsed;
}

Config clipboardOverlayConfig()
{
    Config config;
    config.surfaceNamespace = QStringLiteral("vibranium:clipboard");
    config.layer = Layer::Overlay;
    config.anchors = 1 | 2 | 4 | 8;
    config.keyboardInteractivity = KeyboardInteractivity::Exclusive;
    config.exclusiveZone = -1;
    config.inputRegion = InputRegion::Full;
    return config;
}

} // namespace vb::layershell
