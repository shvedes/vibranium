#include "filemanagerbridge.h"
#include "filemanagerbackendbridge.h"
#include "../src/backend_main.h"

#include "vb/host/vbhost.h"
#include "vb/paths/paths.h"
#include "vb/session/appcontrol.h"
#include "vb/session/applicationadaptor.h"
#include "vb/session/launchintent.h"
#include "vb/session/sessionservice.h"

#include <QDBusConnection>
#include <QDBusConnectionInterface>
#include <QDBusInterface>
#include <QDBusMessage>
#include <QDBusVariant>
#include <QDir>
#include <QFileInfo>
#include <QGuiApplication>
#include <QLibraryInfo>
#include <QMetaObject>
#include <QRegularExpression>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QStandardPaths>
#include <QTimer>
#include <QUrl>
#include <QVariantMap>

#include <cstdio>
#include <cstring>
#include <unistd.h>

#if defined(__GLIBC__)
#include <malloc.h>
#endif

// vb-app-file-manager: the standalone File Manager
// (org.vibranium.FileManager). The window is the moved
// shell QML under the plain Qt host; the filesystem backend
// (Dispatcher, lanes, thumbnail pool) runs in-process on a dedicated
// worker thread. This process owns the session name,
// org.freedesktop.Application, AppControl1 and org.freedesktop.FileManager1.
//
// Modes:
// vb-app-file-manager [file...] the window (activation/Open)
// vb-app-file-manager --toggle forward Toggle, or start hidden
// vb-app-file-manager --graceful-close
// forward GracefulClose, print outcome
// vb-app-file-manager --import-only run the shell.jsonc import, exit
// vb-app-file-manager --probe-open <path>
// Probe: open, report, quit
// vb-app-file-manager --probe-drive <file>
// Probe: JSON action steps
// vb-app-file-manager --vb-backend headless picker backend (no window)
// --probe is handled by vb::host::run (component handshake).

