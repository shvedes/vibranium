#include "secretstore.h"

#include <QDBusArgument>
#include <QDBusConnection>
#include <QDBusConnectionInterface>
#include <QDBusInterface>
#include <QDBusMessage>
#include <QDBusMetaType>
#include <QDBusObjectPath>
#include <QDBusVariant>
#include <QEventLoop>
#include <QList>
#include <QMap>
#include <QMetaType>
#include <QObject>
#include <QTimer>
#include <QVariant>
#include <QVariantMap>

namespace vb::ytmusic {

// The freedesktop Secret Service "secret" struct: (session, parameters,
// value, content-type). Marshalled through QDBusArgument below. Kept
// in this namespace (not the anonymous one) so Q_DECLARE_METATYPE can
// name it for the Qt meta-type system.
struct SecretValue {
    QDBusObjectPath session;
    QByteArray parameters;
    QByteArray value;
    QString mimeType;
};

// a{ss} string map for item attributes and search attributes. The
// alias exists so Q_DECLARE_METATYPE can name the type.
using StringMap = QMap<QString, QString>;

QDBusArgument &operator<<(QDBusArgument &argument, const SecretValue &secret)
{
    argument.beginStructure();
    argument << secret.session << secret.parameters << secret.value << secret.mimeType;
    argument.endStructure();
    return argument;
}

const QDBusArgument &operator>>(const QDBusArgument &argument, SecretValue &secret)
{
    argument.beginStructure();
    argument >> secret.session >> secret.parameters >> secret.value >> secret.mimeType;
    argument.endStructure();
    return argument;
}

} // namespace vb::ytmusic

Q_DECLARE_METATYPE(vb::ytmusic::SecretValue)
Q_DECLARE_METATYPE(vb::ytmusic::StringMap)

