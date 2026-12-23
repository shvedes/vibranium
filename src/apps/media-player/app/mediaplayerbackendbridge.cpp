#include "mediaplayerbackendbridge.h"

#include "../src/dispatcher.h"

#include <vb/ipc/reply.h>

#include <QJsonArray>
#include <QJsonValue>
#include <QMetaObject>
#include <QQmlEngine>
#include <QSet>
#include <QThread>
#include <QtGlobal>

#include <unistd.h>

namespace vb::mediaplayerapp {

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

QJSValue metaResultToJsValue(QQmlEngine *engine, const MetaResult &result)
{
    if (engine == nullptr)
        return QJSValue();
    if (const auto *probe = std::get_if<ProbeResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("durationMs"), QJSValue(probe->durationMs));
        object.setProperty(QStringLiteral("hasVideo"), QJSValue(probe->hasVideo));
        object.setProperty(QStringLiteral("hasAudio"), QJSValue(probe->hasAudio));
        object.setProperty(QStringLiteral("hasArtwork"), QJSValue(probe->hasArtwork));
        object.setProperty(QStringLiteral("frameRate"), QJSValue(probe->frameRate));
        object.setProperty(QStringLiteral("width"), QJSValue(double(probe->width)));
        object.setProperty(QStringLiteral("height"), QJSValue(double(probe->height)));
        if (probe->title.has_value())
            object.setProperty(QStringLiteral("title"), QJSValue(*probe->title));
        if (probe->artist.has_value())
            object.setProperty(QStringLiteral("artist"), QJSValue(*probe->artist));
        if (probe->album.has_value())
            object.setProperty(QStringLiteral("album"), QJSValue(*probe->album));
        if (probe->lyrics.has_value())
            object.setProperty(QStringLiteral("lyrics"), QJSValue(*probe->lyrics));
        object.setProperty(QStringLiteral("path"), QJSValue(probe->path));
        object.setProperty(QStringLiteral("cached"), QJSValue(probe->cached));
        return object;
    }
    if (const auto *full = std::get_if<ProbeFullResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("path"), QJSValue(full->path));
        object.setProperty(QStringLiteral("json"), QJSValue(full->json));
        return object;
    }
    if (const auto *stat = std::get_if<StatResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("path"), QJSValue(stat->path));
        object.setProperty(QStringLiteral("exists"), QJSValue(stat->exists));
        object.setProperty(QStringLiteral("isDir"), QJSValue(stat->isDir));
        object.setProperty(QStringLiteral("isFile"), QJSValue(stat->isFile));
        object.setProperty(QStringLiteral("size"), QJSValue(double(stat->size)));
        return object;
    }
    return engine->newObject();
}

QJSValue imageResultToJsValue(QQmlEngine *engine, const ImageResult &result)
{
    if (engine == nullptr)
        return QJSValue();
    if (const auto *info = std::get_if<ImageInfoResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("width"), QJSValue(double(info->width)));
        object.setProperty(QStringLiteral("height"), QJSValue(double(info->height)));
        object.setProperty(QStringLiteral("bands"), QJSValue(double(info->bands)));
        object.setProperty(QStringLiteral("pages"), QJSValue(double(info->pages)));
        object.setProperty(QStringLiteral("format"), QJSValue(info->format));
        object.setProperty(QStringLiteral("interpretation"), QJSValue(info->interpretation));
        object.setProperty(QStringLiteral("hasAlpha"), QJSValue(info->hasAlpha));
        object.setProperty(QStringLiteral("needsStretch"), QJSValue(info->needsStretch));
        object.setProperty(QStringLiteral("displayLo"), QJSValue(info->displayLo));
        object.setProperty(QStringLiteral("displayHi"), QJSValue(info->displayHi));
        object.setProperty(QStringLiteral("path"), QJSValue(info->path));
        return object;
    }
    if (const auto *file = std::get_if<ImageFileResult>(&result)) {
        QJSValue object = engine->newObject();
        object.setProperty(QStringLiteral("path"), QJSValue(file->path));
        object.setProperty(QStringLiteral("cached"), QJSValue(file->cached));
        return object;
    }
    return engine->newObject();
}

} // namespace

