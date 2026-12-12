#include "controlservice.h"
#include "dispatcher.h"

#include <vb/ipc/jsonchannel.h>

#include <QCoreApplication>
#include <QJsonArray>
#include <QSocketNotifier>

#include <cerrno>
#include <csignal>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <unistd.h>

int runPreviewWorker(int argc, char **argv);
int runImageWorker(int argc, char **argv);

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

// vb-media-player: the Media Player's native backend. One executable:
// the JSON-Lines service (default), or a supervised worker mode
// (--preview-worker / --image-worker) this process spawns for codec and
// composition work that must be killable and resource-bounded.
int main(int argc, char **argv)
{
    if (argc > 1 && std::strcmp(argv[1], "--preview-worker") == 0)
        return runPreviewWorker(argc, argv);
    if (argc > 1 && std::strcmp(argv[1], "--image-worker") == 0)
        return runImageWorker(argc, argv);

    QCoreApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("vb-media-player"));
    app.setApplicationVersion(QStringLiteral("1.0"));

    if (argc > 1 && std::strcmp(argv[1], "--ping") == 0) {
        if (ControlServer::ping() != 0)
            std::printf("idle\n");
        return 0;
    }

    const bool control = argc > 1 && std::strcmp(argv[1], "--control") == 0;

    if (::pipe2(signalPipe, O_CLOEXEC | O_NONBLOCK) != 0)
        return 1;
    std::signal(SIGINT, handleSignal);
    std::signal(SIGTERM, handleSignal);
    std::signal(SIGPIPE, SIG_IGN);

    vb::ipc::JsonChannel channel;
    if (!channel.valid())
        return 1;

    Dispatcher dispatcher(&channel);
    dispatcher.setQuitHook([&app] { app.quit(); });
    ControlServer controlServer(control ? ControlServer::socketPath() : QString(),
                                [&dispatcher] {
        const QString detail = dispatcher.busyDetail();
        return QJsonObject{{QStringLiteral("busy"), dispatcher.busy()},
                           {QStringLiteral("detail"), detail}};
    });
    channel.received = [&dispatcher](QJsonObject request, qsizetype) {
        dispatcher.handle(std::move(request));
    };
    channel.eof = [&dispatcher] { dispatcher.requestEof(); };
    channel.drained = [&app] { app.quit(); };
    channel.disconnected = [&app] { app.quit(); };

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
         QJsonArray{QStringLiteral("ping"), QStringLiteral("shutdown"),
                     QStringLiteral("setState"), QStringLiteral("cancel"),
                     QStringLiteral("probe"), QStringLiteral("probeFull"),
                     QStringLiteral("statPath"),
                     QStringLiteral("artwork"), QStringLiteral("previewStill"),
                     QStringLiteral("previewExact"),
                     QStringLiteral("previewStrip"), QStringLiteral("previewOverview"),
                     QStringLiteral("mprisPublish"), QStringLiteral("cacheInfo"),
                     QStringLiteral("imageInfo"), QStringLiteral("imageThumb"),
                     QStringLiteral("imagePreview"), QStringLiteral("imageTile"),
                     QStringLiteral("cacheClear"), QStringLiteral("composeExport"),
                     QStringLiteral("exportBegin"), QStringLiteral("exportChunk"),
                     QStringLiteral("exportCommit"), QStringLiteral("exportAbort"),
                     QStringLiteral("encodeTrim")}},
    });

    const int result = app.exec();
    std::signal(SIGINT, SIG_DFL);
    std::signal(SIGTERM, SIG_DFL);
    ::close(signalPipe[0]);
    ::close(signalPipe[1]);
    return result;
}
