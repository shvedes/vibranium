#include "vb/session/scope.h"

#include <QDBusArgument>
#include <QDBusConnection>
#include <QDBusMessage>
#include <QDBusMetaType>
#include <QDBusPendingCallWatcher>
#include <QDBusPendingReply>
#include <QDBusVariant>
#include <QFile>
#include <QFileInfo>
#include <QStringList>

namespace vb::session {
namespace {

// StartTransientUnit(s name, s mode, a(sv) properties, a(sa(sv)) aux)
struct UnitProperty {
    QString name;
    QDBusVariant value;
};
using UnitProperties = QList<UnitProperty>;
struct AuxUnit {
    QString name;
    UnitProperties properties;
};
using AuxUnits = QList<AuxUnit>;

} // namespace
} // namespace vb::session

Q_DECLARE_METATYPE(vb::session::UnitProperty)
Q_DECLARE_METATYPE(vb::session::UnitProperties)
Q_DECLARE_METATYPE(vb::session::AuxUnit)
Q_DECLARE_METATYPE(vb::session::AuxUnits)

namespace vb::session {
namespace {

QDBusArgument &operator<<(QDBusArgument &arg, const UnitProperty &p)
{
    arg.beginStructure();
    arg << p.name << p.value;
    arg.endStructure();
    return arg;
}

const QDBusArgument &operator>>(const QDBusArgument &arg, UnitProperty &p)
{
    arg.beginStructure();
    arg >> p.name >> p.value;
    arg.endStructure();
    return arg;
}

QDBusArgument &operator<<(QDBusArgument &arg, const AuxUnit &a)
{
    arg.beginStructure();
    arg << a.name << a.properties;
    arg.endStructure();
    return arg;
}

const QDBusArgument &operator>>(const QDBusArgument &arg, AuxUnit &a)
{
    arg.beginStructure();
    arg >> a.name >> a.properties;
    arg.endStructure();
    return arg;
}

void registerTypes()
{
    static const bool registered = [] {
        qDBusRegisterMetaType<UnitProperty>();
        qDBusRegisterMetaType<UnitProperties>();
        qDBusRegisterMetaType<AuxUnit>();
        qDBusRegisterMetaType<AuxUnits>();
        qDBusRegisterMetaType<QList<uint>>();
        return true;
    }();
    (void)registered;
}

} // namespace

QString unitFromCgroup(const QString &procCgroupText)
{
    // cgroup v2 has one line "0::<path>"; on hybrid hierarchies prefer it,
    // else fall back to the name=systemd line.
    QString path;
    for (const QString &line : procCgroupText.split(QLatin1Char('\n'), Qt::SkipEmptyParts)) {
        if (line.startsWith(QLatin1String("0::"))) {
            path = line.mid(3);
            break;
        }
        if (line.contains(QLatin1String(":name=systemd:")))
            path = line.section(QLatin1Char(':'), 2);
    }
    const QStringList parts = path.split(QLatin1Char('/'), Qt::SkipEmptyParts);
    for (auto it = parts.crbegin(); it != parts.crend(); ++it) {
        if (it->endsWith(QLatin1String(".service")) || it->endsWith(QLatin1String(".scope")))
            return it->left(256);
    }
    return {};
}

QString scopeNameFor(pid_t pid, const QString &prefix)
{
    return prefix + QString::number(qint64(pid)) + QLatin1String(".scope");
}

bool isOwnScope(const QString &unit, const QString &prefix)
{
    return unit.startsWith(prefix) && unit.endsWith(QLatin1String(".scope"));
}

bool isOwnUnit(const QString &unit, const QString &ownUnit)
{
    return !ownUnit.isEmpty() && unit == ownUnit;
}

QString currentUnit()
{
    QFile file(QStringLiteral("/proc/self/cgroup"));
    if (!file.open(QIODevice::ReadOnly))
        return {};
    return unitFromCgroup(QString::fromUtf8(file.read(64 * 1024)));
}

void moveToOwnScope(pid_t pid, const QString &scopeName, const QString &description,
                    std::function<void(const QString &error)> done)
{
    registerTypes();
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected()) {
        done(QStringLiteral("no session bus"));
        return;
    }
    QDBusMessage call = QDBusMessage::createMethodCall(
        QStringLiteral("org.freedesktop.systemd1"), QStringLiteral("/org/freedesktop/systemd1"),
        QStringLiteral("org.freedesktop.systemd1.Manager"), QStringLiteral("StartTransientUnit"));
    const UnitProperties properties{
        {QStringLiteral("Description"), QDBusVariant(description)},
        {QStringLiteral("PIDs"), QDBusVariant(QVariant::fromValue(QList<uint>{uint(pid)}))},
        {QStringLiteral("Slice"), QDBusVariant(QStringLiteral("app.slice"))},
        // Stops with the graphical session, not with the shell's service.
        {QStringLiteral("PartOf"), QDBusVariant(QStringList{QStringLiteral("graphical-session.target")})},
        {QStringLiteral("CollectMode"), QDBusVariant(QStringLiteral("inactive-or-failed"))},
    };
    call << scopeName << QStringLiteral("fail") << QVariant::fromValue(properties)
         << QVariant::fromValue(AuxUnits{});
    auto *watcher = new QDBusPendingCallWatcher(bus.asyncCall(call, 5000));
    QObject::connect(watcher, &QDBusPendingCallWatcher::finished, watcher,
                     [done = std::move(done)](QDBusPendingCallWatcher *w) mutable {
                         const QDBusPendingReply<QDBusObjectPath> reply = *w;
                         done(reply.isError() ? reply.error().name() + QLatin1String(": ")
                                                   + reply.error().message().left(200)
                                             : QString());
                         w->deleteLater();
                     });
}

bool buildReplaced(const QString &launchPath, const QString &runningExe)
{
    if (launchPath.isEmpty() || runningExe.isEmpty())
        return false;
    const QFileInfo launched(launchPath);
    const QString target = launched.canonicalFilePath();
    if (target.isEmpty() || !launched.isExecutable())
        return false; // a missing or half-installed build is never a reason to restart
    return target != QFileInfo(runningExe).canonicalFilePath() && target != runningExe;
}

} // namespace vb::session
