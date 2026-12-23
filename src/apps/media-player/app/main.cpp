#include "mediaplayerbridge.h"
#include "mediaplayerbackendbridge.h"

#include "vb/host/vbhost.h"
#include "vb/paths/paths.h"
#include "vb/session/appcontrol.h"
#include "vb/session/applicationadaptor.h"
#include "vb/session/launchintent.h"
#include "vb/session/presentation.h"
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
#include <QTimer>
#include <QStandardPaths>
#include <QUrl>
#include <QVariantMap>

#include <cstdio>
#include <cstring>
#include <unistd.h>

// vb-app-media-player: the standalone Media Player
// (org.vibranium.MediaPlayer). The window is the moved
// shell QML under the plain Qt host; the backend runs in-process on
// a worker thread. This process owns the session name,
// org.freedesktop.Application, AppControl1 and Annotation1.
//
// Modes:
// vb-app-media-player [file...] Open (files) or Activate, delivered once
// vb-app-media-player --toggle Toggle: shows a hidden or absent app,
//                               hides a visible one
// vb-app-media-player --graceful-close
//                               GracefulClose, print outcome; a no-op
//                               when nothing runs
// vb-app-media-player --dbus-activate
//                               server mode (D-Bus Exec): own the name,
//                               show nothing, let the incoming call decide
//
// With a running owner the CLI process forwards its one verb before
// creating any Qt object (vb::session::forwardIntent) and exits.
// vb-app-media-player --import-only run the shell.jsonc import, exit
// vb-app-media-player --probe-open <path>
// Probe: open, report, quit
// vb-app-media-player --probe-drive <file>
// Probe: JSON action steps
// --probe is handled by vb::host::run (component handshake).

namespace {

using vb::mediaplayerapp::AnnotationAdaptor;
using vb::mediaplayerapp::MediaPlayerBackendBridge;
using vb::mediaplayerapp::MediaPlayerBridge;

const QString &busName()
{
    static const QString name = QStringLiteral("org.vibranium.MediaPlayer");
    return name;
}

const QString &objectPath()
{
    static const QString path = QStringLiteral("/org/vibranium/MediaPlayer");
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
    paths.appStateDir = QString::fromStdString(vb::paths::appState("org.vibranium.MediaPlayer"));
    paths.stateFile = paths.appStateDir + QStringLiteral("/state.json");
    paths.markerFile = paths.appStateDir + QStringLiteral("/imported");
    paths.sessionFile = paths.appStateDir + QStringLiteral("/session.json");
    paths.shellJsoncFile = paths.stateDir + QStringLiteral("/shell.jsonc");
    return paths;
}

// QML functions are QVariant-typed: every cross-boundary call goes
// through QVariant args and a QVariant return, never QString/bool
// signatures (invokeMethod refuses the conversion otherwise).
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

