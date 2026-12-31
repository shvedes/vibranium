#include "pickersession.h"
#include "portalservice.h"
#include "portaltypes.h"
#ifdef VB_TEST_HOOKS
#include "testdriver.h"
#endif

#include "vb/host/vbhost.h"

#include <QCoreApplication>
#include <QDBusConnection>
#include <QDir>
#include <QFileInfo>
#include <QGuiApplication>
#include <QLibraryInfo>
#include <QMetaObject>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QUrl>
#include <QWindow>
#include <csignal>
#include <cstdio>
#include <unistd.h>

// vb-core-file-picker-portal: the XDG FileChooser portal backend.
//
// It owns the org.freedesktop.impl.portal.FileChooser D-Bus
// interface behind xdg-desktop-portal and presents requests in its
// own QtQuick window (PickerHost.qml: the moved FilePickerWindow
// over the Common tiers, driven in-process - no shell, no bridge
// socket). Filesystem work belongs to a vb-app-file-manager child the
// picker window spawns through FilePickerBackend (Common.Io).
//
// Presentation is always the in-process window.
//
// Modes:
// vb-core-file-picker-portal the D-Bus service (activation)
// vb-core-file-picker-portal --probe readiness handshake, no display

namespace {

void quitOnSignal(int)
{
    // exit, not quit: quit tries to close every window first,
    // and the picker window vetoes close (a compositor close dismisses
    // the visit instead), which would abort the quit entirely once
    // the window has been presented. Process exit needs no window
    // close handshake.
    QCoreApplication::exit(0);
}

QString qmlRootPath()
{
    QStringList importPaths;
    const QString bundleDir = vb::host::bundleQmlDir();
    if (!bundleDir.isEmpty())
        importPaths.append(bundleDir);
    else {
        const QString exe = QFileInfo(QStringLiteral("/proc/self/exe")).canonicalFilePath();
        const QString devDir = QFileInfo(exe).absolutePath()
            + QStringLiteral("/../../src/ui-kit");
        const QString clean = QDir::cleanPath(devDir);
        if (QFileInfo(clean).isDir())
            importPaths.append(clean);
    }
    return importPaths.isEmpty() ? QString() : importPaths.first();
}

} // namespace

int main(int argc, char *argv[])
{
    const QStringList args = [&] {
        QStringList out;
        for (int i = 1; i < argc; i++)
            out.append(QString::fromLocal8Bit(argv[i]));
        return out;
    }();

    // Component probe (--probe): handled by vb::host::run before any
    // display is needed; it prints the JSON ready event vb-native
    // validation requires (see AppSpec::protocol below).

    // The platform theme probes the portal frontend synchronously
    // during QGuiApplication creation (host::run). This process is the
    // FileChooser impl the frontend activates at session start, so that
    // probe would deadlock against the frontend's activation wait until
    // the 25s D-Bus timeout. Pin generic for this process only; the
    // picker font comes from vb::host::systemFontFamily instead.
    qputenv("QT_QPA_PLATFORMTHEME", "generic");

    struct sigaction action;
    action.sa_handler = quitOnSignal;
    sigemptyset(&action.sa_mask);
    action.sa_flags = 0;
    sigaction(SIGTERM, &action, nullptr);
    sigaction(SIGINT, &action, nullptr);
    signal(SIGPIPE, SIG_IGN);

    vb::host::AppSpec spec;
    spec.desktopFileName = QStringLiteral("org.freedesktop.impl.portal.desktop.vibranium");
    // Matches COMPONENT_PROTOCOL=0 in the Makefile (not applicable):
    // the host probe handshake prints {"event": "ready", "protocol": 0}.
    spec.protocol = 0;
    spec.quitOnLastWindowClosed = false;
    QStringList importPaths;
    const QString bundleDir = qmlRootPath();
    if (!bundleDir.isEmpty())
        importPaths.append(bundleDir);
    const QString qtQmlDir = QLibraryInfo::path(QLibraryInfo::Qml2ImportsPath);
    if (!qtQmlDir.isEmpty() && !importPaths.contains(qtQmlDir))
        importPaths.append(qtQmlDir);
    if (!importPaths.isEmpty())
        spec.importPaths = importPaths;

    // PickerHost's FilePickerBackend still uses the shared backend
    // client (NativeBackend.qml) until the in-process backends land.
    // Register VbProcess before vb::host::run so --vb-precompile can
    // compile the picker roots instead of skipping them and forcing a
    // runtime compile on the first call.
    vb::host::registerProcessTypes();

    return vb::host::run(argc, argv, spec, [&](QQmlApplicationEngine &engine) {
        registerPortalTypes();

        PortalService service;
        engine.rootContext()->setContextProperty(QStringLiteral("pickerSession"),
                                                 service.pickerSession());
        // Idle exit via exit, not quit: see quitOnSignal. quit
        // would be aborted by the picker window's close veto after
        // any presented visit, leaving the process resident forever
        // with its single-shot idle timer already spent.
        QObject::connect(&service, &PortalService::finished, QGuiApplication::instance(), [] {
            QCoreApplication::exit(0);
        });

        // Own the bus name first: a second instance must fail there,
        // before touching any presenter state.
        if (!service.registerOnBus())
            return 1;

#ifdef VB_TEST_HOOKS
        const QString driverPath = qEnvironmentVariable("VB_PICKER_TEST_DRIVER");
        PortalTestDriver *driver = nullptr;
        if (!driverPath.isEmpty()) {
            driver = new PortalTestDriver(&service, service.pickerSession(), driverPath, &service);
            if (!driver->listen())
                qWarning("file-picker portal: test driver socket unavailable at %s",
                         qPrintable(driverPath));
        }
        Q_UNUSED(driver)
#endif

        const QString qmlRoot = bundleDir.isEmpty()
            ? QString()
            : bundleDir + QStringLiteral("/PickerHost.qml");
        if (qmlRoot.isEmpty() || !QFileInfo::exists(qmlRoot)) {
            std::fprintf(stderr, "vb-core-file-picker-portal: picker QML not found (looked for %s)\n",
                         qPrintable(qmlRoot));
            return 2;
        }
        QObject::connect(&engine, &QQmlApplicationEngine::warnings, &engine,
                         [](const QList<QQmlError> &warnings) {
                             for (const QQmlError &warning : warnings)
                                 std::fprintf(stderr, "QMLWARN %s\n",
                                              qPrintable(warning.toString()));
                         });
        bool loadStarted = false;
        QObject::connect(&service, &PortalService::presenterNeeded, &service, [&] {
            if (loadStarted || !service.hasPending())
                return;
            loadStarted = true;
            engine.load(QUrl::fromLocalFile(qmlRoot));
            if (engine.rootObjects().isEmpty()) {
                std::fprintf(stderr, "vb-core-file-picker-portal: failed to load %s\n",
                             qPrintable(qmlRoot));
                QCoreApplication::exit(2);
                return;
            }
            service.setPickerWindow(qobject_cast<QWindow *>(engine.rootObjects().constFirst()));
            service.presenterReady();
        }, Qt::QueuedConnection);
        return QGuiApplication::exec();
    });
}
