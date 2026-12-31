#include "ytmusicpaths.h"

#include <vb/host/vbhost.h>
#include <vb/paths/paths.h>

#include <QDir>
#include <QFileInfo>
#include <QLibraryInfo>

#include <unistd.h>

namespace vb::ytapp {

QString busName()
{
    static const QString name = QStringLiteral("org.vibranium.YtMusic");
    return name;
}

QString objectPath()
{
    static const QString path = QStringLiteral("/org/vibranium/YtMusic");
    return path;
}

AppPaths resolveAppPaths()
{
    AppPaths paths;
    paths.home = QString::fromStdString(vb::paths::home());
    paths.configHome = QString::fromStdString(vb::paths::configHome());
    paths.stateDir = QString::fromStdString(vb::paths::vibraniumState());
    paths.appStateDir = QString::fromStdString(vb::paths::appState("org.vibranium.YtMusic"));
    paths.stateFile = paths.appStateDir + QStringLiteral("/state.json");
    paths.markerFile = paths.appStateDir + QStringLiteral("/imported");
    paths.sessionFile = paths.appStateDir + QStringLiteral("/session.json");
    paths.shellJsoncFile = paths.stateDir + QStringLiteral("/shell.jsonc");
    QString runtime = QString::fromStdString(vb::paths::vibraniumRuntime());
    if (runtime.isEmpty())
        runtime = QDir::tempPath() + QStringLiteral("/vibranium-")
            + QString::number(static_cast<qulonglong>(::getuid()));
    paths.runtimeDir = runtime;
    paths.socketPath = paths.runtimeDir + QStringLiteral("/yt-music.sock");
    return paths;
}

QString backendDir(const char *envName, const QString &defaultPath)
{
    const QString env = qEnvironmentVariable(envName);
    return env.isEmpty() ? defaultPath : env;
}

QStringList qmlImportPaths()
{
    QStringList importPaths;
    const QString bundleDir = vb::host::bundleQmlDir();
    if (!bundleDir.isEmpty()) {
        importPaths.append(bundleDir);
    } else {
        const QString exe = QFileInfo(QStringLiteral("/proc/self/exe")).canonicalFilePath();
        const QString devDir = QFileInfo(exe).absolutePath()
            + QStringLiteral("/../../src/ui-kit");
        const QString clean = QDir::cleanPath(devDir);
        if (QFileInfo(clean).isDir())
            importPaths.append(clean);
    }
    const QString qtQmlDir = QLibraryInfo::path(QLibraryInfo::Qml2ImportsPath);
    if (!qtQmlDir.isEmpty() && !importPaths.contains(qtQmlDir))
        importPaths.append(qtQmlDir);
    return importPaths;
}

QString qmlEntryPath()
{
    const QStringList importPaths = qmlImportPaths();
    if (importPaths.isEmpty())
        return {};
    return importPaths.first() + QStringLiteral("/YtMusic/YtMusicApp.qml");
}

} // namespace vb::ytapp
