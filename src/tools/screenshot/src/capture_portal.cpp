#include "capture_portal.h"

#include "portal_response_receiver.h"

#include <QDBusConnection>
#include <QDBusError>
#include <QDBusMessage>
#include <QDBusObjectPath>
#include <QDBusVariant>
#include <QEventLoop>
#include <QImageReader>
#include <QRandomGenerator>
#include <QTimer>
#include <QUrl>
#include <QVariant>

#include <unistd.h>

#include <algorithm>
#include <climits>

namespace vb {

namespace {

constexpr const char *kPortalService = "org.freedesktop.portal.Desktop";
constexpr const char *kPortalPath = "/org/freedesktop/portal/desktop";
constexpr const char *kScreenshotIface = "org.freedesktop.portal.Screenshot";
constexpr const char *kRequestIface = "org.freedesktop.portal.Request";
constexpr const char *kPropertiesIface = "org.freedesktop.DBus.Properties";

bool isUnavailableError(const QString &name)
{
    return name == QStringLiteral("org.freedesktop.DBus.Error.ServiceUnknown")
        || name == QStringLiteral("org.freedesktop.DBus.Error.NameHasNoOwner")
        || name == QStringLiteral("org.freedesktop.DBus.Error.UnknownObject")
        || name == QStringLiteral("org.freedesktop.DBus.Error.UnknownInterface")
        || name == QStringLiteral("org.freedesktop.DBus.Error.UnknownMethod")
        || name == QStringLiteral("org.freedesktop.DBus.Error.UnknownProperty")
        || name == QStringLiteral("org.freedesktop.DBus.Error.NotSupported");
}

bool isDeniedError(const QString &name)
{
    return name == QStringLiteral("org.freedesktop.DBus.Error.AccessDenied")
        || name == QStringLiteral("org.freedesktop.DBus.Error.InteractiveAuthorizationRequired")
        || name == QStringLiteral("org.freedesktop.DBus.Error.AuthFailed");
}

PortalOutcome outcomeFromErrorReply(const QDBusMessage &reply, const QString &what)
{
    PortalOutcome outcome;
    const QString name = reply.errorName();
    const QString message = oneLine(reply.errorMessage());
    if (isDeniedError(name)) {
        outcome.status = PortalOutcome::Status::Cancelled;
        outcome.detail = QStringLiteral("portal denied %1: %2: %3").arg(what, name, message);
        return outcome;
    }
    if (isUnavailableError(name)) {
        outcome.status = PortalOutcome::Status::Unsupported;
        outcome.detail = QStringLiteral("xdg-desktop-portal Screenshot is unavailable (%1: %2)").arg(name, message);
        return outcome;
    }
    outcome.status = PortalOutcome::Status::Failure;
    outcome.detail = QStringLiteral("portal %1 failed: %2: %3").arg(what, name, message);
    return outcome;
}

bool readPortalProperty(QDBusConnection &bus, const QString &property, uint *value,
                        PortalOutcome *outcome, qint64 deadline)
{
    QDBusMessage msg = QDBusMessage::createMethodCall(
        QString::fromLatin1(kPortalService), QString::fromLatin1(kPortalPath),
        QString::fromLatin1(kPropertiesIface), QStringLiteral("Get"));
    msg << QString::fromLatin1(kScreenshotIface) << property;
    const qint64 remaining = deadline - monotonicMs();
    if (remaining <= 0) {
        outcome->status = PortalOutcome::Status::Failure;
        outcome->detail = QStringLiteral("portal timed out before reading %1").arg(property);
        return false;
    }
    const QDBusMessage reply = bus.call(
        msg, QDBus::Block, static_cast<int>(std::min<qint64>(remaining, INT_MAX)));
    if (reply.type() == QDBusMessage::ErrorMessage) {
        *outcome = outcomeFromErrorReply(reply, QStringLiteral("property %1").arg(property));
        return false;
    }
    if (reply.arguments().isEmpty()) {
        outcome->status = PortalOutcome::Status::Unsupported;
        outcome->detail = QStringLiteral("portal returned no value for property %1").arg(property);
        return false;
    }
    const QVariant arg = reply.arguments().constFirst();
    QVariant valueVariant = arg;
    if (arg.canConvert<QDBusVariant>())
        valueVariant = arg.value<QDBusVariant>().variant();
    bool ok = false;
    const uint parsed = valueVariant.toUInt(&ok);
    if (!ok) {
        outcome->status = PortalOutcome::Status::Unsupported;
        outcome->detail = QStringLiteral("portal property %1 has an unexpected type").arg(property);
        return false;
    }
    *value = parsed;
    return true;
}

void connectResponse(QDBusConnection &bus, const QString &path, PortalResponseReceiver *receiver,
                     QStringList *connectedPaths)
{
    if (path.isEmpty())
        return;
    const bool ok = bus.connect(QString::fromLatin1(kPortalService), path,
                                QString::fromLatin1(kRequestIface), QStringLiteral("Response"),
                                receiver, SLOT(onResponse(uint, QVariantMap)));
    if (ok)
        connectedPaths->push_back(path);
}

void disconnectResponses(QDBusConnection &bus, PortalResponseReceiver *receiver,
                         const QStringList &connectedPaths)
{
    for (const QString &path : connectedPaths) {
        bus.disconnect(QString::fromLatin1(kPortalService), path,
                       QString::fromLatin1(kRequestIface), QStringLiteral("Response"),
                       receiver, SLOT(onResponse(uint, QVariantMap)));
    }
}

} // namespace

PortalOutcome capturePortal(const PortalRequest &request, int timeoutMs)
{
    PortalOutcome outcome;
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected()) {
        outcome.status = PortalOutcome::Status::Unsupported;
        outcome.detail = QStringLiteral("session D-Bus is not available (%1)").arg(bus.lastError().message());
        return outcome;
    }

