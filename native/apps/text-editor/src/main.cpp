#include "controlservice.h"
#include "service.h"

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

// vb-text-editor: the Text Editor's document service.
//
// One event thread owns stdin/stdout and the document map. Commands are
// handled in arrival order, so a splice sent before an analysis request is
// always applied first. The heavy work is bounded per line: validation, then
// a single pass over the document. No command blocks on another process.
int main(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("vb-text-editor"));
    app.setApplicationVersion(QStringLiteral("1.0"));

    // A standalone ping is how the updater asks whether unsaved work would be
    // lost. No reachable service means no open editor, so it reports idle.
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

    Service service;
    // Deferred writes answer from the event thread when they finish. An empty
    // reply means the request is still in flight and must not be answered now.
    service.setResponder([&](QJsonValue id, vb::ipc::Reply reply) {
        channel.send(reply.frame(id));
        if (service.shutdownRequested())
            channel.finish();
    });
    service.setDrained([&] { channel.finish(); });
    service.setEventSink([&](const QJsonObject &event) { channel.sendEvent(event); });
    ControlServer controlServer(control ? ControlServer::socketPath() : QString(), [&service] {
        return QJsonObject{{QStringLiteral("busy"), service.busy()},
                           {QStringLiteral("detail"), QStringLiteral("unsaved changes")}};
    });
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
        {QStringLiteral("protocol"), 2},
        {QStringLiteral("version"), QStringLiteral("1.0")},
        {QStringLiteral("pid"), double(::getpid())},
        {QStringLiteral("commands"),
         QJsonArray{QStringLiteral("ping"), QStringLiteral("setHistoryPath"),
                     QStringLiteral("setUndoLimit"), QStringLiteral("setAutoSave"),
                     QStringLiteral("createDoc"), QStringLiteral("open"),
                     QStringLiteral("blobBegin"), QStringLiteral("blobChunk"),
                     QStringLiteral("blobEnd"), QStringLiteral("edit"),
                     QStringLiteral("vimKey"), QStringLiteral("vimPaste"),
                     QStringLiteral("vimGet"), QStringLiteral("vimSetEnabled"),
                     QStringLiteral("undo"), QStringLiteral("redo"),
                     QStringLiteral("replaceAll"), QStringLiteral("analyse"),
                     QStringLiteral("stats"), QStringLiteral("findAll"),
                     QStringLiteral("getRange"), QStringLiteral("save"),
                     QStringLiteral("flushHistory"), QStringLiteral("conflictResolve"), QStringLiteral("setPosition"),
                     QStringLiteral("drop"), QStringLiteral("shutdown")}},
    });

    const int result = app.exec();
    std::signal(SIGINT, SIG_DFL);
    std::signal(SIGTERM, SIG_DFL);
    ::close(signalPipe[0]);
    ::close(signalPipe[1]);
    return result;
}
