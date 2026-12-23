#include "audiobackendbridge.h"

#include "../src/backendjs.h"
#include "../src/coordinatorprotocol.h"
#include "../src/service.h"

#include <vb/ipc/reply.h>

#include <QDBusConnection>
#include <QDBusMessage>
#include <QDBusPendingCall>
#include <QDBusPendingCallWatcher>
#include <QJsonArray>
#include <QJsonValue>
#include <QList>
#include <QSet>
#include <QMetaObject>
#include <QQmlEngine>
#include <QThread>
#include <QtGlobal>

#include <unistd.h>

namespace vb::audioapp {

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

bool isEqCommand(const QString &cmd)
{
    return cmd == QLatin1String("eqGet") || cmd == QLatin1String("eqUpdate")
        || cmd == QLatin1String("eqSetEnabled") || cmd == QLatin1String("eqSetOutput")
        || cmd == QLatin1String("eqRestart") || cmd == QLatin1String("eqPresetList")
        || cmd == QLatin1String("eqPresetSave") || cmd == QLatin1String("eqPresetLoad")
        || cmd == QLatin1String("eqPresetDelete") || cmd == QLatin1String("eqPresetImport")
        || cmd == QLatin1String("eqPresetExport");
}



} // namespace

AudioBackendBridge::AudioBackendBridge(const QString &stateDir, const QString &runtimeDir,
                                         QObject *parent)
    : QObject(parent)
    , _stateDir(stateDir)
    , _runtimeDir(runtimeDir)
{
    _eventFlushTimer.setSingleShot(true);
    _eventFlushTimer.setInterval(0);
    connect(&_eventFlushTimer, &QTimer::timeout, this, [this] {
        const QStringList order = _latestOrder;
        const QHash<QString, AudioEvent> events = _latestEvents;
        _latestOrder.clear();
        _latestEvents.clear();
        for (const QString &key : order) {
            const auto it = events.constFind(key);
            if (it != events.constEnd())
                deliverEvent(*it);
        }
    });
    ensureSignalConnected();
}

AudioBackendBridge::~AudioBackendBridge()
{
    _restartRequested = false;
    detachCoordinator();
    if (_signalConnected) {
        QDBusConnection::sessionBus().disconnect(
            QStringLiteral("org.vibranium.Audio"), QStringLiteral("/org/vibranium/Audio1"),
            QStringLiteral("org.vibranium.Audio1"), QStringLiteral("StateChanged"), this,
            SLOT(onCoordinatorStateChanged(QString)));
        _signalConnected = false;
    }
    if (_thread != nullptr && _thread->isRunning()) {
        _thread->quit();
        _thread->wait();
    }
}

QString AudioBackendBridge::idKey(const QJsonValue &id)
{
    if (id.isString())
        return id.toString();
    if (id.isDouble())
        return QString::number(qint64(id.toDouble()));
    return QString();
}

QString AudioBackendBridge::idKey(double id)
{
    return QString::number(qint64(id));
}

int AudioBackendBridge::workerCount() const
{
    if (_thread == nullptr || !_thread->isRunning() || _service == nullptr)
        return 0;
    auto *service = static_cast<vb::audio::Service *>(_service);
    if (QThread::currentThread() == _thread)
        return service->workerCount();
    int count = 0;
    QMetaObject::invokeMethod(service, [service, &count] {
        count = service->workerCount();
    }, Qt::BlockingQueuedConnection);
    return count;
}

