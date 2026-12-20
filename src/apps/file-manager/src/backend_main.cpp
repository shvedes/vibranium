#include "backend_main.h"

#include "dispatcher.h"
#include "fsbackend.h"
#include "jsonchannel.h"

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

// Headless stdio backend: speaks the protocol-1 JSON-lines transport the
// picker portal's FilePickerBackend drives. The File Manager GUI hosts its
// backend in-process and never calls this entry; --vb-backend is used by
// the picker portal, and the test harness uses the same implementation.
int fileManagerBackendMain(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("vb-app-file-manager"));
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
    FsBackend backend(
        [&](QJsonObject event) {
            QMetaObject::invokeMethod(&app, [&channel, &outputBlocked, event = std::move(event)]() mutable {
                const QString kind = event.value(QStringLiteral("event")).toString();
                using Delivery = JsonChannel::EventDelivery;
                if (kind == QLatin1String("progress"))
                    channel.sendEvent(event, Delivery::DropWhenBlocked);
                else
                    channel.sendEvent(event, Delivery::Latest,
                                      kind + QLatin1Char(':') + event.value(QStringLiteral("path")).toString());
            }, Qt::QueuedConnection);
        },
        [&](const ListingServiceEvent &event) {
            QJsonObject object = listingServiceEventToJsonObject(event);
            QMetaObject::invokeMethod(&app, [&channel, &outputBlocked, object = std::move(object)]() mutable {
                const QString kind = object.value(QStringLiteral("event")).toString();
                using Delivery = JsonChannel::EventDelivery;
                // Latest can replace earlier batches for this folder while the
                // pipe is backed up. A full invalidation covers all of them.
                if (outputBlocked && kind == QLatin1String("changed")) {
                    object.remove(QStringLiteral("entries"));
                    object.remove(QStringLiteral("removed"));
                }
                channel.sendEvent(object, Delivery::Latest,
                                  kind + QLatin1Char(':') + object.value(QStringLiteral("path")).toString());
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

    QSocketNotifier signalNotifier(signalPipe[0], QSocketNotifier::Read);
    channel.disconnected = [&] {
        signalNotifier.setEnabled(false);
        channel.abort();
        dispatcher.stop();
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
