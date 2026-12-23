#include "tray.h"

#include <QBuffer>
#include <QCoreApplication>
#include <QDBusConnection>
#include <QDBusMessage>
#include <QDBusMetaType>
#include <QDBusObjectPath>
#include <QDBusPendingCallWatcher>
#include <QDBusPendingReply>
#include <QDBusServiceWatcher>
#include <QImage>
#include <QPainter>
#include <QSvgRenderer>
#include <QtEndian>

namespace vb::ytmusic {
namespace {
constexpr const char *kPath = "/StatusNotifierItem";
constexpr const char *kMenuPath = "/StatusNotifierItem/Menu";
constexpr const char *kWatcherService = "org.kde.StatusNotifierWatcher";
constexpr const char *kWatcherPath = "/StatusNotifierWatcher";
// dbusmenu item ids. The root must be 0 (com.canonical.dbusmenu): hosts
// request GetLayout(0,...) and attach the returned tree to the item id
// it carries, so a root of 1 left Quickshell's menu empty.
constexpr int kRootId = 0;
constexpr int kOpenId = 2;
constexpr int kSeparator1Id = 3;
constexpr int kPlayPauseId = 4;
constexpr int kNextId = 5;
constexpr int kPreviousId = 6;
constexpr int kSeparator2Id = 7;
constexpr int kQuitId = 8;

QImage renderIcon(const QString &name, int size)
{
    QSvgRenderer svg(QStringLiteral(":/yt-music/tray/") + name + QStringLiteral(".svg"));
    if (!svg.isValid())
        return {};

    QImage image(size, size, QImage::Format_ARGB32);
    image.fill(Qt::transparent);
    QPainter painter(&image);
    svg.render(&painter);
    painter.end();
    return image;
}

QByteArray menuIcon(const QString &name)
{
    QByteArray png;
    QBuffer buffer(&png);
    if (buffer.open(QIODevice::WriteOnly))
        renderIcon(name, 32).save(&buffer, "PNG");
    return png;
}

TrayPixmap trayIcon(int size)
{
    const QImage image = renderIcon(QStringLiteral("vibranium-yt-music"), size);
    if (image.isNull())
        return {};

    // StatusNotifierItem transports ARGB32 in network byte order.
    QByteArray pixels(image.sizeInBytes(), Qt::Uninitialized);
    qToBigEndian<quint32>(image.constBits(), qsizetype(size) * size, pixels.data());
    return {size, size, pixels};
}

void registerMenuTypes()
{
    static const bool registered = [] {
        qDBusRegisterMetaType<TrayPixmap>();
        qDBusRegisterMetaType<TrayPixmapList>();
        qDBusRegisterMetaType<TrayToolTip>();
        qDBusRegisterMetaType<TrayMenuItem>();
        qDBusRegisterMetaType<TrayMenuItemList>();
        qDBusRegisterMetaType<TrayMenuItemKeys>();
        qDBusRegisterMetaType<TrayMenuItemKeysList>();
        qDBusRegisterMetaType<TrayMenuLayoutItem>();
        qDBusRegisterMetaType<TrayMenuEvent>();
        qDBusRegisterMetaType<TrayMenuEventList>();
        QDBusMetaType::registerCustomType(QMetaType::fromType<TrayMenuItem>(), "(ia{sv})");
        QDBusMetaType::registerCustomType(QMetaType::fromType<TrayMenuItemList>(), "a(ia{sv})");
        QDBusMetaType::registerCustomType(QMetaType::fromType<TrayMenuItemKeys>(), "(ias)");
        QDBusMetaType::registerCustomType(QMetaType::fromType<TrayMenuItemKeysList>(), "a(ias)");
        QDBusMetaType::registerCustomType(QMetaType::fromType<TrayMenuLayoutItem>(), "(ia{sv}av)");
        QDBusMetaType::registerCustomType(QMetaType::fromType<TrayMenuEvent>(), "(isvu)");
        QDBusMetaType::registerCustomType(QMetaType::fromType<TrayMenuEventList>(), "a(isvu)");
        return true;
    }();
    Q_UNUSED(registered);
}
} // namespace

// --- dbusmenu wire types -------------------------------------------------

QDBusArgument &operator<<(QDBusArgument &arg, const TrayPixmap &pixmap)
{
    arg.beginStructure();
    arg << pixmap.width << pixmap.height << pixmap.pixels;
    arg.endStructure();
    return arg;
}

const QDBusArgument &operator>>(const QDBusArgument &arg, TrayPixmap &pixmap)
{
    arg.beginStructure();
    arg >> pixmap.width >> pixmap.height >> pixmap.pixels;
    arg.endStructure();
    return arg;
}

QDBusArgument &operator<<(QDBusArgument &arg, const TrayToolTip &tip)
{
    arg.beginStructure();
    arg << tip.iconName << tip.iconPixmap << tip.title << tip.description;
    arg.endStructure();
    return arg;
}

const QDBusArgument &operator>>(const QDBusArgument &arg, TrayToolTip &tip)
{
    arg.beginStructure();
    arg >> tip.iconName >> tip.iconPixmap >> tip.title >> tip.description;
    arg.endStructure();
    return arg;
}

QDBusArgument &operator<<(QDBusArgument &arg, const TrayMenuItem &item)
{
    arg.beginStructure();
    arg << item.id << item.properties;
    arg.endStructure();
    return arg;
}

const QDBusArgument &operator>>(const QDBusArgument &arg, TrayMenuItem &item)
{
    arg.beginStructure();
    arg >> item.id >> item.properties;
    arg.endStructure();
    return arg;
}

QDBusArgument &operator<<(QDBusArgument &arg, const TrayMenuItemKeys &item)
{
    arg.beginStructure();
    arg << item.id << item.properties;
    arg.endStructure();
    return arg;
}

const QDBusArgument &operator>>(const QDBusArgument &arg, TrayMenuItemKeys &item)
{
    arg.beginStructure();
    arg >> item.id >> item.properties;
    arg.endStructure();
    return arg;
}

QDBusArgument &operator<<(QDBusArgument &arg, const TrayMenuLayoutItem &item)
{
    arg.beginStructure();
    arg << item.id << item.properties;
    arg.beginArray(qMetaTypeId<QDBusVariant>());
    for (const TrayMenuLayoutItem &child : item.children)
        arg << QDBusVariant(QVariant::fromValue(child));
    arg.endArray();
    arg.endStructure();
    return arg;
}

const QDBusArgument &operator>>(const QDBusArgument &arg, TrayMenuLayoutItem &item)
{
    arg.beginStructure();
    arg >> item.id >> item.properties;
    arg.beginArray();
    item.children.clear();
    while (!arg.atEnd()) {
        QDBusVariant child;
        arg >> child;
        item.children.append(qdbus_cast<TrayMenuLayoutItem>(child.variant()));
    }
    arg.endArray();
    arg.endStructure();
    return arg;
}

QDBusArgument &operator<<(QDBusArgument &arg, const TrayMenuEvent &event)
{
    arg.beginStructure();
    arg << event.id << event.eventId << event.data << event.timestamp;
    arg.endStructure();
    return arg;
}

const QDBusArgument &operator>>(const QDBusArgument &arg, TrayMenuEvent &event)
{
    arg.beginStructure();
    arg >> event.id >> event.eventId >> event.data >> event.timestamp;
    arg.endStructure();
    return arg;
}

// --- TrayItem ------------------------------------------------------------

TrayItem::TrayItem(QObject *parent) : QObject(parent)
{
    registerMenuTypes();
    _adaptor = new TrayAdaptor(this, this);
    _menuAdaptor = new TrayMenuAdaptor(this, this);
}

TrayItem::~TrayItem()
{
    stop();
}

void TrayItem::start()
{
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return;
    if (_objectRegistered && _menuRegistered && !_serviceName.isEmpty())
        return;

    if (!_objectRegistered) {
        _objectRegistered = bus.registerObject(QString::fromLatin1(kPath), this,
                                               QDBusConnection::ExportAdaptors);
        if (!_objectRegistered)
            return;
    }
    if (!_menuRegistered) {
        _menuRegistered = bus.registerObject(QString::fromLatin1(kMenuPath), this,
                                             QDBusConnection::ExportAdaptors);
        if (!_menuRegistered) {
            bus.unregisterObject(QString::fromLatin1(kPath));
            _objectRegistered = false;
            return;
        }
    }
    // StatusNotifierWatcher tracks items by their D-Bus service name and
    // drops an item only when that name leaves the bus. Own a dedicated
    // name while the tray is enabled, so disabling it releases the name
    // and hosts remove the icon live instead of waiting for the app to
    // exit. A fresh serial on each start avoids stale watcher entries.
    if (_serviceName.isEmpty()) {
        const QString candidate = QStringLiteral("org.kde.StatusNotifierItem-%1-%2")
                                      .arg(QCoreApplication::applicationPid())
                                      .arg(++_serviceSerial);
        if (!bus.registerService(candidate)) {
            if (_menuRegistered)
                bus.unregisterObject(QString::fromLatin1(kMenuPath));
            if (_objectRegistered)
                bus.unregisterObject(QString::fromLatin1(kPath));
            _menuRegistered = false;
            _objectRegistered = false;
            return;
        }
        _serviceName = candidate;
    }
    if (_watcher == nullptr) {
        _watcher = new QDBusServiceWatcher(QString::fromLatin1(kWatcherService), bus,
                                         QDBusServiceWatcher::WatchForOwnerChange, this);
        connect(_watcher, &QDBusServiceWatcher::serviceOwnerChanged, this,
                [this](const QString &, const QString &, const QString &owner) {
            ++_registration;
            _registered = false;
            if (!owner.isEmpty())
                registerWithWatcher();
        });
    }
    registerWithWatcher();
}

void TrayItem::stop()
{
    ++_registration;
    delete _watcher;
    _watcher = nullptr;
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (_registered)
        emit _adaptor->NewStatus(QStringLiteral("Passive"));
    _registered = false;
    if (_menuRegistered)
        bus.unregisterObject(QString::fromLatin1(kMenuPath));
    if (_objectRegistered)
        bus.unregisterObject(QString::fromLatin1(kPath));
    _menuRegistered = false;
    _objectRegistered = false;
    if (!_serviceName.isEmpty()) {
        if (bus.isConnected())
            bus.unregisterService(_serviceName);
        _serviceName.clear();
    }
}

void TrayItem::registerWithWatcher()
{
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected() || _serviceName.isEmpty())
        return;
    const QString service = QString::fromLatin1(kWatcherService);
    QDBusMessage registration = QDBusMessage::createMethodCall(service, QString::fromLatin1(kWatcherPath),
        service, QStringLiteral("RegisterStatusNotifierItem"));
    registration << _serviceName;
    const quint64 attempt = ++_registration;
    auto *call = new QDBusPendingCallWatcher(bus.asyncCall(registration, 2000), this);
    connect(call, &QDBusPendingCallWatcher::finished, this, [this, attempt](QDBusPendingCallWatcher *done) {
        const QDBusPendingReply<> result = *done;
        done->deleteLater();
        if (attempt == _registration && _objectRegistered && !_serviceName.isEmpty())
            _registered = !result.isError();
    });
}

