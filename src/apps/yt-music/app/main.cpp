#include "ytbridge.h"
#include "ytmusicbackendbridge.h"
#include "ytmusicowner.h"
#include "ytmusicpaths.h"

#include "vb/host/vbhost.h"
#include "vb/paths/paths.h"
#include "vb/session/launchintent.h"
#include "vb/session/sessionservice.h"

#include <QCoreApplication>
#include <QDir>
#include <QFileInfo>
#include <QGuiApplication>
#include <QJsonObject>
#include <QLibraryInfo>
#include <QMetaObject>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QTimer>
#include <QUrl>
#include <QVariant>

#include <cstdio>
#include <utility>

// vb-app-yt-music: the standalone YT Music app (org.vibranium.YtMusic).
// The owner process (default, --dbus-activate, probes) owns the session
// name, AppControl/Application, Service, MPRIS, tray, socket and
// checkpoints. --presentation is the transient QML window child; it
// connects to the owner socket, owns no Service, and exits on hide.
// --probe and --vb-precompile stay tool modes with no owner.

namespace {

using vb::ytapp::AppPaths;
using vb::ytapp::OwnerLaunch;
using vb::ytapp::YtBridge;
using vb::ytapp::YtMusicBackendBridge;
using vb::ytapp::YtMusicOwner;

QVariant invokeRoot(const QObject *root, const char *method, const QVariant &arg)
{
    QVariant result;
    if (root == nullptr)
        return result;
    QMetaObject::invokeMethod(const_cast<QObject *>(root), method,
                              Q_RETURN_ARG(QVariant, result), Q_ARG(QVariant, arg));
    return result;
}

void invokeRootVoidVariant(const QObject *root, const char *method, const QVariant &arg)
{
    if (root == nullptr)
        return;
    QMetaObject::invokeMethod(const_cast<QObject *>(root), method, Q_ARG(QVariant, arg));
}

bool invokeRootBool(const QObject *root, const char *method)
{
    if (root == nullptr)
        return false;
    QVariant result;
    QMetaObject::invokeMethod(const_cast<QObject *>(root), method,
                              Q_RETURN_ARG(QVariant, result));
    return result.toBool();
}

bool invokeRootPresent(const QObject *root)
{
    return invokeRootBool(root, "presentWindow");
}

void appendHostSpec(vb::host::AppSpec &spec)
{
    spec.desktopFileName = vb::ytapp::busName();
    spec.protocol = 1;
    const QStringList importPaths = vb::ytapp::qmlImportPaths();
    if (!importPaths.isEmpty())
        spec.importPaths = importPaths;
}

int runPresentation(int argc, char **argv)
{
    const AppPaths paths = vb::ytapp::resolveAppPaths();
    const QString qmlRoot = vb::ytapp::qmlEntryPath();
    if (qmlRoot.isEmpty() || !QFileInfo::exists(qmlRoot)) {
        std::fprintf(stderr, "vb-app-yt-music: QML entry not found (looked for %s)\n",
                     qPrintable(qmlRoot));
        return 2;
    }
    vb::host::AppSpec spec;
    appendHostSpec(spec);
    return vb::host::run(argc, argv, spec, [&](vb::host::QmlEngineHost &ui) {
        YtBridge bridge;
        bridge.setPaths(paths.stateDir, paths.stateFile, paths.markerFile,
                        paths.sessionFile, paths.shellJsoncFile);
        YtMusicBackendBridge backendBridge(paths.socketPath);
        QObject lifecycle;

        QQmlApplicationEngine *engine = ui.create();
        backendBridge.setEngine(engine);
        // The owner process keeps the session, so this window reports its
        // snapshots and state to it.
        bridge.setSessionSnapshotSink([&backendBridge](const QJsonObject &snapshot) {
            backendBridge.sendInternal({{QStringLiteral("cmd"),
                                         QStringLiteral("presentationSnapshot")},
                                        {QStringLiteral("snapshot"), snapshot}});
        });
        bridge.setPresentationStateSink([&backendBridge](const QJsonObject &state) {
            QJsonObject frame = state;
            frame.insert(QStringLiteral("cmd"), QStringLiteral("presentationState"));
            backendBridge.sendInternal(frame);
        });
        QQmlContext *ctx = engine->rootContext();
        ctx->setContextProperty(QStringLiteral("vbYt"), &bridge);
        ctx->setContextProperty(QStringLiteral("ytStatePath"), paths.stateFile);
        ctx->setContextProperty(QStringLiteral("ytSessionPath"), paths.sessionFile);
        ctx->setContextProperty(QStringLiteral("vbYtMusicBackend"), &backendBridge);
        QObject::connect(engine, &QQmlApplicationEngine::warnings, engine,
                         [](const QList<QQmlError> &warnings) {
                             for (const QQmlError &warning : warnings)
                                 std::fprintf(stderr, "QMLWARN %s\n",
                                              qPrintable(warning.toString()));
                         });
        QObject *rootObject = ui.load(QUrl::fromLocalFile(qmlRoot));
        if (rootObject == nullptr) {
            std::fprintf(stderr, "vb-app-yt-music: failed to load %s\n",
                         qPrintable(qmlRoot));
            QCoreApplication::exit(2);
            return 2;
        }
        vb::host::trace("root-loaded");
        bridge.setRootObject(rootObject);

        // Hiding the window ends this process. The last snapshot is sent first so
        // that the owner can restore it.
        const auto finishPresentation = [&](bool sendSnapshot) {
            if (sendSnapshot) {
                const QJsonObject snapshot = bridge.sessionSnapshot();
                if (!snapshot.isEmpty()) {
                    backendBridge.sendInternal(
                        {{QStringLiteral("cmd"), QStringLiteral("presentationSnapshot")},
                         {QStringLiteral("snapshot"), snapshot}});
                }
            }
            backendBridge.flushAndClose();
            QCoreApplication::quit();
        };

        QObject::connect(&bridge, &YtBridge::windowHidden, &lifecycle,
                         [&] { finishPresentation(true); }, Qt::QueuedConnection);
        QObject::connect(&backendBridge, &YtMusicBackendBridge::internalEvent,
                         &lifecycle, [&](const QJsonObject &event) {
            const QString name = event.value(QStringLiteral("event")).toString();
            if (name == QLatin1String("presentationStart")) {
                const QString token = event.value(QStringLiteral("token")).toString();
                if (!token.isEmpty())
                    qputenv("XDG_ACTIVATION_TOKEN", token.toUtf8());
                if (event.value(QStringLiteral("new")).toBool()) {
                    invokeRootPresent(rootObject);
                    return;
                }
                const QString uri = event.value(QStringLiteral("uri")).toString();
                if (!uri.isEmpty()) {
                    invokeRootVoidVariant(rootObject, "mpOpenUri", uri);
                    return;
                }
                const QString restore = event.value(QStringLiteral("restore")).toString();
                if (!restore.isEmpty())
                    invokeRoot(rootObject, "restoreSession", restore);
                invokeRootPresent(rootObject);
            } else if (name == QLatin1String("presentationOpen")) {
                const QString uri = event.value(QStringLiteral("uri")).toString();
                if (!uri.isEmpty())
                    invokeRootVoidVariant(rootObject, "mpOpenUri", uri);
                else
                    invokeRootPresent(rootObject);
            } else if (name == QLatin1String("presentationFocus")) {
                invokeRootPresent(rootObject);
            } else if (name == QLatin1String("presentationHide")) {
                invokeRootBool(rootObject, "hideWindow");
            } else if (name == QLatin1String("presentationShutdown")
                       || name == QLatin1String("presentationQuit")) {
                QCoreApplication::quit();
            }
        });
        QObject::connect(&backendBridge, &YtMusicBackendBridge::connectionClosed,
                         &lifecycle, [] { QCoreApplication::quit(); });
        if (!backendBridge.start()) {
            QTimer::singleShot(0, &lifecycle, [] { QCoreApplication::exit(2); });
        }
        vb::host::trace("ready(1)");
        return QGuiApplication::exec();
    });
}

} // namespace

