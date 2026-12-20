#include "coordinatoradaptor.h"
#include "service.h"

#include <vb/daemonclient/daemonclient.h>
#include <vb/ipc/jsonchannel.h>
#include <vb/paths/paths.h>

#include <QCoreApplication>
#include <QDBusConnection>
#include <QFileInfo>
#include <QFileSystemWatcher>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSocketNotifier>
#include <QTimer>

#include <csignal>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <unistd.h>

namespace {

int signalPipe[2];

void handleSignal(int)
{
    const int saved = errno;
    const char byte = 1;
    const ssize_t ignored = ::write(signalPipe[1], &byte, 1);
    Q_UNUSED(ignored)
    errno = saved;
}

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

int vbCoordinatorNeededMain(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("vb-app-audio-settings"));
    app.setApplicationVersion(QStringLiteral("1.0"));

    const CoordinatorPaths paths = coordinatorPaths(argc, argv);
    vb::audio::Service service(vb::audio::Service::Mode::Coordinator);
    if (!paths.stateDir.isEmpty() || !paths.runtimeDir.isEmpty())
        service.setStatePaths(paths.stateDir, paths.runtimeDir);

    vb::daemonclient::DaemonClient client;
    configurePublicationDir(client, paths);
    const bool loopback = readLoopbackWanted(client);
    return (service.eqWanted() || loopback) ? 0 : 1;
}

int vbCoordinatorMain(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("vb-app-audio-settings"));
    app.setApplicationVersion(QStringLiteral("1.0"));

    const CoordinatorPaths paths = coordinatorPaths(argc, argv);
    vb::audio::Service service(vb::audio::Service::Mode::Coordinator);
    if (!paths.stateDir.isEmpty() || !paths.runtimeDir.isEmpty())
        service.setStatePaths(paths.stateDir, paths.runtimeDir);
    service.acquireWriterLock();

    vb::daemonclient::DaemonClient client;
    configurePublicationDir(client, paths);
    bool publicationOk = false;
    const bool initialLoopback = readLoopbackWanted(client, &publicationOk);

    QObject exported;
    vb::audio::CoordinatorAdaptor adaptor(&exported, &service);

    int clientCount = 0;
    const auto hasReason = [&] {
        return clientCount > 0 || service.eqWanted() || service.loopbackWanted()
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
    const int result = app.exec();
    bus.unregisterService(QStringLiteral("org.vibranium.Audio"));
    bus.unregisterObject(objectPath);
    return result;
}