    MediaPlayerBridge bridge;
    MediaPlayerBackendBridge backendBridge;
    QStringList files;
    bool toggleFlag = false;
    bool closeFlag = false;
    bool importOnly = false;
    bool serverMode = false;
    bool toolMode = false;
    qsizetype next = 0;
    while (next < args.size()) {
        const QString arg = args.at(next++);
        if (arg == QStringLiteral("--vb-precompile") || arg == QStringLiteral("--probe")) {
            // Tool invocations (vb-native's handshake and install-time QML
            // compile, both answered inside vb::host::run): never forward,
            // never own the name, and the precompile roots are not files.
            toolMode = true;
            break;
        }
        if (arg == QStringLiteral("--dbus-activate"))
            serverMode = true;
        else if (arg == QStringLiteral("--toggle"))
            toggleFlag = true;
        else if (arg == QStringLiteral("--graceful-close"))
            closeFlag = true;
        else if (arg == QStringLiteral("--import-only"))
            importOnly = true;
        else if (arg == QStringLiteral("--probe-open") && next < args.size()) {
            bridge._probeMode = QStringLiteral("open");
            bridge._probeOpenPath = args.at(next++);
        } else if (arg == QStringLiteral("--probe-drive") && next < args.size()) {
            bridge._probeMode = QStringLiteral("drive");
            bridge._driveFile = args.at(next++);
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
    // The window is never shown by construction: the launch intent below
    // (or, in server mode, the first D-Bus call) decides presentation.
    bridge._startHidden = true;

    using vb::session::ForwardResult;
    using vb::session::LaunchIntent;
    const bool probe = !bridge._probeMode.isEmpty();
    LaunchIntent intent;
    intent.platformData = vb::session::takePlatformDataFromEnvironment();
    if (toggleFlag) {
        intent.verb = LaunchIntent::Verb::Toggle;
    } else if (closeFlag) {
        intent.verb = LaunchIntent::Verb::GracefulClose;
    } else if (!files.isEmpty()) {
        intent.verb = LaunchIntent::Verb::Open;
        for (const QString &file : files)
            intent.uris.append(vb::session::uriForArgument(file));
    }
    // Deliver to a running owner before any Qt object, state import or
    // file write: one call, no Activate prefix, no engine.
    if (!serverMode && !probe && !importOnly && !toolMode) {
        const ForwardResult forwarded =
            vb::session::forwardIntent(busName(), objectPath(), intent);
        if (forwarded.status == ForwardResult::Status::Delivered) {
            if (closeFlag)
                std::printf("KV graceful_close=%s\n", qPrintable(forwarded.reply));
            return 0;
        }
        if (forwarded.status == ForwardResult::Status::Failed) {
            std::fprintf(stderr, "vb-app-media-player: %s\n", qPrintable(forwarded.error));
            return 4;
        }
        if (closeFlag)
            return 0; // nothing runs: nothing to close, nothing to start
    }

    const Paths paths = resolvePaths();
    bridge.setPaths(paths.stateDir, paths.stateFile, paths.markerFile,
                    paths.sessionFile, paths.shellJsoncFile);
    if (!bridge.importShellState()) {
        std::fprintf(stderr, "vb-app-media-player: state import failed\n");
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
    // Retained encodes hold the process after the window closes; the close
    // path quits only after the backend worker drains.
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
        ctx->setContextProperty(QStringLiteral("vbMediaPlayerBackend"), &backendBridge);
        ctx->setContextProperty(QStringLiteral("vbMediaPlayer"), &bridge);
        ctx->setContextProperty(QStringLiteral("mediaPlayerStatePath"), paths.stateFile);
        ctx->setContextProperty(QStringLiteral("mediaPlayerSessionPath"), paths.sessionFile);

        bool shutdownStarted = false;
        const auto beginShutdown = [&]() {
            if (shutdownStarted)
                return;
            shutdownStarted = true;
            if (!backendBridge.backendRunning()) {
                QCoreApplication::quit();
                return;
            }
            QObject::connect(&backendBridge, &MediaPlayerBackendBridge::stateChanged, &engine,
                             [&backendBridge]() {
                                 if (!backendBridge.backendRunning()
                                     && !backendBridge.stopping())
                                     QCoreApplication::quit();
                             });
            backendBridge.shutdownForClose();
        };

        vb::session::SessionService service;
        ctx->setContextProperty(QStringLiteral("vbPresentation"), service.presentation());
        AnnotationAdaptor annotationAdaptor(&bridge);
        annotationAdaptor.setParent(&service);
        QObject::connect(&bridge, &MediaPlayerBridge::annotationFinished,
                         &annotationAdaptor, &AnnotationAdaptor::Finished);
        service.appControl()->setIdentity(busName(), QStringLiteral("1"));
        QObject *rootObject = nullptr;
        const bool busConnected = QDBusConnection::sessionBus().isConnected();
        if (busConnected) {
            if (service.start(busName(), objectPath())
                != vb::session::SingleInstance::Result::Acquired) {
                if (service.singleInstance()->nameTaken()) {
                    // Lost a start race after the pre-GUI check: the winner
                    // gets this process's intent, exactly once.
                    if (serverMode)
                        return 0;
                    const ForwardResult forwarded =
                        vb::session::forwardIntent(busName(), objectPath(), intent);
                    if (forwarded.status == ForwardResult::Status::Delivered && closeFlag)
                        std::printf("KV graceful_close=%s\n", qPrintable(forwarded.reply));
                    return forwarded.status == ForwardResult::Status::Delivered ? 0 : 4;
                }
                std::fprintf(stderr,
                             "vb-app-media-player: session service unavailable; running without it\n");
            }
        } else if (serverMode) {
            return 1;
        }

        if (busConnected && service.isStarted())
            vb::host::trace("name-owned");

        const QString qmlRoot = importPaths.isEmpty()
            ? QString()
            : importPaths.first()
                  + QStringLiteral("/MediaPlayer/MediaPlayerController.qml");
        if (qmlRoot.isEmpty() || !QFileInfo::exists(qmlRoot)) {
            std::fprintf(stderr, "vb-app-media-player: media player QML not found (looked for %s)\n",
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
            std::fprintf(stderr, "vb-app-media-player: failed to load %s\n", qPrintable(qmlRoot));
            return 2;
        }
        rootObject = engine.rootObjects().first();
        vb::host::trace("root-loaded");
        bridge.setRootObject(rootObject);
        auto *presentation = service.presentation();
        QObject::connect(presentation, &vb::session::Presentation::readyReported,
                         presentation, [](int generation) {
                             char edge[32];
                             std::snprintf(edge, sizeof(edge), "ready(%d)", generation);
                             vb::host::trace(edge);
                         });
        presentation->setRealizeSink([presentation, rootObject, &beginShutdown](const QString &intent, int) {
            if (rootObject == nullptr)
                return;
            if (intent == QLatin1String("visible")) {
                if (presentation->state() != QLatin1String("visible"))
                    return;
                const QString uri = presentation->takePendingOpen();
                if (!uri.isEmpty())
                    invokeRootVoid(rootObject, "mpOpenUri", uri);
                (void)invokeRootBool(rootObject, "focusWindow");
            } else if (intent == QLatin1String("closing")) {
                // QML retires the Loader and reports hidden(gen); the backend
                // stops here and the process exits once retained encodes land.
                beginShutdown();
            } else if (intent == QLatin1String("exited")) {
                beginShutdown();
            }
        });
        QObject::connect(&bridge, &MediaPlayerBridge::sessionRestored, &bridge,
                         [rootObject](const QStringList &losses) {
                             if (!losses.isEmpty())
                                 QMetaObject::invokeMethod(
                                     rootObject, "showSessionLosses",
                                     Q_ARG(QVariant, losses));
                         });
        QObject::connect(qApp, &QCoreApplication::aboutToQuit, &bridge,
                         &MediaPlayerBridge::writeCleanSession);

        // Session restore runs once, on the first presenting intent that is
        // not an Open (an explicit file replaces the checkpoint).
        bool restored = false;
        bool intentSeen = false;
        const auto present = [&] {
            intentSeen = true;
            if (!restored) {
                restored = true;
                bridge.restoreSessionIfNeeded();
            }
            presentation->present();
        };
        const auto open = [&](const QString &uri) {
            intentSeen = true;
            restored = true;
            presentation->requestOpen(uri);
        };

        const bool probeOpen = bridge.probeMode() == QStringLiteral("open");
        if (serverMode) {
            // Nothing is shown until a call arrives; an activation that
            // never delivers one (or only asked for Status) must not leave
            // an idle process behind.
            QTimer::singleShot(10000, &bridge, [&, rootObject] {
                if (intentSeen || presentation->intent() != QLatin1String("hidden"))
                    return;
                const QVariantMap state = invokeRootMap(rootObject, "mpStatus");
                if (state.value(QStringLiteral("windows")).toInt() == 0
                    && !state.value(QStringLiteral("busy")).toBool())
                    QCoreApplication::quit();
            });
        } else if (probeOpen) {
            intentSeen = true;
            restored = true;
            presentation->present();
        } else if (intent.verb == LaunchIntent::Verb::Open && !intent.uris.isEmpty()) {
            open(intent.uris.first());
        } else {
            // Activate, and Toggle of an absent app: create and present.
            present();
        }

        if (busConnected && service.isStarted()) {
            service.appControl()->setStatusProvider([rootObject, presentation, &backendBridge]() {
                const QVariantMap map = invokeRootMap(rootObject, "mpStatus");
                const QString busyDetail = map.value(QStringLiteral("busyDetail")).toString();
                vb::session::AppControlStatus status;
                status.id = busName();
                status.version = QStringLiteral("1");
                status.windows = map.value(QStringLiteral("windows"), 0).toInt();
                status.visible = map.value(QStringLiteral("visible"), false).toBool();
                status.busy = map.value(QStringLiteral("busy"), false).toBool()
                    || !busyDetail.isEmpty();
                status.dirty = map.value(QStringLiteral("dirty"), false).toBool()
                    || busyDetail == QStringLiteral("unsaved edits");
                const QString detail = QStringLiteral("pid=%1 path=%2 engine=loaded windows=%3 lanes=%4 workers=%5")
                                           .arg(int(::getpid()))
                                           .arg(map.value(QStringLiteral("path")).toString())
                                           .arg(status.windows)
                                           .arg(backendBridge.laneCount())
                                           .arg(backendBridge.workerCount());
                status.detail = busyDetail.isEmpty()
                    ? detail
                    : busyDetail + QLatin1Char(' ') + detail;
                status.intent = presentation->intent();
                return status;
            });
            service.appControl()->setToggleHandler([&, presentation]() {
                intentSeen = true;
                if (presentation->intent() == QLatin1String("hidden")
                    && presentation->state() != QLatin1String("closing")
                    && presentation->state() != QLatin1String("exited")) {
                    if (!restored) {
                        restored = true;
                        bridge.restoreSessionIfNeeded();
                    }
                }
                return presentation->toggle();
            });
            service.appControl()->setGracefulCloseHandler([&, rootObject]() {
                intentSeen = true;
                return invokeRootString(rootObject, "mpGracefulClose");
            });
            QObject::connect(service.applicationAdaptor(),
                             &vb::session::ApplicationAdaptor::activateRequested,
                             &service, [&](const QVariantMap &) { present(); });
            QObject::connect(service.applicationAdaptor(),
                             &vb::session::ApplicationAdaptor::openRequested,
                             &service,
                             [&](const QStringList &uris, const QVariantMap &) {
                                 if (!uris.isEmpty())
                                     open(uris.first());
                                 else
                                     present();
                             });
            QObject::connect(service.applicationAdaptor(),
                             &vb::session::ApplicationAdaptor::activateActionRequested,
                             &service,
                             [&, rootObject](const QString &action,
                                             const QVariantList &params,
                                             const QVariantMap &) {
                                 intentSeen = true;
                                 if (action == QStringLiteral("annotateCancel")) {
                                     (void)invokeRootBool(rootObject,
                                                          "probeAnnotateCancel");
                                 } else if (action == QStringLiteral("annotateSave")) {
                                     (void)invokeRootBool(rootObject,
                                                          "probeAnnotateSave");
                                 } else if (action == QStringLiteral("openPath")
                                            && !params.isEmpty()) {
                                     open(params.first().toString());
                                 } else if (action == QStringLiteral("present")) {
                                     present();
                                 } else if (action == QStringLiteral("hide")) {
                                     (void)invokeRootBool(rootObject, "hideWindow");
                                 }
                             });
        }

        if (bridge.quitRequested())
            return 0;
        return QGuiApplication::exec();
    });
}
