#include "audiobackendbridge.h"
#include "audiobridge.h"

#include "vb/host/vbhost.h"
#include "vb/paths/paths.h"
#include "vb/session/appcontrol.h"
#include "vb/session/applicationadaptor.h"
#include "vb/session/launchintent.h"
#include "vb/session/sessionservice.h"

#include <QCoreApplication>
#include <QDBusConnection>
#include <QDBusMessage>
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

// vb-app-audio-settings: the standalone Audio Settings app
// (org.vibranium.AudioSettings). The foreground app owns the bus
// name while its UI and in-process worker are active.
//
// Modes:
// vb-app-audio-settings [file...] the window
// vb-app-audio-settings --graceful-close closes the current instance
// vb-app-audio-settings --import-only run the shell.jsonc import, exit
// vb-app-audio-settings --probe-open <path>
// Probe: open, report, quit
// vb-app-audio-settings --probe-drive <file>
// Probe: JSON action steps
// --probe is handled by vb::host::run (component handshake).

namespace {

using vb::audioapp::AudioBackendBridge;
using vb::audioapp::AudioBridge;

const QString &busName()
{
    static const QString name = QStringLiteral("org.vibranium.AudioSettings");
    return name;
}

const QString &objectPath()
{
    static const QString path = QStringLiteral("/org/vibranium/AudioSettings");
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
    paths.appStateDir = QString::fromStdString(
        vb::paths::appState("org.vibranium.AudioSettings"));
    paths.stateFile = paths.appStateDir + QStringLiteral("/state.json");
    paths.markerFile = paths.appStateDir + QStringLiteral("/imported");
    paths.sessionFile = paths.appStateDir + QStringLiteral("/session.json");
    paths.shellJsoncFile = paths.stateDir + QStringLiteral("/shell.jsonc");
    return paths;
}

// QML functions are QVariant-typed: every cross-boundary call goes
// through QVariant args and a QVariant return, never QString/bool
// signatures (invokeMethod refuses the conversion otherwise).
void invokeRootVoid(QObject *root, const char *method, const QVariant &arg)
{
    if (root != nullptr)
        QMetaObject::invokeMethod(root, method, Q_ARG(QVariant, arg));
}

QVariant invokeRoot(QObject *root, const char *method)
{
    QVariant result;
    QMetaObject::invokeMethod(root, method, Q_RETURN_ARG(QVariant, result));
    return result;
}

} // namespace

// Headless stdio backend entry (src/main.cpp): kept as a one-shot tool
// for the shell's audio route visits; the GUI never calls it in-process.
int vbBackendMain(int argc, char **argv);
int vbCoordinatorMain(int argc, char **argv);
int vbCoordinatorNeededMain(int argc, char **argv);

