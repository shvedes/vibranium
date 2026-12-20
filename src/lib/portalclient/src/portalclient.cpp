#include "vb/portalclient/portalclient.h"

#include <QDBusConnection>
#include <QDBusConnectionInterface>
#include <QDBusMessage>
#include <QDBusPendingCallWatcher>
#include <QDBusPendingReply>
#include <QTimer>
#include <QUrl>
#include <QUuid>

namespace vb::portalclient {

void registerPortalTypes()
{
    static bool registered = false;
    if (registered)
        return;
    registered = true;
    qDBusRegisterMetaType<FilterPattern>();
    qDBusRegisterMetaType<Filter>();
    qDBusRegisterMetaType<QList<FilterPattern>>();
    qDBusRegisterMetaType<QList<Filter>>();
    qDBusRegisterMetaType<QPair<QString, QString>>();
    qDBusRegisterMetaType<Choice>();
    qDBusRegisterMetaType<QList<Choice>>();
    qDBusRegisterMetaType<QMap<QString, QString>>();
    QDBusMetaType::registerCustomType(QMetaType::fromType<FilterPattern>(), "(us)");
    QDBusMetaType::registerCustomType(QMetaType::fromType<Filter>(), "(sa(us))");
    QDBusMetaType::registerCustomType(QMetaType::fromType<QList<FilterPattern>>(), "a(us)");
    QDBusMetaType::registerCustomType(QMetaType::fromType<QList<Filter>>(), "a(sa(us))");
    QDBusMetaType::registerCustomType(QMetaType::fromType<Choice>(), "(ssa(ss)s)");
    QDBusMetaType::registerCustomType(QMetaType::fromType<QList<Choice>>(), "a(ssa(ss)s)");
}

QString pathFromUri(const QString &uri)
{
    const QUrl url = QUrl::fromEncoded(uri.toUtf8());
    const QString local = url.toLocalFile();
    if (!local.isEmpty())
        return local;
    // Document-portal and other file-like URIs: the decoded path is
    // a mounted file path even when toLocalFile balks at the
    // scheme. Percent-decoding happened on the raw bytes via
    // fromEncoded above.
    const QString path = url.path(QUrl::FullyDecoded);
    return path.isEmpty() ? uri : path;
}

QString uriForPath(const QString &path)
{
    return QUrl::fromLocalFile(path).toString();
}

namespace {

template <typename T>
bool takeTyped(const QVariant &value, T *out)
{
    if (value.userType() == qMetaTypeId<T>()) {
        *out = value.value<T>();
        return true;
    }
    if (value.userType() == qMetaTypeId<QDBusArgument>()) {
        const QDBusArgument argument = value.value<QDBusArgument>();
        argument >> *out;
        return true;
    }
    return false;
}

QByteArray nulTerminated(const QByteArray &bytes)
{
    if (bytes.endsWith('\0'))
        return bytes;
    return bytes + '\0';
}

QString methodName(Method method)
{
    switch (method) {
    case Method::OpenFile:
    case Method::OpenMultiple:
    case Method::Folder:
        return QStringLiteral("OpenFile");
    case Method::SaveFile:
        return QStringLiteral("SaveFile");
    case Method::SaveFiles:
        return QStringLiteral("SaveFiles");
    }
    return QStringLiteral("OpenFile");
}

Result cancelledResult()
{
    Result result;
    result.response = 1;
    return result;
}

Result unavailableResult()
{
    Result result;
    result.response = 2;
    result.error = QStringLiteral("portal-unavailable");
    return result;
}

Result parseResponse(const QVariantMap &results)
{
    Result result;
    result.uris = results.value(QStringLiteral("uris")).toStringList();
    for (const QString &uri : result.uris)
        result.paths.append(pathFromUri(uri));
    result.writable = results.value(QStringLiteral("writable")).toBool();
    Filter filter;
    if (takeTyped(results.value(QStringLiteral("current_filter")), &filter)) {
        result.hasFilter = true;
        result.filter = filter;
    }
    const QVariant choices = results.value(QStringLiteral("choices"));
    if (choices.userType() == qMetaTypeId<QMap<QString, QString>>()) {
        const QMap<QString, QString> map = choices.value<QMap<QString, QString>>();
        for (auto it = map.constBegin(); it != map.constEnd(); ++it)
            result.choices.insert(it.key(), it.value());
    } else if (choices.userType() == qMetaTypeId<QDBusArgument>()) {
        QMap<QString, QString> map;
        choices.value<QDBusArgument>() >> map;
        for (auto it = map.constBegin(); it != map.constEnd(); ++it)
            result.choices.insert(it.key(), it.value());
    } else if (choices.canConvert<QVariantMap>()) {
        result.choices = choices.toMap();
    }
    return result;
}

void closeRequest(const QString &serviceName, const QString &path)
{
    QDBusMessage call = QDBusMessage::createMethodCall(
        serviceName, path, QStringLiteral("org.freedesktop.portal.Request"),
        QStringLiteral("Close"));
    call.setAutoStartService(false);
    QDBusConnection::sessionBus().asyncCall(call, 3000);
}

} // namespace

FileChooserClient::FileChooserClient(QObject *parent)
    : QObject(parent)
{
    registerPortalTypes();
    qRegisterMetaType<Result>("vb::portalclient::Result");
}

FileChooserClient::~FileChooserClient()
{
    if (_liveRequestId != 0)
        cancel(_liveRequestId);
}

void FileChooserClient::refreshAvailability()
{
    QDBusConnection bus = QDBusConnection::sessionBus();
    const bool owned = bus.isConnected()
        && bus.interface()->isServiceRegistered(_serviceName);
    if (!owned) {
        if (_available) {
            _available = false;
            Q_EMIT availableChanged();
        }
        return;
    }
    // Owner present does not prove the FileChooser interface is
    // implemented; one no-auto-start property read settles it.
    QDBusMessage call = QDBusMessage::createMethodCall(
        _serviceName, _objectPath,
        QStringLiteral("org.freedesktop.DBus.Properties"), QStringLiteral("Get"));
    call.setAutoStartService(false);
    call << _interface << QStringLiteral("version");
    auto *watcher = new QDBusPendingCallWatcher(bus.asyncCall(call, 3000), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this,
            [this](QDBusPendingCallWatcher *w) {
                const bool ok = !QDBusPendingReply<QVariant>(*w).isError();
                w->deleteLater();
                if (_available != ok) {
                    _available = ok;
                    Q_EMIT availableChanged();
                }
            });
}

quint64 FileChooserClient::open(Method method, const Options &options)
{
    if (_liveRequestId != 0)
        return 0;
    const quint64 requestId = _nextId++;
    _liveRequestId = requestId;
    Q_EMIT busyChanged();

    auto finishUnavailable = [this, requestId]() {
        if (_liveRequestId == requestId)
            finishRequest(requestId, unavailableResult());
    };

    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected()) {
        QTimer::singleShot(0, this, finishUnavailable);
        return requestId;
    }

