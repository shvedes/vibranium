#include "vb/session/launchintent.h"

#include <QAtomicInt>
#include <QDBusConnection>
#include <QDBusMessage>
#include <QDir>
#include <QFileInfo>
#include <QUrl>

namespace vb::session {

QVariantMap takePlatformDataFromEnvironment()
{
    QVariantMap data;
    QByteArray token = qgetenv("XDG_ACTIVATION_TOKEN");
    if (token.isEmpty())
        token = qgetenv("DESKTOP_STARTUP_ID");
    if (!token.isEmpty())
        data.insert(QStringLiteral("activation-token"), QString::fromUtf8(token));
    qunsetenv("XDG_ACTIVATION_TOKEN");
    qunsetenv("DESKTOP_STARTUP_ID");
    return data;
}

QString uriForArgument(const QString &argument)
{
    if (argument.isEmpty())
        return {};
    // "scheme:" with a letter-led scheme of two or more characters; a
    // single letter would be a drive-like path, which Linux paths never
    // are, but keep the rule explicit.
    const int colon = argument.indexOf(QLatin1Char(':'));
    if (colon > 1 && !argument.startsWith(QLatin1Char('/'))) {
        const QString scheme = argument.left(colon);
        bool schemeLike = scheme.at(0).isLetter();
        for (const QChar c : scheme)
            schemeLike = schemeLike
                && (c.isLetterOrNumber() || c == QLatin1Char('+') || c == QLatin1Char('-')
                    || c == QLatin1Char('.'));
        if (schemeLike)
            return argument;
    }
    const QString absolute = QDir::isAbsolutePath(argument)
        ? argument
        : QFileInfo(QDir::current(), argument).absoluteFilePath();
    return QUrl::fromLocalFile(QDir::cleanPath(absolute)).toString(QUrl::FullyEncoded);
}

namespace {

bool isNoOwnerError(const QString &name)
{
    return name == QLatin1String("org.freedesktop.DBus.Error.ServiceUnknown")
        || name == QLatin1String("org.freedesktop.DBus.Error.NameHasNoOwner");
}

} // namespace

ForwardResult forwardIntent(const QString &busName, const QString &objectPath,
                            const LaunchIntent &intent, int timeoutMs)
{
    // A uniquely named private connection: no QCoreApplication exists yet
    // in the common case, and the shared sessionBus() must not be created
    // before the application object of a process that goes on to start.
    static QAtomicInt serial;
    const QString connectionName =
        QStringLiteral("vb-forward-%1").arg(serial.fetchAndAddRelaxed(1));
    ForwardResult result;
    {
        QDBusConnection bus =
            QDBusConnection::connectToBus(QDBusConnection::SessionBus, connectionName);
        if (!bus.isConnected()) {
            result.status = ForwardResult::Status::BusUnavailable;
            result.error = bus.lastError().message();
        } else {
            QDBusMessage owner = QDBusMessage::createMethodCall(
                QStringLiteral("org.freedesktop.DBus"), QStringLiteral("/org/freedesktop/DBus"),
                QStringLiteral("org.freedesktop.DBus"), QStringLiteral("NameHasOwner"));
            owner << busName;
            const QDBusMessage ownerReply = bus.call(owner, QDBus::Block, timeoutMs);
            if (ownerReply.type() == QDBusMessage::ErrorMessage) {
                result.status = ForwardResult::Status::BusUnavailable;
                result.error = ownerReply.errorName() + QStringLiteral(": ")
                    + ownerReply.errorMessage();
            } else if (!ownerReply.arguments().value(0).toBool()) {
                result.status = ForwardResult::Status::NoOwner;
            } else {
                const QString application = QStringLiteral("org.freedesktop.Application");
                const QString appControl = QStringLiteral("org.vibranium.AppControl1");
                QDBusMessage call;
                switch (intent.verb) {
                case LaunchIntent::Verb::Activate:
                    call = QDBusMessage::createMethodCall(busName, objectPath, application,
                                                          QStringLiteral("Activate"));
                    call << intent.platformData;
                    break;
                case LaunchIntent::Verb::Open:
                    call = QDBusMessage::createMethodCall(busName, objectPath, application,
                                                          QStringLiteral("Open"));
                    call << intent.uris << intent.platformData;
                    break;
                case LaunchIntent::Verb::Toggle:
                    call = QDBusMessage::createMethodCall(busName, objectPath, appControl,
                                                          QStringLiteral("Toggle"));
                    break;
                case LaunchIntent::Verb::GracefulClose:
                    call = QDBusMessage::createMethodCall(busName, objectPath, appControl,
                                                          QStringLiteral("GracefulClose"));
                    break;
                case LaunchIntent::Verb::ActivateAction:
                    call = QDBusMessage::createMethodCall(busName, objectPath, application,
                                                          QStringLiteral("ActivateAction"));
                    call << intent.action << QVariant::fromValue(intent.parameters)
                         << intent.platformData;
                    break;
                }
                call.setAutoStartService(false);
                const QDBusMessage reply = bus.call(call, QDBus::Block, timeoutMs);
                if (reply.type() == QDBusMessage::ErrorMessage) {
                    result.status = isNoOwnerError(reply.errorName())
                        ? ForwardResult::Status::NoOwner
                        : ForwardResult::Status::Failed;
                    result.error = reply.errorName() + QStringLiteral(": ") + reply.errorMessage();
                } else {
                    result.status = ForwardResult::Status::Delivered;
                    result.reply = reply.arguments().value(0).toString();
                }
            }
        }
    }
    QDBusConnection::disconnectFromBus(connectionName);
    return result;
}

} // namespace vb::session
