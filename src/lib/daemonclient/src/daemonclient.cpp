#include "vb/daemonclient/daemonclient.h"

#include "vb/paths/paths.h"

#include <QDBusConnection>
#include <QDBusConnectionInterface>
#include <QDBusError>
#include <QDBusMetaType>
#include <QDBusPendingCallWatcher>
#include <QDBusPendingReply>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QCryptographicHash>

namespace vb::daemonclient {
namespace {

QByteArray readFileBytes(const QString &path)
{
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly))
        return {};
    return file.readAll();
}

QJsonObject parseObject(const QByteArray &bytes)
{
    const QJsonDocument doc = QJsonDocument::fromJson(bytes);
    return doc.isObject() ? doc.object() : QJsonObject{};
}

QString sha256Hex(const QByteArray &bytes)
{
    return QString::fromLatin1(QCryptographicHash::hash(bytes, QCryptographicHash::Sha256).toHex());
}

QDBusMessage daemonCall(const QString &objectPath, const QString &iface, const QString &member,
                        bool autoStart = false)
{
    QDBusMessage call = QDBusMessage::createMethodCall(QStringLiteral("org.vibranium.Daemon"),
                                                       objectPath, iface, member);
    // Reads never auto-start the daemon; writes (Transact) pass
    // autoStart=true so a write wakes it via D-Bus activation instead
    // of failing whenever the resident has idle-exited.
    call.setAutoStartService(autoStart);
    return call;
}

} // namespace

DaemonClient::DaemonClient(QObject *parent)
    : QObject(parent)
{
    qDBusRegisterMetaType<QMap<QString, QString>>();
}

DaemonClient::~DaemonClient()
{
    stop();
}

QString DaemonClient::publicationDir() const
{
    if (!_pubDir.isEmpty())
        return _pubDir;
    const QString runtime = QString::fromStdString(vb::paths::vibraniumRuntime());
    if (runtime.isEmpty())
        return {};
    return runtime + QStringLiteral("/pub");
}

DaemonClient::ErrorCode DaemonClient::errorFromDBus(const QDBusError &error)
{
    const QString name = error.name();
    const QString prefix = QStringLiteral("org.vibranium.Daemon1.Error.");
    if (name.startsWith(prefix)) {
        const QString suffix = name.mid(prefix.size());
        if (suffix == QLatin1String("Invalid"))
            return ErrorCode::Invalid;
        if (suffix == QLatin1String("Conflict"))
            return ErrorCode::Conflict;
        if (suffix == QLatin1String("Fault"))
            return ErrorCode::Fault;
        if (suffix == QLatin1String("Unavailable"))
            return ErrorCode::Unavailable;
        return ErrorCode::Unknown;
    }
    if (error.type() == QDBusError::ServiceUnknown)
        return ErrorCode::Unavailable;
    return ErrorCode::Unknown;
}

QString DaemonClient::errorCodeName(ErrorCode code)
{
    switch (code) {
    case ErrorCode::None: return QStringLiteral("none");
    case ErrorCode::Invalid: return QStringLiteral("invalid");
    case ErrorCode::Conflict: return QStringLiteral("conflict");
    case ErrorCode::Fault: return QStringLiteral("fault");
    case ErrorCode::Unavailable: return QStringLiteral("unavailable");
    case ErrorCode::Unknown: return QStringLiteral("unknown");
    }
    return QStringLiteral("unknown");
}

void DaemonClient::start()
{
    if (_started)
        return;
    _started = true;
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (bus.isConnected()) {
        // Subscribe BEFORE the snapshot (rule 1): events that race
        // the call are buffered and replayed by revision.
        bus.connect(_busName, _objectPath, QStringLiteral("org.freedesktop.DBus.Properties"),
                    QStringLiteral("PropertiesChanged"), this,
                    SLOT(onPropertiesChanged(QString, QVariantMap, QStringList)));
        bus.connect(_busName, _objectPath, _interface, QStringLiteral("Committed"), this,
                    SLOT(onCommitted(quint64, QStringList)));
        bus.connect(QStringLiteral("org.freedesktop.DBus"), QStringLiteral("/org/freedesktop/DBus"),
                    QStringLiteral("org.freedesktop.DBus"), QStringLiteral("NameOwnerChanged"),
                    this, SLOT(onNameOwnerChanged(QString, QString, QString)));
    }
    refresh();
}