// All members are touched only on the bridge's worker thread (or during
// initialize before the first queued call).
class MediaPlayerWorker : public QObject {
public:
    explicit MediaPlayerWorker(QPointer<MediaPlayerBackendBridge> guard)
        : _guard(std::move(guard))
    {
    }

    ~MediaPlayerWorker() override { destroy(); }

    void initialize()
    {
        if (_dispatcher != nullptr)
            return;
        _transport = new Transport(this);
        _dispatcher = new Dispatcher(_transport);
        if (_guard) {
            QMetaObject::invokeMethod(_guard.data(), [guard = _guard] {
                if (guard)
                    guard->onBackendReady();
            }, Qt::QueuedConnection);
        }
    }

    void handle(const QJsonObject &request)
    {
        if (_dispatcher != nullptr)
            _dispatcher->handle(request);
    }

    void handleMeta(qint64 id, const MetaRequest &request)
    {
        if (_dispatcher != nullptr)
            _dispatcher->handleMeta(id, request);
    }

    void handleImage(qint64 id, const ImageRequest &request)
    {
        if (_dispatcher != nullptr)
            _dispatcher->handleImage(id, request);
    }

    void handleMpris(const QJsonValue &id, const MprisRequest &request)
    {
        if (_dispatcher != nullptr)
            _dispatcher->handleMpris(id, request);
    }

    QString busyDetail() const
    {
        return _dispatcher != nullptr ? _dispatcher->busyDetail() : QString();
    }

    int laneCount() const
    {
        return _dispatcher != nullptr ? _dispatcher->laneCount() : 0;
    }

    int workerCount() const
    {
        return _dispatcher != nullptr ? _dispatcher->workerCount() : 0;
    }

    void shutdown(const QString &shutdownCommand, bool wasReady)
    {
        if (_dispatcher == nullptr) {
            finish();
            return;
        }
        if (wasReady && !shutdownCommand.isEmpty()) {
            QJsonObject request{
                {QStringLiteral("id"), 0},
                {QStringLiteral("cmd"), shutdownCommand},
                {QStringLiteral("interactive"), true},
            };
            _dispatcher->handle(request);
        } else {
            _dispatcher->requestEof();
        }
    }

    // Immediate teardown for bridge destruction: stops retained encodes
    // too and quits the worker thread.
    void abort() { finishNow(); }

    void finish()
    {
        if (_finishScheduled)
            return;
        _finishScheduled = true;
        QMetaObject::invokeMethod(this, [this] { finishNow(); },
                                  Qt::QueuedConnection);
    }

    void sendReply(const QJsonValue &id, const vb::ipc::Reply &reply)
    {
        if (!_guard)
            return;
        QMetaObject::invokeMethod(_guard.data(), [guard = _guard, id, reply] {
            if (guard)
                guard->deliverReply(id, reply);
        }, Qt::QueuedConnection);
    }

    void sendEvent(const QJsonObject &event)
    {
        if (!_guard)
            return;
        QMetaObject::invokeMethod(_guard.data(), [guard = _guard, event] {
            if (guard)
                guard->deliverEvent(event);
        }, Qt::QueuedConnection);
    }

    void sendTypedReply(const QJsonValue &id, const MetaResult &result)
    {
        if (!_guard)
            return;
        QMetaObject::invokeMethod(_guard.data(), [guard = _guard, id, result] {
            if (guard)
                guard->deliverTypedReply(id, result);
        }, Qt::QueuedConnection);
    }

    void sendTypedImageReply(const QJsonValue &id, const ImageResult &result)
    {
        if (!_guard)
            return;
        QMetaObject::invokeMethod(_guard.data(), [guard = _guard, id, result] {
            if (guard)
                guard->deliverTypedImageReply(id, result);
        }, Qt::QueuedConnection);
    }

    void sendTypedMprisReply(const QJsonValue &id, const MprisResult &result)
    {
        if (!_guard)
            return;
        QMetaObject::invokeMethod(_guard.data(), [guard = _guard, id, result] {
            if (guard)
                guard->deliverTypedMprisReply(id, result);
        }, Qt::QueuedConnection);
    }

