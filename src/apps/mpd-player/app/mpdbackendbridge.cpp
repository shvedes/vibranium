#include "mpdbackendbridge.h"

#include "../src/service.h"

#include <vb/ipc/reply.h>

#include <QJsonArray>
#include <QJsonValue>
#include <QSet>
#include <QMetaObject>
#include <QQmlEngine>
#include <QThread>
#include <QtGlobal>

#include <unistd.h>

namespace vb::mpdapp {

namespace {

constexpr int kMaxPendingRequests = 128;

QJSValue jsonToJsValue(QQmlEngine *engine, const QJsonValue &value)
{
    if (engine == nullptr)
        return QJSValue();
    switch (value.type()) {
    case QJsonValue::Null:
    case QJsonValue::Undefined:
        return QJSValue(QJSValue::NullValue);
    case QJsonValue::Bool:
        return QJSValue(value.toBool());
    case QJsonValue::Double:
        return QJSValue(value.toDouble());
    case QJsonValue::String:
        return QJSValue(value.toString());
    case QJsonValue::Array: {
        const QJsonArray array = value.toArray();
        QJSValue result = engine->newArray(static_cast<uint>(array.size()));
        for (qsizetype i = 0; i < array.size(); ++i)
            result.setProperty(static_cast<quint32>(i), jsonToJsValue(engine, array.at(i)));
        return result;
    }
    case QJsonValue::Object: {
        const QJsonObject object = value.toObject();
        QJSValue result = engine->newObject();
        for (auto it = object.constBegin(); it != object.constEnd(); ++it)
            result.setProperty(it.key(), jsonToJsValue(engine, it.value()));
        return result;
    }
    }
    return QJSValue(QJSValue::UndefinedValue);
}

QJSValue jsonObjectToJsValue(QQmlEngine *engine, const QJsonObject &object)
{
    return jsonToJsValue(engine, QJsonValue(object));
}

QJSValue variantMapToJsValue(QQmlEngine *engine, const QVariantMap &map)
{
    return jsonToJsValue(engine, QJsonObject::fromVariantMap(map));
}

QJSValue resultObjectToJsValue(QQmlEngine *engine, const QJsonObject &object)
{
    if (engine == nullptr)
        return QJSValue();
    return jsonObjectToJsValue(engine, object);
}

} // namespace

MpdBackendBridge::MpdBackendBridge(const QString &cacheDir, QObject *parent)
    : QObject(parent)
    , _cacheDir(cacheDir)
{
    _eventFlushTimer.setSingleShot(true);
    _eventFlushTimer.setInterval(0);
    connect(&_eventFlushTimer, &QTimer::timeout, this, [this] {
        const QStringList order = _latestOrder;
        const QHash<QString, QJsonObject> events = _latestEvents;
        _latestOrder.clear();
        _latestEvents.clear();
        for (const QString &key : order) {
            const auto it = events.constFind(key);
            if (it != events.constEnd())
                deliverEvent(*it);
        }
    });
}

MpdBackendBridge::~MpdBackendBridge()
{
    _restartRequested = false;
    if (_thread != nullptr && _thread->isRunning()) {
        _thread->quit();
        _thread->wait();
    }
}

QString MpdBackendBridge::idKey(const QJsonValue &id)
{
    if (id.isString())
        return id.toString();
    if (id.isDouble())
        return QString::number(qint64(id.toDouble()));
    return QString();
}

QString MpdBackendBridge::idKey(double id)
{
    return QString::number(qint64(id));
}

int MpdBackendBridge::laneCount() const
{
    if (!_ready || _service == nullptr)
        return 0;
    auto *service = static_cast<vb::mpd::Service *>(_service);
    if (QThread::currentThread() == service->thread())
        return service->laneCount();
    int count = 0;
    QMetaObject::invokeMethod(service, [service, &count] {
        count = service->laneCount();
    }, Qt::BlockingQueuedConnection);
    return count;
}

int MpdBackendBridge::workerCount() const
{
    if (!_ready || _service == nullptr)
        return 0;
    auto *service = static_cast<vb::mpd::Service *>(_service);
    if (QThread::currentThread() == service->thread())
        return service->workerCount();
    int count = 0;
    QMetaObject::invokeMethod(service, [service, &count] {
        count = service->workerCount();
    }, Qt::BlockingQueuedConnection);
    return count;
}

void MpdBackendBridge::start()
{
    if (!_acceptingRequests)
        return;
    // The old worker is still closing, so start again once it has finished.
    if (_stopping) {
        _restartRequested = true;
        return;
    }
    if (_thread != nullptr && _thread->isRunning())
        return;
    if (_starting)
        return;
    _starting = true;
    _failed = false;
    _failure.clear();
    _lastError.clear();
    emit stateChanged();

    _thread = new QThread(this);
    _worker = new QObject;
    _worker->moveToThread(_thread);
    connect(_thread, &QThread::finished, _worker, &QObject::deleteLater);
    connect(_thread, &QThread::finished, this, &MpdBackendBridge::onThreadFinished,
            Qt::QueuedConnection);
    _thread->start();

    const QString cacheDir = _cacheDir;
    QObject *worker = _worker;
    // The service lives on the worker thread. Each callback below hops back to
    // this thread, and the guard drops it if the bridge is already gone.
    QPointer<MpdBackendBridge> guard(this);
    QMetaObject::invokeMethod(worker, [guard, cacheDir, worker] {
        if (!guard)
            return;
        auto *service = new vb::mpd::Service();
        if (!cacheDir.isEmpty())
            service->setCacheDir(cacheDir);
        service->setParent(worker);
        QObject *svcObject = service;
        Q_UNUSED(svcObject);
        service->setResponder([guard](QJsonValue id, const vb::ipc::Reply &reply) {
            if (!guard)
                return;
            QObject *target = guard.data();
            if (target == nullptr)
                return;
            QMetaObject::invokeMethod(target, [guard, id, reply] {
                if (guard)
                    guard->deliverReply(id, reply);
            }, Qt::QueuedConnection);
        });
        service->setQueueLibraryResponder([guard](QJsonValue id, const QueueLibraryReply &reply) {
            if (!guard)
                return;
            QObject *target = guard.data();
            if (target == nullptr)
                return;
            QMetaObject::invokeMethod(target, [guard, id, reply] {
                if (guard)
                    guard->deliverTypedReply(id, reply);
            }, Qt::QueuedConnection);
        });
        service->setLibraryEventSink([guard](const MpdLibraryStatus &status) {
            if (!guard)
                return;
            QObject *target = guard.data();
            if (target == nullptr)
                return;
            QMetaObject::invokeMethod(target, [guard, status] {
                if (guard)
                    guard->deliverLibraryEvent(status);
            }, Qt::QueuedConnection);
        });
        service->setEventSink([guard](const QJsonObject &event) {
            if (!guard)
                return;
            QObject *target = guard.data();
            if (target == nullptr)
                return;
            // "changed" events share a key so that only the latest one is delivered.
            const QString key = event.value(QStringLiteral("event")).toString()
                        == QLatin1String("changed")
                ? QStringLiteral("changed")
                : QString();
            QMetaObject::invokeMethod(target, [guard, event, key] {
                if (guard)
                    guard->enqueueEvent(event, key);
            }, Qt::QueuedConnection);
        });
        service->setDrained([guard] {
            if (!guard)
                return;
            QObject *target = guard.data();
            if (target == nullptr)
                return;
            QMetaObject::invokeMethod(target, [guard] {
                if (guard)
                    guard->finishStop();
            }, Qt::QueuedConnection);
        });
        guard->_service = service;
        QObject *target = guard.data();
        if (target != nullptr) {
            QMetaObject::invokeMethod(target, [guard] {
                if (guard)
                    guard->onServiceReady();
            }, Qt::QueuedConnection);
        }
    }, Qt::QueuedConnection);
}

void MpdBackendBridge::onServiceReady()
{
    if (!_starting || _stopping || _service == nullptr)
        return;
    _starting = false;
    _ready = true;
    _failed = false;
    _failure.clear();
    emit stateChanged();

    const std::deque<Queued> queued = std::move(_queue);
    _queue.clear();
    for (const Queued &entry : queued) {
        if (!_pending.contains(idKey(entry.id)))
            continue;
        if (entry.typed)
            dispatchTyped(entry.typedRequest, QJsonValue(entry.id));
        else
            dispatch(entry.request);
    }

    QJsonArray commands{
        QStringLiteral("ping"), QStringLiteral("shutdown"), QStringLiteral("configure"),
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
        QStringLiteral("addMany"), QStringLiteral("recentTracks"), QStringLiteral("recentlyPlayed"),
        QStringLiteral("artistBanner"), QStringLiteral("cancelRead"),
        QStringLiteral("rawCommand")};
    const QVariantMap ready{
        {QStringLiteral("event"), QStringLiteral("ready")},
        {QStringLiteral("protocol"), 1},
        {QStringLiteral("version"), QStringLiteral("1.0")},
        {QStringLiteral("pid"), double(::getpid())},
        {QStringLiteral("commands"), commands.toVariantList()},
    };
    emit event(variantMapToJsValue(_engine, ready));
}

void MpdBackendBridge::stop(const QString &shutdownCommand)
{
    _restartRequested = false;
    if (_stopping)
        return;
    if (_thread == nullptr || !_thread->isRunning()) {
        _ready = false;
        _starting = false;
        _failed = false;
        _failure.clear();
        emit stateChanged();
        failAll(QStringLiteral("backend-stopping"), QStringLiteral("The native backend is closing."));
        return;
    }
    _stopping = true;
    const bool wasReady = _ready;
    _ready = false;
    _starting = false;
    _failed = false;
    _failure.clear();
    emit stateChanged();
    failAll(QStringLiteral("backend-stopping"), QStringLiteral("The native backend is closing."));

    QObject *worker = _worker;
    QPointer<MpdBackendBridge> guard(this);
    if (worker != nullptr) {
        QMetaObject::invokeMethod(worker, [guard, wasReady, shutdownCommand] {
            if (!guard || guard->_service == nullptr)
                return;
            auto *service = static_cast<vb::mpd::Service *>(guard->_service);
            if (wasReady && !shutdownCommand.isEmpty()) {
                QJsonObject request{
                    {QStringLiteral("id"), 0},
                    {QStringLiteral("cmd"), shutdownCommand},
                    {QStringLiteral("interactive"), true},
                };
                service->handle(request);
            } else {
                service->requestEof();
            }
        }, Qt::QueuedConnection);
    }
    QTimer::singleShot(1500, this, [guard] {
        if (guard)
            guard->finishStop();
    });
}

void MpdBackendBridge::finishStop()
{
    if (!_stopping)
        return;
    if (_thread != nullptr && _thread->isRunning()) {
        _thread->quit();
        return;
    }
    if (_thread == nullptr)
        onThreadFinished();
}

void MpdBackendBridge::onThreadFinished()
{
    _worker = nullptr;
    _service = nullptr;
    if (_thread != nullptr) {
        _thread->deleteLater();
        _thread = nullptr;
    }
    const bool wasStopping = _stopping;
    _stopping = false;
    emit stateChanged();
    if (_restartRequested) {
        _restartRequested = false;
        start();
    } else if (wasStopping) {
        _ready = false;
        _starting = false;
    }
}

double MpdBackendBridge::request(const QString &command, const QVariantMap &args,
                                 const QJSValue &onOk, const QJSValue &onFail,
                                 const QJSValue &onEvent, const QJSValue &owner)
{
    if (!_acceptingRequests)
        return 0;
    if (_stopping && !_restartRequested) {
        if (onFail.isCallable() && _engine != nullptr) {
            const QVariantMap error{
                {QStringLiteral("code"), QStringLiteral("backend-stopping")},
                {QStringLiteral("message"), QStringLiteral("The native backend is closing.")},
            };
            onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
        }
        return 0;
    }
    const double id = _nextId++;
    const QString key = idKey(id);
    const int limit = _ready
        ? ((!command.isEmpty() && command == _cancelOperationCommand)
               ? kMaxPendingRequests * 3
               : ((!command.isEmpty() && command == _cancelReadCommand)
                      ? kMaxPendingRequests * 2
                      : kMaxPendingRequests))
        : kMaxPendingRequests;
    if (_pending.size() >= limit) {
        if (onFail.isCallable() && _engine != nullptr) {
            const QVariantMap error{
                {QStringLiteral("code"), QStringLiteral("busy")},
                {QStringLiteral("message"), QStringLiteral("The native request queue is full")},
            };
            onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
        }
        return 0;
    }
    const bool typed = vb::mpd::isQueueLibraryCommand(command);
    QueueLibraryRequest typedRequest;
    QJsonObject request;
    if (typed) {
        typedRequest = vb::mpd::queueLibraryRequestFromVariant(command, args);
    } else {
        for (auto it = args.constBegin(); it != args.constEnd(); ++it) {
            if (!it.value().isValid())
                continue;
            request.insert(it.key(), QJsonValue::fromVariant(it.value()));
        }
        request.insert(QStringLiteral("id"), id);
        request.insert(QStringLiteral("cmd"), command);
        request.insert(QStringLiteral("interactive"), true);
    }

    Pending pending;
    pending.onOk = onOk;
    pending.onFail = onFail;
    pending.onEvent = onEvent;
    pending.owner = owner;
    if (command != _cancelReadCommand)
        pending.replaceKey = args.value(QStringLiteral("replaceKey")).toString();
    _pending.insert(key, pending);

    if (_ready && _service != nullptr) {
        if (typed)
            dispatchTyped(typedRequest, QJsonValue(id));
        else
            dispatch(request);
        return id;
    }
    if (!_starting && !_stopping && (_thread == nullptr || !_thread->isRunning()))
        start();
    _queue.push_back(Queued{id, typed, request, typedRequest});
    return id;
}

void MpdBackendBridge::dispatch(const QJsonObject &request)
{
    if (_worker == nullptr || _service == nullptr)
        return;
    QObject *worker = _worker;
    QPointer<MpdBackendBridge> guard(this);
    QMetaObject::invokeMethod(worker, [guard, request] {
        if (!guard || guard->_service == nullptr)
            return;
        auto *service = static_cast<vb::mpd::Service *>(guard->_service);
        const vb::ipc::Reply reply = service->handle(request);
        if (reply.isEmpty())
            return;
        const QJsonValue id = request.value(QStringLiteral("id"));
        QObject *target = guard.data();
        if (target == nullptr)
            return;
        QMetaObject::invokeMethod(target, [guard, id, reply] {
            if (guard)
                guard->deliverReply(id, reply);
        }, Qt::QueuedConnection);
    }, Qt::QueuedConnection);
}

void MpdBackendBridge::dispatchTyped(const QueueLibraryRequest &request, const QJsonValue &id)
{
    if (_worker == nullptr || _service == nullptr)
        return;
    QObject *worker = _worker;
    QPointer<MpdBackendBridge> guard(this);
    QMetaObject::invokeMethod(worker, [guard, request, id] {
        if (!guard || guard->_service == nullptr)
            return;
        auto *service = static_cast<vb::mpd::Service *>(guard->_service);
        const QueueLibraryReply reply = service->handleQueueLibrary(request, id);
        if (reply.pending)
            return;
        QObject *target = guard.data();
        if (target == nullptr)
            return;
        QMetaObject::invokeMethod(target, [guard, id, reply] {
            if (guard)
                guard->deliverTypedReply(id, reply);
        }, Qt::QueuedConnection);
    }, Qt::QueuedConnection);
}

void MpdBackendBridge::deliverTypedReply(const QJsonValue &id, const QueueLibraryReply &reply)
{
    const QString key = idKey(id);
    auto it = _pending.find(key);
    if (it == _pending.end())
        return;
    const Pending pending = it.value();
    _pending.erase(it);
    if (reply.ok) {
        if (pending.onOk.isCallable() && _engine != nullptr)
            pending.onOk.call(QJSValueList{vb::mpd::queueLibraryReplyToJsValue(_engine, reply)});
        return;
    }
    if (pending.onFail.isCallable() && _engine != nullptr) {
        QVariantMap error;
        error.insert(QStringLiteral("code"),
                     reply.error.code.isEmpty() ? QStringLiteral("failed") : reply.error.code);
        error.insert(QStringLiteral("message"),
                     reply.error.message.isEmpty() ? QStringLiteral("The operation failed")
                                                   : reply.error.message);
        pending.onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
    }
}

void MpdBackendBridge::deliverLibraryEvent(const MpdLibraryStatus &status)
{
    emit event(vb::mpd::libraryEventToJsValue(_engine, status));
}

void MpdBackendBridge::deliverReply(const QJsonValue &id, const vb::ipc::Reply &reply)
{
    const QString key = idKey(id);
    auto it = _pending.find(key);
    if (it == _pending.end())
        return;
    const Pending pending = it.value();
    _pending.erase(it);
    if (reply.isOk()) {
        if (pending.onOk.isCallable() && _engine != nullptr)
            pending.onOk.call(QJSValueList{resultObjectToJsValue(_engine, reply.resultObject())});
        return;
    }
    if (pending.onFail.isCallable() && _engine != nullptr) {
        QVariantMap error;
        error.insert(QStringLiteral("code"),
                     reply.errorCode().isEmpty() ? QStringLiteral("failed") : reply.errorCode());
        error.insert(QStringLiteral("message"),
                     reply.errorMessage().isEmpty() ? QStringLiteral("The operation failed")
                                                    : reply.errorMessage());
        pending.onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
    }
}

void MpdBackendBridge::enqueueEvent(const QJsonObject &event, const QString &latestKey)
{
    if (latestKey.isEmpty()) {
        deliverEvent(event);
        return;
    }
    if (!_latestEvents.contains(latestKey))
        _latestOrder.append(latestKey);
    _latestEvents.insert(latestKey, event);
    if (!_eventFlushTimer.isActive())
        _eventFlushTimer.start();
}

void MpdBackendBridge::deliverEvent(const QJsonObject &payload)
{
    const QString kind = payload.value(QStringLiteral("event")).toString();
    if (kind == QLatin1String("error")) {
        _lastError = payload.value(QStringLiteral("message")).toString();
        emit stateChanged();
    }
    if (payload.contains(QStringLiteral("id"))) {
        const QString key = idKey(payload.value(QStringLiteral("id")));
        auto it = _pending.find(key);
        if (it != _pending.end()) {
            if (it->onEvent.isCallable() && _engine != nullptr)
                it->onEvent.call(QJSValueList{jsonObjectToJsValue(_engine, payload)});
            return;
        }
    }
    emit event(jsonObjectToJsValue(_engine, payload));
}

void MpdBackendBridge::release(const QJSValue &owner)
{
    QSet<QString> cancelKeys;
    for (auto it = _pending.begin(); it != _pending.end();) {
        if (it->owner.strictlyEquals(owner)) {
            if (!it->replaceKey.isEmpty())
                cancelKeys.insert(it->replaceKey);
            it = _pending.erase(it);
        } else {
            ++it;
        }
    }
    for (auto it = _queue.begin(); it != _queue.end();) {
        if (!_pending.contains(idKey(it->id)))
            it = _queue.erase(it);
        else
            ++it;
    }
    if (!_ready || _cancelReadCommand.isEmpty())
        return;
    for (const Pending &pending : _pending) {
        if (!pending.replaceKey.isEmpty())
            cancelKeys.remove(pending.replaceKey);
    }
    const QJSValue none;
    for (const QString &key : cancelKeys)
        request(_cancelReadCommand, QVariantMap{{QStringLiteral("replaceKey"), key}},
                none, none, none, none);
}

bool MpdBackendBridge::withdraw(double id)
{
    const QString key = idKey(id);
    for (auto it = _queue.begin(); it != _queue.end(); ++it) {
        if (idKey(it->id) != key)
            continue;
        _queue.erase(it);
        auto pending = _pending.find(key);
        if (pending != _pending.end()) {
            const Pending entry = pending.value();
            _pending.erase(pending);
            if (entry.onFail.isCallable() && _engine != nullptr) {
                const QVariantMap error{
                    {QStringLiteral("code"), QStringLiteral("cancelled")},
                    {QStringLiteral("message"), QStringLiteral("The operation was cancelled.")},
                };
                entry.onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
            }
        }
        return true;
    }
    return false;
}

void MpdBackendBridge::failAll(const QString &code, const QString &message)
{
    const QHash<QString, Pending> pending = _pending;
    _pending.clear();
    _queue.clear();
    for (const Pending &entry : pending) {
        if (entry.onFail.isCallable() && _engine != nullptr) {
            const QVariantMap error{
                {QStringLiteral("code"), code},
                {QStringLiteral("message"), message},
            };
            entry.onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
        }
    }
}

} // namespace vb::mpdapp