void TrayItem::publishProperties(const QStringList &changed)
{
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!_registered || !bus.isConnected())
        return;
    QVariantMap props;
    for (const QString &name : changed) {
        if (name == QLatin1String("Title"))
            props.insert(name, _title);
        else if (name == QLatin1String("Status"))
            props.insert(name, _playing ? QStringLiteral("Active")
                                        : QStringLiteral("Passive"));
        else if (name == QLatin1String("ToolTip"))
            props.insert(name, QVariant::fromValue(_adaptor->toolTip()));
    }
    if (props.isEmpty())
        return;
    QDBusMessage msg = QDBusMessage::createSignal(
        QString::fromLatin1(kPath), QStringLiteral("org.freedesktop.DBus.Properties"),
        QStringLiteral("PropertiesChanged"));
    msg << QStringLiteral("org.kde.StatusNotifierItem") << props << QStringList{};
    bus.send(msg);
}

void TrayItem::setTitle(const QString &title)
{
    if (_title == title)
        return;
    _title = title;
    publishProperties({QStringLiteral("Title"), QStringLiteral("ToolTip")});
    if (_registered) {
        emit _adaptor->NewTitle();
        emit _adaptor->NewToolTip();
    }
}

void TrayItem::setPlaying(bool playing)
{
    if (_playing == playing)
        return;
    _playing = playing;
    publishProperties({QStringLiteral("Status")});
    if (_registered)
        emit _adaptor->NewStatus(_adaptor->status());
    publishMenuLayoutUpdated(kRootId);
}

