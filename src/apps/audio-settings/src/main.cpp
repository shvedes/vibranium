#include "service.h"

#include <vb/ipc/jsonchannel.h>

#include <QCoreApplication>
#include <QJsonArray>
#include <QJsonObject>
#include <QSocketNotifier>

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

} // namespace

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

    service.setResponder([&](QJsonValue id, const vb::ipc::Reply &reply) {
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