    const qint64 deadline = monotonicMs() + timeoutMs;
    QVariantMap options;

    // Window capture needs portal version 3 and a backend that offers it.
    if (request.target != PortalTarget::Screen) {
        uint version = 0;
        uint targets = 0;
        if (!readPortalProperty(bus, QStringLiteral("version"), &version, &outcome, deadline))
            return outcome;
        if (version < 3) {
            outcome.status = PortalOutcome::Status::Unsupported;
            outcome.detail = QStringLiteral("portal Screenshot version %1 has no window target (needs version 3)").arg(version);
            return outcome;
        }
        if (!readPortalProperty(bus, QStringLiteral("AvailableTargets"), &targets, &outcome, deadline))
            return outcome;
        const uint targetBit = request.target == PortalTarget::ActiveWindow ? 8u : 2u;
        if ((targets & targetBit) == 0) {
            outcome.status = PortalOutcome::Status::Unsupported;
            outcome.detail = QStringLiteral("portal AvailableTargets mask %1 does not include window target %2")
                                 .arg(targets)
                                 .arg(targetBit);
            return outcome;
        }
        options.insert(QStringLiteral("target"), targetBit);
        options.insert(QStringLiteral("interactive"), false);
    } else {
        options.insert(QStringLiteral("interactive"), request.interactive);
    }

    const QString token = QStringLiteral("vibranium_screenshot_%1_%2")
                              .arg(static_cast<qlonglong>(::getpid()))
                              .arg(QRandomGenerator::global()->generate());
    options.insert(QStringLiteral("handle_token"), token);

    // The portal may answer before the call returns. Its request path can be
    // worked out in advance, so listen there first.
    QString sender = bus.baseService();
    if (sender.startsWith(QLatin1Char(':')))
        sender.remove(0, 1);
    sender.replace(QLatin1Char('.'), QLatin1Char('_'));
    const QString predictedPath = QStringLiteral("/org/freedesktop/portal/desktop/request/%1/%2")
                                      .arg(sender, token);

    PortalResponseReceiver receiver;
    QStringList connectedPaths;
    connectResponse(bus, predictedPath, &receiver, &connectedPaths);