    // Subscribe before dispatch so a portal that completes immediately
    // cannot emit its Response between the reply and the subscription.
    const QString token = QStringLiteral("vb_") + QUuid::createUuid().toString(QUuid::Id128);
    const QString sender = bus.baseService().mid(1).replace(QLatin1Char('.'), QLatin1Char('_'));
    const QString expectedPath = _objectPath + QStringLiteral("/request/") + sender
        + QLatin1Char('/') + token;
    watchRequestPath(expectedPath);

    QVariantMap wire;
    wire.insert(QStringLiteral("handle_token"), token);
    if (!options.acceptLabel.isEmpty())
        wire.insert(QStringLiteral("accept_label"), options.acceptLabel);
    if (!options.filters.isEmpty())
        wire.insert(QStringLiteral("filters"), QVariant::fromValue(options.filters));
    if (!options.currentFolder.isEmpty())
        wire.insert(QStringLiteral("current_folder"),
                    QVariant::fromValue(nulTerminated(options.currentFolder)));
    if (!options.currentName.isEmpty())
        wire.insert(QStringLiteral("current_name"), options.currentName);
    if (!options.currentFile.isEmpty())
        wire.insert(QStringLiteral("current_file"),
                    QVariant::fromValue(nulTerminated(options.currentFile)));
    if (options.modal)
        wire.insert(QStringLiteral("modal"), true);

