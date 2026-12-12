#include "portalservice.h"
#include "portaltypes.h"
#include "shellbridge.h"

#include <QCoreApplication>
#include <QDBusConnection>
#include <csignal>
#include <unistd.h>

// vb-file-picker-portal: the XDG FileChooser portal backend.
//
// It owns exactly two things: the org.freedesktop.impl.portal.FileChooser
// D-Bus interface behind xdg-desktop-portal, and a private Unix socket the
// running Vibranium shell connects to for presentation. It keeps no
// filesystem state of its own: listing, metadata, thumbnails and mutations
// all belong to vb-file-manager, which the shell drives for the picker the
// same way it drives it for the File Manager window (in its own process).
//
// D-Bus activation starts this process on demand; after an idle stretch
// with no pending request it exits and the next portal call starts it again.

namespace {

void quitOnSignal(int)
{
    QCoreApplication::quit();
}

} // namespace

int main(int argc, char *argv[])
{
    // --ping is a client mode for vb-update's busy guard: it asks the
    // running service (if any) whether a request is pending and prints
    // idle/busy. It must never start a service of its own.
    for (int i = 1; i < argc; ++i) {
        if (qstrcmp(argv[i], "--ping") == 0) {
            QCoreApplication pingApp(argc, argv);
            return ShellBridge::pingService();
        }
    }

    QCoreApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("vb-file-picker-portal"));
    app.setOrganizationName(QStringLiteral("vibranium"));
    registerPortalTypes();

    struct sigaction action;
    action.sa_handler = quitOnSignal;
    sigemptyset(&action.sa_mask);
    action.sa_flags = 0;
    sigaction(SIGTERM, &action, nullptr);
    sigaction(SIGINT, &action, nullptr);
    signal(SIGPIPE, SIG_IGN);

    ShellBridge bridge;
    PortalService service(&bridge);
    // The service is the sole arbiter of idle shutdown: it emits finished
    // only when nothing is pending, queued, presented or awaiting the
    // shell. Wiring the bridge timer straight to quit here would kill a
    // presented dialog at the idle boundary regardless.
    QObject::connect(&service, &PortalService::finished, &app, &QCoreApplication::quit);

    // Own the bus name first: a second instance must fail there, before
    // it touches the first instance's socket path.
    if (!service.registerOnBus())
        return 1;
    if (!bridge.listen())
        return 1;

    qInfo("file-picker portal: listening on %s", qPrintable(ShellBridge::socketPath()));
    return app.exec();
}
