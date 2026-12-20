#include "ytmusicbackendbridge.h"

#include "ytmusicsocket.h"
#include "vb/host/allocator.h"

#include <QCoreApplication>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonValue>
#include <QQmlEngine>

#include <cstdio>

namespace vb::ytapp {

void YtMusicBackendBridge::reclaimMemory()
{
    vb::host::trimAllocator();
}

namespace {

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

} // namespace

YtMusicBackendBridge::YtMusicBackendBridge(QString socketPath, QObject *parent)
    : QObject(parent)
    , _socketPath(std::move(socketPath))
{
}

YtMusicBackendBridge::~YtMusicBackendBridge()
{
    if (_channel != nullptr) {
        _channel->disconnect(this);
        _channel->abort();
    }
}

void YtMusicBackendBridge::setEngine(QQmlEngine *engine)
{
    if (_engine == engine)
        return;
    _engine = engine;
    if (_engine == nullptr)
        return;
    const QList<QJsonValue> pending = std::exchange(_pendingMessages, {});
    for (const QJsonValue &value : pending) {
        if (value.isObject())
            deliverMessage(value.toObject());
    }
}

bool YtMusicBackendBridge::connected() const
{
    return _channel != nullptr && _channel->isConnected();
}

bool YtMusicBackendBridge::start()
{
    if (_channel != nullptr && _channel->isConnected())
        return true;
    if (_channel != nullptr) {
        _channel->disconnect(this);
        _channel->deleteLater();
        _channel = nullptr;
    }
    _ready = false;
    QString error;
    _channel = SocketLineChannel::connectToServer(_socketPath, 3000, this, &error);
    if (_channel == nullptr) {
        std::fprintf(stderr, "vb-app-yt-music: presentation socket failed: %s\n",
                     qPrintable(error));
        emit connectionClosed();
        return false;
    }
    _channel->received = [this](const QJsonObject &message) { onClientMessage(message); };
    _channel->disconnected = [this] { onDisconnected(); };
    return true;
}

void YtMusicBackendBridge::request(const QVariantMap &requestMap)
{
    if (_channel == nullptr || !_channel->isConnected())
        return;
    const QJsonObject request = QJsonObject::fromVariantMap(requestMap);
    _channel->sendLine(QJsonDocument(request).toJson(QJsonDocument::Compact) + '\n');
}

void YtMusicBackendBridge::sendInternal(const QJsonObject &object)
{
    if (_channel == nullptr || !_channel->isConnected())
        return;
    QJsonObject frame = object;
    frame.insert(QStringLiteral("internal"), true);
    _channel->sendEvent(frame);
}

void YtMusicBackendBridge::flushAndClose()
{
    if (_channel == nullptr)
        return;
    _channel->flushAndWait(500);
}

void YtMusicBackendBridge::deliverMessage(const QJsonObject &frame)
{
    if (_engine == nullptr) {
        _pendingMessages.append(frame);
        return;
    }
    const QJsonValue value(frame);
    const QJSValue js = jsonToJsValue(_engine, value);
    if (frame.value(QStringLiteral("event")).toString() == QLatin1String("ready"))
        _ready = true;
    emit message(js);
}

void YtMusicBackendBridge::onClientMessage(const QJsonObject &message)
{
    if (message.value(QStringLiteral("internal")).toBool())
        emit internalEvent(message);
    else
        deliverMessage(message);
}

void YtMusicBackendBridge::onDisconnected()
{
    _ready = false;
    emit connectionClosed();
}

} // namespace vb::ytapp
