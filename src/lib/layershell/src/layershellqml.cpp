#include <vb/layershell/layershell.h>

#include <QLoggingCategory>
#include <QQmlEngine>
#include <qqml.h>

#include <QWindow>

Q_LOGGING_CATEGORY(lcVbLayerShellQml, "vb.layershell.qml")

namespace vb::layershell {

LayerShellQml::LayerShellQml(QObject *parent)
    : QObject(parent)
{
}

LayerShellQml *LayerShellQml::createSingleton()
{
    return new LayerShellQml;
}

void LayerShellQml::apply(QObject *object, const QString &surfaceNamespace, int layer,
                          int anchors, int keyboardInteractivity, int exclusiveZone)
{
    auto *window = qobject_cast<QWindow *>(object);
    if (!window) {
        qCWarning(lcVbLayerShellQml) << "LayerShell.apply object is not a QWindow; ignored";
        return;
    }
    if (surfaceNamespace.isEmpty()) {
        qCWarning(lcVbLayerShellQml) << "LayerShell.apply without namespace; window stays a plain toplevel";
        return;
    }

    Config config;
    config.surfaceNamespace = surfaceNamespace;
    config.layer = static_cast<Layer>(layer);
    config.anchors = anchors;
    config.keyboardInteractivity = static_cast<KeyboardInteractivity>(keyboardInteractivity);
    config.exclusiveZone = exclusiveZone;
    vb::layershell::apply(window, config);
}

bool registerQmlTypes()
{
    static bool registered = false;
    if (registered)
        return true;
    // Type registration first so the QML engine has type traits for
    // LayerShellQml itself; the singleton name is the public face. The
    // class is stateless, so registering it as creatable under an internal
    // name is harmless.
    qmlRegisterType<LayerShellQml>("Vibranium.LayerShell", 1, 0, "LayerShellImpl");
    const int id = qmlRegisterSingletonType<LayerShellQml>(
        "Vibranium.LayerShell", 1, 0, "LayerShell",
        [](QQmlEngine *, QJSEngine *) -> QObject * { return LayerShellQml::createSingleton(); });
    registered = id >= 0;
    return registered;
}

} // namespace vb::layershell