    const bool multiple = method == Method::OpenMultiple || options.multiple;
    const bool directory = method == Method::Folder || options.directory;
    if (method == Method::OpenFile || method == Method::OpenMultiple
        || method == Method::Folder) {
        wire.insert(QStringLiteral("multiple"), multiple);
        wire.insert(QStringLiteral("directory"), directory);
    }
    if (!options.choices.isEmpty())
        wire.insert(QStringLiteral("choices"), QVariant::fromValue(options.choices));

    QDBusMessage call = QDBusMessage::createMethodCall(_serviceName, _objectPath, _interface,
                                                       methodName(method));
    call << options.parentWindowHandle << options.title << wire;

    auto *watcher = new QDBusPendingCallWatcher(bus.asyncCall(call, 10000), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this,
            [this, requestId, expectedPath](QDBusPendingCallWatcher *w) {
                w->deleteLater();
                const QDBusPendingReply<QDBusObjectPath> reply = *w;
                if (_liveRequestId != requestId) {
                    if (!reply.isError() && reply.value().path() != expectedPath)
                        closeRequest(_serviceName, reply.value().path());
                    return;
                }
                if (reply.isError()) {
                    callError(reply.error());
                    return;
                }
                watchRequestPath(reply.value().path());
            });
    return requestId;
}

void FileChooserClient::callError(const QDBusError &error)
{
    if (error.type() == QDBusError::ServiceUnknown || error.type() == QDBusError::UnknownMethod
        || error.type() == QDBusError::UnknownInterface) {
        const quint64 requestId = _liveRequestId;
        _available = false;
        Q_EMIT availableChanged();
        finishRequest(requestId, unavailableResult());
        return;
    }
    Result result;
    result.response = 2;
    result.error = error.name() + QLatin1String(": ") + error.message();
    finishRequest(_liveRequestId, result);
}

void FileChooserClient::watchRequestPath(const QString &path)
{
    if (path == _liveRequestPath)
        return;
    QDBusConnection bus = QDBusConnection::sessionBus();
    const QString interface = QStringLiteral("org.freedesktop.portal.Request");
    const QString signal = QStringLiteral("Response");
    const char *slot = SLOT(onRequestResponse(uint, QVariantMap, QDBusMessage));
    if (!_liveRequestPath.isEmpty())
        bus.disconnect(_serviceName, _liveRequestPath, interface, signal, this, slot);
    _liveRequestPath = path;
    if (!path.isEmpty())
        bus.connect(_serviceName, path, interface, signal, this, slot);
}

void FileChooserClient::cancel(quint64 requestId)
{
    if (requestId == 0 || _liveRequestId != requestId)
        return;
    if (!_liveRequestPath.isEmpty())
        closeRequest(_serviceName, _liveRequestPath);
    finishRequest(requestId, cancelledResult());
}

void FileChooserClient::onRequestResponse(uint responseCode, const QVariantMap &results,
                                          const QDBusMessage &message)
{
    if (_liveRequestId == 0 || message.path() != _liveRequestPath)
        return;
    Result result = parseResponse(results);
    result.response = int(responseCode);
    finishRequest(_liveRequestId, result);
}

void FileChooserClient::finishRequest(quint64 requestId, const Result &result)
{
    if (_liveRequestId != requestId)
        return;
    watchRequestPath({});
    _liveRequestId = 0;
    Q_EMIT busyChanged();
    Q_EMIT requestFinished(requestId, result);
}

} // namespace vb::portalclient
