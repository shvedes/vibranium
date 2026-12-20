#pragma once

// In-process host for the Media Player backend. The GUI process owns the
// Dispatcher (and its lane threads) on a dedicated worker thread; QML reaches
// it through the same request/event surface NativeBackend exposed, without
// spawning a second process or worker children.

#include "../src/backendtypes.h"

#include <vb/ipc/reply.h>

#include <QHash>
#include <QJSValue>
#include <QJsonObject>
#include <QObject>
#include <QPointer>
#include <QString>
#include <QVariant>
#include <QVariantMap>

#include <deque>
#include <variant>

class QThread;
class QQmlEngine;

namespace vb::mediaplayerapp {

class MediaPlayerWorker;

class MediaPlayerBackendBridge : public QObject {
    Q_OBJECT
    friend class MediaPlayerWorker;

    Q_PROPERTY(bool ready READ ready NOTIFY stateChanged)
    Q_PROPERTY(bool starting READ starting NOTIFY stateChanged)
    Q_PROPERTY(bool stopping READ stopping NOTIFY stateChanged)
    Q_PROPERTY(bool acceptingRequests READ acceptingRequests WRITE setAcceptingRequests NOTIFY stateChanged)
    Q_PROPERTY(bool failed READ failed NOTIFY stateChanged)
    Q_PROPERTY(QString failure READ failure NOTIFY stateChanged)
    Q_PROPERTY(QString lastError READ lastError NOTIFY stateChanged)
    Q_PROPERTY(bool available READ available NOTIFY stateChanged)
    Q_PROPERTY(QString cancelReadCommand READ cancelReadCommand WRITE setCancelReadCommand NOTIFY stateChanged)
    Q_PROPERTY(QString cancelOperationCommand READ cancelOperationCommand WRITE setCancelOperationCommand NOTIFY stateChanged)

public:
    explicit MediaPlayerBackendBridge(QObject *parent = nullptr);
    ~MediaPlayerBackendBridge() override;

    void setEngine(QQmlEngine *engine) { _engine = engine; }

    bool ready() const { return _ready; }
    bool starting() const { return _starting; }
    bool stopping() const { return _stopping; }
    bool acceptingRequests() const { return _acceptingRequests; }
    void setAcceptingRequests(bool accepting) { _acceptingRequests = accepting; }
    bool failed() const { return _failed; }
    QString failure() const { return _failure; }
    QString lastError() const { return _lastError; }
    bool available() const { return _ready || _starting; }
    bool backendRunning() const;
    QString cancelReadCommand() const { return _cancelReadCommand; }
    void setCancelReadCommand(const QString &command) { _cancelReadCommand = command; }
    QString cancelOperationCommand() const { return _cancelOperationCommand; }
    void setCancelOperationCommand(const QString &command) { _cancelOperationCommand = command; }

    Q_INVOKABLE void start();
    Q_INVOKABLE void stop(const QString &shutdownCommand);
    // Window-close path: drop pending frontend callbacks without failing
    // them and let retained encode jobs settle before the worker finishes.
    void shutdownForClose();
    Q_INVOKABLE double request(const QString &command, const QVariantMap &args,
                               const QJSValue &onOk, const QJSValue &onFail,
                               const QJSValue &onEvent, const QJSValue &owner);
    Q_INVOKABLE void release(const QJSValue &owner);
    Q_INVOKABLE bool withdraw(double id);
    Q_INVOKABLE QString busyDetail() const;
    int laneCount() const;
    int workerCount() const;

signals:
    void event(const QJSValue &payload);
    void stateChanged();

private:
    struct Pending {
        QJSValue onOk;
        QJSValue onFail;
        QJSValue onEvent;
        QJSValue owner;
        QString replaceKey;
    };
    struct Queued {
        double id = 0;
        QJsonObject request;
        std::variant<std::monostate, MetaRequest> meta;
        std::variant<std::monostate, ImageRequest> image;
        std::variant<std::monostate, MprisRequest> mpris;
    };

    static QString idKey(const QJsonValue &id);
    static QString idKey(double id);
    void dispatch(const QJsonObject &request);
    void dispatchTyped(double id, const MetaRequest &request);
    void dispatchTypedImage(double id, const ImageRequest &request);
    void dispatchTypedMpris(double id, const MprisRequest &request);
    void deliverReply(const QJsonValue &id, const vb::ipc::Reply &reply);
    void deliverTypedReply(const QJsonValue &id, const MetaResult &result);
    void deliverTypedImageReply(const QJsonValue &id, const ImageResult &result);
    void deliverTypedMprisReply(const QJsonValue &id, const MprisResult &result);
    void deliverMprisCommand(const MprisCommandEvent &command);
    void deliverEvent(const QJsonObject &payload);
    void failAll(const QString &code, const QString &message);
    void onBackendReady();
    void onThreadFinished();

    QQmlEngine *_engine = nullptr;
    QThread *_thread = nullptr;
    QObject *_worker = nullptr;

    bool _ready = false;
    bool _starting = false;
    bool _stopping = false;
    bool _acceptingRequests = true;
    bool _failed = false;
    bool _restartRequested = false;
    bool _closing = false;
    QString _failure;
    QString _lastError;
    QString _cancelReadCommand = QStringLiteral("cancel");
    QString _cancelOperationCommand = QStringLiteral("cancel");

    double _nextId = 1;
    QHash<QString, Pending> _pending;
    std::deque<Queued> _queue;
};

} // namespace vb::mediaplayerapp
