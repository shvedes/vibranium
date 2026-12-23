#pragma once

// StatusNotifierItem with a real com.canonical.dbusmenu menu object at
// /StatusNotifierItem/Menu (Open, Play/Pause, Next, Previous, Quit).
// Activate raises the frontend; Deactivate toggles playback and scroll
// steps tracks. Menu clicks travel the same callbacks as the other tray
// actions; tray failure never affects playback.

#include <QDBusAbstractAdaptor>
#include <QDBusArgument>
#include <QDBusObjectPath>
#include <QDBusVariant>
#include <QObject>
#include <QString>
#include <QStringList>
#include <QVariantMap>

#include <functional>

class QDBusServiceWatcher;

namespace vb::ytmusic {

class TrayAdaptor;
class TrayMenuAdaptor;

struct TrayPixmap {
    int width = 0;
    int height = 0;
    QByteArray pixels;
};
using TrayPixmapList = QList<TrayPixmap>;
QDBusArgument &operator<<(QDBusArgument &arg, const TrayPixmap &pixmap);
const QDBusArgument &operator>>(const QDBusArgument &arg, TrayPixmap &pixmap);

struct TrayToolTip {
    QString iconName;
    TrayPixmapList iconPixmap;
    QString title;
    QString description;
};
QDBusArgument &operator<<(QDBusArgument &arg, const TrayToolTip &tip);
const QDBusArgument &operator>>(const QDBusArgument &arg, TrayToolTip &tip);

// Custom QtDBus wire types for com.canonical.dbusmenu, mirroring QtGui's
// private QDBusMenu* types. Registered (with explicit D-Bus signatures)
// in tray.cpp before either object is exported.
struct TrayMenuItem {
    int id = 0;
    QVariantMap properties;
};
QDBusArgument &operator<<(QDBusArgument &arg, const TrayMenuItem &item);
const QDBusArgument &operator>>(const QDBusArgument &arg, TrayMenuItem &item);
typedef QList<TrayMenuItem> TrayMenuItemList;

struct TrayMenuItemKeys {
    int id = 0;
    QStringList properties;
};
QDBusArgument &operator<<(QDBusArgument &arg, const TrayMenuItemKeys &item);
const QDBusArgument &operator>>(const QDBusArgument &arg, TrayMenuItemKeys &item);
typedef QList<TrayMenuItemKeys> TrayMenuItemKeysList;

// One layout node: (id, properties, children) where children is an array
// of variants, each variant holding a nested layout node ("(ia{sv}av)").
struct TrayMenuLayoutItem {
    int id = 0;
    QVariantMap properties;
    QList<TrayMenuLayoutItem> children;
};
QDBusArgument &operator<<(QDBusArgument &arg, const TrayMenuLayoutItem &item);
const QDBusArgument &operator>>(const QDBusArgument &arg, TrayMenuLayoutItem &item);

struct TrayMenuEvent {
    int id = 0;
    QString eventId;
    QDBusVariant data;
    uint timestamp = 0;
};
QDBusArgument &operator<<(QDBusArgument &arg, const TrayMenuEvent &event);
const QDBusArgument &operator>>(const QDBusArgument &arg, TrayMenuEvent &event);
typedef QList<TrayMenuEvent> TrayMenuEventList;

class TrayItem : public QObject {
    Q_OBJECT
public:
    explicit TrayItem(QObject *parent = nullptr);
    ~TrayItem() override;

    void start();
    void stop();
    bool registered() const { return _registered; }
    void setTitle(const QString &title);
    void setPlaying(bool playing);

    std::function<void()> onActivate;
    std::function<void(const QString &)> onCommand; // playPause|next|previous|quit

private:
    friend class TrayAdaptor;
    friend class TrayMenuAdaptor;
    void registerWithWatcher();
    void publishProperties(const QStringList &changed);

    // dbusmenu model (ids: 0 root, 2 Open, 3 separator, 4 Play/Pause,
    // 5 Next, 6 Previous, 7 separator, 8 Quit).
    bool menuItemExists(int id) const;
    QVariantMap menuProperties(int id, const QStringList &requested) const;
    TrayMenuLayoutItem menuLayout(int id, int recursionDepth, const QStringList &requested) const;
    void dispatchMenuEvent(int id, const QString &eventId);
    void publishMenuLayoutUpdated(int parentId);