namespace {

using vb::filemanagerapp::FileManagerBackendBridge;
using vb::filemanagerapp::FileManagerBridge;

const QString &busName()
{
    static const QString name = QStringLiteral("org.vibranium.FileManager");
    return name;
}

const QString &objectPath()
{
    static const QString path = QStringLiteral("/org/vibranium/FileManager");
    return path;
}

struct Paths {
    QString home;
    QString configHome;
    QString stateDir;
    QString appStateDir;
    QString stateFile;
    QString markerFile;
    QString sessionFile;
    QString shellJsoncFile;
};

Paths resolvePaths()
{
    Paths paths;
    paths.home = QString::fromStdString(vb::paths::home());
    paths.configHome = QString::fromStdString(vb::paths::configHome());
    paths.stateDir = QString::fromStdString(vb::paths::vibraniumState());
    paths.appStateDir = QString::fromStdString(vb::paths::appState("org.vibranium.FileManager"));
    paths.stateFile = paths.appStateDir + QStringLiteral("/state.json");
    paths.markerFile = paths.appStateDir + QStringLiteral("/imported");
    paths.sessionFile = paths.appStateDir + QStringLiteral("/session.json");
    paths.shellJsoncFile = paths.stateDir + QStringLiteral("/shell.jsonc");
    return paths;
}

// QML functions are QVariant-typed: every cross-boundary call goes
// through QVariant args and a QVariant return, never QString/bool
// signatures (invokeMethod refuses the conversion otherwise).
QString variantToString(const QVariant &value)
{
    const QVariant inner = value.canConvert<QDBusVariant>()
                               ? value.value<QDBusVariant>().variant()
                               : value;
    return inner.toString();
}


QStringList splitJoinedUris(const QVariantList &params)
{
    QStringList out;
    for (const QVariant &value : params) {
        const QString text = variantToString(value);
        const QStringList parts = text.split(QLatin1Char('\n'));
        for (const QString &part : parts) {
            if (!part.isEmpty())
                out.append(part);
        }
    }
    return out;
}

bool invokeRootBool(QObject *root, const char *method)
{
    QVariant result;
    if (root != nullptr)
        QMetaObject::invokeMethod(root, method, Q_RETURN_ARG(QVariant, result));
    return result.toBool();
}

QString invokeRootString(QObject *root, const char *method)
{
    QVariant result;
    if (root != nullptr)
        QMetaObject::invokeMethod(root, method, Q_RETURN_ARG(QVariant, result));
    return result.toString();
}

QVariantMap invokeRootMap(QObject *root, const char *method)
{
    QVariant result;
    if (root != nullptr)
        QMetaObject::invokeMethod(root, method, Q_RETURN_ARG(QVariant, result));
    return result.toMap();
}

void invokeRootVoid(QObject *root, const char *method, const QVariant &arg)
{
    if (root != nullptr)
        QMetaObject::invokeMethod(root, method, Q_ARG(QVariant, arg));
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

    // The picker portal spawns this process headless to serve its
    // filesystem session. It must not enter the GUI path (no window,
    // no session bus name, no control socket).
    if (args.contains(QStringLiteral("--vb-backend")))
        return fileManagerBackendMain(argc, argv);

#if defined(__GLIBC__)
    // The GUI, listing lanes and thumbnail workers share this heap. A few
    // arenas let freed listing and image allocations serve the next request.
    mallopt(M_ARENA_MAX, 2);
#endif

    QStringList files;
    bool toggleFlag = false;
    bool closeFlag = false;
    bool newFlag = false;
    bool newWindowFlag = false;
    bool showItemsFlag = false;
    bool importOnly = false;
    bool serverMode = false;
    bool toolMode = false;
    QString probeMode;
    QString probeOpenPath;
    QString driveFile;
    qsizetype next = 0;
    while (next < args.size()) {
        const QString arg = args.at(next++);
        if (arg == QStringLiteral("--dbus-activate"))
            serverMode = true;
        else if (arg == QStringLiteral("--toggle"))
            toggleFlag = true;
        else if (arg == QStringLiteral("--graceful-close"))
            closeFlag = true;
        else if (arg == QStringLiteral("--new"))
            newFlag = true;
        else if (arg == QStringLiteral("--new-window"))
            newWindowFlag = true;
        else if (arg == QStringLiteral("--show-items"))
            showItemsFlag = true;
        else if (arg == QStringLiteral("--import-only"))
            importOnly = true;
        else if (arg == QStringLiteral("--probe-open") && next < args.size()) {
            probeMode = QStringLiteral("open");
            probeOpenPath = args.at(next++);
        } else if (arg == QStringLiteral("--probe-drive") && next < args.size()) {
            probeMode = QStringLiteral("drive");
            driveFile = args.at(next++);
        } else if (arg == QStringLiteral("--vb-precompile")
                   || arg == QStringLiteral("--probe")) {
            toolMode = true;
            break;
        } else if (arg.startsWith(QLatin1Char('-'))) {
            // Unknown options (including --gapplication-service from
            // D-Bus activation files)
            // carry no files and must not block the window.
            continue;
        } else if (arg.startsWith(QStringLiteral("file:"))) {
            const QString local = QUrl(arg).toLocalFile();
            files.append(local.isEmpty() ? arg : local);
        } else {
            files.append(arg);
        }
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
    } else if (newWindowFlag) {
        intent.verb = LaunchIntent::Verb::ActivateAction;
        intent.action = QStringLiteral("newWindow");
        for (const QString &file : files)
            intent.parameters.append(vb::session::uriForArgument(file));
    } else if (showItemsFlag) {
        intent.verb = LaunchIntent::Verb::ActivateAction;
        intent.action = QStringLiteral("showItems");
        for (const QString &file : files)
            intent.parameters.append(vb::session::uriForArgument(file));
    } else if (!files.isEmpty()) {
        intent.verb = LaunchIntent::Verb::Open;
        for (const QString &file : files)
            intent.uris.append(vb::session::uriForArgument(file));
    }
    const bool probe = !probeMode.isEmpty();
    if (!serverMode && !probe && !importOnly && !toolMode) {
        const ForwardResult forwarded =
            vb::session::forwardIntent(busName(), objectPath(), intent);
        if (forwarded.status == ForwardResult::Status::Delivered) {
            if (closeFlag)
                std::printf("KV graceful_close=%s\n", qPrintable(forwarded.reply));
            return 0;
        }
        if (forwarded.status == ForwardResult::Status::Failed) {
            std::fprintf(stderr, "vb-app-file-manager: %s\n", qPrintable(forwarded.error));
            return 4;
        }
        if (closeFlag)
            return 0;
    }
    FileManagerBridge bridge;
    FileManagerBackendBridge backendBridge;
    bridge._probeMode = probeMode;
    bridge._probeOpenPath = probeOpenPath;
    bridge._driveFile = driveFile;
    // The window is never shown by construction: the launch intent below
    // (or, in server mode, the first D-Bus call) decides presentation.
    bridge._startHidden = true;

    const Paths paths = resolvePaths();
    bridge.setPaths(paths.stateDir, paths.stateFile, paths.markerFile,
                    paths.sessionFile, paths.shellJsoncFile);
    if (!bridge.importShellState()) {
        std::fprintf(stderr, "vb-app-file-manager: state import failed\n");
        if (importOnly)
            return 1;
    }
    if (importOnly) {
        std::printf("KV imported=true state=%s\n", qPrintable(paths.stateFile));
        return 0;
    }
    vb::host::AppSpec spec;
    spec.desktopFileName = busName();
    spec.protocol = 1;
    // Windows come and go under the facade; quitting is explicit
    // (last window finished, idle FileManager1 expiry).
    spec.quitOnLastWindowClosed = false;
    QStringList importPaths;
    const QString bundleDir = vb::host::bundleQmlDir();
    if (!bundleDir.isEmpty())
        importPaths.append(bundleDir);
    else {
        const QString exe = QFileInfo(QStringLiteral("/proc/self/exe")).canonicalFilePath();
        const QString devDir = QFileInfo(exe).absolutePath()
            + QStringLiteral("/../../qml");
        const QString clean = QDir::cleanPath(devDir);
        if (QFileInfo(clean).isDir())
            importPaths.append(clean);
    }
    const QString qtQmlDir = QLibraryInfo::path(QLibraryInfo::Qml2ImportsPath);
    if (!qtQmlDir.isEmpty() && !importPaths.contains(qtQmlDir))
        importPaths.append(qtQmlDir);
    if (!importPaths.isEmpty())
        spec.importPaths = importPaths;

    return vb::host::run(argc, argv, spec, [&](QQmlApplicationEngine &engine) {
        vb::host::trace("engine-created");
        backendBridge.setEngine(&engine);
        QQmlContext *ctx = engine.rootContext();
        ctx->setContextProperty(QStringLiteral("vbFileManagerBackend"), &backendBridge);
        ctx->setContextProperty(QStringLiteral("vbFileManager"), &bridge);
        ctx->setContextProperty(QStringLiteral("fileManagerStatePath"), paths.stateFile);
        ctx->setContextProperty(QStringLiteral("fileManagerSessionPath"), paths.sessionFile);

        vb::session::SessionService service;
        service.appControl()->setIdentity(busName(), QStringLiteral("1"));
        QObject *rootObject = nullptr;
        const bool busConnected = QDBusConnection::sessionBus().isConnected();
        if (busConnected) {
            const auto result = service.start(busName(), objectPath());
            if (result != vb::session::SingleInstance::Result::Acquired) {
                if (service.singleInstance()->nameTaken()) {
                    if (serverMode)
                        return 0;
                    const ForwardResult forwarded =
                        vb::session::forwardIntent(busName(), objectPath(), intent);
                    if (forwarded.status == ForwardResult::Status::Delivered && closeFlag)
                        std::printf("KV graceful_close=%s\n", qPrintable(forwarded.reply));
                    return forwarded.status == ForwardResult::Status::Delivered ? 0 : 4;
                }
                std::fprintf(stderr,
                             "vb-app-file-manager: session service unavailable; running without it\n");
            }
        } else if (serverMode) {
            return 1;
        }

        if (busConnected && service.isStarted())
            vb::host::trace("name-owned");

        const QString qmlRoot = importPaths.isEmpty()
            ? QString()
            : importPaths.first()
                  + QStringLiteral("/FileManager/FileManagerApp.qml");
        if (qmlRoot.isEmpty() || !QFileInfo::exists(qmlRoot)) {
            std::fprintf(stderr, "vb-app-file-manager: text editor QML not found (looked for %s)\n",
                         qPrintable(qmlRoot));
            return 2;
        }
        QObject::connect(&engine, &QQmlApplicationEngine::warnings, &engine,
                         [](const QList<QQmlError> &warnings) {
                             for (const QQmlError &warning : warnings)
                                 std::fprintf(stderr, "QMLWARN %s\n",
                                              qPrintable(warning.toString()));
                         });
        QObject::connect(&engine, &QQmlApplicationEngine::objectCreationFailed, &engine,
                         [] { QCoreApplication::exit(2); });
        engine.load(QUrl::fromLocalFile(qmlRoot));
        if (engine.rootObjects().isEmpty()) {
            std::fprintf(stderr, "vb-app-file-manager: failed to load %s\n", qPrintable(qmlRoot));
            return 2;
        }
        rootObject = engine.rootObjects().first();
        vb::host::trace("root-loaded");
        bridge.setRootObject(rootObject);
        bridge.setApp(rootObject);
        bridge.installCapsFilter();
        (void)bridge.startFileManager1();
        QObject::connect(qApp, &QCoreApplication::aboutToQuit, &bridge,
                         &FileManagerBridge::writeCleanSession);

        const bool probeOpen = probeMode == QStringLiteral("open");
        bool restored = false;
        bool intentSeen = false;
        const auto present = [&]() {
            intentSeen = true;
            if (!restored) {
                restored = true;
                bridge.restoreSessionIfNeeded();
            }
            (void)invokeRootBool(rootObject, "presentWindow");
        };
        // Launcher and keybind launches arrive as Activate. They open one
        // more window, or one more tab in the active window when the
        // "Open new tabs instead of windows" preference is on.
        const auto launch = [&]() {
            intentSeen = true;
            if (!restored) {
                restored = true;
                bridge.restoreSessionIfNeeded();
            }
            (void)invokeRootBool(rootObject, "mpNew");
        };
        const auto open = [&](const QStringList &uris) {
            intentSeen = true;
            restored = true;
            if (!uris.isEmpty())
                invokeRootVoid(rootObject, "mpOpenUris", QVariant(uris));
            else
                present();
        };
        const auto runAction = [&](const QString &action, const QVariantList &params) {
            intentSeen = true;
            if (action == QStringLiteral("new")) {
                restored = true;
                (void)invokeRootBool(rootObject, "mpNew");
            } else if (action == QStringLiteral("newWindow")) {
                restored = true;
                if (!params.isEmpty()) {
                    QVariantList list;
                    for (const QString &u : splitJoinedUris(params))
                        list.append(u);
                    invokeRootVoid(rootObject, "fmNewWindows", QVariant(list));
                } else {
                    (void)invokeRootBool(rootObject, "mpNew");
                }
            } else if (action == QStringLiteral("showItems")) {
                restored = true;
                QVariantList list;
                for (const QString &u : splitJoinedUris(params))
                    list.append(u);
                invokeRootVoid(rootObject, "fmShowItems", QVariant(list));
            } else if (action == QStringLiteral("openPath") && !params.isEmpty()) {
                restored = true;
                invokeRootVoid(rootObject, "mpOpenUri", params.first().toString());
            } else if (action == QStringLiteral("present")) {
                present();
            } else if (action == QStringLiteral("hide")) {
                (void)invokeRootBool(rootObject, "hideWindow");
            }
        };

        if (serverMode) {
            QTimer::singleShot(10000, &bridge, [&, rootObject] {
                if (intentSeen)
                    return;
                const QVariantMap state = invokeRootMap(rootObject, "mpStatus");
                if (state.value(QStringLiteral("windows")).toInt() == 0
                    && !state.value(QStringLiteral("busy")).toBool())
                    QCoreApplication::quit();
            });
        } else if (probeOpen) {
            intentSeen = true;
            restored = true;
        } else if (intent.verb == LaunchIntent::Verb::Open && !intent.uris.isEmpty()) {
            open(intent.uris);
        } else if (intent.verb == LaunchIntent::Verb::Toggle) {
            intentSeen = true;
            if (!restored) {
                restored = true;
                bridge.restoreSessionIfNeeded();
            }
            (void)invokeRootString(rootObject, "mpToggle");
        } else if (intent.verb == LaunchIntent::Verb::ActivateAction) {
            runAction(intent.action, intent.parameters);
        } else {
            launch();
        }

        if (busConnected && service.isStarted()) {
            service.appControl()->setStatusProvider([rootObject, &backendBridge]() {
                const QVariantMap map = invokeRootMap(rootObject, "mpStatus");
                const QString busyDetail = backendBridge.busyDetail();
                vb::session::AppControlStatus status;
                status.id = busName();
                status.version = QStringLiteral("1");
                status.windows = map.value(QStringLiteral("windows"), 0).toInt();
                status.visible = map.value(QStringLiteral("visible"), false).toBool();
                status.busy = map.value(QStringLiteral("busy"), false).toBool()
                    || !busyDetail.isEmpty();
                status.dirty = map.value(QStringLiteral("dirty"), false).toBool();
                const QString detail = QStringLiteral("pid=%1 path=%2 engine=loaded windows=%3 lanes=%4 workers=%5")
                                           .arg(int(::getpid()))
                                           .arg(map.value(QStringLiteral("path")).toString())
                                           .arg(status.windows)
                                           .arg(backendBridge.laneCount())
                                           .arg(backendBridge.workerCount());
                status.detail = busyDetail.isEmpty()
                    ? detail
                    : busyDetail + QLatin1Char(' ') + detail;
                return status;
            });
            service.appControl()->setToggleHandler([&]() {
                intentSeen = true;
                if (!restored) {
                    restored = true;
                    bridge.restoreSessionIfNeeded();
                }
                return invokeRootString(rootObject, "mpToggle");
            });
            service.appControl()->setGracefulCloseHandler([&]() {
                intentSeen = true;
                return invokeRootString(rootObject, "mpGracefulClose");
            });
            QObject::connect(service.applicationAdaptor(),
                             &vb::session::ApplicationAdaptor::activateRequested,
                             &service, [&](const QVariantMap &) { launch(); });
            QObject::connect(service.applicationAdaptor(),
                             &vb::session::ApplicationAdaptor::openRequested,
                             &service,
                             [&](const QStringList &uris, const QVariantMap &) {
                                 open(uris);
                             });
            QObject::connect(service.applicationAdaptor(),
                             &vb::session::ApplicationAdaptor::activateActionRequested,
                             &service,
                             [&](const QString &action, const QVariantList &params,
                                 const QVariantMap &) {
                                 runAction(action, params);
                             });
        }

        vb::host::trace("ready(1)");
        if (bridge.quitRequested())
            return 0;
        return QGuiApplication::exec();
    });
}
