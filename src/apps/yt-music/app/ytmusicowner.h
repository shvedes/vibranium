#pragma once

// Headless owner process for vb-app-yt-music. It owns the
// session name, AppControl/Application, Service (decoder, playback,
// queue, MPRIS, tray, transfers) and the presentation socket server.
// One transient presentation child runs QML and exits on hide.

#include "ytbridge.h"
#include "ytmusicpaths.h"

#include <QElapsedTimer>
#include <QJsonArray>
#include <QObject>
#include <QString>
#include <QStringList>
#include <QVariantList>
#include <QVariantMap>

#include <functional>
#include <memory>

class QLocalServer;
class QProcess;
class QTimer;

namespace vb::session {
class SessionService;
}

namespace vb::ytmusic {
class Service;
}

namespace vb::ytapp {

class SocketLineChannel;

struct OwnerLaunch {
    bool serverMode = false;
    QString probeMode; // "", "open", "drive"
    QString probeOpenPath;
    QString driveFile;
    QString verb; // "activate", "open", "toggle", "close", "action", ""
    QStringList uris;
    QString action;
    QVariantList parameters;
    QString token;
};

struct PresentIntent {
    bool restore = true;
    QString uri;
    bool fresh = false; // action "new": do not restore
    QString token;
};

class YtMusicOwner : public QObject {
public:
    YtMusicOwner(OwnerLaunch launch, const QString &backendStateDir,
                 const QString &backendCacheDir, const QString &qmlRoot,
                 QObject *parent = nullptr);
    ~YtMusicOwner() override;

    // Returns -1 to enter the event loop, or a non-negative process exit code.
    int start();

private:
    bool startSocketServer();
    void installServiceEventSender();
    void onServiceReady();
    void sendProtocolReady();
    void onNewConnection();
    void onClientMessage(const QJsonObject &request);
    void onClientConnected(SocketLineChannel *channel);
    void onClientDisconnected();
    void handlePresentationState(const QJsonObject &state);
    void handlePresentationSnapshot(const QJsonObject &snapshot);
    void sendFrame(const QJsonObject &frame);
    bool present(PresentIntent intent);
    bool presentRestore(bool focus, const QString &token = {});
    bool openUri(const QString &uri, const QString &token = {});
    bool runAction(const QString &action, const QVariantList &params, const QString &token);
    bool hide(bool waitForExit = true);
    bool toggle(QString *outcome = nullptr);
    void gracefulClose();
    void launchPresentation();
    void onPresentationFinished();
    void mergePendingIntent(const PresentIntent &intent);
    void sendInternal(const QJsonObject &event);
    void playProbe(const QJsonObject &step);
    void probeTick();
    void finishProbe(const char *mode);
    void printProbeStatus(const QString &label);
    QVariantMap statusMap() const;
    QString extractToken(const QVariantMap &platformData) const;
    void greetPresentation();
    void quitOwner();

    OwnerLaunch _launch;
    QString _backendStateDir;
    QString _backendCacheDir;
    QString _qmlRoot;
    AppPaths _paths;
    YtBridge _bridge;
    std::unique_ptr<vb::session::SessionService> _session;
    std::unique_ptr<vb::ytmusic::Service> _service;
    QLocalServer *_server = nullptr;
    QProcess *_child = nullptr;
    SocketLineChannel *_client = nullptr;
    QTimer *_probeTimer = nullptr;
    QTimer *_clientDropTimer = nullptr;
    QTimer *_killTimer = nullptr;
    QElapsedTimer _probeClock;
    QJsonArray _steps;
    qsizetype _nextStep = 0;
    qint64 _nextStepAt = 0;
    bool _probeFinished = false;

    bool _serviceReady = false;
    bool _serviceStarted = false;
    bool _presentationConnected = false;
    bool _readySent = false;
    bool _visible = false;
    int _windows = 0;
    bool _probeReady = false;
    int _icons = 0;
    QString _lastPage;
    QString _savedSessionJson;
    QString _currentToken;
    bool _hasPendingIntent = false;
    PresentIntent _pendingIntent;
    PresentIntent _currentIntent;
    bool _hiding = false;
    bool _closeAfterHide = false;
    bool _quitting = false;
    bool _intentSeen = false;
};

} // namespace vb::ytapp