// --- dbusmenu model ------------------------------------------------------

bool TrayItem::menuItemExists(int id) const
{
    return id >= kRootId && id <= kQuitId;
}

QVariantMap TrayItem::menuProperties(int id, const QStringList &requested) const
{
    QVariantMap props;
    auto add = [&props, &requested](const char *key, const QVariant &value) {
        if (requested.isEmpty() || requested.contains(QLatin1String(key)))
            props.insert(QString::fromLatin1(key), value);
    };
    add("enabled", QVariant(true));
    add("visible", QVariant(true));
    switch (id) {
    case kRootId:
        break;
    case kOpenId:
        add("type", QVariant(QStringLiteral("standard-item")));
        add("label", QVariant(QStringLiteral("Open")));
        {
            static const auto icon = menuIcon(QStringLiteral("open"));
            add("icon-data", icon);
        }
        break;
    case kSeparator1Id:
    case kSeparator2Id:
        add("type", QVariant(QStringLiteral("separator")));
        break;
    case kPlayPauseId:
        add("type", QVariant(QStringLiteral("standard-item")));
        add("label", QVariant(QStringLiteral("Play/Pause")));
        {
            static const auto play = menuIcon(QStringLiteral("play"));
            static const auto pause = menuIcon(QStringLiteral("pause"));
            add("icon-data", _playing ? pause : play);
        }
        break;
    case kNextId:
        add("type", QVariant(QStringLiteral("standard-item")));
        add("label", QVariant(QStringLiteral("Next")));
        {
            static const auto icon = menuIcon(QStringLiteral("skip-forward"));
            add("icon-data", icon);
        }
        break;
    case kPreviousId:
        add("type", QVariant(QStringLiteral("standard-item")));
        add("label", QVariant(QStringLiteral("Previous")));
        {
            static const auto icon = menuIcon(QStringLiteral("skip-back"));
            add("icon-data", icon);
        }
        break;
    case kQuitId:
        add("type", QVariant(QStringLiteral("standard-item")));
        add("label", QVariant(QStringLiteral("Quit")));
        {
            static const auto icon = menuIcon(QStringLiteral("power"));
            add("icon-data", icon);
        }
        break;
    default:
        break;
    }
    return props;
}

