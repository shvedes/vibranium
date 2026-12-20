#include "udiskswatcher.h"

#include <QDBusConnection>

namespace {
constexpr const char *kService = "org.freedesktop.UDisks2";
constexpr const char *kPath = "/org/freedesktop/UDisks2";
constexpr const char *kInterface = "org.freedesktop.DBus.ObjectManager";
} // namespace

UDisksWatcher::UDisksWatcher(QObject *parent) : QObject(parent)
{
    QDBusConnection bus = QDBusConnection::systemBus();
    if (!bus.isConnected())
        return;
    bus.connect(QString::fromLatin1(kService), QString::fromLatin1(kPath),
                QString::fromLatin1(kInterface),
                QStringLiteral("InterfacesAdded"), this,
                SLOT(onInterfacesChanged(QDBusMessage)));
    bus.connect(QString::fromLatin1(kService), QString::fromLatin1(kPath),
                QString::fromLatin1(kInterface),
                QStringLiteral("InterfacesRemoved"), this,
                SLOT(onInterfacesChanged(QDBusMessage)));
}

void UDisksWatcher::onInterfacesChanged(const QDBusMessage &)
{
    Q_EMIT changed();
}

#include "udiskswatcher.moc"
