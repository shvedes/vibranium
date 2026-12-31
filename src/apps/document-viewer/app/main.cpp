#include "documentviewerplugin.h"

#include "vb/host/vbhost.h"
#include "vb/paths/paths.h"
#include "vb/session/appcontrol.h"
#include "vb/session/applicationadaptor.h"
#include "vb/session/launchintent.h"
#include "vb/session/sessionservice.h"

#include <QDBusConnection>
#include <QDir>
#include <QFileInfo>
#include <QGuiApplication>
#include <QLibrary>
#include <QLibraryInfo>
#include <QMetaObject>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QTimer>
#include <QUrl>
#include <QVariantMap>

#include <cstdio>
#include <unistd.h>

// vb-app-document-viewer: the standalone Document Viewer (org.vibranium.DocumentViewer).
// The MuPDF engine lives in DocumentViewerBridge on a worker thread; the window QML
// under qml/DocumentViewer is the application surface.

namespace {

using CreateBridgeFn = decltype(&vb_document_viewer_create_bridge);
using AttachEngineFn = decltype(&vb_document_viewer_attach);
using SetRootFn = decltype(&vb_document_viewer_set_root);
using DestroyBridgeFn = decltype(&vb_document_viewer_destroy_bridge);

const QString &busName()
{
    static const QString name = QStringLiteral("org.vibranium.DocumentViewer");
    return name;
}

const QString &objectPath()
{
    static const QString path = QStringLiteral("/org/vibranium/DocumentViewer");
    return path;
}

struct Paths {
    QString stateDir;
    QString appStateDir;
    QString stateFile;
    QString sessionFile;
};

Paths resolvePaths()
{
    Paths paths;
    paths.stateDir = QString::fromStdString(vb::paths::vibraniumState());
    paths.appStateDir = QString::fromStdString(vb::paths::appState("org.vibranium.DocumentViewer"));
    paths.stateFile = paths.appStateDir + QStringLiteral("/state.json");
    paths.sessionFile = paths.appStateDir + QStringLiteral("/session.json");
    return paths;
}

QString enginePluginPath()
{
    const QString exe = QFileInfo(QStringLiteral("/proc/self/exe")).canonicalFilePath();
    if (exe.isEmpty())
        return {};
    const QString libexecDir = QDir::cleanPath(QFileInfo(exe).absolutePath()
                                               + QStringLiteral("/../libexec"));
    // Installed generations place the plugin under libexec/document-viewer/.
    // A development build keeps it directly in build/libexec/.
    const QString installed = libexecDir
        + QStringLiteral("/document-viewer/libvb-document-viewer-engine.so");
    if (QFileInfo::exists(installed))
        return installed;
    const QString dev = libexecDir + QStringLiteral("/libvb-document-viewer-engine.so");
    if (QFileInfo::exists(dev))
        return dev;
    return installed;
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
    // Standalone Document Viewer entry point.
    // Parse modes/flags, resolve the session service identity, forward an
    // intent to an existing owner, or start the GUI in server mode. The QML
    // engine installs the bridge and presentation context before the D-Bus
    // service is started; handlers are registered before name acquisition so
    // activation never races an unconstructed window or missing adaptor.
    // Probes and import-only modes exit without creating a window or service.
    // The final event loop runs until the accepted close path quits it.
    vb::host::trace("entry");
    const QStringList args = [&] {
        QStringList out;
        for (int i = 1; i < argc; i++)
            out.append(QString::fromLocal8Bit(argv[i]));
        return out;
    }();

    QStringList files;
    bool toggleFlag = false;
    bool closeFlag = false;
    bool newFlag = false;
    bool serverMode = false;
    bool toolMode = false;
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
        else if (arg == QStringLiteral("--vb-precompile") || arg == QStringLiteral("--probe")) {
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
    } else if (newFlag) {
        intent.verb = LaunchIntent::Verb::ActivateAction;
        intent.action = QStringLiteral("new");
    } else if (!files.isEmpty()) {
        intent.verb = LaunchIntent::Verb::Open;
        for (const QString &file : files)
            intent.uris.append(vb::session::uriForArgument(file));
    }
    if (!serverMode && !toolMode) {
        const ForwardResult forwarded =
            vb::session::forwardIntent(busName(), objectPath(), intent);
        if (forwarded.status == ForwardResult::Status::Delivered) {
            if (closeFlag)
                std::printf("KV graceful_close=%s\n", qPrintable(forwarded.reply));
            return 0;
        }
        if (forwarded.status == ForwardResult::Status::Failed) {
            std::fprintf(stderr, "vb-app-document-viewer: %s\n", qPrintable(forwarded.error));
            return 4;
        }
        if (closeFlag)
            return 0;
    }

    const Paths paths = resolvePaths();
    QDir().mkpath(paths.appStateDir);

    QLibrary enginePlugin;
    QObject *bridge = nullptr;
    DestroyBridgeFn destroyBridge = nullptr;

    vb::host::AppSpec spec;
    spec.desktopFileName = busName();
    spec.protocol = 1;
    QStringList importPaths;
    const QString bundleDir = vb::host::bundleQmlDir();
    if (!bundleDir.isEmpty()) {
        importPaths.append(bundleDir);
    } else {
        const QString exe = QFileInfo(QStringLiteral("/proc/self/exe")).canonicalFilePath();
        const QString devDir = QFileInfo(exe).absolutePath() + QStringLiteral("/../../src/ui-kit");
        const QString clean = QDir::cleanPath(devDir);
        if (QFileInfo(clean).isDir())
            importPaths.append(clean);
    }
    const QString qtQmlDir = QLibraryInfo::path(QLibraryInfo::Qml2ImportsPath);
    if (!qtQmlDir.isEmpty() && !importPaths.contains(qtQmlDir))
        importPaths.append(qtQmlDir);
    if (!importPaths.isEmpty())
        spec.importPaths = importPaths;

    const int result = vb::host::run(argc, argv, spec, [&](QQmlApplicationEngine &engine) {
        vb::host::trace("engine-created");
        QQmlContext *ctx = engine.rootContext();
        ctx->setContextProperty(QStringLiteral("documentViewerStatePath"), paths.stateFile);
        ctx->setContextProperty(QStringLiteral("documentViewerSessionPath"), paths.sessionFile);
        ctx->setContextProperty(QStringLiteral("documentViewerEngineError"), QString());

        SetRootFn setEngineRoot = nullptr;
        enginePlugin.setFileName(enginePluginPath());
        if (!enginePlugin.load()) {
            std::fprintf(stderr, "vb-app-document-viewer: engine plugin load failed: %s\n",
                         qPrintable(enginePlugin.errorString()));
        } else {
            const auto createBridge = reinterpret_cast<CreateBridgeFn>(
                enginePlugin.resolve("vb_document_viewer_create_bridge"));
            const auto attachEngine = reinterpret_cast<AttachEngineFn>(
                enginePlugin.resolve("vb_document_viewer_attach"));
            setEngineRoot = reinterpret_cast<SetRootFn>(
                enginePlugin.resolve("vb_document_viewer_set_root"));
            destroyBridge = reinterpret_cast<DestroyBridgeFn>(
                enginePlugin.resolve("vb_document_viewer_destroy_bridge"));
            if (createBridge == nullptr || attachEngine == nullptr || setEngineRoot == nullptr
                || destroyBridge == nullptr) {
                std::fprintf(stderr, "vb-app-document-viewer: engine plugin is incomplete\n");
            } else {
                bridge = createBridge(paths.stateFile.toLocal8Bit().constData(),
                                      paths.sessionFile.toLocal8Bit().constData());
                if (bridge == nullptr) {
                    std::fprintf(stderr,
                                 "vb-app-document-viewer: engine failed to create its bridge\n");
                } else {
                    attachEngine(bridge, &engine);
                }
            }
        }
        if (bridge == nullptr) {
            const QString engineError = QStringLiteral(
                "Document Viewer cannot open documents because MuPDF is not installed.\n\n"
                "Install the mupdf package, then start Document Viewer again.");
            ctx->setContextProperty(QStringLiteral("vbDocumentViewer"), QVariant());
            ctx->setContextProperty(QStringLiteral("documentViewerEngineError"), engineError);
        } else {
            ctx->setContextProperty(QStringLiteral("vbDocumentViewer"), bridge);
        }

        vb::session::SessionService service;
        service.appControl()->setIdentity(busName(), QStringLiteral("1"));
        QObject *rootObject = nullptr;
        const bool busConnected = QDBusConnection::sessionBus().isConnected();
        if (!busConnected && serverMode)
            return 1;

        const QString qmlRoot = importPaths.isEmpty()
            ? QString()
            : importPaths.first() + QStringLiteral("/DocumentViewer/DocumentViewerController.qml");
        if (qmlRoot.isEmpty() || !QFileInfo::exists(qmlRoot)) {
            std::fprintf(stderr, "vb-app-document-viewer: Document Viewer QML not found (looked for %s)\n",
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
            std::fprintf(stderr, "vb-app-document-viewer: failed to load %s\n", qPrintable(qmlRoot));
            return 2;
        }
        rootObject = engine.rootObjects().first();
        vb::host::trace("root-loaded");
        if (bridge != nullptr && setEngineRoot != nullptr)
            setEngineRoot(bridge, rootObject);

        bool intentSeen = false;
        const auto present = [&]() {
            intentSeen = true;
            (void)invokeRootBool(rootObject, "presentWindow");
        };
        const auto open = [&](const QStringList &uris) {
            intentSeen = true;
            if (!uris.isEmpty())
                invokeRootVoid(rootObject, "documentViewerOpenUris", QVariant(uris));
            else
                present();
        };
        const auto runAction = [&](const QString &action, const QVariantList &params) {
            intentSeen = true;
            if (action == QStringLiteral("new")) {
                (void)invokeRootBool(rootObject, "documentViewerNew");
            } else if (action == QStringLiteral("openPath") && !params.isEmpty()) {
                invokeRootVoid(rootObject, "documentViewerOpenUri", params.first().toString());
            } else if (action == QStringLiteral("present")) {
                present();
            }
        };

        if (busConnected) {
            service.appControl()->setStatusProvider([rootObject]() {
                const QVariantMap map = invokeRootMap(rootObject, "documentViewerStatus");
                vb::session::AppControlStatus status;
                status.id = busName();
                status.version = QStringLiteral("1");
                status.windows = map.value(QStringLiteral("windows"), 0).toInt();
                status.visible = map.value(QStringLiteral("visible"), false).toBool();
                status.busy = map.value(QStringLiteral("busy"), false).toBool();
                status.dirty = map.value(QStringLiteral("dirty"), false).toBool();
                status.detail = QStringLiteral("pid=%1 path=%2 engine=mupdf windows=%3")
                                    .arg(int(::getpid()))
                                    .arg(map.value(QStringLiteral("path")).toString())
                                    .arg(status.windows);
                return status;
            });
            service.appControl()->setToggleHandler([&]() {
                intentSeen = true;
                return invokeRootString(rootObject, "documentViewerToggle");
            });
            service.appControl()->setGracefulCloseHandler([&]() {
                intentSeen = true;
                return invokeRootString(rootObject, "documentViewerGracefulClose");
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
                             "vb-app-document-viewer: session service unavailable; running without it\n");
            }
            if (service.isStarted())
                vb::host::trace("name-owned");
        }

        if (serverMode) {
            QTimer::singleShot(10000, &engine, [&, rootObject] {
                if (intentSeen)
                    return;
                const QVariantMap state = invokeRootMap(rootObject, "documentViewerStatus");
                if (state.value(QStringLiteral("windows")).toInt() == 0
                    && !state.value(QStringLiteral("busy")).toBool())
                    QCoreApplication::quit();
            });
        } else if (intent.verb == LaunchIntent::Verb::Open && !intent.uris.isEmpty()) {
            open(intent.uris);
        } else if (intent.verb == LaunchIntent::Verb::Toggle) {
            intentSeen = true;
            (void)invokeRootString(rootObject, "documentViewerToggle");
        } else if (intent.verb == LaunchIntent::Verb::ActivateAction) {
            runAction(intent.action, intent.parameters);
        } else {
            present();
        }

        vb::host::trace("ready(1)");
        if (bridge != nullptr && bridge->property("quitRequested").toBool())
            return 0;
        return QGuiApplication::exec();
    });
    if (bridge != nullptr && destroyBridge != nullptr)
        destroyBridge(bridge);
    return result;
}