void AudioBackendBridge::start()
{
    if (!_acceptingRequests)
        return;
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
    ensureSignalConnected();
    attachCoordinator();

    _thread = new QThread(this);
    _worker = new QObject;
    _worker->moveToThread(_thread);
    connect(_thread, &QThread::finished, _worker, &QObject::deleteLater);
    connect(_thread, &QThread::finished, this, &AudioBackendBridge::onThreadFinished,
            Qt::QueuedConnection);
    _thread->start();

    const QString stateDir = _stateDir;
    const QString runtimeDir = _runtimeDir;
    QObject *worker = _worker;
    QPointer<AudioBackendBridge> guard(this);
    QMetaObject::invokeMethod(worker, [guard, stateDir, runtimeDir, worker] {
        if (!guard)
            return;
        auto *service = new vb::audio::Service();
        service->setEqClientOnly(true);
        if (!stateDir.isEmpty() || !runtimeDir.isEmpty())
            service->setStatePaths(stateDir, runtimeDir);
        service->setParent(worker);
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
        service->setEventSink([guard](const AudioEvent &event) {
            if (!guard)
                return;
            QObject *target = guard.data();
            if (target == nullptr)
                return;
            const QString key = event.kind == AudioEvent::Kind::Graph
                    && event.graph.kind == GraphEventKind::NodeParams
                ? QStringLiteral("nodeParams:") + event.graph.ref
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
        service->startGraph();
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

void AudioBackendBridge::onServiceReady()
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
        if (_pending.contains(idKey(entry.id)))
            dispatch(entry.request);
    }

    QJsonArray commands{
        QStringLiteral("ping"), QStringLiteral("snapshot"), QStringLiteral("setVolume"),
        QStringLiteral("setDefault"), QStringLiteral("routeStream"), QStringLiteral("setProfile"),
        QStringLiteral("setRoute"), QStringLiteral("connectPorts"), QStringLiteral("disconnectLinks"),
        QStringLiteral("disconnectOwned"), QStringLiteral("monitorStart"), QStringLiteral("monitorStop"),
        QStringLiteral("eqGet"), QStringLiteral("eqUpdate"),
        QStringLiteral("eqSetEnabled"), QStringLiteral("eqSetOutput"), QStringLiteral("eqRestart"),
        QStringLiteral("eqPresetList"), QStringLiteral("eqPresetSave"), QStringLiteral("eqPresetLoad"),
        QStringLiteral("eqPresetDelete"), QStringLiteral("eqPresetImport"), QStringLiteral("eqPresetExport"),
        QStringLiteral("shutdown")};
    const QVariantMap ready{
        {QStringLiteral("event"), QStringLiteral("ready")},
        {QStringLiteral("protocol"), 1},
        {QStringLiteral("version"), QStringLiteral("1.0")},
        {QStringLiteral("pid"), double(::getpid())},
        {QStringLiteral("commands"), commands.toVariantList()},
    };
    emit event(variantMapToJsValue(_engine, ready));
}

void AudioBackendBridge::stop(const QString &shutdownCommand)
{
    _restartRequested = false;
    detachCoordinator();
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
    QPointer<AudioBackendBridge> guard(this);
    if (worker != nullptr) {
        QMetaObject::invokeMethod(worker, [guard, wasReady, shutdownCommand] {
            if (!guard || guard->_service == nullptr)
                return;
            auto *service = static_cast<vb::audio::Service *>(guard->_service);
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

void AudioBackendBridge::finishStop()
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

void AudioBackendBridge::onThreadFinished()
{
    detachCoordinator();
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

double AudioBackendBridge::request(const QString &command, const QVariantMap &args,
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
    QJsonObject request;
    for (auto it = args.constBegin(); it != args.constEnd(); ++it) {
        if (!it.value().isValid())
            continue;
        request.insert(it.key(), QJsonValue::fromVariant(it.value()));
    }
    request.insert(QStringLiteral("id"), id);
    request.insert(QStringLiteral("cmd"), command);
    request.insert(QStringLiteral("interactive"), true);

    Pending pending;
    pending.onOk = onOk;
    pending.onFail = onFail;
    pending.onEvent = onEvent;
    pending.owner = owner;
    if (command != _cancelReadCommand)
        pending.replaceKey = args.value(QStringLiteral("replaceKey")).toString();
    _pending.insert(key, pending);

    if (_ready && _service != nullptr) {
        dispatch(request);
        return id;
    }
    if (!_starting && !_stopping && (_thread == nullptr || !_thread->isRunning()))
        start();
    _queue.push_back(Queued{id, request});
    return id;
}

void AudioBackendBridge::dispatch(const QJsonObject &request)
{
    if (isEqCommand(request.value(QStringLiteral("cmd")).toString())) {
        dispatchEq(request);
        return;
    }
    if (_worker == nullptr || _service == nullptr)
        return;
    QObject *worker = _worker;
    QPointer<AudioBackendBridge> guard(this);
    QMetaObject::invokeMethod(worker, [guard, request] {
        if (!guard || guard->_service == nullptr)
            return;
        auto *service = static_cast<vb::audio::Service *>(guard->_service);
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

void AudioBackendBridge::ensureSignalConnected()
{
    if (_signalConnected)
        return;
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return;
    _signalConnected = bus.connect(
        QStringLiteral("org.vibranium.Audio"), QStringLiteral("/org/vibranium/Audio1"),
        QStringLiteral("org.vibranium.Audio1"), QStringLiteral("StateChanged"), this,
        SLOT(onCoordinatorStateChanged(QString)));
}

void AudioBackendBridge::attachCoordinator()
{
    if (_attached)
        return;
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return;
    const QDBusMessage message = QDBusMessage::createMethodCall(
        QStringLiteral("org.vibranium.Audio"), QStringLiteral("/org/vibranium/Audio1"),
        QStringLiteral("org.vibranium.Audio1"), QStringLiteral("Attach"));
    _attached = true;
    const QDBusPendingCall call = bus.asyncCall(message, 10000);
    auto *watcher = new QDBusPendingCallWatcher(call, this);
    QPointer<AudioBackendBridge> guard(this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this,
            [guard](QDBusPendingCallWatcher *self) {
                self->deleteLater();
                if (!guard)
                    return;
                if (self->reply().type() == QDBusMessage::ErrorMessage)
                    guard->_attached = false;
            });
}

void AudioBackendBridge::detachCoordinator()
{
    if (!_attached)
        return;
    _attached = false;
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return;
    const QDBusMessage message = QDBusMessage::createMethodCall(
        QStringLiteral("org.vibranium.Audio"), QStringLiteral("/org/vibranium/Audio1"),
        QStringLiteral("org.vibranium.Audio1"), QStringLiteral("Detach"));
    const QDBusPendingCall call = bus.asyncCall(message, 10000);
    auto *watcher = new QDBusPendingCallWatcher(call, this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this,
            [](QDBusPendingCallWatcher *self) { self->deleteLater(); });
}

void AudioBackendBridge::dispatchEq(const QJsonObject &request)
{
    const QString cmd = request.value(QStringLiteral("cmd")).toString();
    const QJsonValue id = request.value(QStringLiteral("id"));
    ensureSignalConnected();
    if (!_attached)
        attachCoordinator();
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected()) {
        deliverReply(id, vb::ipc::Reply::fail(QStringLiteral("unavailable"),
                                              QStringLiteral("Equalizer service unavailable")));
        return;
    }

    QDBusMessage message;
    if (cmd == QLatin1String("eqGet")) {
        message = QDBusMessage::createMethodCall(
            QStringLiteral("org.vibranium.Audio"), QStringLiteral("/org/vibranium/Audio1"),
            QStringLiteral("org.vibranium.Audio1"), QStringLiteral("GetState"));
    } else if (cmd == QLatin1String("eqUpdate")) {
        message = QDBusMessage::createMethodCall(
            QStringLiteral("org.vibranium.Audio"), QStringLiteral("/org/vibranium/Audio1"),
            QStringLiteral("org.vibranium.Audio1"), QStringLiteral("SetEq"));
        message << vb::audio::coordinatorprotocol::encodeEqUpdate(request);
    } else if (cmd == QLatin1String("eqSetEnabled")) {
        message = QDBusMessage::createMethodCall(
            QStringLiteral("org.vibranium.Audio"), QStringLiteral("/org/vibranium/Audio1"),
            QStringLiteral("org.vibranium.Audio1"), QStringLiteral("SetEqEnabled"));
        message << request.value(QStringLiteral("enabled")).toBool();
    } else if (cmd == QLatin1String("eqSetOutput")) {
        message = QDBusMessage::createMethodCall(
            QStringLiteral("org.vibranium.Audio"), QStringLiteral("/org/vibranium/Audio1"),
            QStringLiteral("org.vibranium.Audio1"), QStringLiteral("SetEqOutput"));
        const QString name = request.value(QStringLiteral("name")).toString();
        message << name << request.value(QStringLiteral("label")).toString(name);
    } else if (cmd == QLatin1String("eqRestart")) {
        message = QDBusMessage::createMethodCall(
            QStringLiteral("org.vibranium.Audio"), QStringLiteral("/org/vibranium/Audio1"),
            QStringLiteral("org.vibranium.Audio1"), QStringLiteral("RestartEq"));
    } else if (cmd == QLatin1String("eqPresetList")) {
        message = QDBusMessage::createMethodCall(
            QStringLiteral("org.vibranium.Audio"), QStringLiteral("/org/vibranium/Audio1"),
            QStringLiteral("org.vibranium.Audio1"), QStringLiteral("PresetList"));
    } else if (cmd == QLatin1String("eqPresetSave") || cmd == QLatin1String("eqPresetLoad")
               || cmd == QLatin1String("eqPresetDelete") || cmd == QLatin1String("eqPresetExport")) {
        const QString method = cmd == QLatin1String("eqPresetSave") ? QStringLiteral("PresetSave")
            : cmd == QLatin1String("eqPresetLoad") ? QStringLiteral("PresetLoad")
            : cmd == QLatin1String("eqPresetDelete") ? QStringLiteral("PresetDelete")
            : QStringLiteral("PresetExport");
        message = QDBusMessage::createMethodCall(
            QStringLiteral("org.vibranium.Audio"), QStringLiteral("/org/vibranium/Audio1"),
            QStringLiteral("org.vibranium.Audio1"), method);
        message << request.value(QStringLiteral("name")).toString();
    } else if (cmd == QLatin1String("eqPresetImport")) {
        message = QDBusMessage::createMethodCall(
            QStringLiteral("org.vibranium.Audio"), QStringLiteral("/org/vibranium/Audio1"),
            QStringLiteral("org.vibranium.Audio1"), QStringLiteral("PresetImport"));
        message << request.value(QStringLiteral("name")).toString()
                << request.value(QStringLiteral("text")).toString();
    } else {
        deliverReply(id, vb::ipc::Reply::fail(QStringLiteral("unknown-command"),
                                              QStringLiteral("Unknown command: %1").arg(cmd)));
        return;
    }

    const QDBusPendingCall call = bus.asyncCall(message, 10000);
    auto *watcher = new QDBusPendingCallWatcher(call, this);
    QPointer<AudioBackendBridge> guard(this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this,
            [guard, id, cmd](QDBusPendingCallWatcher *self) {
                self->deleteLater();
                if (!guard)
                    return;
                const QString key = idKey(id);
                if (!guard->_pending.contains(key))
                    return;
                const QDBusMessage reply = self->reply();
                if (reply.type() == QDBusMessage::ErrorMessage) {
                    guard->deliverReply(id, vb::ipc::Reply::fail(
                        QStringLiteral("unavailable"),
                        QStringLiteral("Equalizer service unavailable")));
                    return;
                }
                const QList<QVariant> args = reply.arguments();
                if (args.isEmpty()) {
                    guard->deliverReply(id, vb::ipc::Reply::fail(
                        QStringLiteral("unavailable"),
                        QStringLiteral("Equalizer service unavailable")));
                    return;
                }
                if (cmd == QLatin1String("eqGet")) {
                    guard->deliverReply(id,
                                        vb::audio::coordinatorprotocol::parseEqState(args.first().toString()));
                    return;
                }
                guard->deliverReply(id,
                                    vb::audio::coordinatorprotocol::parseEnvelope(args.first().toString()));
            });
}

void AudioBackendBridge::onCoordinatorStateChanged(const QString &state)
{
    const auto event = vb::audio::coordinatorprotocol::parseStateEvent(state);
    if (!event.has_value())
        return;
    enqueueEvent(AudioEvent::fromEqState(*event), QString());
}

void AudioBackendBridge::deliverReply(const QJsonValue &id, const vb::ipc::Reply &reply)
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

void AudioBackendBridge::enqueueEvent(const AudioEvent &event, const QString &latestKey)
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

void AudioBackendBridge::deliverEvent(const AudioEvent &payloadEvent)
{
    if (payloadEvent.kind == AudioEvent::Kind::Graph) {
        const QJSValue payload = vb::audio::graphEventToJsValue(_engine, payloadEvent.graph);
        quint32 id = 0;
        if (vb::audio::graphEventHasId(payloadEvent.graph, id)) {
            const QString key = idKey(double(id));
            auto it = _pending.find(key);
            if (it != _pending.end()) {
                if (it->onEvent.isCallable() && _engine != nullptr)
                    it->onEvent.call(QJSValueList{payload});
                return;
            }
        }
        emit event(payload);
        return;
    }
    QJsonObject payload = payloadEvent.eqState;
    payload.insert(QStringLiteral("event"), QStringLiteral("eqState"));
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

void AudioBackendBridge::release(const QJSValue &owner)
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

bool AudioBackendBridge::withdraw(double id)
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

void AudioBackendBridge::failAll(const QString &code, const QString &message)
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

} // namespace vb::audioapp
