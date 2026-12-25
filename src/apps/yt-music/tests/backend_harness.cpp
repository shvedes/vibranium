// Test-only protocol harness for the YouTube Music Service.
// Speaks the protocol-1 JSON-Lines transport over stdin/stdout in
// isolated state/cache dirs. Contains no daemonize, detach, socket or
// process-supervision modes: production playback lives in the GUI app.

#include "service.h"

#include <vb/image/image.h>
#include <vb/ipc/jsonchannel.h>

#include <QCoreApplication>
#include <QJSEngine>
#include <QJsonDocument>
#include <QDir>
#include <QJsonArray>
#include <QJsonObject>
#include <QSocketNotifier>
#include <QTimer>

#include <csignal>
#include <cstdio>
#include <cstring>
#include <errno.h>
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

bool isPlayingState(const QString &state)
{
    return state == QLatin1String("playing") || state == QLatin1String("buffering")
        || state == QLatin1String("resolving") || state == QLatin1String("seeking");
}

} // namespace

int runBrowseParity()
{
    QJSEngine engine;
    vb::ytmusic::FixtureProvider provider;
    int cases = 0;
    int mismatches = 0;
    auto check = [&](const vb::ytmusic::BrowseRequest &request) {
        ++cases;
        vb::ytmusic::BrowseReply reply;
        provider.browse(request, [&](vb::ytmusic::BrowseReply value) { reply = std::move(value); });
        if (!reply.ok) {
            ++mismatches;
            std::fprintf(stderr, "browse parity fixture failed: %s\n", request.kind.toUtf8().constData());
            return;
        }
        const QJsonObject json = vb::ytmusic::browsePageToJsonObject(reply.page);
        const QJsonValue fromJs =
            QJsonValue::fromVariant(vb::ytmusic::browsePageToJsValue(&engine, reply.page).toVariant());
        const QByteArray a = QJsonDocument(json).toJson(QJsonDocument::Compact);
        const QByteArray b = QJsonDocument(fromJs.toObject()).toJson(QJsonDocument::Compact);
        if (a != b) {
            ++mismatches;
            std::fprintf(stderr, "browse parity mismatch for %s\n", request.kind.toUtf8().constData());
        }
    };
    auto makeRequest = [](const QString &kind, const QString &id, const QString &query,
                          const QString &searchType) {
        vb::ytmusic::BrowseRequest request;
        request.kind = kind;
        request.id = id;
        request.query = query;
        request.searchType = searchType;
        return request;
    };
    check(makeRequest(QStringLiteral("home"), {}, {}, QStringLiteral("songs")));
    check(makeRequest(QStringLiteral("search"), {}, QStringLiteral("fixture"), QStringLiteral("songs")));
    check(makeRequest(QStringLiteral("search"), {}, QStringLiteral("fixture"), QStringLiteral("all")));
    check(makeRequest(QStringLiteral("artist"), QStringLiteral("fixture-artist-vb"), {}, QStringLiteral("songs")));
    check(makeRequest(QStringLiteral("album"), QStringLiteral("fixture-album-signals"), {}, QStringLiteral("songs")));
    check(makeRequest(QStringLiteral("playlist"), QStringLiteral("fixture-playlist-signals"), {}, QStringLiteral("songs")));
    {
        ++cases;
        const vb::ytmusic::BrowseCommandReply reply =
            vb::ytmusic::BrowseCommandReply::failure(QStringLiteral("invalid-argument"),
                                                     QStringLiteral("Unsupported browse kind."));
        const QJsonValue fromJs = QJsonValue::fromVariant(
            vb::ytmusic::browseCommandReplyEnvelopeToJsValue(&engine, 1, reply).toVariant());
        const QJsonObject envelope = fromJs.toObject();
        if (envelope.value(QStringLiteral("ok")) != QJsonValue(false)
            || envelope.value(QStringLiteral("error")).toObject().value(QStringLiteral("code")).toString()
                   != QLatin1String("invalid-argument"))
            ++mismatches;
    }
    std::printf("BROWSE_PARITY cases=%d mismatches=%d\n", cases, mismatches);
    return mismatches == 0 ? 0 : 1;
}

