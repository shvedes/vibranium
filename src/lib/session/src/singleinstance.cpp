#include "vb/session/singleinstance.h"

#include <QDBusConnection>
#include <QDBusConnectionInterface>
#include <QDBusMessage>
#include <QDBusPendingCallWatcher>
#include <QDBusPendingReply>
#include <QUrl>

namespace vb::session {

SingleInstance::SingleInstance(QObject *parent)
    : QObject(parent)
{
}

SingleInstance::~SingleInstance()
{
    release();
}

SingleInstance::Result SingleInstance::acquire(const QString &busName)
{
    release();
    _busName = busName;
    _nameTaken = false;
    _holdsName = false;

    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return Result::Failed;

    const QDBusReply<QDBusConnectionInterface::RegisterServiceReply> registration =
        bus.interface()->registerService(busName, QDBusConnectionInterface::DontQueueService);
    if (!registration.isValid()) {
        // A synchronous error (notably a dead bus) is not contention.
        if (registration.error().type() == QDBusError::NoReply
            || registration.error().type() == QDBusError::Disconnected)
            return Result::Failed;
        _nameTaken = true;
        return Result::Failed;
    }
    switch (registration.value()) {
    case QDBusConnectionInterface::ServiceRegistered:
        _holdsName = true;
        return Result::Acquired;
    case QDBusConnectionInterface::ServiceQueued:
        // Queued behind the current owner. With DontQueueService
        // this reply does not occur in practice; treat it as taken.
        _nameTaken = true;
        return Result::Failed;
    case QDBusConnectionInterface::ServiceNotRegistered:
        _nameTaken = true;
        return Result::Failed;
    }
    return Result::Failed;
}

bool SingleInstance::forward(const QString &busName, const QStringList &files,
                             const QVariantMap &platformData, int timeoutMs)
{
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return false;

    const QString objectPath =
        QLatin1Char('/') + QString(busName).replace(QLatin1Char('.'), QLatin1Char('/'));
    QDBusMessage call;
    if (files.isEmpty()) {
        call = QDBusMessage::createMethodCall(busName, objectPath,
                                              QStringLiteral("org.freedesktop.Application"),
                                              QStringLiteral("Activate"));
        call << platformData;
    } else {
        QStringList uris;
        uris.reserve(files.size());
        for (const QString &file : files)
            uris.append(QUrl::fromLocalFile(file).toString(QUrl::FullyEncoded));
        call = QDBusMessage::createMethodCall(busName, objectPath,
                                              QStringLiteral("org.freedesktop.Application"),
                                              QStringLiteral("Open"));
        call << uris << platformData;
    }
    // No auto-start flag is needed: the caller only forwards after
    // the name proved taken, so an owner exists by construction.
    // The forward happens before the event loop of the losing
    // process starts, so a bounded blocking call is the contract.
    const QDBusMessage reply = bus.call(call, QDBus::BlockWithGui, timeoutMs);
    return reply.type() != QDBusMessage::ErrorMessage;
}

SingleInstance::Result SingleInstance::acquireOrForward(const QString &busName,
                                                       const QStringList &files,
                                                       const QVariantMap &platformData)
{
    const Result acquired = acquire(busName);
    if (acquired == Result::Acquired)
        return Result::Acquired;
    if (!_nameTaken)
        return Result::Failed;
    return forward(busName, files, platformData) ? Result::Forwarded : Result::Failed;
}

void SingleInstance::release()
{
    if (!_holdsName || _busName.isEmpty())
        return;
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (bus.isConnected())
        bus.unregisterService(_busName);
    _holdsName = false;
}

} // namespace vb::session