void DaemonClient::stop()
{
    if (_started) {
        QDBusConnection bus = QDBusConnection::sessionBus();
        if (bus.isConnected()) {
            bus.disconnect(_busName, _objectPath, QStringLiteral("org.freedesktop.DBus.Properties"),
                           QStringLiteral("PropertiesChanged"), this,
                           SLOT(onPropertiesChanged(QString, QVariantMap, QStringList)));
            bus.disconnect(_busName, _objectPath, _interface, QStringLiteral("Committed"), this,
                           SLOT(onCommitted(quint64, QStringList)));
            bus.disconnect(QStringLiteral("org.freedesktop.DBus"),
                           QStringLiteral("/org/freedesktop/DBus"),
                           QStringLiteral("org.freedesktop.DBus"),
                           QStringLiteral("NameOwnerChanged"), this,
                           SLOT(onNameOwnerChanged(QString, QString, QString)));
        }
    }
    _started = false;
    _snapshotInFlight = false;
    _bufferedProps.clear();
    _bufferedCommits.clear();
}

void DaemonClient::refresh()
{
    if (!_started)
        return;
    requestSnapshot();
}

void DaemonClient::setAvailable(bool available)
{
    if (_available == available)
        return;
    _available = available;
    Q_EMIT availableChanged();
}

void DaemonClient::setReady(bool ready)
{
    if (_ready == ready)
        return;
    _ready = ready;
    Q_EMIT readyChanged();
}

void DaemonClient::setSource(const QString &source)
{
    if (_source == source)
        return;
    _source = source;
    Q_EMIT sourceChanged();
}

void DaemonClient::requestSnapshot()
{
    QDBusConnection bus = QDBusConnection::sessionBus();
    const bool owned = bus.isConnected()
        && bus.interface()->isServiceRegistered(_busName);
    setAvailable(owned);
    if (!owned) {
        _snapshotInFlight = false;
        if (loadPublicationFiles())
            return;
        setReady(false);
        setSource(QStringLiteral("none"));
        return;
    }
    if (_snapshotInFlight) {
        _resyncPending = true;
        return;
    }
    _snapshotInFlight = true;
    QDBusMessage call = daemonCall(_objectPath, _interface, QStringLiteral("Snapshot"));
    auto *watcher = new QDBusPendingCallWatcher(bus.asyncCall(call, 10000), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [this](QDBusPendingCallWatcher *w) {
        _snapshotInFlight = false;
        w->deleteLater();
        if (!_started)
            return;
        const QDBusPendingReply<quint64, QString, QMap<QString, QString>> reply = *w;
        if (reply.isError()) {
            if (errorFromDBus(reply.error()) == ErrorCode::Unavailable) {
                setAvailable(false);
                if (loadPublicationFiles())
                    return;
            }
            setReady(false);
            return;
        }
        const quint64 revision = reply.argumentAt<0>();
        const QString epoch = reply.argumentAt<1>();
        const QMap<QString, QString> bodies = reply.argumentAt<2>();
        QVariantMap map;
        for (auto it = bodies.constBegin(); it != bodies.constEnd(); ++it)
            map.insert(it.key(), it.value());
        applyBodyMap(revision, epoch, map, QStringLiteral("bus"));
        setReady(true);
        drainBuffered();
        if (_resyncPending) {
            _resyncPending = false;
            requestSnapshot();
        }
    });
}

void DaemonClient::applyBodyMap(quint64 revision, const QString &epoch,
                                const QVariantMap &bodies, const QString &fromSource)
{
    _revision = revision;
    Q_EMIT revisionChanged();
    if (_epoch != epoch) {
        _epoch = epoch;
        Q_EMIT epochChanged();
    }
    auto take = [&](const QString &key, QString &slot, auto notify) {
        const QString value = bodies.value(key).toString();
        if (slot != value) {
            slot = value;
            (this->*notify)();
        }
    };
    take(QStringLiteral("settings"), _settings, &DaemonClient::settingsChanged);
    take(QStringLiteral("hypr"), _hypr, &DaemonClient::hyprChanged);
    take(QStringLiteral("misc"), _misc, &DaemonClient::miscChanged);
    take(QStringLiteral("theme"), _theme, &DaemonClient::themeChanged);
    take(QStringLiteral("wallpaper"), _wallpaper, &DaemonClient::wallpaperChanged);
    take(QStringLiteral("faults"), _faults, &DaemonClient::faultsChanged);
    setSource(fromSource);
}

