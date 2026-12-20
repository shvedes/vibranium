#include "service.h"

#include <vb/image/image.h>
#include <vb/ipc/jsonchannel.h>

#include <QCoreApplication>
#include <QJsonArray>
#include <QSocketNotifier>

#include <csignal>
#include <fcntl.h>
#include <cstdio>
#include <cstring>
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

// vb-app-mpd-player: the MPD Player backend (protocol 1).
//
// One Qt event thread owns stdin/stdout (the shared JSON-lines IPC library),
// both MPD connections (main + idle, inside vb::mpd::Client) and the
// artwork/lyrics resolution. Nothing blocks on a socket: every MPD reply,
// idle wakeup and LRCLIB fetch completes through a callback on this thread.
// The executable spawns no process and speaks to nothing but the configured
// MPD endpoint and lrclib.net.
//
// There is no in-flight work an update must not discard: artwork and
// lyrics resolve into caches, playback lives in the daemon. `--cache-dir`
// is a test seam for the artwork cache.
int main(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("vb-app-mpd-player"));
    app.setApplicationVersion(QStringLiteral("1.0"));

    QString cacheDir;
    // `--cache-dir` takes a value, so a match consumes two arguments. The
    // index is advanced in one place per iteration instead of being bumped
    // inside the body.
    int argIndex = 1;
    while (argIndex < argc) {
        if (std::strcmp(argv[argIndex], "--cache-dir") == 0 && argIndex + 1 < argc) {
            cacheDir = QString::fromUtf8(argv[argIndex + 1]);
            argIndex += 2;
        } else {
            ++argIndex;
        }
    }

    if (::pipe2(signalPipe, O_CLOEXEC | O_NONBLOCK) != 0)
        return 1;
    std::signal(SIGINT, handleSignal);
    std::signal(SIGTERM, handleSignal);
    std::signal(SIGPIPE, SIG_IGN);

    // Deliberate libvips policy for this process: one evaluation thread
    // per worker job; pool sizes in Service provide the parallelism. Set
    // before Service construction.
    vb::image::configure(1, 64);

    vb::ipc::JsonChannel channel;
    if (!channel.valid())
        return 1;

    vb::mpd::Service service;
    if (!cacheDir.isEmpty())
        service.setCacheDir(cacheDir);

    service.setResponder([&](QJsonValue id, vb::ipc::Reply reply) {
        channel.send(reply.frame(id));
        if (service.shutdownRequested())
            channel.finish();
    });
    service.setDrained([&] { channel.finish(); });
    service.setQueueLibraryResponder([&](QJsonValue id, vb::mpd::QueueLibraryReply reply) {
        channel.send(vb::mpd::queueLibraryReplyToReply(reply).frame(id));
        if (service.shutdownRequested())
            channel.finish();
    });
    service.setLibraryEventSink([&](const vb::mpd::MpdLibraryStatus &status) {
        channel.sendEvent(vb::mpd::libraryEventToJsonObject(status));
    });
    service.setEventSink([&](const QJsonObject &event) {
        const QString kind = event.value(QStringLiteral("event")).toString();
        if (kind == QLatin1String("changed"))
            channel.sendEvent(event, vb::ipc::JsonChannel::EventDelivery::Latest,
                              QStringLiteral("changed"));
        else
            channel.sendEvent(event);
    });
    channel.received = [&](QJsonObject request, qsizetype) {
        const QJsonValue id = request.value(QStringLiteral("id"));
        if (vb::mpd::isQueueLibraryCommand(request.value(QStringLiteral("cmd")).toString())) {
            const vb::mpd::QueueLibraryRequest typed = vb::mpd::queueLibraryRequestFromJson(request);
            const vb::mpd::QueueLibraryReply reply = service.handleQueueLibrary(typed, id);
            if (reply.pending)
                return;
            channel.send(vb::mpd::queueLibraryReplyToReply(reply).frame(id));
            if (service.shutdownRequested())
                channel.finish();
            return;
        }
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
         QJsonArray{QStringLiteral("ping"), QStringLiteral("shutdown"), QStringLiteral("configure"),
                    QStringLiteral("disconnect"), QStringLiteral("reconnect"), QStringLiteral("snapshot"),
                    QStringLiteral("play"), QStringLiteral("pause"), QStringLiteral("stop"),
                    QStringLiteral("next"), QStringLiteral("previous"), QStringLiteral("seekCur"),
                    QStringLiteral("seekId"), QStringLiteral("playPos"), QStringLiteral("playId"),
                    QStringLiteral("setVolume"), QStringLiteral("setRepeat"), QStringLiteral("setRandom"),
                    QStringLiteral("setSingle"), QStringLiteral("setConsume"), QStringLiteral("setCrossfade"),
                    QStringLiteral("setMixRampDb"), QStringLiteral("setMixRampDelay"),
                    QStringLiteral("setReplayGainMode"), QStringLiteral("setReplayGainPreamp"),
                    QStringLiteral("setReplayGainMissingPreamp"), QStringLiteral("playlist"),
                    QStringLiteral("playlistId"), QStringLiteral("add"), QStringLiteral("addId"),
                    QStringLiteral("insert"), QStringLiteral("insertId"), QStringLiteral("deleteAt"),
                    QStringLiteral("deleteId"), QStringLiteral("movePos"), QStringLiteral("moveId"),
                    QStringLiteral("swapId"), QStringLiteral("clearQueue"), QStringLiteral("shuffleQueue"),
                    QStringLiteral("addTag"), QStringLiteral("clearTag"), QStringLiteral("search"),
                    QStringLiteral("find"), QStringLiteral("searchExpression"), QStringLiteral("libraryTracks"),
                    QStringLiteral("libraryList"), QStringLiteral("lsinfo"), QStringLiteral("count"),
                    QStringLiteral("updateDatabase"), QStringLiteral("rescanDatabase"),
                    QStringLiteral("listPlaylists"), QStringLiteral("listPlaylist"),
                    QStringLiteral("loadPlaylist"), QStringLiteral("savePlaylist"),
                    QStringLiteral("renamePlaylist"), QStringLiteral("deletePlaylist"),
                    QStringLiteral("outputs"), QStringLiteral("enableOutput"), QStringLiteral("disableOutput"),
                    QStringLiteral("toggleOutput"), QStringLiteral("setOutputName"), QStringLiteral("partitions"),
                    QStringLiteral("newPartition"), QStringLiteral("deletePartition"),
                    QStringLiteral("switchPartition"), QStringLiteral("neighbors"), QStringLiteral("mounts"),
                    QStringLiteral("mount"), QStringLiteral("unmount"), QStringLiteral("channels"),
                    QStringLiteral("sendMessage"), QStringLiteral("readMessages"), QStringLiteral("stickerGet"),
                    QStringLiteral("stickerSet"), QStringLiteral("stickerDelete"), QStringLiteral("stickerList"),
                    QStringLiteral("stickerFind"), QStringLiteral("stats"), QStringLiteral("serverInfo"),
                    QStringLiteral("artwork"), QStringLiteral("artworkForAlbum"), QStringLiteral("lyrics"),
                     QStringLiteral("playlistChanges"), QStringLiteral("searchAdd"),
                     QStringLiteral("addMany"), QStringLiteral("recentTracks"), QStringLiteral("recentlyPlayed"), QStringLiteral("artistBanner"),
                     QStringLiteral("cancelRead"),
                    QStringLiteral("rawCommand")}},
    });

    const int result = app.exec();
    std::signal(SIGINT, SIG_DFL);
    std::signal(SIGTERM, SIG_DFL);
    ::close(signalPipe[0]);
    ::close(signalPipe[1]);
    return result;
}