// vb-app-audio-settings: the Audio Settings backend (protocol 1).
//
// One Qt event thread owns stdin/stdout (the shared JSON-lines IPC library)
// and the equalizer lifecycle; the PipeWire thread loop runs on its own
// thread inside the graph client. Nothing on either thread blocks on the
// other: operations cross through pw_loop_invoke, results and events cross
// back through a wake pipe.
//
// This is a plain child process, not a daemon: the window/app that
// spawns it owns its lifetime, and it exits when stdin closes.
int vbBackendMain(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("vb-app-audio-settings"));
    app.setApplicationVersion(QStringLiteral("1.0"));

    // --state-dir/--runtime-dir seams for isolated tests; production uses
    // the XDG/VIBRANIUM_RUNTIME resolution in the service.
    QString stateDir;
    QString runtimeDir;
    bool prepareEqualizer = false;
    bool routeOnly = false;
    for (int i = 1, step = 1; i < argc; i += step) {
        step = 1;
        if (std::strcmp(argv[i], "--state-dir") == 0 && i + 1 < argc) {
            stateDir = QString::fromUtf8(argv[i + 1]);
            step = 2;
        } else if (std::strcmp(argv[i], "--runtime-dir") == 0 && i + 1 < argc) {
            runtimeDir = QString::fromUtf8(argv[i + 1]);
            step = 2;
        } else if (std::strcmp(argv[i], "--prepare-equalizer") == 0) {
            prepareEqualizer = true;
        } else if (std::strcmp(argv[i], "--route-only") == 0) {
            routeOnly = true;
        }
    }

    using Mode = vb::audio::Service::Mode;
    vb::audio::Service service(routeOnly ? Mode::RouteVisit : Mode::Mixer);
    if (!stateDir.isEmpty() || !runtimeDir.isEmpty())
        service.setStatePaths(stateDir, runtimeDir);
    if (prepareEqualizer)
        return service.prepareEqualizer();
    if (!routeOnly && !service.acquireWriterLock())
        service.setEqClientOnly(true);

    if (::pipe2(signalPipe, O_CLOEXEC | O_NONBLOCK) != 0)
        return 1;
    std::signal(SIGINT, handleSignal);
    std::signal(SIGTERM, handleSignal);
    std::signal(SIGPIPE, SIG_IGN);

    vb::ipc::JsonChannel channel;
    if (!channel.valid())
        return 1;

    service.setResponder([&](QJsonValue id, vb::ipc::Reply reply) {
        channel.send(reply.frame(id));
        if (service.shutdownRequested())
            channel.finish();
    });
    service.setDrained([&] { channel.finish(); });
    service.setEventSink([&](const vb::audio::AudioEvent &event) {
        // High-frequency node parameter events coalesce while the frontend
        // is behind; discrete topology events are always reliable. JSON is
        // written only here, at the external stdio boundary.
        const QJsonObject payload = vb::audio::serviceEventToJsonObject(event);
        if (event.kind == vb::audio::AudioEvent::Kind::Graph
            && event.graph.kind == vb::audio::GraphEventKind::NodeParams) {
            channel.sendEvent(payload, vb::ipc::JsonChannel::EventDelivery::Latest,
                              QStringLiteral("nodeParams:") + event.graph.ref);
        } else {
            channel.sendEvent(payload);
        }
    });
    service.startGraph();
    channel.received = [&](QJsonObject request, qsizetype) {
        const QJsonValue id = request.value(QStringLiteral("id"));
        const vb::ipc::Reply reply = service.handle(request);
        if (reply.isEmpty())
            return;
        channel.send(reply.frame(id));
        if (service.shutdownRequested())
            channel.finish();
    };
    channel.eof = [&] { service.requestEof(); };
    channel.drained = [&] { app.quit(); };
    channel.disconnected = [&] { app.quit(); };

    QSocketNotifier signalNotifier(signalPipe[0], QSocketNotifier::Read);
    QObject::connect(&signalNotifier, &QSocketNotifier::activated, &app, [&] {
        signalNotifier.setEnabled(false);
        channel.abort();
        app.quit();
    });

    channel.sendEvent({
        {QStringLiteral("event"), QStringLiteral("ready")},
        {QStringLiteral("protocol"), 1},
        {QStringLiteral("version"), QStringLiteral("1.0")},
        {QStringLiteral("pid"), double(::getpid())},
        {QStringLiteral("commands"),
         routeOnly ? QJsonArray{QStringLiteral("ping"), QStringLiteral("snapshot"),
                                QStringLiteral("routeStream"), QStringLiteral("shutdown")}
                   : QJsonArray{QStringLiteral("ping"), QStringLiteral("snapshot"), QStringLiteral("setVolume"),
                    QStringLiteral("setDefault"), QStringLiteral("routeStream"), QStringLiteral("setProfile"),
                    QStringLiteral("setRoute"), QStringLiteral("connectPorts"), QStringLiteral("disconnectLinks"),
                    QStringLiteral("disconnectOwned"), QStringLiteral("monitorStart"), QStringLiteral("monitorStop"),
                    QStringLiteral("eqGet"), QStringLiteral("eqUpdate"),
                    QStringLiteral("eqSetEnabled"), QStringLiteral("eqSetOutput"), QStringLiteral("eqRestart"),
                    QStringLiteral("eqPresetList"), QStringLiteral("eqPresetSave"), QStringLiteral("eqPresetLoad"),
                    QStringLiteral("eqPresetDelete"), QStringLiteral("eqPresetImport"), QStringLiteral("eqPresetExport"),
                    QStringLiteral("shutdown")}},
    });

    const int result = app.exec();
    std::signal(SIGINT, SIG_DFL);
    std::signal(SIGTERM, SIG_DFL);
    ::close(signalPipe[0]);
    ::close(signalPipe[1]);
    return result;
}