    QDBusMessage message = QDBusMessage::createMethodCall(
        QString::fromLatin1(kPortalService), QString::fromLatin1(kPortalPath),
        QString::fromLatin1(kScreenshotIface), QStringLiteral("Screenshot"));
    message << QString() << options;

    qint64 remaining = deadline - monotonicMs();
    if (remaining <= 0) {
        disconnectResponses(bus, &receiver, connectedPaths);
        outcome.status = PortalOutcome::Status::Failure;
        outcome.detail = QStringLiteral("portal request timed out before Screenshot call");
        return outcome;
    }
    const QDBusMessage reply = bus.call(
        message, QDBus::Block, static_cast<int>(std::min<qint64>(remaining, INT_MAX)));
    if (reply.type() == QDBusMessage::ErrorMessage) {
        disconnectResponses(bus, &receiver, connectedPaths);
        return outcomeFromErrorReply(reply, QStringLiteral("Screenshot"));
    }

    QString handlePath;
    if (!reply.arguments().isEmpty()) {
        const QVariant first = reply.arguments().constFirst();
        if (first.canConvert<QDBusObjectPath>())
            handlePath = first.value<QDBusObjectPath>().path();
        if (handlePath.isEmpty())
            handlePath = first.toString();
    }
    // Old portals choose a path of their own.
    if (!handlePath.isEmpty() && handlePath != predictedPath)
        connectResponse(bus, handlePath, &receiver, &connectedPaths);

    if (!receiver.received) {
        remaining = deadline - monotonicMs();
        if (remaining > 0) {
            QEventLoop loop;
            QTimer timer;
            timer.setSingleShot(true);
            QObject::connect(&timer, &QTimer::timeout, &loop, &QEventLoop::quit);
            QObject::connect(&receiver, &PortalResponseReceiver::done, &loop, &QEventLoop::quit);
            timer.start(static_cast<int>(std::min<qint64>(remaining, INT_MAX)));
            loop.exec();
        }
    }
    disconnectResponses(bus, &receiver, connectedPaths);

    if (!receiver.received) {
        outcome.status = PortalOutcome::Status::Failure;
        outcome.detail = QStringLiteral("portal Screenshot response timed out after %1 s").arg(timeoutMs / 1000.0, 0, 'f', 1);
        return outcome;
    }
    if (receiver.responseCode == 1) {
        outcome.status = PortalOutcome::Status::Cancelled;
        outcome.detail = QStringLiteral("portal request was cancelled or denied");
        return outcome;
    }
    if (receiver.responseCode != 0) {
        outcome.status = PortalOutcome::Status::Failure;
        const QString extra = oneLine(receiver.results.value(QStringLiteral("error")).toString());
        outcome.detail = QStringLiteral("portal returned failure response %1%2")
                             .arg(receiver.responseCode)
                             .arg(extra.isEmpty() ? QString() : QStringLiteral(" (%1)").arg(extra));
        return outcome;
    }

    const QString uri = receiver.results.value(QStringLiteral("uri")).toString();
    if (uri.isEmpty()) {
        outcome.status = PortalOutcome::Status::Failure;
        outcome.detail = QStringLiteral("portal response succeeded but contains no uri");
        return outcome;
    }
    const QUrl url(uri);
    if (!url.isLocalFile()) {
        outcome.status = PortalOutcome::Status::Failure;
        outcome.detail = QStringLiteral("portal returned a non-local uri: %1").arg(uri);
        return outcome;
    }
    const QString localPath = url.toLocalFile();
    QImageReader reader(localPath);
    reader.setAutoTransform(false);
    QImage image = reader.read();
    if (image.isNull()) {
        outcome.status = PortalOutcome::Status::Failure;
        outcome.detail = QStringLiteral("cannot read portal screenshot %1: %2").arg(localPath, reader.errorString());
        return outcome;
    }
    outcome.status = PortalOutcome::Status::Success;
    outcome.image = std::move(image);
    return outcome;
}

} // namespace vb
