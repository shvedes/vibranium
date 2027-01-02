#include "vb/host/vbpaths.h"

#include "vb/paths/paths.h"

namespace vb::host {
namespace {

QString qstring(const std::string &value)
{
    return QString::fromStdString(value);
}

} // namespace

VbPaths::VbPaths(QObject *parent)
    : QObject(parent)
    , _home(qstring(vb::paths::home()))
    , _configHome(qstring(vb::paths::configHome()))
    , _stateHome(qstring(vb::paths::stateHome()))
    , _cacheHome(qstring(vb::paths::cacheHome()))
    , _dataHome(qstring(vb::paths::dataHome()))
    , _runtimeBase(qstring(vb::paths::runtimeBase().value_or(std::string())))
    , _vibraniumState(qstring(vb::paths::vibraniumState()))
    , _vibraniumRuntime(qstring(vb::paths::vibraniumRuntime()))
    , _vibraniumCache(qstring(vb::paths::vibraniumCache()))
    , _generationRoot(qstring(vb::paths::generationRoot()))
    , _binRoot(qstring(vb::paths::binRoot()))
    , _libRoot(qstring(vb::paths::libRoot()))
    , _shareRoot(qstring(vb::paths::shareRoot()))
{
}

VbPaths *VbPaths::createSingleton()
{
    return new VbPaths();
}

QString VbPaths::appState(const QString &appId) const
{
    return qstring(vb::paths::appState(appId.toStdString()));
}

QString VbPaths::asset(const QString &relative) const
{
    return qstring(vb::paths::assetForGeneration(_generationRoot.toStdString(),
                                                 relative.toStdString()));
}

} // namespace vb::host
