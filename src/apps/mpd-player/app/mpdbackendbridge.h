#pragma once

// In-process host for the MPD Player backend Service. The GUI process owns
// the Service on a dedicated worker thread; QML reaches it through the
// same request/event surface NativeBackend exposed, without spawning a
// second process.

#include <vb/ipc/reply.h>

#include "../src/backendtypes.h"

#include <QHash>
#include <QJSValue>
#include <QJsonObject>
#include <QObject>
#include <QPointer>
#include <QString>
#include <QTimer>
#include <QVariant>
#include <QVariantMap>

#include <deque>

class QThread;
class QQmlEngine;

namespace vb::mpdapp {

using vb::mpd::MpdLibraryStatus;
using vb::mpd::QueueLibraryReply;
using vb::mpd::QueueLibraryRequest;

class MpdBackendBridge : public QObject {
    Q_OBJECT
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
    explicit MpdBackendBridge(const QString &cacheDir = QString(), QObject *parent = nullptr);
    ~MpdBackendBridge() override;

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
    QString cancelReadCommand() const { return _cancelReadCommand; }
    void setCancelReadCommand(const QString &command) { _cancelReadCommand = command; }
    QString cancelOperationCommand() const { return _cancelOperationCommand; }
    void setCancelOperationCommand(const QString &command) { _cancelOperationCommand = command; }

    Q_INVOKABLE void start();
    Q_INVOKABLE void stop(const QString &shutdownCommand);
    Q_INVOKABLE double request(const QString &command, const QVariantMap &args,
                               const QJSValue &onOk, const QJSValue &onFail,
                               const QJSValue &onEvent, const QJSValue &owner);
    Q_INVOKABLE void release(const QJSValue &owner);
    Q_INVOKABLE bool withdraw(double id);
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
        bool typed = false;
        QJsonObject request;
        QueueLibraryRequest typedRequest;
    };

    static QString idKey(const QJsonValue &id);
    static QString idKey(double id);
    void dispatch(const QJsonObject &request);
    void dispatchTyped(const QueueLibraryRequest &request, const QJsonValue &id);
    void deliverReply(const QJsonValue &id, const vb::ipc::Reply &reply);
    void deliverTypedReply(const QJsonValue &id, const QueueLibraryReply &reply);
    void deliverLibraryEvent(const MpdLibraryStatus &status);
    void enqueueEvent(const QJsonObject &event, const QString &latestKey);
    void deliverEvent(const QJsonObject &event);
    void failAll(const QString &code, const QString &message);
    void onServiceReady();
    void finishStop();
    void onThreadFinished();

    QQmlEngine *_engine = nullptr;
    QThread *_thread = nullptr;
    QObject *_worker = nullptr;
    QObject *_service = nullptr;
    QString _cacheDir;

    bool _ready = false;
    bool _starting = false;
    bool _stopping = false;
    bool _acceptingRequests = true;
    bool _failed = false;
    bool _restartRequested = false;
    QString _failure;
    QString _lastError;
    QString _cancelReadCommand = QStringLiteral("cancelRead");
    QString _cancelOperationCommand;

    double _nextId = 1;
    QHash<QString, Pending> _pending;
    std::deque<Queued> _queue;

    QHash<QString, QJsonObject> _latestEvents;
    QStringList _latestOrder;
    QTimer _eventFlushTimer;
};

} // namespace vb::mpdapp
