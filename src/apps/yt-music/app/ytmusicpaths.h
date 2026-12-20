#pragma once

#include <QString>
#include <QStringList>

namespace vb::ytapp {

struct AppPaths {
    QString home;
    QString configHome;
    QString stateDir;
    QString appStateDir;
    QString stateFile;
    QString markerFile;
    QString sessionFile;
    QString shellJsoncFile;
    QString runtimeDir;
    QString socketPath;
};

AppPaths resolveAppPaths();
QStringList qmlImportPaths();
QString qmlEntryPath();
QString backendDir(const char *envName, const QString &defaultPath);
QString busName();
QString objectPath();

} // namespace vb::ytapp
