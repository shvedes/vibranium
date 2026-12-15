#include "service.h"

#include <QFileInfo>

#include <vb/ipc/jsonchannel.h>

#include <QCoreApplication>
#include <QDir>
#include <QJsonArray>
#include <QSocketNotifier>
#include <QStandardPaths>
#include <QTimer>

#include <csignal>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#ifdef __GLIBC__
#include <malloc.h>
#endif
#include <memory>
#include <sys/stat.h>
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

QString stateDirFor(const QString &overrideDir)
{
    if (!overrideDir.isEmpty())
        return overrideDir;
    const QString env = qEnvironmentVariable("VB_YT_MUSIC_STATE_DIR");
    if (!env.isEmpty())
        return env;
    const QString generic =
        QStandardPaths::writableLocation(QStandardPaths::StandardLocation::GenericStateLocation);
    if (!generic.isEmpty())
        return QDir(generic).filePath(QStringLiteral("vibranium/yt-music"));
    const QString home = qEnvironmentVariable("HOME");
    return home + QStringLiteral("/.local/state/vibranium/yt-music");
}

QString cacheDirFor(const QString &overrideDir)
{
    if (!overrideDir.isEmpty())
        return overrideDir;
    const QString env = qEnvironmentVariable("VB_YT_MUSIC_CACHE_DIR");
    if (!env.isEmpty())
        return env;
    const QString generic = QStandardPaths::writableLocation(
        QStandardPaths::StandardLocation::GenericCacheLocation);
    if (!generic.isEmpty())
        return QDir(generic).filePath(QStringLiteral("vibranium/yt-music"));
    const QString home = qEnvironmentVariable("HOME");
    return home + QStringLiteral("/.cache/vibranium/yt-music");
}

} // namespace