    void sendMprisCommand(const MprisCommandEvent &command)
    {
        if (!_guard)
            return;
        QMetaObject::invokeMethod(_guard.data(), [guard = _guard, command] {
            if (guard)
                guard->deliverMprisCommand(command);
        }, Qt::QueuedConnection);
    }

private:
    struct Transport : DispatcherTransport {
        explicit Transport(MediaPlayerWorker *owner) : _owner(owner) {}

        void reply(const QJsonValue &id, const vb::ipc::Reply &reply) override
        {
            _owner->sendReply(id, reply);
        }
        void typedReply(const QJsonValue &id, const MetaResult &result) override
        {
            _owner->sendTypedReply(id, result);
        }
        void typedReply(const QJsonValue &id, const ImageResult &result) override
        {
            _owner->sendTypedImageReply(id, result);
        }
        void typedReply(const QJsonValue &id, const MprisResult &result) override
        {
            _owner->sendTypedMprisReply(id, result);
        }
        void typedEvent(const MprisCommandEvent &event) override
        {
            _owner->sendMprisCommand(event);
        }
        void event(const QJsonObject &event) override
        {
            _owner->sendEvent(event);
        }
        void finish() override
        {
            _owner->finish();
        }
        MediaPlayerWorker *_owner = nullptr;
    };

    void destroy()
    {
        if (_dispatcher != nullptr) {
            delete _dispatcher;
            _dispatcher = nullptr;
        }
        if (_transport != nullptr) {
            delete _transport;
            _transport = nullptr;
        }
    }

    void finishNow()
    {
        destroy();
        if (QThread *thread = QThread::currentThread())
            thread->quit();
    }

    QPointer<MediaPlayerBackendBridge> _guard;
    Transport *_transport = nullptr;
    Dispatcher *_dispatcher = nullptr;
    bool _finishScheduled = false;
};

MediaPlayerBackendBridge::MediaPlayerBackendBridge(QObject *parent)
    : QObject(parent)
{
}

MediaPlayerBackendBridge::~MediaPlayerBackendBridge()
{
    _restartRequested = false;
    if (_thread != nullptr && _thread->isRunning()) {
        if (_worker != nullptr) {
            auto *worker = static_cast<MediaPlayerWorker *>(_worker);
            QMetaObject::invokeMethod(worker, [worker] { worker->abort(); },
                                      Qt::QueuedConnection);
        }
        if (!_thread->wait(5000)) {
            _thread->quit();
            _thread->wait(2000);
        }
    }
}

QString MediaPlayerBackendBridge::busyDetail() const
{
    if (_thread == nullptr || !_thread->isRunning() || _worker == nullptr)
        return {};
    auto *worker = static_cast<MediaPlayerWorker *>(_worker);
    if (QThread::currentThread() == _thread)
        return worker->busyDetail();
    QString detail;
    QMetaObject::invokeMethod(worker, [worker, &detail] {
        detail = worker->busyDetail();
    }, Qt::BlockingQueuedConnection);
    return detail;
}

int MediaPlayerBackendBridge::laneCount() const
{
    if (_thread == nullptr || !_thread->isRunning() || _worker == nullptr)
        return 0;
    auto *worker = static_cast<MediaPlayerWorker *>(_worker);
    if (QThread::currentThread() == _thread)
        return worker->laneCount();
    int count = 0;
    QMetaObject::invokeMethod(worker, [worker, &count] {
        count = worker->laneCount();
    }, Qt::BlockingQueuedConnection);
    return count;
}

int MediaPlayerBackendBridge::workerCount() const
{
    if (_thread == nullptr || !_thread->isRunning() || _worker == nullptr)
        return 0;
    auto *worker = static_cast<MediaPlayerWorker *>(_worker);
    if (QThread::currentThread() == _thread)
        return worker->workerCount();
    int count = 0;
    QMetaObject::invokeMethod(worker, [worker, &count] {
        count = worker->workerCount();
    }, Qt::BlockingQueuedConnection);
    return count;
}

QString MediaPlayerBackendBridge::idKey(const QJsonValue &id)
{
    if (id.isString())
        return id.toString();
    if (id.isDouble())
        return QString::number(qint64(id.toDouble()));
    return QString();
}

QString MediaPlayerBackendBridge::idKey(double id)
{
    return QString::number(qint64(id));
}

bool MediaPlayerBackendBridge::backendRunning() const
{
    return _thread != nullptr && _thread->isRunning();
}