TrayMenuLayoutItem TrayItem::menuLayout(int id, int recursionDepth,
                                        const QStringList &requested) const
{
    TrayMenuLayoutItem layout;
    layout.id = id;
    layout.properties = menuProperties(id, requested);
    // recursionDepth 0: this node only, no children. -1 (or any negative):
    // unlimited. Otherwise that many levels below this node.
    if (id == kRootId && recursionDepth != 0) {
        const int childDepth = recursionDepth < 0 ? -1 : recursionDepth - 1;
        for (int childId : {kOpenId, kSeparator1Id, kPlayPauseId, kNextId, kPreviousId,
                            kSeparator2Id, kQuitId})
            layout.children.append(menuLayout(childId, childDepth, requested));
    }
    return layout;
}

void TrayItem::dispatchMenuEvent(int id, const QString &eventId)
{
    if (eventId != QLatin1String("clicked"))
        return;
    switch (id) {
    case kOpenId:
        if (onActivate)
            onActivate();
        break;
    case kPlayPauseId:
        if (onCommand)
            onCommand(QStringLiteral("playPause"));
        break;
    case kNextId:
        if (onCommand)
            onCommand(QStringLiteral("next"));
        break;
    case kPreviousId:
        if (onCommand)
            onCommand(QStringLiteral("previous"));
        break;
    case kQuitId:
        if (onCommand)
            onCommand(QStringLiteral("quit"));
        break;
    default:
        break;
    }
}

void TrayItem::publishMenuLayoutUpdated(int parentId)
{
    ++_menuRevision;
    if (!_menuRegistered)
        return;
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return;
    // Sent explicitly to the menu object path: this QObject is exported at
    // two paths, and the adaptor-signal route does not say which path a
    // dbusmenu client subscribed to (same pattern as publishProperties).
    QDBusMessage msg = QDBusMessage::createSignal(QString::fromLatin1(kMenuPath),
                                                  QStringLiteral("com.canonical.dbusmenu"),
                                                  QStringLiteral("LayoutUpdated"));
    msg << _menuRevision << parentId;
    bus.send(msg);
}

// ---------------------------------------------------------------

TrayAdaptor::TrayAdaptor(QObject *parent, TrayItem *item)
    : QDBusAbstractAdaptor(parent), _item(item)
{
}

void TrayAdaptor::Activate(int, int)
{
    if (_item->onActivate)
        _item->onActivate();
}

void TrayAdaptor::Deactivate()
{
    if (_item->onCommand)
        _item->onCommand(QStringLiteral("playPause"));
}

void TrayAdaptor::SecondaryActivate(int, int)
{
    if (_item->onActivate)
        _item->onActivate();
}

void TrayAdaptor::ContextMenu(int, int)
{
    if (_item->onActivate)
        _item->onActivate();
}

