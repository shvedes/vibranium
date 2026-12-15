#include "controlservice.h"
#include "dispatcher.h"
#include "filemanager1service.h"
#include "fsbackend.h"
#include "jsonchannel.h"
#include "thumbnaildecoder.h"
#include "thumbnailwire.h"

#include <QCoreApplication>

#include <cerrno>
#include <csignal>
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

int main(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("vb-file-manager"));
    if (argc > 1 && std::strcmp(argv[1], ThumbnailWire::workerOption) == 0)
        return runThumbnailWorker(argc, argv);
    if (argc > 1 && std::strcmp(argv[1], "--filemanager1") == 0)
        return runFileManager1Service();
    if (argc > 1 && std::strcmp(argv[1], "--ping") == 0)
        return ControlServer::ping();

    const bool control = argc > 1 && std::strcmp(argv[1], "--control") == 0;
    app.setApplicationVersion(QStringLiteral("1.0"));

    if (::pipe2(signalPipe, O_CLOEXEC | O_NONBLOCK) != 0)
        return 1;
    std::signal(SIGINT, handleSignal);
    std::signal(SIGTERM, handleSignal);
    std::signal(SIGPIPE, SIG_IGN);

    JsonChannel channel;
    if (!channel.valid())
        return 1;
    bool outputBlocked = false;
    FsBackend backend([&](QJsonObject event) {
        QMetaObject::invokeMethod(&app, [&channel, &outputBlocked, event = std::move(event)]() mutable {
            const QString kind = event.value(QStringLiteral("event")).toString();
            using Delivery = JsonChannel::EventDelivery;
            // Latest can replace earlier batches for this folder while the
            // pipe is backed up. A full invalidation covers all of them.
            if (outputBlocked && kind == QLatin1String("changed")) {
                event.remove(QStringLiteral("entries"));
                event.remove(QStringLiteral("removed"));
            }
            if (kind == QLatin1String("progress"))
                channel.sendEvent(event, Delivery::DropWhenBlocked);
            else
                channel.sendEvent(event, Delivery::Latest,
                                  kind + QLatin1Char(':') + event.value(QStringLiteral("path")).toString());
        }, Qt::QueuedConnection);
    });
    Dispatcher dispatcher(backend, [&](QByteArray line) { channel.send(std::move(line)); },
                          [&] { channel.finish(); });
    channel.received = [&](QJsonObject request, qsizetype bytes) {
        dispatcher.submit(std::move(request), bytes);
    };
    channel.eof = [&] { dispatcher.finishInput(); };
    channel.drained = [&] { app.quit(); };
    channel.pressureChanged = [&](bool blocked) {
        outputBlocked = blocked;
        dispatcher.setOutputBlocked(blocked);
    };

    ControlServer controlServer(control ? ControlServer::socketPath() : QString(),
                               [&dispatcher] { return dispatcher.activity(); });

    QSocketNotifier signalNotifier(signalPipe[0], QSocketNotifier::Read);
    channel.disconnected = [&] {
        signalNotifier.setEnabled(false);
        channel.abort();
        dispatcher.stop();
        // A closed pipe or a SIGTERM used to leave the process alive with no
        // way to answer: aborting the channel only stopped I/O. Quit so the
        // dispatcher destructor can join its workers and the process exits.
        app.quit();
    };
    QObject::connect(&signalNotifier, &QSocketNotifier::activated, &app, channel.disconnected);

    channel.sendEvent({{"event", "ready"}, {"protocol", 1}, {"version", "1.0"},
                       {"pid", double(::getpid())},
                       {"operations", Dispatcher::operations()},
                       {"batchCancel", true},
                       {"thumbnailWorkers", dispatcher.thumbnailWorkers()}});
    const int result = app.exec();
    std::signal(SIGINT, SIG_DFL);
    std::signal(SIGTERM, SIG_DFL);
    ::close(signalPipe[0]);
    ::close(signalPipe[1]);
    return result;
}