void MediaPlayerBackendBridge::start()
{
    if (!_acceptingRequests || _closing)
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

    _thread = new QThread(this);
    _worker = new MediaPlayerWorker(QPointer<MediaPlayerBackendBridge>(this));
    _worker->moveToThread(_thread);
    connect(_thread, &QThread::finished, _worker, &QObject::deleteLater);
    connect(_thread, &QThread::finished, this,
            &MediaPlayerBackendBridge::onThreadFinished, Qt::QueuedConnection);
    _thread->start();

    auto *worker = static_cast<MediaPlayerWorker *>(_worker);
    QMetaObject::invokeMethod(worker, [worker] { worker->initialize(); },
                              Qt::QueuedConnection);
}

void MediaPlayerBackendBridge::onBackendReady()
{
    if (_closing || !_starting || _stopping)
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
        if (const auto *meta = std::get_if<MetaRequest>(&entry.meta))
            dispatchTyped(entry.id, *meta);
        else if (const auto *image = std::get_if<ImageRequest>(&entry.image))
            dispatchTypedImage(entry.id, *image);
        else if (const auto *mpris = std::get_if<MprisRequest>(&entry.mpris))
            dispatchTypedMpris(entry.id, *mpris);
        else
            dispatch(entry.request);
    }

    const QJsonArray commands{
        QStringLiteral("ping"), QStringLiteral("shutdown"), QStringLiteral("setState"),
        QStringLiteral("cancel"), QStringLiteral("probe"), QStringLiteral("probeFull"),
        QStringLiteral("statPath"), QStringLiteral("artwork"),
        QStringLiteral("previewStill"), QStringLiteral("previewExact"),
        QStringLiteral("previewStrip"), QStringLiteral("previewOverview"),
        QStringLiteral("mprisPublish"), QStringLiteral("cacheInfo"),
        QStringLiteral("imageInfo"), QStringLiteral("imageThumb"),
        QStringLiteral("imagePreview"), QStringLiteral("imageTile"),
        QStringLiteral("cacheClear"), QStringLiteral("composeExport"),
        QStringLiteral("exportBegin"), QStringLiteral("exportChunk"),
        QStringLiteral("exportCommit"), QStringLiteral("exportAbort"),
        QStringLiteral("encodeTrim")};
    const QVariantMap ready{
        {QStringLiteral("event"), QStringLiteral("ready")},
        {QStringLiteral("protocol"), 1},
        {QStringLiteral("version"), QStringLiteral("1.0")},
        {QStringLiteral("pid"), double(::getpid())},
        {QStringLiteral("commands"), commands.toVariantList()},
    };
    emit event(variantMapToJsValue(_engine, ready));
}

void MediaPlayerBackendBridge::stop(const QString &shutdownCommand)
{
    _restartRequested = false;
    if (_closing || _stopping)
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

    if (_worker != nullptr) {
        auto *worker = static_cast<MediaPlayerWorker *>(_worker);
        QMetaObject::invokeMethod(worker, [worker, wasReady, shutdownCommand] {
            worker->shutdown(shutdownCommand, wasReady);
        }, Qt::QueuedConnection);
    }
}

void MediaPlayerBackendBridge::shutdownForClose()
{
    _restartRequested = false;
    if (_closing)
        return;
    _closing = true;
    if (_thread == nullptr || !_thread->isRunning()) {
        _ready = false;
        _starting = false;
        _failed = false;
        _failure.clear();
        emit stateChanged();
        return;
    }
    _stopping = true;
    const bool wasReady = _ready;
    _ready = false;
    _starting = false;
    _failed = false;
    _failure.clear();
    // The window is gone: a retained encode reports through the dispatcher's
    // desktop notification, not through QML callbacks.
    _pending.clear();
    _queue.clear();
    emit stateChanged();
    if (_worker != nullptr) {
        auto *worker = static_cast<MediaPlayerWorker *>(_worker);
        QMetaObject::invokeMethod(worker, [worker, wasReady] {
            worker->shutdown(QStringLiteral("shutdown"), wasReady);
        }, Qt::QueuedConnection);
    }
}