namespace vb::ytmusic {
namespace {

constexpr const char *kServiceName = "org.freedesktop.secrets";
constexpr const char *kServicePath = "/org/freedesktop/secrets";
constexpr const char *kServiceInterface = "org.freedesktop.Secret.Service";
constexpr const char *kCollectionInterface = "org.freedesktop.Secret.Collection";
constexpr const char *kItemInterface = "org.freedesktop.Secret.Item";
constexpr const char *kPromptInterface = "org.freedesktop.Secret.Prompt";
// Bounded wait for a keyring prompt (unlock confirmation). A dismissed
// prompt or this timeout fails the operation; no GUI is assumed here.
constexpr int kPromptTimeoutMs = 60'000;

using SecretMap = QMap<QDBusObjectPath, SecretValue>;

void registerDbusTypes()
{
    static const bool registered = [] {
        qDBusRegisterMetaType<SecretValue>();
        qDBusRegisterMetaType<StringMap>();
        return true;
    }();
    (void)registered;
}

QDBusInterface serviceInterface()
{
    return QDBusInterface(QString::fromLatin1(kServiceName), QString::fromLatin1(kServicePath),
                          QString::fromLatin1(kServiceInterface),
                          QDBusConnection::sessionBus());
}

QDBusMessage callBlocking(QDBusInterface &interface, const QString &method,
                          const QList<QVariant> &arguments)
{
    return interface.callWithArgumentList(QDBus::Block, method, arguments);
}

// Search attributes are a{ss} (plain string map). Item properties
// are a{sv} keyed by the Secret Service property names, with the
// attributes nested as a{ss} under Item.Attributes.
StringMap itemAttributes()
{
    return StringMap{{QStringLiteral("application"), QStringLiteral("vibranium-yt-music")},
                     {QStringLiteral("kind"), QStringLiteral("innertube-cookie")}};
}

QVariantMap itemProperties()
{
    QVariantMap properties;
    properties.insert(QStringLiteral("org.freedesktop.Secret.Item.Label"),
                      QVariant(QStringLiteral("vibranium-yt-music innertube cookie")));
    properties.insert(QStringLiteral("org.freedesktop.Secret.Item.Attributes"),
                      QVariant::fromValue(itemAttributes()));
    return properties;
}

QDBusInterface objectInterface(const QString &path, const char *interfaceName)
{
    return QDBusInterface(QString::fromLatin1(kServiceName), path,
                          QString::fromLatin1(interfaceName), QDBusConnection::sessionBus());
}

bool awaitPrompt(const QDBusObjectPath &prompt)
{
    if (prompt.path().isEmpty() || prompt.path() == QLatin1String("/"))
        return true; // no prompt object: the call already completed

    QDBusConnection bus = QDBusConnection::sessionBus();
    QEventLoop loop;
    SecretPromptWaiter waiter;
    QObject::connect(&waiter, &SecretPromptWaiter::finished, &loop, &QEventLoop::quit);
    const bool connected = bus.connect(
        QString::fromLatin1(kServiceName), prompt.path(), QString::fromLatin1(kPromptInterface),
        QStringLiteral("Completed"), &waiter, SLOT(onPromptCompleted(bool, const QDBusVariant &)));
    if (!connected)
        return false;

    QTimer timer;
    timer.setSingleShot(true);
    timer.setInterval(kPromptTimeoutMs);
    QObject::connect(&timer, &QTimer::timeout, &loop, &QEventLoop::quit);
    timer.start();
    loop.exec();
    bus.disconnect(QString::fromLatin1(kServiceName), prompt.path(),
                   QString::fromLatin1(kPromptInterface), QStringLiteral("Completed"), &waiter,
                   SLOT(onPromptCompleted(bool, const QDBusVariant &)));
    return waiter.completed() && !waiter.dismissed();
}

// 'ao' replies arrive as QDBusArgument (not a ready QList), so they
// are streamed out explicitly.
QList<QDBusObjectPath> pathList(const QVariant &value)
{
    QList<QDBusObjectPath> paths;
    value.value<QDBusArgument>() >> paths;
    return paths;
}

struct SearchResult {
    QList<QDBusObjectPath> unlocked;
    QList<QDBusObjectPath> locked;
    bool ok = false;
};

SearchResult searchItems(QDBusInterface &interface)
{
    SearchResult result;
    const QDBusMessage reply = callBlocking(interface, QStringLiteral("SearchItems"),
                                            {QVariant::fromValue(itemAttributes())});
    if (reply.type() != QDBusMessage::ReplyMessage || reply.arguments().size() < 2)
        return result;
    result.unlocked = pathList(reply.arguments().at(0));
    result.locked = pathList(reply.arguments().at(1));
    result.ok = true;
    return result;
}

// Unlocks the given locked items, following any prompt. Returns the
// newly unlocked paths (empty on failure, timeout, or dismissal).
QList<QDBusObjectPath> unlockItems(QDBusInterface &interface,
                                   const QList<QDBusObjectPath> &locked)
{
    const QDBusMessage reply =
        callBlocking(interface, QStringLiteral("Unlock"), {QVariant::fromValue(locked)});
    if (reply.type() != QDBusMessage::ReplyMessage || reply.arguments().size() < 2)
        return {};
    if (!awaitPrompt(reply.arguments().at(1).value<QDBusObjectPath>()))
        return {};
    return pathList(reply.arguments().at(0));
}

void appendUnique(QList<QDBusObjectPath> &paths, const QList<QDBusObjectPath> &extra)
{
    for (const QDBusObjectPath &path : extra) {
        if (!paths.contains(path))
            paths.append(path);
    }
}

} // namespace

SecretPromptWaiter::SecretPromptWaiter(QObject *parent) : QObject(parent) {}

void SecretPromptWaiter::onPromptCompleted(bool promptDismissed, const QDBusVariant &)
{
    _completed = true;
    _dismissed = promptDismissed;
    emit finished();
}

bool SecretStore::available() const
{
    if (_availableChecked)
        return _available;
    _availableChecked = true;
    _available = false;

    const QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return false;
    QDBusConnectionInterface *connection = bus.interface();
    if (connection != nullptr)
        _available = connection->isServiceRegistered(QString::fromLatin1(kServiceName));
    return _available;
}

bool SecretStore::ensureSession()
{
    if (_sessionOpen)
        return true;

    auto interface = serviceInterface();
    // OpenSession replies (output v, session o). The plain algorithm
    // takes an empty variant input; Qt cannot marshal a typeless
    // empty QVariant, so an empty-string variant is sent instead,
    // which plain-session implementations accept and ignore.
    const QVariant plainInput = QVariant::fromValue(QDBusVariant(QVariant(QString())));
    const QDBusMessage reply = callBlocking(interface, QStringLiteral("OpenSession"),
                                            {QVariant(QStringLiteral("plain")), plainInput});
    if (reply.type() != QDBusMessage::ReplyMessage || reply.arguments().size() < 2)
        return false;
    _sessionPath = reply.arguments().at(1).value<QDBusObjectPath>().path();
    _sessionOpen = !_sessionPath.isEmpty();
    return _sessionOpen;
}

bool SecretStore::ensureCollection()
{
    if (!_collectionPath.isEmpty() && _collectionPath != QLatin1String("/"))
        return true;

    auto interface = serviceInterface();
    const QDBusMessage alias = callBlocking(interface, QStringLiteral("ReadAlias"),
                                            {QVariant(QStringLiteral("default"))});
    if (alias.type() == QDBusMessage::ReplyMessage && !alias.arguments().isEmpty()) {
        const QString path = alias.arguments().at(0).value<QDBusObjectPath>().path();
        if (!path.isEmpty() && path != QLatin1String("/")) {
            _collectionPath = path;
            return true;
        }
    }

    // No default collection yet: create one under the "default"
    // alias (the service may prompt for a password for it).
    const QVariantMap properties{
        {QStringLiteral("org.freedesktop.Secret.Collection.Label"),
         QVariant(QStringLiteral("Default"))}};
    const QDBusMessage created = callBlocking(
        interface, QStringLiteral("CreateCollection"),
        {QVariant(properties), QVariant(QStringLiteral("default"))});
    if (created.type() != QDBusMessage::ReplyMessage || created.arguments().size() < 2
        || !awaitPrompt(created.arguments().at(1).value<QDBusObjectPath>()))
        return false;
    _collectionPath = created.arguments().at(0).value<QDBusObjectPath>().path();
    return !_collectionPath.isEmpty() && _collectionPath != QLatin1String("/");
}

bool SecretStore::store(const QByteArray &secret)
{
    if (secret.isEmpty() || !available() || !ensureSession() || !ensureCollection())
        return false;
    registerDbusTypes();

    // CreateItem is a Collection method, called on the collection path.
    auto interface = objectInterface(_collectionPath, kCollectionInterface);
    const SecretValue value{QDBusObjectPath(_sessionPath), {}, secret,
                            QStringLiteral("application/octet-stream")};
    const QDBusMessage reply = callBlocking(
        interface, QStringLiteral("CreateItem"),
        {QVariant(itemProperties()), QVariant::fromValue(value), QVariant(true)});
    if (reply.type() != QDBusMessage::ReplyMessage || reply.arguments().size() < 2)
        return false;
    return awaitPrompt(reply.arguments().at(1).value<QDBusObjectPath>());
}

std::optional<QByteArray> SecretStore::load()
{
    if (!available() || !ensureSession())
        return std::nullopt;
    registerDbusTypes();

    auto interface = serviceInterface();
    const SearchResult found = searchItems(interface);
    if (!found.ok)
        return std::nullopt;

    QList<QDBusObjectPath> paths = found.unlocked;
    if (!found.locked.isEmpty())
        appendUnique(paths, unlockItems(interface, found.locked));
    if (paths.isEmpty())
        return std::nullopt;

    // GetSecrets takes the item paths plus the session they are
    // decrypted for, and replies a{ o (oayays) }.
    const QDBusMessage reply = callBlocking(
        interface, QStringLiteral("GetSecrets"),
        {QVariant::fromValue(paths), QVariant::fromValue(QDBusObjectPath(_sessionPath))});
    if (reply.type() != QDBusMessage::ReplyMessage || reply.arguments().isEmpty())
        return std::nullopt;

    SecretMap secrets;
    reply.arguments().at(0).value<QDBusArgument>() >> secrets;
    for (const QDBusObjectPath &path : paths) {
        const auto it = secrets.constFind(path);
        if (it != secrets.constEnd() && !it.value().value.isEmpty())
            return it.value().value;
    }
    return std::nullopt;
}

void SecretStore::erase()
{
    if (!available())
        return;
    registerDbusTypes();

    auto interface = serviceInterface();
    const SearchResult found = searchItems(interface);
    if (!found.ok)
        return;

    QList<QDBusObjectPath> paths = found.unlocked;
    if (!found.locked.isEmpty())
        appendUnique(paths, unlockItems(interface, found.locked));
    appendUnique(paths, found.locked); // Delete itself may prompt for unlock

    for (const QDBusObjectPath &path : paths) {
        // Delete is an Item method, called on the item's own path.
        auto itemInterface = objectInterface(path.path(), kItemInterface);
        const QDBusMessage reply = callBlocking(itemInterface, QStringLiteral("Delete"), {});
        if (reply.type() == QDBusMessage::ReplyMessage && !reply.arguments().isEmpty())
            (void)awaitPrompt(reply.arguments().at(0).value<QDBusObjectPath>());
    }
}

} // namespace vb::ytmusic