int main(int argc, char **argv)
{
    vb::host::trace("entry");
    const QStringList args = [&] {
        QStringList out;
        for (int i = 1; i < argc; i++)
            out.append(QString::fromLocal8Bit(argv[i]));
        return out;
    }();

    // Headless coordinator modes: QCoreApplication only, before any GUI
    // object or backend dispatch.
    if (args.contains(QStringLiteral("--coordinator-needed")))
        return vbCoordinatorNeededMain(argc, argv);
    if (args.contains(QStringLiteral("--coordinator")))
        return vbCoordinatorMain(argc, argv);

    // Headless stdio backend tool mode: the shell's audio route visits
    // spawn this binary with --vb-backend as a one-shot assistant. The
    // GUI path hosts the Service in-process and never spawns a child;
    // these flags exist solely for the external tool invocation.
    {
        static const char *const backendFlags[] = {
            "--vb-backend", "--route-only", "--state-dir", "--runtime-dir", "--prepare-equalizer"
        };
        for (const char *flag : backendFlags) {
            if (args.contains(QLatin1String(flag)))
                return vbBackendMain(argc, argv);
        }
    }

    QStringList files;
    bool toggleFlag = false;
    bool closeFlag = false;
    bool newFlag = false;
    bool importOnly = false;
    bool serverMode = false;
    bool toolMode = false;
    QString startTab;
    QString probeMode;
    QString probeOpenPath;
    QString driveFile;
    for (int i = 0; i < args.size(); i++) {
        const QString arg = args.at(i);
        if (arg == QStringLiteral("--dbus-activate"))
            serverMode = true;
        else if (arg == QStringLiteral("--toggle"))
            toggleFlag = true;
        else if (arg == QStringLiteral("--graceful-close"))
            closeFlag = true;
        else if (arg == QStringLiteral("--new"))
            newFlag = true;
        else if (arg == QStringLiteral("--tab") && i + 1 < args.size())
            startTab = args.at(++i);
        else if (arg == QStringLiteral("--import-only"))
            importOnly = true;
        else if (arg == QStringLiteral("--probe-open") && i + 1 < args.size()) {
            probeMode = QStringLiteral("open");
            probeOpenPath = args.at(++i);
        } else if (arg == QStringLiteral("--probe-drive") && i + 1 < args.size()) {
            probeMode = QStringLiteral("drive");
            driveFile = args.at(++i);
        } else if (arg == QStringLiteral("--vb-precompile")
                   || arg == QStringLiteral("--probe")) {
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
    using vb::session::ForwardResult;
    using vb::session::LaunchIntent;
    LaunchIntent intent;
    intent.platformData = vb::session::takePlatformDataFromEnvironment();
    if (toggleFlag) {
        intent.verb = LaunchIntent::Verb::Toggle;
    } else if (closeFlag) {
        intent.verb = LaunchIntent::Verb::GracefulClose;
    } else if (!startTab.isEmpty()) {
        intent.verb = LaunchIntent::Verb::ActivateAction;
        intent.action = QStringLiteral("tab");
        intent.parameters.append(startTab);
    } else if (newFlag) {
        intent.verb = LaunchIntent::Verb::ActivateAction;
        intent.action = QStringLiteral("new");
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
            std::fprintf(stderr, "vb-app-audio-settings: %s\n", qPrintable(forwarded.error));
            return 4;
        }
        if (closeFlag)
            return 0;
    }
    AudioBridge bridge;
    AudioBackendBridge backend;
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
        std::fprintf(stderr, "vb-app-audio-settings: state import failed\n");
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
        QQmlContext *ctx = engine.rootContext();
        ctx->setContextProperty(QStringLiteral("vbAudio"), &bridge);
        ctx->setContextProperty(QStringLiteral("vbAudioBackend"), &backend);
        backend.setEngine(&engine);
        ctx->setContextProperty(QStringLiteral("audioStatePath"), paths.stateFile);
        ctx->setContextProperty(QStringLiteral("audioSessionPath"), paths.sessionFile);

        const QString qmlRoot = importPaths.isEmpty()
            ? QString()
            : importPaths.first()
                  + QStringLiteral("/AudioSettings/AudioSettings.qml");
        if (qmlRoot.isEmpty() || !QFileInfo::exists(qmlRoot)) {
            std::fprintf(stderr, "vb-app-audio-settings: QML not found (looked for %s)\n",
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
                             "vb-app-audio-settings: session service unavailable; running without it\n");
            }
        } else if (serverMode) {
            return 1;
        }
        if (busConnected && service.isStarted())
            vb::host::trace("name-owned");

        engine.load(QUrl::fromLocalFile(qmlRoot));
        if (engine.rootObjects().isEmpty()) {
            std::fprintf(stderr, "vb-app-audio-settings: failed to load %s\n", qPrintable(qmlRoot));
            return 2;
        }
        rootObject = engine.rootObjects().first();
        vb::host::trace("root-loaded");
        bridge.setRootObject(rootObject);
        QObject::connect(qApp, &QCoreApplication::aboutToQuit, &bridge,
                         &AudioBridge::writeCleanSession);

        const bool probeOpen = probeMode == QStringLiteral("open");
        bool restored = false;
        bool intentSeen = false;
        const auto present = [&]() {
            intentSeen = true;
            if (!restored) {
                restored = true;
                bridge.restoreSessionIfNeeded();
            }
            (void)invokeRoot(rootObject, "presentWindow");
        };
        const auto open = [&](const QStringList &uris) {
            intentSeen = true;
            restored = true;
            if (!uris.isEmpty())
                invokeRootVoid(rootObject, "mpOpenUris", QVariant(uris));
            else
                (void)invokeRoot(rootObject, "presentWindow");
        };
        const auto runAction = [&](const QString &action, const QVariantList &params) {
            intentSeen = true;
            if (action == QLatin1String("tab") && params.size() == 1) {
                restored = true;
                invokeRootVoid(rootObject, "mpOpenTab", params.first());
            } else if (action == QLatin1String("new")) {
                restored = true;
                invokeRootVoid(rootObject, "mpOpenTab", QStringLiteral("apps"));
            } else if (action == QLatin1String("present")) {
                present();
            } else if (action == QLatin1String("hide")) {
                (void)invokeRoot(rootObject, "hideWindow");
            }
        };

        if (serverMode) {
            QTimer::singleShot(10000, &bridge, [&, rootObject] {
                if (intentSeen)
                    return;
                const QVariantMap state = invokeRoot(rootObject, "mpStatus").toMap();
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
            (void)invokeRoot(rootObject, "mpToggle");
        } else if (intent.verb == LaunchIntent::Verb::ActivateAction) {
            runAction(intent.action, intent.parameters);
        } else {
            present();
        }

        auto *control = service.appControl();
        control->setIdentity(busName(), QStringLiteral("1"));
        if (busConnected && service.isStarted()) {
            control->setStatusProvider([rootObject, &backend]() {
                const QVariantMap state = invokeRoot(rootObject, "mpStatus").toMap();
                vb::session::AppControlStatus status;
                status.id = busName();
                status.version = QStringLiteral("1");
                status.visible = state.value(QStringLiteral("visible")).toBool();
                status.windows = state.value(QStringLiteral("windows")).toInt();
                const QString tab = state.value(QStringLiteral("tab")).toString();
                const QString runtime = QStringLiteral("engine=loaded windows=%1 lanes=0 workers=%2")
                                            .arg(status.windows)
                                            .arg(backend.workerCount());
                status.detail = tab.isEmpty() ? runtime : tab + QLatin1Char(' ') + runtime;
                return status;
            });
            control->setToggleHandler([&]() {
                intentSeen = true;
                if (!restored) {
                    restored = true;
                    bridge.restoreSessionIfNeeded();
                }
                return invokeRoot(rootObject, "mpToggle").toString();
            });
            control->setGracefulCloseHandler([&]() {
                intentSeen = true;
                return invokeRoot(rootObject, "mpGracefulClose").toString();
            });
            QObject::connect(service.applicationAdaptor(),
                             &vb::session::ApplicationAdaptor::activateRequested, &service,
                             [&](const QVariantMap &) { present(); });
            QObject::connect(service.applicationAdaptor(),
                             &vb::session::ApplicationAdaptor::openRequested, &service,
                             [&](const QStringList &uris, const QVariantMap &) { open(uris); });
            QObject::connect(service.applicationAdaptor(),
                             &vb::session::ApplicationAdaptor::activateActionRequested, &service,
                             [&](const QString &action, const QVariantList &params,
                                 const QVariantMap &) { runAction(action, params); });
        }

        vb::host::trace("ready(1)");
        if (bridge.quitRequested())
            return 0;
        return QGuiApplication::exec();
    });
}