void MediaPlayerBackendBridge::onThreadFinished()
{
    _worker = nullptr;
    if (_thread != nullptr) {
        _thread->deleteLater();
        _thread = nullptr;
    }
    const bool wasStopping = _stopping;
    _stopping = false;
    if (wasStopping) {
        _ready = false;
        _starting = false;
    } else {
        const bool wasReady = _ready;
        _ready = false;
        _starting = false;
        _failed = true;
        _failure = !_lastError.isEmpty()
            ? _lastError
            : (wasReady ? QStringLiteral("The Media Player backend stopped.")
                        : QStringLiteral("The native Media Player backend is missing or incompatible. Run vb-update to install it."));
        failAll(QStringLiteral("backend-unavailable"), _failure);
    }
    emit stateChanged();
    if (_restartRequested) {
        _restartRequested = false;
        start();
    }
}

double MediaPlayerBackendBridge::request(const QString &command, const QVariantMap &args,
                                         const QJSValue &onOk, const QJSValue &onFail,
                                         const QJSValue &onEvent, const QJSValue &owner)
{
    if (!_acceptingRequests || _closing)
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
    // Cancel commands get extra room so that a full queue can still be
    // cancelled.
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
    // These commands use typed requests. Everything else is sent as JSON.
    const bool metaCommand = command == QLatin1String("probe")
        || command == QLatin1String("probeFull")
        || command == QLatin1String("statPath");
    const bool imageCommand = command == QLatin1String("imageInfo")
        || command == QLatin1String("imageThumb")
        || command == QLatin1String("imagePreview")
        || command == QLatin1String("imageTile");
    const bool mprisCommand = command == QLatin1String("mprisPublish");
    std::optional<MetaRequest> meta;
    std::optional<ImageRequest> image;
    std::optional<MprisRequest> mpris;
    QJsonObject request;
    if (metaCommand) {
        meta = fromVariant(command, args);
        if (!meta) {
            if (onFail.isCallable() && _engine != nullptr) {
                const QVariantMap error{
                    {QStringLiteral("code"), QStringLiteral("invalid-argument")},
                    {QStringLiteral("message"), QStringLiteral("A local absolute path is required.")},
                };
                onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
            }
            return 0;
        }
    } else if (imageCommand) {
        image = imageFromVariant(command, args);
        if (!image) {
            if (onFail.isCallable() && _engine != nullptr) {
                const QVariantMap error{
                    {QStringLiteral("code"), QStringLiteral("invalid-argument")},
                    {QStringLiteral("message"), QStringLiteral("A local absolute path is required.")},
                };
                onFail.call(QJSValueList{variantMapToJsValue(_engine, error)});
            }
            return 0;
        }
    } else if (mprisCommand) {
        mpris = mprisFromVariant(args);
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

    if (_ready && _worker != nullptr) {
        if (meta)
            dispatchTyped(id, *meta);
        else if (image)
            dispatchTypedImage(id, *image);
        else if (mpris)
            dispatchTypedMpris(id, *mpris);
        else
            dispatch(request);
        return id;
    }
    // Not ready yet: start the worker and hold the request until it is.
    if (!_starting && !_stopping && (_thread == nullptr || !_thread->isRunning()))
        start();
    Queued queued;
    queued.id = id;
    if (meta)
        queued.meta = *meta;
    else if (image)
        queued.image = *image;
    else if (mpris)
        queued.mpris = *mpris;
    else
        queued.request = request;
    _queue.push_back(std::move(queued));
    return id;
}

void MediaPlayerBackendBridge::dispatch(const QJsonObject &request)
{
    if (_worker == nullptr)
        return;
    auto *worker = static_cast<MediaPlayerWorker *>(_worker);
    QMetaObject::invokeMethod(worker, [worker, request] {
        worker->handle(request);
    }, Qt::QueuedConnection);
}

void MediaPlayerBackendBridge::dispatchTyped(double id, const MetaRequest &request)
{
    if (_worker == nullptr)
        return;
    auto *worker = static_cast<MediaPlayerWorker *>(_worker);
    QMetaObject::invokeMethod(worker, [worker, id, request] {
        worker->handleMeta(qint64(id), request);
    }, Qt::QueuedConnection);
}

void MediaPlayerBackendBridge::dispatchTypedImage(double id, const ImageRequest &request)
{
    if (_worker == nullptr)
        return;
    auto *worker = static_cast<MediaPlayerWorker *>(_worker);
    QMetaObject::invokeMethod(worker, [worker, id, request] {
        worker->handleImage(qint64(id), request);
    }, Qt::QueuedConnection);
}

void MediaPlayerBackendBridge::dispatchTypedMpris(double id, const MprisRequest &request)
{
    if (_worker == nullptr)
        return;
    auto *worker = static_cast<MediaPlayerWorker *>(_worker);
    QMetaObject::invokeMethod(worker, [worker, id, request] {
        worker->handleMpris(QJsonValue(id), request);
    }, Qt::QueuedConnection);
}

void MediaPlayerBackendBridge::deliverReply(const QJsonValue &id, const vb::ipc::Reply &reply)
{
    if (_closing)
        return;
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

void MediaPlayerBackendBridge::deliverTypedReply(const QJsonValue &id, const MetaResult &result)
{
    if (_closing)
        return;
    const QString key = idKey(id);
    auto it = _pending.find(key);
    if (it == _pending.end())
        return;
    const Pending pending = it.value();
    _pending.erase(it);
    if (_engine == nullptr)
        return;
    if (const auto *error = std::get_if<BackendError>(&result)) {
        if (pending.onFail.isCallable()) {
            QJSValue object = _engine->newObject();
            object.setProperty(QStringLiteral("code"), QJSValue(error->code));
            object.setProperty(QStringLiteral("message"), QJSValue(error->message));
            pending.onFail.call(QJSValueList{object});
        }
        return;
    }
    if (pending.onOk.isCallable())
        pending.onOk.call(QJSValueList{metaResultToJsValue(_engine, result)});
}

void MediaPlayerBackendBridge::deliverTypedImageReply(const QJsonValue &id,
                                                        const ImageResult &result)
{
    if (_closing)
        return;
    const QString key = idKey(id);
    auto it = _pending.find(key);
    if (it == _pending.end())
        return;
    const Pending pending = it.value();
    _pending.erase(it);
    if (_engine == nullptr)
        return;
    if (const auto *error = std::get_if<BackendError>(&result)) {
        if (pending.onFail.isCallable()) {
            QJSValue object = _engine->newObject();
            object.setProperty(QStringLiteral("code"), QJSValue(error->code));
            object.setProperty(QStringLiteral("message"), QJSValue(error->message));
            pending.onFail.call(QJSValueList{object});
        }
        return;
    }
    if (pending.onOk.isCallable())
        pending.onOk.call(QJSValueList{imageResultToJsValue(_engine, result)});
}

void MediaPlayerBackendBridge::deliverTypedMprisReply(const QJsonValue &id,
                                                       const MprisResult &result)
{
    if (_closing)
        return;
    const QString key = idKey(id);
    auto it = _pending.find(key);
    if (it == _pending.end())
        return;
    const Pending pending = it.value();
    _pending.erase(it);
    if (_engine == nullptr)
        return;
    if (const auto *error = std::get_if<BackendError>(&result)) {
        if (pending.onFail.isCallable()) {
            QJSValue object = _engine->newObject();
            object.setProperty(QStringLiteral("code"), QJSValue(error->code));
            object.setProperty(QStringLiteral("message"), QJSValue(error->message));
            pending.onFail.call(QJSValueList{object});
        }
        return;
    }
    if (pending.onOk.isCallable())
        pending.onOk.call(QJSValueList{_engine->newObject()});
}

void MediaPlayerBackendBridge::deliverMprisCommand(const MprisCommandEvent &command)
{
    if (_closing || _engine == nullptr)
        return;
    QJSValue payload = _engine->newObject();
    payload.setProperty(QStringLiteral("event"), QJSValue(QStringLiteral("mprisCommand")));
    payload.setProperty(QStringLiteral("action"), QJSValue(command.action));
    payload.setProperty(QStringLiteral("value"), QJSValue(command.value));
    emit event(payload);
}

void MediaPlayerBackendBridge::deliverEvent(const QJsonObject &payload)
{
    if (_closing)
        return;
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

void MediaPlayerBackendBridge::release(const QJSValue &owner)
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

bool MediaPlayerBackendBridge::withdraw(double id)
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

void MediaPlayerBackendBridge::failAll(const QString &code, const QString &message)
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

} // namespace vb::mediaplayerapp