void DaemonClient::applyChangedProperties(const QVariantMap &changed)
{
    auto takeProp = [&](const QString &key, QString &slot, auto notify) {
        if (!changed.contains(key))
            return;
        const QString value = changed.value(key).toString();
        if (slot != value) {
            slot = value;
            (this->*notify)();
        }
    };
    if (changed.contains(QStringLiteral("Revision"))) {
        const quint64 revision = changed.value(QStringLiteral("Revision")).toULongLong();
        if (revision != _revision) {
            _revision = revision;
            Q_EMIT revisionChanged();
        }
    }
    if (changed.contains(QStringLiteral("Epoch"))) {
        const QString epoch = changed.value(QStringLiteral("Epoch")).toString();
        if (_epoch != epoch) {
            _epoch = epoch;
            Q_EMIT epochChanged();
        }
    }
    takeProp(QStringLiteral("Settings"), _settings, &DaemonClient::settingsChanged);
    takeProp(QStringLiteral("Hypr"), _hypr, &DaemonClient::hyprChanged);
    takeProp(QStringLiteral("Theme"), _theme, &DaemonClient::themeChanged);
    takeProp(QStringLiteral("Wallpaper"), _wallpaper, &DaemonClient::wallpaperChanged);
    takeProp(QStringLiteral("Faults"), _faults, &DaemonClient::faultsChanged);
}

void DaemonClient::onPropertiesChanged(const QString &interfaceName,
                                       const QVariantMap &changedProperties,
                                       const QStringList &invalidatedProperties)
{
    if (!_started || interfaceName != _interface)
        return;
    Q_UNUSED(invalidatedProperties);
    const quint64 revision = changedProperties.value(QStringLiteral("Revision")).toULongLong();
    if (_snapshotInFlight) {
        _bufferedProps.append({revision, changedProperties});
        return;
    }
    // An epoch move under a live client means the daemon restarted
    // its publication lineage: resync rather than blend values.
    const QString epoch = changedProperties.value(QStringLiteral("Epoch")).toString();
    if (!epoch.isEmpty() && _ready && !_epoch.isEmpty() && epoch != _epoch) {
        requestSnapshot();
        return;
    }
    applyChangedProperties(changedProperties);
    setReady(true);
    setSource(QStringLiteral("bus"));
    setAvailable(true);
}

void DaemonClient::onCommitted(quint64 revision, const QStringList &domains)
{
    if (!_started)
        return;
    if (_snapshotInFlight) {
        _bufferedCommits.append(revision);
        return;
    }
    Q_EMIT committed(revision, domains);
    if (!_ready || revision <= _revision)
        return;
    if (revision == _revision + 1) {
        fetchAllProperties();
    } else {
        // Gap: at least one commit was missed. Resync (rule 3).
        requestSnapshot();
    }
}

void DaemonClient::onNameOwnerChanged(const QString &name, const QString &oldOwner,
                                      const QString &newOwner)
{
    if (!_started || name != _busName)
        return;
    Q_UNUSED(oldOwner);
    if (newOwner.isEmpty()) {
        setAvailable(false);
        if (!loadPublicationFiles()) {
            setReady(false);
            setSource(QStringLiteral("none"));
        }
    } else {
        setAvailable(true);
        requestSnapshot();
    }
}

void DaemonClient::fetchAllProperties()
{
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected())
        return;
    QDBusMessage call = daemonCall(_objectPath, QStringLiteral("org.freedesktop.DBus.Properties"),
                                   QStringLiteral("GetAll"));
    call << _interface;
    call.setAutoStartService(false);
    auto *watcher = new QDBusPendingCallWatcher(bus.asyncCall(call, 5000), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this,
            [this](QDBusPendingCallWatcher *w) {
                w->deleteLater();
                if (!_started)
                    return;
                const QDBusPendingReply<QVariantMap> reply = *w;
                if (reply.isError())
                    return;
                applyChangedProperties(reply.value());
            });
}

void DaemonClient::drainBuffered()
{
    const auto props = _bufferedProps;
    const auto commits = _bufferedCommits;
    _bufferedProps.clear();
    _bufferedCommits.clear();
    bool gap = false;
    for (const auto &entry : props) {
        if (entry.first > _revision)
            applyChangedProperties(entry.second);
        // Buffered entries at or below the snapshot revision are
        // stale by rule 2 and dropped.
    }
    for (const quint64 revision : commits) {
        if (revision > _revision + 1)
            gap = true;
    }
    if (gap)
        requestSnapshot();
}

