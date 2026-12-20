#pragma once

// In-process host for the File Manager backend. The GUI process owns
// FsBackend and the Dispatcher (and its lane threads) on a dedicated worker
// thread; QML reaches it through the same request/event surface
// NativeBackend exposed, without spawning a second process or worker
// children.

#include "../src/backendtypes.h"

#include <QHash>
#include <QJSValue>
#include <QJsonObject>
#include <QObject>
#include <QPointer>
#include <QString>
#include <QVariant>
#include <QVariantMap>

#include <deque>
#include <optional>

class QThread;
class QQmlEngine;

namespace vb::filemanagerapp {

class FileManagerWorker;

class FileManagerBackendBridge : public QObject {
    Q_OBJECT
    friend class FileManagerWorker;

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
    explicit FileManagerBackendBridge(QObject *parent = nullptr);
    ~FileManagerBackendBridge() override;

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
    Q_INVOKABLE void reclaimMemory();
    QString busyDetail() const;
    int laneCount() const;
    int workerCount() const;

signals:
    void event(const QJSValue &payload);
    void stateChanged();

private:
    Q_SIGNAL void streamFrameDelivered(quint64 generation);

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
        qint64 bytes = 0;
        std::optional<ListingCommandRequest> listing;
        std::optional<StatOperationRequest> statOperation;
    };

    static QString idKey(const QJsonValue &id);
    static QString idKey(double id);
    void dispatch(const QJsonObject &request);
    void dispatchListing(double id, const ListingCommandRequest &request, qint64 wireBytes);
    void dispatchStatOperation(double id, const StatOperationRequest &request, qint64 wireBytes);
    void deliver(const QJsonObject &payload);
    void deliverReply(const QJsonValue &id, const vb::ipc::Reply &reply);
    void deliverSearchBatch(const SearchBatchEvent &event);
    void deliverListingReply(const QJsonValue &id, const ListingCommandResult &result);
    void deliverStatOperationReply(const QJsonValue &id, const StatOperationResult &result);
    void deliverListingBatch(const ListingBatchEvent &event);
    void deliverListingServiceEvent(const ListingServiceEvent &event);
    void failAll(const QString &code, const QString &message);
    void onBackendReady(const QJsonObject &ready);
    void onThreadFinished();

    QQmlEngine *_engine = nullptr;
    QThread *_thread = nullptr;
    QObject *_worker = nullptr;
    quint64 _workerGeneration = 0;

    bool _ready = false;
    bool _starting = false;
    bool _stopping = false;
    bool _acceptingRequests = true;
    bool _failed = false;
    bool _restartRequested = false;
    QString _failure;
    QString _lastError;
    QString _cancelReadCommand = QStringLiteral("cancelRead");
    QString _cancelOperationCommand = QStringLiteral("cancel");

    double _nextId = 1;
    QHash<QString, Pending> _pending;
    std::deque<Queued> _queue;
    qint64 _queuedBytes = 0;
};

} // namespace vb::filemanagerapp