// vb-yt-music: YouTube Music backend (protocol 1).
//
// stdout/stdin carry the shared JSON-Lines transport for the shell's
// child process (the vb-native validation probe speaks this), and the
// service additionally listens on a private Unix socket
// ($XDG_RUNTIME_DIR/vibranium/yt-music.sock) for reconnectable
// clients. stdin EOF ends the process only when no socket client is
// attached and playback is not active — background playback survives
// frontend loss, and `--socket-only` runs it as a standalone service.
int main(int argc, char **argv)
{
#ifdef __GLIBC__
    // glibc gives every thread that allocates its own arena (up to 8 per
    // core), and each arena keeps its own free memory. This process has
    // ~17 threads with a low allocation rate, so two arenas cost no
    // measurable contention and stop free memory being spread over many.
    mallopt(M_ARENA_MAX, 2);
#endif
    QString stateOverride;
    QString cacheOverride;
    bool socketOnly = false;
    bool daemonize = false;
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--state-dir") == 0 && i + 1 < argc)
            stateOverride = QString::fromUtf8(argv[++i]);
        else if (std::strcmp(argv[i], "--cache-dir") == 0 && i + 1 < argc)
            cacheOverride = QString::fromUtf8(argv[++i]);
        else if (std::strcmp(argv[i], "--socket-only") == 0)
            socketOnly = true;
        else if (std::strcmp(argv[i], "--daemonize") == 0)
            daemonize = true;
        // "--control" accepted for parity with the other backends.
    }

    if (daemonize) {
        // Independent production service: detach into its own session
        // so terminating the shell (or this launcher) cannot take
        // playback down. The parent exits at once; the frontend
        // connects to the socket the child owns. A second launch
        // while one is live forks a child that fails to bind the
        // socket and exits nonzero — the parent still exits 0, so
        // activation is idempotent and single-instance by construction.
        const pid_t pid = ::fork();
        if (pid < 0)
            return 1;
        if (pid > 0)
            return 0;
        if (::setsid() < 0)
            _exit(1);
        std::signal(SIGHUP, SIG_IGN);
        socketOnly = true;
        const int devnull = ::open("/dev/null", O_RDWR);
        if (devnull < 0 || ::dup2(devnull, STDIN_FILENO) < 0
            || ::dup2(devnull, STDOUT_FILENO) < 0 || ::dup2(devnull, STDERR_FILENO) < 0)
            _exit(1);
        if (devnull > 2)
            ::close(devnull);
    }
    // Establish the process/session boundary before Qt initializes its dispatcher.
    QCoreApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("vb-yt-music"));
    app.setApplicationVersion(QStringLiteral("1.0"));
    ::umask(0077);
    if (::pipe2(signalPipe, O_CLOEXEC | O_NONBLOCK) != 0)
        return 1;
    std::signal(SIGINT, handleSignal);
    std::signal(SIGTERM, handleSignal);
    std::signal(SIGPIPE, SIG_IGN);

    const QString stateDir = stateDirFor(stateOverride);
    const QString cacheDir = cacheDirFor(cacheOverride);
    QDir().mkpath(stateDir);
    QDir().mkpath(cacheDir);

    // Deliberate libvips policy for this process (read by vb::image at
    // first use): one evaluation thread per worker job; pool sizes in
    // ArtworkCache provide the parallelism. Set before Service
    // construction so no probe/thumbnail can initialise libvips first.
    qputenv("VB_IMAGE_CONCURRENCY", "1");
    // Every artwork job thumbnails a uniquely named temp file once, and
    // the disk cache stops it from ever being derived again. A libvips
    // operation-cache hit is only possible between the edge sizes of
    // one job (one small JPEG decode saved); afterwards the entries are
    // dead but still pin their images (a 1200 px cover is ~4 MiB).
    qputenv("VB_IMAGE_CACHE_MIB", "0");

    std::unique_ptr<vb::ipc::JsonChannel> channel;
    vb::ytmusic::Service service(stateDir, cacheDir);
    bool stdoutBlocked = false;
    bool keepSocketGrace = false;
    auto stopStdout = [&] {
        service.stdoutDisconnected();
        if (channel)
            channel->abort();
        const QString state = service.snapshot().value(QStringLiteral("state")).toString();
        if (service.socketClientCount() == 0 && state != QLatin1String("playing")
            && state != QLatin1String("buffering") && state != QLatin1String("resolving")
            && state != QLatin1String("seeking"))
            app.quit();
    };
    QObject::connect(&service, &vb::ytmusic::Service::quitRequested, &app, [&] {
        keepSocketGrace = service.socketClientCount() > 0;
        // A shutdown command queues its reply in the dispatch turn.
        // This is the upper bound for peers that cannot drain.
        QTimer::singleShot(50, &app, &QCoreApplication::quit);
        if (channel)
            channel->finish();
        else if (!keepSocketGrace)
            app.quit();
    }, Qt::QueuedConnection);

    QSocketNotifier signalNotifier(signalPipe[0], QSocketNotifier::Read);
    QObject::connect(&signalNotifier, &QSocketNotifier::activated, &app, [&] {
        signalNotifier.setEnabled(false);
        if (channel)
            channel->abort();
        app.quit();
    });

    QObject::connect(&service, &vb::ytmusic::Service::ready, &app, [&] {
        if (socketOnly)
            return;
        channel = std::make_unique<vb::ipc::JsonChannel>();
        if (!channel->valid()) {
            app.exit(1);
            return;
        }
        // The shared channel pauses input at its high water mark.
        // Drop publications while blocked and terminate the stdio peer
        // if asynchronous replies would add to that backlog.
        service.setStdoutSender([&](const QByteArray &bytes) {
            if (!stdoutBlocked)
                channel->send(bytes);
        });
        channel->pressureChanged = [&](bool blocked) { stdoutBlocked = blocked; };
        channel->disconnected = stopStdout;
        channel->drained = [&] {
            if (!keepSocketGrace)
                app.quit();
        };
        channel->eof = [&] {
            service.stdoutDisconnected();
            const QString state = service.snapshot().value(QStringLiteral("state")).toString();
            if (service.socketClientCount() == 0 && state != QLatin1String("playing")
                && state != QLatin1String("buffering") && state != QLatin1String("resolving")
                && state != QLatin1String("seeking"))
                channel->finish();
        };
        const auto sendReply = [&](const QByteArray &bytes) {
            if (stdoutBlocked)
                stopStdout();
            else
                channel->send(bytes);
        };
        channel->received = [&, sendReply](QJsonObject request, qsizetype) {
            const vb::ipc::Reply reply = service.handle(request, sendReply, QStringLiteral("stdout"));
            if (!reply.isEmpty())
                sendReply(reply.frame(request.value(QStringLiteral("id"))));
        };
        channel->sendEvent({
        {QStringLiteral("event"), QStringLiteral("ready")},
        {QStringLiteral("protocol"), 1},
        {QStringLiteral("version"), QStringLiteral("1.0")},
        {QStringLiteral("pid"), double(::getpid())},
        {QStringLiteral("socketPath"), service.socketPath()},
        {QStringLiteral("commands"),
         QJsonArray{QStringLiteral("ping"), QStringLiteral("shutdown"),
                    QStringLiteral("clientAttached"), QStringLiteral("clientDetached"),
                    QStringLiteral("snapshot"), QStringLiteral("diagnostics"),
                    QStringLiteral("play"), QStringLiteral("pause"),
                    QStringLiteral("togglePlay"), QStringLiteral("stop"),
                    QStringLiteral("next"), QStringLiteral("previous"),
                    QStringLiteral("seek"), QStringLiteral("setVolume"),
                    QStringLiteral("setShuffle"), QStringLiteral("setRepeat"),
                    QStringLiteral("playTracks"), QStringLiteral("playCollection"),
                    QStringLiteral("playQueueEntry"),
                    QStringLiteral("queueAppend"), QStringLiteral("queuePlayNext"),
                    QStringLiteral("queueRemove"), QStringLiteral("queueMove"),
                    QStringLiteral("queueClear"), QStringLiteral("queueWindow"),
                    QStringLiteral("playUrl"), QStringLiteral("browse"), QStringLiteral("resolveUri"),
                    QStringLiteral("artwork"), QStringLiteral("settingsGet"),
                    QStringLiteral("settingsSet"), QStringLiteral("cacheClear"),
                    QStringLiteral("cancelRead")}},
    });

    });
    service.begin(socketOnly);
    if (socketOnly && !service.socketListening()) {
        std::fprintf(stderr, "vb-yt-music: socket service already running or unavailable\n");
        return 3;
    }
    if (daemonize) // the launch path as invoked (current/...), and the build actually running
        service.setDaemonContext(QString::fromLocal8Bit(argv[0]),
                                 QFileInfo(QStringLiteral("/proc/self/exe")).canonicalFilePath());
    return app.exec();
}
