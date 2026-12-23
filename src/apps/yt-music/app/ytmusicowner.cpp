#include "ytmusicowner.h"

#include "ytmusicpaths.h"
#include "ytmusicsocket.h"

#include "backendtypes.h"
#include "service.h"

#include <vb/host/vbhost.h>
#include <vb/image/image.h>
#include <vb/ipc/reply.h>
#include <vb/session/appcontrol.h>
#include <vb/session/applicationadaptor.h>
#include <vb/session/launchintent.h>
#include <vb/session/sessionservice.h>
#include <vb/session/singleinstance.h>

#include <QCoreApplication>
#include <QDBusConnection>
#include <QDir>
#include <QEventLoop>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QLocalServer>
#include <QLocalSocket>
#include <QPointer>
#include <QProcess>
#include <QProcessEnvironment>
#include <QTimer>
#include <QUrl>

#ifdef __GLIBC__
#include <malloc.h>
#endif

#include <cstdio>
#include <unistd.h>

namespace vb::ytapp {

namespace {

const QStringList &protocolCommands()
{
    static const QStringList commands{
        QStringLiteral("ping"), QStringLiteral("shutdown"),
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
        QStringLiteral("settingsGet"), QStringLiteral("settingsSet"),
        QStringLiteral("cacheClear"), QStringLiteral("cancelRead"),
        QStringLiteral("forceFetch")};
    return commands;
}

QJsonObject replyEnvelope(const QJsonValue &id, const vb::ipc::Reply &reply)
{
    QJsonObject envelope;
    envelope.insert(QStringLiteral("id"), id);
    if (reply.isOk()) {
        envelope.insert(QStringLiteral("ok"), true);
        envelope.insert(QStringLiteral("result"), reply.resultObject());
    } else {
        envelope.insert(QStringLiteral("ok"), false);
        envelope.insert(QStringLiteral("error"), QJsonObject{
            {QStringLiteral("code"), reply.errorCode().isEmpty() ? QStringLiteral("failed")
                                                                 : reply.errorCode()},
            {QStringLiteral("message"), reply.errorMessage().isEmpty()
                                             ? QStringLiteral("The operation failed")
                                             : reply.errorMessage()},
        });
    }
    return envelope;
}

QJsonObject errorEnvelope(const QJsonValue &id, const QString &code, const QString &message)
{
    return QJsonObject{
        {QStringLiteral("id"), id},
        {QStringLiteral("ok"), false},
        {QStringLiteral("error"), QJsonObject{{QStringLiteral("code"), code},
                                              {QStringLiteral("message"), message}}},
    };
}

vb::session::LaunchIntent launchIntentFor(const OwnerLaunch &launch)
{
    vb::session::LaunchIntent intent;
    if (launch.verb == QLatin1String("toggle")) {
        intent.verb = vb::session::LaunchIntent::Verb::Toggle;
    } else if (launch.verb == QLatin1String("close")) {
        intent.verb = vb::session::LaunchIntent::Verb::GracefulClose;
    } else if (launch.verb == QLatin1String("action")) {
        intent.verb = vb::session::LaunchIntent::Verb::ActivateAction;
        intent.action = launch.action;
        intent.parameters = launch.parameters;
    } else if (launch.verb == QLatin1String("open")) {
        intent.verb = vb::session::LaunchIntent::Verb::Open;
        intent.uris = launch.uris;
    } else {
        intent.verb = vb::session::LaunchIntent::Verb::Activate;
    }
    if (!launch.token.isEmpty())
        intent.platformData.insert(QStringLiteral("activation-token"), launch.token);
    return intent;
}

} // namespace

YtMusicOwner::YtMusicOwner(OwnerLaunch launch, const QString &backendStateDir,
                           const QString &backendCacheDir, const QString &qmlRoot,
                           QObject *parent)
    : QObject(parent)
    , _launch(std::move(launch))
    , _backendStateDir(backendStateDir)
    , _backendCacheDir(backendCacheDir)
    , _qmlRoot(qmlRoot)
{
}

YtMusicOwner::~YtMusicOwner()
{
    if (_killTimer != nullptr)
        _killTimer->stop();
    if (_child != nullptr) {
        _child->disconnect(this);
        _child->kill();
        _child->waitForFinished(500);
    }
    if (_client != nullptr) {
        _client->disconnect(this);
        _client->abort();
    }
    if (_server != nullptr)
        _server->close();
}

int YtMusicOwner::start()
{
    _paths = resolveAppPaths();
    _bridge.setPaths(_paths.stateDir, _paths.stateFile, _paths.markerFile,
                     _paths.sessionFile, _paths.shellJsoncFile);
    if (!_bridge.importShellState())
        std::fprintf(stderr, "vb-app-yt-music: state import failed\n");
    _savedSessionJson = _bridge.readUncleanSessionJson();

    if (_launch.probeMode == QLatin1String("drive")) {
        QFile actions(_launch.driveFile);
        if (!actions.open(QIODevice::ReadOnly)) {
            std::fprintf(stderr, "KV drive_error=actions-file-unreadable\n");
            return 2;
        }
        const QJsonDocument document = QJsonDocument::fromJson(actions.readAll());
        if (!document.isArray()) {
            std::fprintf(stderr, "KV drive_error=actions-file-unparseable\n");
            return 2;
        }
        _steps = document.array();
        std::fprintf(stderr, "KV drive_steps=%lld\n",
                     static_cast<long long>(_steps.size()));
        std::fflush(stderr);
    }

    // Returns an exit code when this process should stop here, or -1 to go on
    // as the owner.
    const int sessionCode = [this] {
        _session = std::make_unique<vb::session::SessionService>();
        _session->appControl()->setIdentity(busName(), QStringLiteral("1"));
        _session->appControl()->setStatusProvider([this] {
            vb::session::AppControlStatus status;
            status.id = busName();
            status.version = QStringLiteral("1");
            status.windows = _windows;
            status.visible = _visible;
            status.busy = _service && _service->downloadsBusy();
            status.dirty = false;
            status.detail = QStringLiteral("pid=%1 path=%2 engine=%3 windows=%4 lanes=0 workers=%5")
                                .arg(static_cast<int>(::getpid()))
                                .arg(QString(),
                                     (_child != nullptr || _client != nullptr)
                                         ? QStringLiteral("loaded")
                                         : QStringLiteral("released"))
                                .arg(_windows)
                                .arg(_service ? _service->workerCount() : 0);
            return status;
        });
        _session->appControl()->setToggleHandler([this] {
            QString outcome;
            toggle(&outcome);
            return outcome;
        });
        _session->appControl()->setGracefulCloseHandler([this] {
            gracefulClose();
            return QStringLiteral("closed");
        });
        QObject::connect(_session->applicationAdaptor(),
                         &vb::session::ApplicationAdaptor::activateRequested,
                         this, [this](const QVariantMap &platformData) {
                             _intentSeen = true;
                             presentRestore(true, extractToken(platformData));
                         });
        QObject::connect(_session->applicationAdaptor(),
                         &vb::session::ApplicationAdaptor::openRequested,
                         this, [this](const QStringList &uris, const QVariantMap &platformData) {
                             _intentSeen = true;
                             const QString token = extractToken(platformData);
                             if (uris.isEmpty() || uris.first().isEmpty())
                                 presentRestore(true, token);
                             else
                                 openUri(uris.first(), token);
                         });
        QObject::connect(_session->applicationAdaptor(),
                         &vb::session::ApplicationAdaptor::activateActionRequested,
                         this, [this](const QString &action, const QVariantList &params,
                                      const QVariantMap &platformData) {
                             _intentSeen = true;
                             runAction(action, params, extractToken(platformData));
                         });

        const bool busConnected = QDBusConnection::sessionBus().isConnected();
        if (busConnected) {
            const auto result = _session->start(busName(), objectPath());
            if (result != vb::session::SingleInstance::Result::Acquired) {
                // Another owner won the race for the name, so hand it the request.
                if (_session->singleInstance()->nameTaken()) {
                    if (_launch.serverMode)
                        return 0;
                    const OwnerLaunch &launch = _launch;
                    vb::session::LaunchIntent intent = launchIntentFor(launch);
                    const vb::session::ForwardResult forwarded =
                        vb::session::forwardIntent(busName(), objectPath(), intent);
                    if (forwarded.status == vb::session::ForwardResult::Status::Delivered) {
                        if (launch.verb == QLatin1String("close"))
                            std::printf("KV graceful_close=%s\n",
                                        qPrintable(forwarded.reply));
                        return 0;
                    }
                    return 4;
                }
                std::fprintf(stderr,
                             "vb-app-yt-music: session service unavailable; running without it\n");
            }
        } else if (_launch.serverMode) {
            return 1;
        }
        if (_session->isStarted())
            vb::host::trace("name-owned");
        return -1;
    }();
    if (sessionCode >= 0)
        return sessionCode;

    if (!startSocketServer())
        return 1;

    QDir().mkpath(_backendStateDir);
    QDir().mkpath(_backendCacheDir);
    vb::image::configure(1, 0);
    _service = std::make_unique<vb::ytmusic::Service>(_backendStateDir, _backendCacheDir);
    _service->setOwnerMode(true);
    _service->setActivateSink([this] { presentRestore(true); });
    installServiceEventSender();
    QObject::connect(_service.get(), &vb::ytmusic::Service::ready, this,
                     [this] { onServiceReady(); }, Qt::DirectConnection);
    QObject::connect(_service.get(), &vb::ytmusic::Service::quitRequested, this,
                     [this] { quitOwner(); }, Qt::QueuedConnection);
    QObject::connect(qApp, &QCoreApplication::aboutToQuit, this, [this] {
        _bridge.writeCleanSession();
        if (_server != nullptr)
            _server->close();
    });

    _probeTimer = new QTimer(this);
    _probeTimer->setInterval(100);
    QObject::connect(_probeTimer, &QTimer::timeout, this, [this] { probeTick(); });
    // Ends a window process that did not close by itself.
    _killTimer = new QTimer(this);
    _killTimer->setSingleShot(true);
    QObject::connect(_killTimer, &QTimer::timeout, this, [this] {
        if (_child != nullptr)
            _child->kill();
    });

    _serviceReady = false;
    _serviceStarted = true;
    _service->begin();

    if (_launch.probeMode == QLatin1String("open")) {
        _intentSeen = true;
        present(PresentIntent{false, _launch.probeOpenPath, false, _launch.token});
        _probeClock.start();
        _probeTimer->start();
    } else if (_launch.probeMode == QLatin1String("drive")) {
        _probeClock.start();
        _probeTimer->start();
    } else if (!_launch.serverMode && _launch.probeMode.isEmpty()) {
        if (_launch.verb == QLatin1String("open") && !_launch.uris.isEmpty()) {
            openUri(_launch.uris.first(), _launch.token);
        } else if (_launch.verb == QLatin1String("toggle")) {
            toggle();
        } else if (_launch.verb == QLatin1String("action")) {
            runAction(_launch.action, _launch.parameters, _launch.token);
        } else if (_launch.verb == QLatin1String("close")) {
            gracefulClose();
        } else {
            presentRestore(true, _launch.token);
        }
    }
    return -1;
}

bool YtMusicOwner::startSocketServer()
{
    QDir dir;
    if (!dir.mkpath(_paths.runtimeDir)) {
        std::fprintf(stderr, "vb-app-yt-music: runtime directory unavailable (%s)\n",
                     qPrintable(_paths.runtimeDir));
        return false;
    }
    QFile::setPermissions(_paths.runtimeDir,
                          QFileDevice::ReadOwner | QFileDevice::WriteOwner
                              | QFileDevice::ExeOwner);
    QLocalServer::removeServer(_paths.socketPath);
    _server = new QLocalServer(this);
    _server->setSocketOptions(QLocalServer::UserAccessOption);
    if (!_server->listen(_paths.socketPath)) {
        std::fprintf(stderr, "vb-app-yt-music: socket listen failed (%s): %s\n",
                     qPrintable(_paths.socketPath), qPrintable(_server->errorString()));
        return false;
    }
    QFile::setPermissions(_paths.socketPath,
                          QFileDevice::ReadOwner | QFileDevice::WriteOwner);
    QObject::connect(_server, &QLocalServer::newConnection, this,
                     [this] { onNewConnection(); });
    return true;
}

void YtMusicOwner::installServiceEventSender()
{
    if (_service)
        _service->setEventSender([this](const QJsonObject &event) { sendFrame(event); });
}

void YtMusicOwner::onServiceReady()
{
    _serviceReady = true;
    if (_client != nullptr && _presentationConnected)
        sendProtocolReady();
}

void YtMusicOwner::sendProtocolReady()
{
    if (_readySent || _service == nullptr || _client == nullptr
        || !_client->isConnected())
        return;
    _readySent = true;
    QJsonArray commands;
    for (const QString &command : protocolCommands())
        commands.append(command);
    QJsonObject ready{
        {QStringLiteral("event"), QStringLiteral("ready")},
        {QStringLiteral("protocol"), 1},
        {QStringLiteral("version"), QStringLiteral("1.0")},
        {QStringLiteral("pid"), double(QCoreApplication::applicationPid())},
        {QStringLiteral("commands"), commands},
        {QStringLiteral("snapshot"), _service->snapshot()},
    };
    _client->sendEvent(ready);
}

void YtMusicOwner::onNewConnection()
{
    while (_server != nullptr && _server->hasPendingConnections()) {
        QLocalSocket *socket = _server->nextPendingConnection();
        if (socket == nullptr)
            continue;
        if (_client != nullptr) {
            socket->abort();
            socket->deleteLater();
            continue;
        }
        auto *channel = new SocketLineChannel(socket, this);
        _client = channel;
        channel->received = [this](const QJsonObject &message) { onClientMessage(message); };
        channel->disconnected = [this] { onClientDisconnected(); };
        onClientConnected(channel);
    }
}

void YtMusicOwner::onClientConnected(SocketLineChannel *channel)
{
    Q_UNUSED(channel);
    _presentationConnected = true;
    _hiding = false;
    _visible = false;
    _windows = 0;
    _probeReady = false;
    _icons = 0;
    _lastPage.clear();
    _readySent = false;
    if (_service) {
        _service->setPresentationAttached(true);
        installServiceEventSender();
    }
    greetPresentation();
    if (_serviceReady)
        sendProtocolReady();
}

void YtMusicOwner::greetPresentation()
{
    PresentIntent intent = _currentIntent;
    if (_hasPendingIntent) {
        if (_pendingIntent.fresh) {
            intent.fresh = true;
            intent.restore = false;
            intent.uri.clear();
        } else if (!_pendingIntent.uri.isEmpty()) {
            intent.uri = _pendingIntent.uri;
            intent.restore = false;
            intent.fresh = false;
        } else if (_pendingIntent.restore && intent.uri.isEmpty() && !intent.fresh) {
            intent.restore = true;
        }
        if (!intent.token.isEmpty() || !_pendingIntent.token.isEmpty())
            intent.token = !_pendingIntent.token.isEmpty() ? _pendingIntent.token : intent.token;
        _hasPendingIntent = false;
        _pendingIntent = PresentIntent{};
    }
    if (!intent.token.isEmpty())
        _currentToken = intent.token;
    QJsonObject event{
        {QStringLiteral("internal"), true},
        {QStringLiteral("event"), QStringLiteral("presentationStart")},
    };
    if (intent.fresh) {
        event.insert(QStringLiteral("new"), true);
    } else if (!intent.uri.isEmpty()) {
        event.insert(QStringLiteral("uri"), intent.uri);
    } else if (intent.restore && !_savedSessionJson.isEmpty()) {
        event.insert(QStringLiteral("restore"), _savedSessionJson);
    }
    if (!_currentToken.isEmpty())
        event.insert(QStringLiteral("token"), _currentToken);
    if (_client != nullptr && _client->isConnected())
        _client->sendEvent(event);
}

void YtMusicOwner::onClientMessage(const QJsonObject &request)
{
    if (request.value(QStringLiteral("internal")).toBool()) {
        const QString command = request.value(QStringLiteral("cmd")).toString();
        if (command == QLatin1String("presentationState"))
            handlePresentationState(request);
        else if (command == QLatin1String("presentationSnapshot")) {
            const QJsonObject snapshot = request.value(QStringLiteral("snapshot")).toObject();
            handlePresentationSnapshot(snapshot);
        }
        return;
    }
    if (_service == nullptr || !_serviceReady) {
        sendFrame(errorEnvelope(request.value(QStringLiteral("id")),
                                QStringLiteral("backend-unavailable"),
                                QStringLiteral("The YT Music backend is not started.")));
        return;
    }
    const QString command = request.value(QStringLiteral("cmd")).toString();
    const bool read = command == QLatin1String("browse")
        || command == QLatin1String("artwork")
        || command == QLatin1String("resolveUri")
        || command == QLatin1String("suggest")
        || command == QLatin1String("lyrics")
        || command == QLatin1String("cancelRead");
    const QString client = read ? QStringLiteral("ui-read") : QStringLiteral("stdout");
    const QJsonValue id = request.value(QStringLiteral("id"));
    if (command == QLatin1String("browse")) {
        const vb::ytmusic::BrowseCommandRequest typed =
            vb::ytmusic::browseCommandRequestFromVariant(request.toVariantMap());
        const auto sendBrowseReply = [this, id](const QJsonValue &,
                                                const vb::ytmusic::BrowseCommandReply &reply) {
            QJsonObject envelope = vb::ytmusic::browseCommandReplyToJsonObject(reply);
            envelope.insert(QStringLiteral("id"), id);
            sendFrame(envelope);
        };
        const vb::ytmusic::BrowseCommandReply immediate =
            _service->handleBrowse(typed, id, sendBrowseReply, client);
        if (!immediate.pending)
            sendBrowseReply(id, immediate);
        return;
    }
    const auto sendReply = [this, id](const QJsonValue &, const vb::ipc::Reply &reply) {
        sendFrame(replyEnvelope(id, reply));
    };
    const vb::ipc::Reply reply = _service->handle(request, sendReply, client);
    if (!reply.isEmpty())
        sendReply(id, reply);
}

void YtMusicOwner::handlePresentationState(const QJsonObject &state)
{
    if (_quitting || _hiding)
        return;
    const bool visible = state.value(QStringLiteral("visible")).toBool(false);
    _visible = visible;
    _windows = visible ? state.value(QStringLiteral("windows")).toInt(0) : 0;
    _probeReady = visible && state.value(QStringLiteral("probeReady")).toBool(false);
    if (state.contains(QStringLiteral("icons")))
        _icons = state.value(QStringLiteral("icons")).toInt(0);
    const QString page = state.value(QStringLiteral("page")).toString();
    if (!page.isEmpty())
        _lastPage = page;
}

void YtMusicOwner::handlePresentationSnapshot(const QJsonObject &snapshot)
{
    if (snapshot.isEmpty() || _quitting)
        return;
    _bridge.writeUncleanSession(snapshot);
    _savedSessionJson =
        QString::fromUtf8(QJsonDocument(snapshot).toJson(QJsonDocument::Compact));
    const QString page = snapshot.value(QStringLiteral("page")).toString();
    if (!page.isEmpty())
        _lastPage = page;
}

void YtMusicOwner::onClientDisconnected()
{
    if (_client == nullptr)
        return;
    SocketLineChannel *channel = _client;
    _client = nullptr;
    _presentationConnected = false;
    if (_child == nullptr) {
        _visible = false;
        _windows = 0;
        _probeReady = false;
    }
    _readySent = false;
    channel->disconnect(this);
    channel->abort();
    channel->deleteLater();
    if (_service) {
        _service->setPresentationAttached(false);
        _service->stdoutDisconnected();
        _service->clientDisconnected(QStringLiteral("ui-read"));
    }
    if (_child != nullptr) {
        QProcess *proc = _child;
        QTimer::singleShot(1500, this, [this, proc] {
            if (proc != _child)
                return;
            proc->terminate();
            QTimer::singleShot(500, this, [this, proc] {
                if (proc == _child)
                    proc->kill();
            });
        });
    }
}

void YtMusicOwner::sendFrame(const QJsonObject &frame)
{
    if (_client == nullptr || !_client->isConnected())
        return;
    _client->sendEvent(frame);
}

void YtMusicOwner::sendInternal(const QJsonObject &event)
{
    if (_client == nullptr || !_client->isConnected())
        return;
    QJsonObject frame = event;
    frame.insert(QStringLiteral("internal"), true);
    _client->sendEvent(frame);
}

QString YtMusicOwner::extractToken(const QVariantMap &platformData) const
{
    const QString token = platformData.value(QStringLiteral("activation-token")).toString();
    if (!token.isEmpty())
        return token;
    return qEnvironmentVariable("XDG_ACTIVATION_TOKEN");
}

bool YtMusicOwner::presentRestore(bool focus, const QString &token)
{
    Q_UNUSED(focus);
    return present(PresentIntent{true, QString(), false, token});
}

bool YtMusicOwner::openUri(const QString &uri, const QString &token)
{
    if (uri.isEmpty())
        return presentRestore(true, token);
    _intentSeen = true;
    return present(PresentIntent{false, uri, false, token});
}

bool YtMusicOwner::runAction(const QString &action, const QVariantList &params,
                             const QString &token)
{
    _intentSeen = true;
    if (action == QLatin1String("new")) {
        return present(PresentIntent{false, QString(), true, token});
    }
    if (action == QLatin1String("openPath") && !params.isEmpty()) {
        return openUri(params.first().toString(), token);
    }
    if (action == QLatin1String("present"))
        return presentRestore(true, token);
    if (action == QLatin1String("hide"))
        return hide();
    return false;
}

bool YtMusicOwner::toggle(QString *outcome)
{
    _intentSeen = true;
    if (_visible) {
        hide();
        if (outcome != nullptr)
            *outcome = QStringLiteral("hidden");
        return false;
    }
    const bool shown = present(PresentIntent{true, QString(), false, _currentToken});
    if (outcome != nullptr)
        *outcome = shown ? QStringLiteral("created") : QStringLiteral("hidden");
    return shown;
}

void YtMusicOwner::gracefulClose()
{
    _intentSeen = true;
    if (_child != nullptr || _client != nullptr) {
        _closeAfterHide = true;
        hide(false);
        return;
    }
    _closeAfterHide = false;
    if (_service && _service->hasOwnerHold())
        return;
    quitOwner();
}

void YtMusicOwner::mergePendingIntent(const PresentIntent &intent)
{
    if (!_hasPendingIntent) {
        _pendingIntent = intent;
        _hasPendingIntent = true;
        return;
    }
    if (intent.fresh) {
        _pendingIntent.fresh = true;
        _pendingIntent.restore = false;
        _pendingIntent.uri.clear();
    } else if (!intent.uri.isEmpty()) {
        _pendingIntent.uri = intent.uri;
        _pendingIntent.restore = false;
        _pendingIntent.fresh = false;
    } else if (intent.restore && _pendingIntent.uri.isEmpty() && !_pendingIntent.fresh) {
        _pendingIntent.restore = true;
    }
    if (!intent.token.isEmpty())
        _pendingIntent.token = intent.token;
}

bool YtMusicOwner::present(PresentIntent intent)
{
    if (_quitting)
        return false;
    _intentSeen = true;
    if (_child != nullptr) {
        if (_presentationConnected && !_hiding && _client != nullptr) {
            if (!intent.uri.isEmpty()) {
                sendInternal({{QStringLiteral("event"), QStringLiteral("presentationOpen")},
                              {QStringLiteral("uri"), intent.uri}});
            } else {
                sendInternal({{QStringLiteral("event"), QStringLiteral("presentationFocus")}});
            }
            return true;
        }
        mergePendingIntent(intent);
        return true;
    }
    _pendingIntent = intent;
    _hasPendingIntent = true;
    launchPresentation();
    return true;
}

bool YtMusicOwner::hide(bool waitForExit)
{
    if (_quitting)
        return false;
    _intentSeen = true;
    if (_child == nullptr) {
        _visible = false;
        _windows = 0;
        _probeReady = false;
        _hiding = false;
        if (_client != nullptr && _client->isConnected())
            sendInternal({{QStringLiteral("event"), QStringLiteral("presentationHide")}});
        return true;
    }
    _hiding = true;
    if (_client != nullptr && _client->isConnected()) {
        sendInternal({{QStringLiteral("event"), QStringLiteral("presentationHide")}});
    } else if (_child->state() != QProcess::NotRunning) {
        _child->terminate();
    }
    if (!waitForExit)
        return true;
    // A Toggle that reports hidden leaves the owner already released:
    // hold the caller until the presentation child has sent its snapshot
    // and exited, while the socket and QProcess events still run.
    QPointer<QProcess> proc(_child);
    if (!proc)
        return true;
    QEventLoop wait;
    const QMetaObject::Connection finished = QObject::connect(
        proc.data(), QOverload<int, QProcess::ExitStatus>::of(&QProcess::finished),
        &wait, [&wait](int, QProcess::ExitStatus) { wait.quit(); });
    QTimer::singleShot(1000, &wait, &QEventLoop::quit);
    wait.exec();
    QObject::disconnect(finished);
    if (_child != nullptr && _child == proc) {
        proc->terminate();
        if (!proc->waitForFinished(200)) {
            proc->kill();
            proc->waitForFinished(200);
        }
    }
    return true;
}

void YtMusicOwner::launchPresentation()
{
    if (_quitting || _child != nullptr || !_hasPendingIntent)
        return;
    const PresentIntent intent = std::exchange(_pendingIntent, PresentIntent{});
    _hasPendingIntent = false;
    _currentIntent = intent;
    _currentToken = intent.token;
    _visible = false;
    _windows = 0;
    _probeReady = false;
    _icons = 0;
    _lastPage.clear();
    _hiding = false;
    _presentationConnected = false;
    _readySent = false;
    _closeAfterHide = false;
    if (_service)
        _service->setPresentationAttached(true);

    auto *proc = new QProcess(this);
    proc->setProgram(QCoreApplication::applicationFilePath());
    proc->setArguments({QStringLiteral("--presentation")});
    proc->setProcessChannelMode(QProcess::ForwardedChannels);
    QProcessEnvironment env = QProcessEnvironment::systemEnvironment();
    if (!intent.token.isEmpty())
        env.insert(QStringLiteral("XDG_ACTIVATION_TOKEN"), intent.token);
    proc->setProcessEnvironment(env);
    QObject::connect(proc, QOverload<int, QProcess::ExitStatus>::of(&QProcess::finished),
                     this, [this, proc](int, QProcess::ExitStatus) {
                         if (proc != _child) {
                             proc->deleteLater();
                             return;
                         }
                         _child = nullptr;
                         proc->deleteLater();
                         onPresentationFinished();
                     });
    QObject::connect(proc, &QProcess::errorOccurred, this,
                     [this, proc](QProcess::ProcessError error) {
                         if (error != QProcess::FailedToStart || proc != _child)
                             return;
                         std::fprintf(stderr,
                                      "vb-app-yt-music: presentation failed to start: %s\n",
                                      qPrintable(proc->errorString()));
                         _child = nullptr;
                         proc->deleteLater();
                         onPresentationFinished();
                     });
    _child = proc;
    vb::host::trace("engine-created");
    proc->start();
}

void YtMusicOwner::onPresentationFinished()
{
    SocketLineChannel *channel = _client;
    _client = nullptr;
    if (channel != nullptr) {
        channel->disconnect(this);
        channel->abort();
        channel->deleteLater();
    }
    _presentationConnected = false;
    _visible = false;
    _windows = 0;
    _probeReady = false;
    _icons = 0;
    _hiding = false;
    _readySent = false;
    _currentIntent = PresentIntent{};
    _currentToken.clear();
    if (_service) {
        _service->setPresentationAttached(false);
        _service->stdoutDisconnected();
        _service->clientDisconnected(QStringLiteral("ui-read"));
    }
#ifdef __GLIBC__
    // A presentation load faults in TLS, network and cache pages in the
    // middle of the owner heap. Return the freed pages when the child
    // closes so hidden idle memory stays flat across show/hide cycles.
    malloc_trim(0);
    QTimer::singleShot(500, this, [this] {
        if (_child == nullptr && _client == nullptr && !_quitting)
            malloc_trim(0);
    });
#endif
    if (_quitting) {
        QCoreApplication::quit();
        return;
    }
    if (_closeAfterHide) {
        _closeAfterHide = false;
        if (_service && _service->hasOwnerHold())
            return;
        quitOwner();
        return;
    }
    if (_hasPendingIntent && !_quitting)
        launchPresentation();
}

void YtMusicOwner::quitOwner()
{
    if (_quitting)
        return;
    _quitting = true;
    _hasPendingIntent = false;
    _closeAfterHide = false;
    if (_probeTimer != nullptr)
        _probeTimer->stop();
    if (_client != nullptr && _client->isConnected()) {
        sendInternal({{QStringLiteral("event"), QStringLiteral("presentationShutdown")}});
        _client->finish();
    }
    if (_child != nullptr) {
        if (_client == nullptr && _child->state() == QProcess::Running)
            _child->terminate();
        if (_killTimer != nullptr)
            _killTimer->start(1500);
        return;
    }
    QCoreApplication::quit();
}

void YtMusicOwner::playProbe(const QJsonObject &step)
{
    if (_service == nullptr)
        return;
    static int probeSequence = 0;
    QJsonObject request = step;
    request.insert(QStringLiteral("id"), ++probeSequence);
    request.insert(QStringLiteral("cmd"), QStringLiteral("playUrl"));
    const auto done = [](const QJsonValue &, const vb::ipc::Reply &reply) {
        if (!reply.isOk()) {
            std::fprintf(stderr, "KV play_error=%s\n",
                         qPrintable(reply.errorCode()));
            std::fflush(stderr);
        }
    };
    const vb::ipc::Reply reply = _service->handle(request, done, QStringLiteral("probe"));
    if (!reply.isEmpty())
        done(QJsonValue(), reply);
}

QVariantMap YtMusicOwner::statusMap() const
{
    return {
        {QStringLiteral("windows"), _windows},
        {QStringLiteral("visible"), _visible},
        {QStringLiteral("busy"), _service && _service->downloadsBusy()},
        {QStringLiteral("dirty"), false},
        {QStringLiteral("path"), QString()},
        {QStringLiteral("page"), _lastPage},
        {QStringLiteral("connected"), _serviceReady},
    };
}

void YtMusicOwner::printProbeStatus(const QString &label)
{
    const QVariantMap status = statusMap();
    const QJsonObject snapshot = _service ? _service->snapshot() : QJsonObject{};
    const QJsonObject track = snapshot.value(QStringLiteral("track")).toObject();
    const QJsonObject record{
        {QStringLiteral("backend_ready"), _serviceReady},
        {QStringLiteral("visible"), status.value(QStringLiteral("visible")).toBool()},
        {QStringLiteral("icons"), _icons},
        {QStringLiteral("windows"), status.value(QStringLiteral("windows")).toInt()},
        {QStringLiteral("busy"), status.value(QStringLiteral("busy")).toBool()},
        {QStringLiteral("dirty"), status.value(QStringLiteral("dirty")).toBool()},
        {QStringLiteral("path"), status.value(QStringLiteral("path")).toString()},
        {QStringLiteral("page"), status.value(QStringLiteral("page")).toString()},
        {QStringLiteral("connected"), _serviceReady},
        {QStringLiteral("state"), snapshot.value(QStringLiteral("state")).toString()},
        {QStringLiteral("title"), track.value(QStringLiteral("title")).toString()},
        {QStringLiteral("position"), snapshot.value(QStringLiteral("positionSec")).toDouble()},
    };
    std::fprintf(stderr, "KV %s %s\n", qPrintable(label),
                 QJsonDocument(record).toJson(QJsonDocument::Compact).constData());
    std::fflush(stderr);
}

void YtMusicOwner::probeTick()
{
    if (_launch.probeMode == QLatin1String("open")) {
        if (!_serviceReady || !_presentationConnected || !_visible || !_probeReady)
            return;
        printProbeStatus(QStringLiteral("open"));
        finishProbe("open");
        return;
    }
    if (_probeClock.elapsed() < _nextStepAt)
        return;
    if (_nextStep == _steps.size()) {
        finishProbe("drive");
        return;
    }
    const QJsonObject step = _steps.at(_nextStep).toObject();
    const QString command = step.value(QStringLiteral("do")).toString();
    const QString label = QStringLiteral("step%1").arg(_nextStep);
    if (command == QLatin1String("waitBackend")) {
        if (!_serviceReady)
            return;
        std::fprintf(stderr, "KV %s_backend_ready=true\n", qPrintable(label));
    } else if (command == QLatin1String("wait")) {
        _nextStepAt = _probeClock.elapsed() + step.value(QStringLiteral("ms")).toInt();
    } else if (command == QLatin1String("kvStatus")) {
        printProbeStatus(label);
    } else if (command == QLatin1String("playUrl")) {
        if (!_visible || !_serviceReady)
            return;
        playProbe(step);
        std::fprintf(stderr, "KV %s_play_url=true\n", qPrintable(label));
    } else if (command == QLatin1String("waitPlaying")) {
        if (!_service
            || _service->snapshot().value(QStringLiteral("state"))
                != QLatin1String("playing"))
            return;
        std::fprintf(stderr, "KV %s_playing=true\n", qPrintable(label));
    } else if (command == QLatin1String("present")
               || command == QLatin1String("hide")) {
        const bool ok = command == QLatin1String("present")
            ? present(PresentIntent{true, QString(), false, QString()})
            : hide(false);
        std::fprintf(stderr, "KV %s_%s=%s\n", qPrintable(label),
                     qPrintable(command), ok ? "true" : "false");
    } else if (command == QLatin1String("quit")) {
        finishProbe("drive-quit");
    } else {
        std::fprintf(stderr, "KV %s_unknown=%s\n", qPrintable(label),
                     qPrintable(command));
    }
    std::fflush(stderr);
    ++_nextStep;
}

void YtMusicOwner::finishProbe(const char *mode)
{
    if (_probeFinished)
        return;
    _probeFinished = true;
    if (_probeTimer != nullptr)
        _probeTimer->stop();
    std::fprintf(stderr, "KV DONE=%s\n", mode);
    std::fflush(stderr);
    quitOwner();
}

} // namespace vb::ytapp
