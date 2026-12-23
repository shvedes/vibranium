#include "coordinatoradaptor.h"
#include "service.h"

#include <vb/daemonclient/daemonclient.h>
#include <vb/paths/paths.h>

#include <QCoreApplication>
#include <QDBusConnection>
#include <QFileInfo>
#include <QFileSystemWatcher>
#include <QJsonDocument>
#include <QJsonObject>
#include <QTimer>

#include <cstring>

namespace {

struct CoordinatorPaths {
    QString stateDir;
    QString runtimeDir;
};

CoordinatorPaths coordinatorPaths(int argc, char **argv)
{
    CoordinatorPaths paths;
    for (int i = 1, step = 1; i < argc; i += step) {
        step = 1;
        if (std::strcmp(argv[i], "--state-dir") == 0 && i + 1 < argc) {
            paths.stateDir = QString::fromUtf8(argv[i + 1]);
            step = 2;
        } else if (std::strcmp(argv[i], "--runtime-dir") == 0 && i + 1 < argc) {
            paths.runtimeDir = QString::fromUtf8(argv[i + 1]);
            step = 2;
        }
    }
    return paths;
}

void configurePublicationDir(vb::daemonclient::DaemonClient &client, const CoordinatorPaths &paths)
{
    if (!paths.runtimeDir.isEmpty())
        client.setPublicationDir(paths.runtimeDir + QStringLiteral("/pub"));
}

bool readLoopbackWanted(vb::daemonclient::DaemonClient &client, bool *ok = nullptr)
{
    if (ok != nullptr)
        *ok = false;
    if (!client.loadPublicationFiles())
        return false;
    const QJsonDocument doc = QJsonDocument::fromJson(client.settings().toUtf8());
    if (!doc.isObject())
        return false;
    const QJsonObject values = doc.object().value(QStringLiteral("values")).toObject();
    if (ok != nullptr)
        *ok = true;
    return values.value(QStringLiteral("shell.audio.loopback")).toBool(false);
}

QString coordinatorStateFile(const CoordinatorPaths &paths)
{
    QString configDir = paths.stateDir;
    if (configDir.isEmpty()) {
        const QString configHome = QString::fromStdString(vb::paths::configHome());
        if (configHome.isEmpty())
            return {};
        configDir = configHome + QStringLiteral("/vibranium/equalizer");
    }
    return configDir + QStringLiteral("/.state.json");
}

} // namespace

int main(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("vb-audio-coordinator"));
    app.setApplicationVersion(QStringLiteral("1.0"));

    const CoordinatorPaths paths = coordinatorPaths(argc, argv);
    vb::audio::Service service(vb::audio::Service::Mode::Coordinator);
    if (!paths.stateDir.isEmpty() || !paths.runtimeDir.isEmpty())
        service.setStatePaths(paths.stateDir, paths.runtimeDir);
    vb::daemonclient::DaemonClient client;
    configurePublicationDir(client, paths);
    bool publicationOk = false;
    const bool initialLoopback = readLoopbackWanted(client, &publicationOk);
    // --needed only answers whether the coordinator has work, by exit code.
    if (app.arguments().contains(QStringLiteral("--needed")))
        return (service.eqWanted() || initialLoopback) ? 0 : 1;

    service.acquireWriterLock();

    QObject exported;
    vb::audio::CoordinatorAdaptor adaptor(&exported, &service);

    int clientCount = 0;
    // The process stays only while something needs it, and leaves five seconds
    // after the last reason is gone.
    const auto hasReason = [&] {
        return clientCount > 0 || service.loopbackWanted()
            || service.loopbackOperationInFlight() || service.eqWorkPending();
    };
    QTimer exitTimer;
    exitTimer.setSingleShot(true);
    exitTimer.setInterval(5000);
    QObject::connect(&exitTimer, &QTimer::timeout, &app, [&] {
        if (!hasReason())
            app.quit();
    });

    const auto checkExit = [&] {
        if (!hasReason()) {
            if (!exitTimer.isActive())
                exitTimer.start();
        } else {
            exitTimer.stop();
        }
    };
    adaptor.setAttachHandler([&] {
        ++clientCount;
        checkExit();
    });
    adaptor.setDetachHandler([&] {
        if (clientCount > 0)
            --clientCount;
        checkExit();
    });
    service.setEventSink([&](const vb::audio::AudioEvent &event) {
        adaptor.onServiceEvent(event);
        checkExit();
    });

    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return 1;
    const QString objectPath = QStringLiteral("/org/vibranium/Audio1");
    if (!bus.registerObject(objectPath, &exported, QDBusConnection::ExportAdaptors))
        return 1;
    if (!bus.registerService(QStringLiteral("org.vibranium.Audio"))) {
        bus.unregisterObject(objectPath);
        return 1;
    }

    service.setPublicationLoopback(publicationOk, initialLoopback);
    service.startGraph();

    const QString stateFile = coordinatorStateFile(paths);
    const QString publicationDir = client.publicationDir();
    const QString manifestFile = publicationDir.isEmpty()
        ? QString()
        : publicationDir + QStringLiteral("/manifest.json");
    QFileSystemWatcher watcher;
    // Files are often replaced by rename, which drops the file watch. Watching
    // the folder too catches that, and each event adds the file again.
    const auto watchPath = [&](const QString &path) {
        if (path.isEmpty())
            return;
        const QString dir = QFileInfo(path).absolutePath();
        if (QFileInfo(dir).isDir() && !watcher.directories().contains(dir))
            watcher.addPath(dir);
        if (QFileInfo(path).isFile() && !watcher.files().contains(path))
            watcher.addPath(path);
    };
    watchPath(stateFile);
    watchPath(manifestFile);

    const auto reloadState = [&] {
        service.reloadState();
        checkExit();
    };
    const auto applyPublication = [&] {
        bool ok = false;
        const bool wanted = readLoopbackWanted(client, &ok);
        if (ok)
            service.setPublicationLoopback(true, wanted);
        checkExit();
    };
    QTimer publicationReloadTimer;
    publicationReloadTimer.setSingleShot(true);
    publicationReloadTimer.setInterval(0);
    QObject::connect(&publicationReloadTimer, &QTimer::timeout, &app, applyPublication);
    const auto schedulePublicationReload = [&] {
        if (!publicationReloadTimer.isActive())
            publicationReloadTimer.start();
    };
    adaptor.setReconcileHandler(applyPublication);
    QObject::connect(&watcher, &QFileSystemWatcher::fileChanged, &app, [&](const QString &path) {
        watchPath(path);
        if (!stateFile.isEmpty() && path == stateFile)
            reloadState();
        else if (!manifestFile.isEmpty() && path == manifestFile)
            schedulePublicationReload();
    });
    QObject::connect(&watcher, &QFileSystemWatcher::directoryChanged, &app, [&](const QString &dir) {
        watchPath(stateFile);
        watchPath(manifestFile);
        if (!stateFile.isEmpty() && dir == QFileInfo(stateFile).absolutePath())
            reloadState();
        if (!manifestFile.isEmpty() && dir == QFileInfo(manifestFile).absolutePath())
            schedulePublicationReload();
    });

    checkExit();
    return app.exec();
}