    TrayAdaptor *_adaptor = nullptr;
    TrayMenuAdaptor *_menuAdaptor = nullptr;
    QDBusServiceWatcher *_watcher = nullptr;
    quint64 _registration = 0;
    quint64 _serviceSerial = 0;
    bool _registered = false; // watcher accepted the SNI registration
    bool _objectRegistered = false; // /StatusNotifierItem exported
    bool _menuRegistered = false; // /StatusNotifierItem/Menu exported
    QString _serviceName; // well-known SNI bus name while enabled
    QString _title = QStringLiteral("YouTube Music");
    bool _playing = false;
    uint _menuRevision = 1;
};

class TrayAdaptor : public QDBusAbstractAdaptor {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.kde.StatusNotifierItem")
public:
    TrayAdaptor(QObject *parent, TrayItem *item);
public slots:
    void Activate(int x, int y);
    void Deactivate();
    void SecondaryActivate(int x, int y);
    void ContextMenu(int x, int y);
    void Scroll(int delta, int orientation);
public:
    Q_PROPERTY(QString Category READ category)
    QString category() const;
    Q_PROPERTY(QString Id READ id)
    QString id() const;
    Q_PROPERTY(QString Title READ title)
    QString title() const;
    Q_PROPERTY(QString Status READ status)
    QString status() const;
    Q_PROPERTY(uint WindowId READ windowId)
    uint windowId() const;
    Q_PROPERTY(QString IconName READ iconName)
    QString iconName() const;
    Q_PROPERTY(vb::ytmusic::TrayPixmapList IconPixmap READ iconPixmap)
    vb::ytmusic::TrayPixmapList iconPixmap() const;
    Q_PROPERTY(QString AttentionIconName READ attentionIconName)
    QString attentionIconName() const;
    Q_PROPERTY(QString OverlayIconName READ overlayIconName)
    QString overlayIconName() const;
    Q_PROPERTY(QDBusObjectPath Menu READ menu)
    QDBusObjectPath menu() const;
    Q_PROPERTY(vb::ytmusic::TrayToolTip ToolTip READ toolTip)
    vb::ytmusic::TrayToolTip toolTip() const;
    Q_PROPERTY(bool ItemIsDynamic READ itemIsDynamic)
    bool itemIsDynamic() const;
    Q_PROPERTY(bool HasAttention READ hasAttention)
    bool hasAttention() const;
signals:
    void NewTitle();
    void NewStatus(const QString &status);
    void NewIcon();
    void NewAttentionIcon();
    void NewOverlayIcon();
    void NewToolTip();
    void NewMenu();
private:
    TrayItem *_item;
};

class TrayMenuAdaptor : public QDBusAbstractAdaptor {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "com.canonical.dbusmenu")
public:
    TrayMenuAdaptor(QObject *parent, TrayItem *item);
public slots:
    // Fully qualified out-param type: moc records the spelling as written,
    // and QtDBus resolves it by (registered) metatype name. The unqualified
    // spelling inside this namespace silently drops GetLayout from
    // introspection/dispatch.
    uint GetLayout(int parentId, int recursionDepth, const QStringList &propertyNames,
                   vb::ytmusic::TrayMenuLayoutItem &layout);
    TrayMenuItemList GetGroupProperties(const QList<int> &ids, const QStringList &propertyNames);
    QDBusVariant GetProperty(int id, const QString &name);
    void Event(int id, const QString &eventId, const QDBusVariant &data, uint timestamp);
    QList<int> EventGroup(const TrayMenuEventList &events);
    bool AboutToShow(int id);
    QList<int> AboutToShowGroup(const QList<int> &ids, QList<int> &idErrors);
public:
    Q_PROPERTY(uint Version READ version)
    uint version() const;
    Q_PROPERTY(QString TextDirection READ textDirection)
    QString textDirection() const;
    Q_PROPERTY(QString Status READ status)
    QString status() const;
    Q_PROPERTY(QStringList IconThemePath READ iconThemePath)
    QStringList iconThemePath() const;
signals:
    void ItemsPropertiesUpdated(const TrayMenuItemList &updatedProps,
                                const TrayMenuItemKeysList &removedProps);
    void LayoutUpdated(uint revision, int parent);
    void ItemActivationRequested(int id, uint timestamp);
private:
    TrayItem *_item;
};

} // namespace vb::ytmusic

// Metatype/typeinfo declarations for the dbusmenu wire types above; these
// macros specialize templates in the global (Qt) namespace, so they live
// outside vb::ytmusic with qualified names.
Q_DECLARE_TYPEINFO(vb::ytmusic::TrayMenuItem, Q_RELOCATABLE_TYPE);
Q_DECLARE_METATYPE(vb::ytmusic::TrayMenuItem)
Q_DECLARE_METATYPE(vb::ytmusic::TrayMenuItemList)
Q_DECLARE_TYPEINFO(vb::ytmusic::TrayMenuItemKeys, Q_RELOCATABLE_TYPE);
Q_DECLARE_METATYPE(vb::ytmusic::TrayMenuItemKeys)
Q_DECLARE_METATYPE(vb::ytmusic::TrayMenuItemKeysList)
Q_DECLARE_TYPEINFO(vb::ytmusic::TrayMenuLayoutItem, Q_RELOCATABLE_TYPE);
Q_DECLARE_METATYPE(vb::ytmusic::TrayMenuLayoutItem)
Q_DECLARE_TYPEINFO(vb::ytmusic::TrayMenuEvent, Q_RELOCATABLE_TYPE);
Q_DECLARE_METATYPE(vb::ytmusic::TrayMenuEvent)
Q_DECLARE_METATYPE(vb::ytmusic::TrayMenuEventList)
Q_DECLARE_METATYPE(vb::ytmusic::TrayPixmap)
Q_DECLARE_METATYPE(vb::ytmusic::TrayPixmapList)
Q_DECLARE_METATYPE(vb::ytmusic::TrayToolTip)
