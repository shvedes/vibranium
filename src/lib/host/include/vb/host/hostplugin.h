#pragma once

// QQmlExtensionPlugin for the Vibranium.Host QML module. The
// plugin.so (libvb-host-qml.so) sits beside qmldir in the module
// directory; registerTypes delegates to registerModuleTypes,
// the same code static-link hosts call directly.

#include <QQmlExtensionPlugin>

namespace vb::host {

class VbHostPlugin : public QQmlExtensionPlugin {
    Q_OBJECT
    Q_PLUGIN_METADATA(IID QQmlExtensionInterface_iid)

public:
    explicit VbHostPlugin(QObject *parent = nullptr);
    ~VbHostPlugin() override = default;

    void registerTypes(const char *uri) override;
};

} // namespace vb::host
