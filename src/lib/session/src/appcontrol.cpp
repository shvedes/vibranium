#include "vb/session/appcontrol.h"

#include <QJsonDocument>
#include <QJsonObject>

namespace vb::session {

QString statusToJson(const AppControlStatus &status)
{
    QJsonObject body;
    body.insert(QStringLiteral("id"), status.id);
    body.insert(QStringLiteral("version"), status.version);
    body.insert(QStringLiteral("windows"), status.windows);
    body.insert(QStringLiteral("visible"), status.visible);
    body.insert(QStringLiteral("busy"), status.busy);
    body.insert(QStringLiteral("dirty"), status.dirty);
    body.insert(QStringLiteral("detail"), status.detail);
    body.insert(QStringLiteral("intent"), status.intent);
    return QString::fromUtf8(QJsonDocument(body).toJson(QJsonDocument::Compact));
}

AppControlAdaptor::AppControlAdaptor(QObject *parent, AppControlServer *server)
    : QDBusAbstractAdaptor(parent)
    , _server(server)
{
}

QString AppControlAdaptor::Status()
{
    return statusToJson(_server != nullptr ? _server->status() : AppControlStatus{});
}

QString AppControlAdaptor::Toggle()
{
    if (_server == nullptr)
        return QStringLiteral("hidden");
    Q_EMIT _server->toggleRequested();
    if (_server->_toggleHandler)
        return _server->_toggleHandler();
    return QStringLiteral("hidden");
}

QString AppControlAdaptor::GracefulClose()
{
    if (_server == nullptr)
        return QStringLiteral("refused-busy");
    Q_EMIT _server->gracefulCloseRequested();
    if (_server->_gracefulCloseHandler)
        return _server->_gracefulCloseHandler();
    return QStringLiteral("refused-busy");
}

AppControlServer::AppControlServer(QObject *parent)
    : QObject(parent)
{
}

void AppControlServer::setIdentity(const QString &id, const QString &version)
{
    _id = id;
    _version = version;
}

void AppControlServer::setStatusProvider(std::function<AppControlStatus()> provider)
{
    _statusProvider = std::move(provider);
}

void AppControlServer::setToggleHandler(std::function<QString()> handler)
{
    _toggleHandler = std::move(handler);
}

void AppControlServer::setGracefulCloseHandler(std::function<QString()> handler)
{
    _gracefulCloseHandler = std::move(handler);
}

AppControlStatus AppControlServer::status() const
{
    if (_statusProvider)
        return _statusProvider();
    AppControlStatus fallback;
    fallback.id = _id;
    fallback.version = _version;
    return fallback;
}

} // namespace vb::session