void TrayAdaptor::Scroll(int delta, int)
{
    if (delta < 0 && _item->onCommand)
        _item->onCommand(QStringLiteral("next"));
    else if (delta > 0 && _item->onCommand)
        _item->onCommand(QStringLiteral("previous"));
}

QString TrayAdaptor::category() const { return QStringLiteral("ApplicationStatus"); }
QString TrayAdaptor::id() const { return QStringLiteral("vibranium-yt-music"); }
QString TrayAdaptor::title() const { return _item->_title; }
QString TrayAdaptor::status() const
{
    return _item->_playing ? QStringLiteral("Active") : QStringLiteral("Passive");
}
uint TrayAdaptor::windowId() const { return 0; }
QString TrayAdaptor::iconName() const { return {}; }
TrayPixmapList TrayAdaptor::iconPixmap() const
{
    static const TrayPixmapList icons{trayIcon(16), trayIcon(22), trayIcon(32), trayIcon(48)};
    return icons;
}
QString TrayAdaptor::attentionIconName() const { return {}; }
QString TrayAdaptor::overlayIconName() const { return QString(); }
QDBusObjectPath TrayAdaptor::menu() const { return QDBusObjectPath(QString::fromLatin1(kMenuPath)); }
TrayToolTip TrayAdaptor::toolTip() const
{
    return {iconName(), iconPixmap(), _item->_title, {}};
}
bool TrayAdaptor::itemIsDynamic() const { return true; }
bool TrayAdaptor::hasAttention() const { return false; }

// ---------------------------------------------------------------

TrayMenuAdaptor::TrayMenuAdaptor(QObject *parent, TrayItem *item)
    : QDBusAbstractAdaptor(parent), _item(item)
{
}

uint TrayMenuAdaptor::GetLayout(int parentId, int recursionDepth,
                                const QStringList &propertyNames, TrayMenuLayoutItem &layout)
{
    layout = _item->menuLayout(parentId, recursionDepth, propertyNames);
    return _item->_menuRevision;
}

TrayMenuItemList TrayMenuAdaptor::GetGroupProperties(const QList<int> &ids,
                                                     const QStringList &propertyNames)
{
    TrayMenuItemList result;
    const QList<int> wanted = ids.isEmpty()
                                  ? QList<int>{kRootId, kOpenId, kSeparator1Id, kPlayPauseId,
                                               kNextId, kPreviousId, kSeparator2Id, kQuitId}
                                  : ids;
    for (int id : wanted) {
        if (!_item->menuItemExists(id))
            continue;
        TrayMenuItem item;
        item.id = id;
        item.properties = _item->menuProperties(id, propertyNames);
        result.append(item);
    }
    return result;
}

QDBusVariant TrayMenuAdaptor::GetProperty(int id, const QString &name)
{
    const QVariantMap props = _item->menuProperties(id, {});
    if (!props.contains(name))
        // An invalid QVariant cannot be marshalled as a D-Bus variant (the
        // call would never be answered); libdbusmenu's server likewise
        // answers unknown properties with an empty string variant.
        return QDBusVariant(QVariant(QString()));
    return QDBusVariant(props.value(name));
}

void TrayMenuAdaptor::Event(int id, const QString &eventId, const QDBusVariant &, uint)
{
    _item->dispatchMenuEvent(id, eventId);
}

QList<int> TrayMenuAdaptor::EventGroup(const TrayMenuEventList &events)
{
    QList<int> idErrors;
    for (const TrayMenuEvent &event : events) {
        if (!_item->menuItemExists(event.id)) {
            idErrors.append(event.id);
            continue;
        }
        _item->dispatchMenuEvent(event.id, event.eventId);
    }
    return idErrors;
}

bool TrayMenuAdaptor::AboutToShow(int)
{
    return false; // layout is static; nothing to refresh on show
}

QList<int> TrayMenuAdaptor::AboutToShowGroup(const QList<int> &ids, QList<int> &idErrors)
{
    for (int id : ids) {
        if (!_item->menuItemExists(id))
            idErrors.append(id);
    }
    return {};
}

uint TrayMenuAdaptor::version() const { return 4; }
QString TrayMenuAdaptor::textDirection() const { return QStringLiteral("ltr"); }
QString TrayMenuAdaptor::status() const { return QStringLiteral("normal"); }
QStringList TrayMenuAdaptor::iconThemePath() const { return {}; }

} // namespace vb::ytmusic