void DaemonClient::transact(quint64 expectedRevision, const QString &domain,
                            const QString &opsJson)
{
    QDBusConnection bus = QDBusConnection::sessionBus();
    auto failNow = [&](ErrorCode code, const QString &message) {
        Q_EMIT transactFinished(false, _revision, QString(), int(code), message);
    };
    if (!_started || !bus.isConnected()) {
        failNow(ErrorCode::Unavailable, QStringLiteral("daemon has no owner"));
        return;
    }
    QDBusMessage call = daemonCall(_objectPath, _interface, QStringLiteral("Transact"), true);
    call << expectedRevision << domain << opsJson;
    auto *watcher = new QDBusPendingCallWatcher(bus.asyncCall(call, 10000), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this,
            [this](QDBusPendingCallWatcher *w) {
                w->deleteLater();
                const QDBusPendingReply<quint64, QString> reply = *w;
                if (reply.isError()) {
                    const ErrorCode code = errorFromDBus(reply.error());
                    Q_EMIT transactFinished(false, _revision, QString(), int(code),
                                            reply.error().message());
                    return;
                }
                const quint64 revision = reply.argumentAt<0>();
                const QString resultJson = reply.argumentAt<1>();
                Q_EMIT transactFinished(true, revision, resultJson, int(ErrorCode::None),
                                        QString());
            });
}

bool DaemonClient::loadPublicationFiles()
{
    const QString dir = publicationDir();
    if (dir.isEmpty())
        return false;
    const QByteArray manifestBytes = readFileBytes(dir + QStringLiteral("/manifest.json"));
    if (manifestBytes.isEmpty())
        return false;
    const QJsonObject manifest = parseObject(manifestBytes);
    if (manifest.isEmpty())
        return false;
    const quint64 manifestRevision =
        static_cast<quint64>(manifest.value(QStringLiteral("revision")).toVariant().toULongLong());
    const QString manifestEpoch = manifest.value(QStringLiteral("epoch")).toString();
    const QJsonObject files = manifest.value(QStringLiteral("files")).toObject();
    if (files.isEmpty())
        return false;

    // Verify the whole set before touching current values: a torn
    // set keeps the last good state.
    QMap<QString, QByteArray> bodies;
    QStringList faultsOrder;
    for (auto it = files.constBegin(); it != files.constEnd(); ++it) {
        const QByteArray bytes = readFileBytes(dir + QLatin1Char('/') + it.key());
        if (bytes.isEmpty() || sha256Hex(bytes) != it.value().toString())
            return false;
        const QJsonObject doc = parseObject(bytes);
        if (static_cast<quint64>(doc.value(QStringLiteral("revision")).toVariant().toULongLong())
                != manifestRevision
            || doc.value(QStringLiteral("epoch")).toString() != manifestEpoch)
            return false;
        bodies.insert(it.key(), bytes);
    }

    auto bodyOf = [&](const QString &name) {
        return QString::fromUtf8(bodies.value(name));
    };
    QJsonObject faults;
    auto faultOf = [&](const QString &file, const QString &key) {
        const QJsonObject doc = parseObject(bodies.value(file));
        faults.insert(key, doc.value(QStringLiteral("fault")).toString());
    };
    faultOf(QStringLiteral("settings.pub.json"), QStringLiteral("settings"));
    faultOf(QStringLiteral("hypr.pub.json"), QStringLiteral("hypr"));
    faultOf(QStringLiteral("misc.pub.json"), QStringLiteral("misc"));
    faultOf(QStringLiteral("theme.pub.json"), QStringLiteral("theme"));
    faultOf(QStringLiteral("wallpaper.pub.json"), QStringLiteral("wallpaper"));

    QVariantMap map;
    map.insert(QStringLiteral("settings"), bodyOf(QStringLiteral("settings.pub.json")));
    map.insert(QStringLiteral("hypr"), bodyOf(QStringLiteral("hypr.pub.json")));
    map.insert(QStringLiteral("misc"), bodyOf(QStringLiteral("misc.pub.json")));
    map.insert(QStringLiteral("theme"), bodyOf(QStringLiteral("theme.pub.json")));
    map.insert(QStringLiteral("wallpaper"), bodyOf(QStringLiteral("wallpaper.pub.json")));
    map.insert(QStringLiteral("faults"),
               QString::fromUtf8(QJsonDocument(faults).toJson(QJsonDocument::Compact)));
    applyBodyMap(manifestRevision, manifestEpoch, map, QStringLiteral("files"));
    setReady(true);
    return true;
}

} // namespace vb::daemonclient