int main(int argc, char **argv)
{
#ifdef __GLIBC__
    mallopt(M_ARENA_MAX, 2);
#endif
    QString stateDir;
    QString cacheDir;
    bool browseParity = false;
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--state-dir") == 0 && i + 1 < argc)
            stateDir = QString::fromUtf8(argv[++i]);
        else if (std::strcmp(argv[i], "--cache-dir") == 0 && i + 1 < argc)
            cacheDir = QString::fromUtf8(argv[++i]);
        else if (std::strcmp(argv[i], "--browse-parity") == 0)
            browseParity = true;
    }
    QCoreApplication app(argc, argv);
    if (browseParity)
        return runBrowseParity();
    app.setApplicationName(QStringLiteral("vb-app-yt-music-harness"));
    app.setApplicationVersion(QStringLiteral("1.0"));
    ::umask(0077);
    if (::pipe2(signalPipe, O_CLOEXEC | O_NONBLOCK) != 0)
        return 1;
    std::signal(SIGINT, handleSignal);
    std::signal(SIGTERM, handleSignal);
    std::signal(SIGPIPE, SIG_IGN);

    QDir().mkpath(stateDir);
    QDir().mkpath(cacheDir);
    vb::image::configure(1, 0);

    std::unique_ptr<vb::ipc::JsonChannel> channel;
    vb::ytmusic::Service service(stateDir, cacheDir);
    bool stdoutBlocked = false;
    auto stopStdout = [&] {
        service.stdoutDisconnected();
        if (channel)
            channel->abort();
        const QString state = service.snapshot().value(QStringLiteral("state")).toString();
        if (!isPlayingState(state))
            app.quit();
    };
    QObject::connect(&service, &vb::ytmusic::Service::quitRequested, &app, [&] {
        // A shutdown command queues its reply in the dispatch turn.
        QTimer::singleShot(50, &app, &QCoreApplication::quit);
        if (channel)
            channel->finish();
        else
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
        channel = std::make_unique<vb::ipc::JsonChannel>();
        if (!channel->valid()) {
            app.exit(1);
            return;
        }
        service.setEventSender([&](const QJsonObject &event) {
            if (!stdoutBlocked)
                channel->sendEvent(event);
        });
        channel->pressureChanged = [&](bool blocked) { stdoutBlocked = blocked; };
        channel->disconnected = stopStdout;
        channel->drained = [&] { app.quit(); };
        channel->eof = [&] {
            service.stdoutDisconnected();
            const QString state = service.snapshot().value(QStringLiteral("state")).toString();
            if (!isPlayingState(state))
                channel->finish();
        };
        const auto sendReply = [&](const QJsonValue &id, const vb::ipc::Reply &reply) {
            if (stdoutBlocked)
                stopStdout();
            else
                channel->send(reply.frame(id));
        };
        channel->received = [&, sendReply](QJsonObject request, qsizetype) {
            if (request.value(QStringLiteral("cmd")).toString() == QLatin1String("browse")) {
                const vb::ytmusic::BrowseCommandRequest typed =
                    vb::ytmusic::browseCommandRequestFromJson(request);
                const QJsonValue id = request.value(QStringLiteral("id"));
                const vb::ytmusic::Service::BrowseResponseSender typedSender =
                    [&](const QJsonValue &replyId, const vb::ytmusic::BrowseCommandReply &reply) {
                        sendReply(replyId, vb::ytmusic::browseCommandReplyToReply(reply));
                    };
                const vb::ytmusic::BrowseCommandReply immediate =
                    service.handleBrowse(typed, id, typedSender, QStringLiteral("stdout"));
                if (!immediate.pending)
                    sendReply(id, vb::ytmusic::browseCommandReplyToReply(immediate));
                return;
            }
            const vb::ipc::Reply reply =
                service.handle(request, sendReply, QStringLiteral("stdout"));
            if (!reply.isEmpty())
                sendReply(request.value(QStringLiteral("id")), reply);
        };
        channel->sendEvent({
            {QStringLiteral("event"), QStringLiteral("ready")},
            {QStringLiteral("protocol"), 1},
            {QStringLiteral("version"), QStringLiteral("1.0")},
            {QStringLiteral("pid"), double(::getpid())},
            {QStringLiteral("commands"),
             QJsonArray{QStringLiteral("ping"), QStringLiteral("shutdown"),
                        QStringLiteral("clientAttached"), QStringLiteral("clientDetached"),
                        QStringLiteral("snapshot"), QStringLiteral("diagnostics"),
                        QStringLiteral("play"), QStringLiteral("pause"),
                        QStringLiteral("togglePlay"), QStringLiteral("stop"),
                        QStringLiteral("next"), QStringLiteral("previous"),
                        QStringLiteral("seek"),
                        QStringLiteral("setVolume"), QStringLiteral("setMuted"),
                        QStringLiteral("setShuffle"), QStringLiteral("setRepeat"),
                        QStringLiteral("playTracks"), QStringLiteral("playCollection"),
                        QStringLiteral("playQueueEntry"),
                        QStringLiteral("queueAppend"), QStringLiteral("queuePlayNext"),
                        QStringLiteral("queueRemove"), QStringLiteral("queueMove"),
                        QStringLiteral("queueClear"), QStringLiteral("queueWindow"),
                        QStringLiteral("playUrl"), QStringLiteral("browse"),
                        QStringLiteral("resolveUri"), QStringLiteral("artwork"),
                        QStringLiteral("confirmContent"), QStringLiteral("confirmSignedPlayback"),
                        QStringLiteral("retryPlayback"),
                        QStringLiteral("settingsGet"), QStringLiteral("settingsSet"),
                        QStringLiteral("cacheClear"), QStringLiteral("cancelRead"),
                        QStringLiteral("forceFetch")}},
            {QStringLiteral("snapshot"), service.snapshot()},
        });
    });
    service.begin();
    return app.exec();
}