int main(int argc, char **argv)
{
    vb::host::trace("entry");
    const QStringList args = [&] {
        QStringList out;
        for (int i = 1; i < argc; i++)
            out.append(QString::fromLocal8Bit(argv[i]));
        return out;
    }();

    bool presentation = false;
    QStringList files;
    bool toggleFlag = false;
    bool closeFlag = false;
    bool newFlag = false;
    bool importOnly = false;
    bool serverMode = false;
    bool toolMode = false;
    QString probeMode;
    QString probeOpenPath;
    QString driveFile;
    qsizetype next = 0;
    while (next < args.size()) {
        const QString arg = args.at(next++);
        if (arg == QLatin1String("--presentation"))
            presentation = true;
        else if (arg == QLatin1String("--dbus-activate"))
            serverMode = true;
        else if (arg == QLatin1String("--toggle"))
            toggleFlag = true;
        else if (arg == QLatin1String("--graceful-close"))
            closeFlag = true;
        else if (arg == QLatin1String("--new"))
            newFlag = true;
        else if (arg == QLatin1String("--import-only"))
            importOnly = true;
        else if (arg == QLatin1String("--probe-open") && next < args.size()) {
            probeMode = QStringLiteral("open");
            probeOpenPath = args.at(next++);
        } else if (arg == QLatin1String("--probe-drive") && next < args.size()) {
            probeMode = QStringLiteral("drive");
            driveFile = args.at(next++);
        } else if (arg == QLatin1String("--vb-precompile")
                   || arg == QLatin1String("--probe")) {
            toolMode = true;
            break;
        } else if (arg.startsWith(QLatin1Char('-'))) {
            continue;
        } else if (arg.startsWith(QStringLiteral("file:"))) {
            const QString local = QUrl(arg).toLocalFile();
            files.append(local.isEmpty() ? arg : local);
        } else {
            files.append(arg);
        }
    }

    // The owner process starts this binary again with --presentation to show
    // the window. All other launches go through the owner.
    if (presentation)
        return runPresentation(argc, argv);

    if (toolMode) {
        vb::host::AppSpec spec;
        appendHostSpec(spec);
        return vb::host::run(argc, argv, spec, [](vb::host::QmlEngineHost &) { return 0; });
    }

    using vb::session::ForwardResult;
    using vb::session::LaunchIntent;
    LaunchIntent intent;
    intent.platformData = vb::session::takePlatformDataFromEnvironment();
    if (toggleFlag) {
        intent.verb = LaunchIntent::Verb::Toggle;
    } else if (closeFlag) {
        intent.verb = LaunchIntent::Verb::GracefulClose;
    } else if (newFlag) {
        intent.verb = LaunchIntent::Verb::ActivateAction;
        intent.action = QStringLiteral("new");
    } else if (!files.isEmpty()) {
        intent.verb = LaunchIntent::Verb::Open;
        for (const QString &file : files)
            intent.uris.append(vb::session::uriForArgument(file));
    }

    const AppPaths paths = vb::ytapp::resolveAppPaths();
    if (importOnly) {
        YtBridge bridge;
        bridge.setPaths(paths.stateDir, paths.stateFile, paths.markerFile,
                        paths.sessionFile, paths.shellJsoncFile);
        if (!bridge.importShellState()) {
            std::fprintf(stderr, "vb-app-yt-music: state import failed\n");
            return 1;
        }
        std::printf("KV imported=true state=%s\n", qPrintable(paths.stateFile));
        return 0;
    }

    const bool probe = !probeMode.isEmpty();
    // A running instance takes the request and this process ends. Otherwise
    // this process becomes the instance.
    if (!serverMode && !probe) {
        const ForwardResult forwarded =
            vb::session::forwardIntent(vb::ytapp::busName(), vb::ytapp::objectPath(), intent);
        if (forwarded.status == ForwardResult::Status::Delivered) {
            if (closeFlag)
                std::printf("KV graceful_close=%s\n", qPrintable(forwarded.reply));
            return 0;
        }
        if (forwarded.status == ForwardResult::Status::Failed) {
            std::fprintf(stderr, "vb-app-yt-music: %s\n", qPrintable(forwarded.error));
            return 4;
        }
        if (closeFlag)
            return 0;
    }

    OwnerLaunch launch;
    launch.serverMode = serverMode;
    launch.probeMode = probeMode;
    launch.probeOpenPath = probeOpenPath;
    launch.driveFile = driveFile;
    launch.token = intent.platformData.value(QStringLiteral("activation-token")).toString();
    switch (intent.verb) {
    case LaunchIntent::Verb::Toggle: launch.verb = QStringLiteral("toggle"); break;
    case LaunchIntent::Verb::GracefulClose: launch.verb = QStringLiteral("close"); break;
    case LaunchIntent::Verb::Open:
        launch.verb = QStringLiteral("open");
        launch.uris = intent.uris;
        break;
    case LaunchIntent::Verb::ActivateAction:
        launch.verb = QStringLiteral("action");
        launch.action = intent.action;
        launch.parameters = intent.parameters;
        break;
    case LaunchIntent::Verb::Activate: launch.verb = QStringLiteral("activate"); break;
    }

    QCoreApplication app(argc, argv);
    QCoreApplication::setApplicationName(QStringLiteral("vb-app-yt-music"));
    const QString backendStateDir = vb::ytapp::backendDir(
        "VB_YT_MUSIC_STATE_DIR",
        QString::fromStdString(vb::paths::vibraniumState()) + QStringLiteral("/yt-music"));
    const QString backendCacheDir = vb::ytapp::backendDir(
        "VB_YT_MUSIC_CACHE_DIR",
        QString::fromStdString(vb::paths::vibraniumCache()) + QStringLiteral("/yt-music"));
    YtMusicOwner owner(std::move(launch), backendStateDir, backendCacheDir,
                       vb::ytapp::qmlEntryPath());
    const int startCode = owner.start();
    if (startCode >= 0)
        return startCode;
    return app.exec();
}
