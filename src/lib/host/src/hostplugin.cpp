#include "vb/host/hostplugin.h"

#include "vb/host/vbhost.h"

namespace vb::host {

VbHostPlugin::VbHostPlugin(QObject *parent)
    : QQmlExtensionPlugin(parent)
{
}

void VbHostPlugin::registerTypes(const char *uri)
{
    registerModuleTypes(uri);
    // The shell plugin still hosts the picker's backend client
    // (NativeBackend.qml) until the in-process backends land. App
    // hosts use static registration without these types.
    registerProcessTypes(uri);
}

} // namespace vb::host
