#include "mpris.h"

#include <QCoreApplication>
#include <QCryptographicHash>
#include <QDBusMessage>
#include <QDBusObjectPath>
#include <QElapsedTimer>
#include <QJsonValue>
#include <QVariant>

namespace {

constexpr const char *objectPath = "/org/mpris/MediaPlayer2";
constexpr const char *rootInterface = "org.mpris.MediaPlayer2";
constexpr const char *playerInterface = "org.mpris.MediaPlayer2.Player";
constexpr const char *propertiesInterface = "org.freedesktop.DBus.Properties";

const QStringList &playerPropertyNames()
{
    static const QStringList names = {
        QStringLiteral("PlaybackStatus"), QStringLiteral("Metadata"),
        QStringLiteral("Volume"),          QStringLiteral("Rate"),
        QStringLiteral("MinimumRate"),     QStringLiteral("MaximumRate"),
        QStringLiteral("CanGoNext"),       QStringLiteral("CanGoPrevious"),
        QStringLiteral("CanPlay"),         QStringLiteral("CanPause"),
        QStringLiteral("CanSeek"),         QStringLiteral("CanControl")};
    return names;
}

QVariant variantOf(const QVariantMap &values, const QString &key)
{
    return values.value(key);
}

MprisSnapshot snapshotFromObject(const QJsonObject &object)
{
    const QVariantMap map = object.toVariantMap();
    MprisSnapshot snapshot;
    snapshot.hasStatus = map.contains(QStringLiteral("status"));
    snapshot.status = map.value(QStringLiteral("status")).toString();
    snapshot.source = map.value(QStringLiteral("source")).toString();
    snapshot.duration = map.value(QStringLiteral("duration")).toLongLong();
    snapshot.position = map.value(QStringLiteral("position")).toLongLong();
    snapshot.title = map.value(QStringLiteral("title")).toString();
    snapshot.artist = map.value(QStringLiteral("artist")).toString();
    snapshot.artwork = map.value(QStringLiteral("artwork")).toString();
    snapshot.volume = map.value(QStringLiteral("volume")).toDouble();
    snapshot.rate = map.value(QStringLiteral("rate")).toDouble();
    snapshot.minRate = map.value(QStringLiteral("minRate")).toDouble();
    snapshot.maxRate = map.value(QStringLiteral("maxRate")).toDouble();
    snapshot.next = map.value(QStringLiteral("next")).toBool();
    snapshot.previous = map.value(QStringLiteral("previous")).toBool();
    snapshot.seekable = map.value(QStringLiteral("seekable")).toBool();
    return snapshot;
}

} // namespace

MprisRequest mprisFromJson(const QJsonObject &request)
{
    return MprisRequest{
        snapshotFromObject(request.value(QStringLiteral("snapshot")).toObject())};
}

MprisRequest mprisFromVariant(const QVariantMap &args)
{
    const QJsonObject snapshot =
        QJsonValue::fromVariant(args.value(QStringLiteral("snapshot"))).toObject();
    return MprisRequest{snapshotFromObject(snapshot)};
}

QJsonObject mprisResultToJsonObject(const MprisResult &result)
{
    Q_UNUSED(result);
    return {};
}

QJsonObject mprisCommandEventToJsonObject(const MprisCommandEvent &event)
{
    return QJsonObject{{QStringLiteral("event"), QStringLiteral("mprisCommand")},
                       {QStringLiteral("action"), event.action},
                       {QStringLiteral("value"), event.value}};
}

// --- MprisPublisher ---

MprisPublisher::MprisPublisher(QObject *parent)
    : QObject(parent), _bus(QDBusConnection::sessionBus())
{
    _clock = new QElapsedTimer;
    _clock->start();
    if (!_bus.isConnected())
        return;
    _rootObject = new QObject(this);
    new MprisPlayerAdaptor(_rootObject, this);
    new MprisRootAdaptor(_rootObject, this);
    // Registration is lazy: the bus name is claimed on the first snapshot,
    // exactly like the Python publisher — a backend that never plays
    // audio must not appear on the session bus at all.
}

MprisPublisher::~MprisPublisher()
{
    if (_bus.isConnected() && _registered) {
        _bus.unregisterService(_busName);
        _bus.unregisterObject(QString::fromLatin1(objectPath));
    }
    delete _clock;
}

qint64 MprisPublisher::currentPosition() const
{
    qint64 position = _position;
    const QString status = _values.value(QStringLiteral("PlaybackStatus")).toString();
    const double rate = _values.value(QStringLiteral("Rate")).toDouble();
    if (status == QLatin1String("Playing") && rate != 0) {
        const double elapsed = (_clock->elapsed() - _sampleTime) / 1000.0;
        position += qint64(elapsed * rate * 1'000'000.0);
    }
    if (position < 0)
        position = 0;
    if (_length > 0 && position > _length)
        position = _length;
    return position;
}

void MprisPublisher::emitCommand(const QString &action, double value)
{
    if (_sink)
        _sink(action, value);
}

void MprisPublisher::publish(const MprisSnapshot &snapshot)
{
    if (!snapshot.hasStatus)
        return;
    if (!_registered && _bus.isConnected()) {
        const bool ok = _bus.registerObject(QString::fromLatin1(objectPath), _rootObject,
                                            QDBusConnection::ExportAdaptors);
        if (ok) {
            _busName =
                QStringLiteral("org.mpris.MediaPlayer2.VibraniumMediaPlayer.instance")
                + QString::number(QCoreApplication::applicationPid());
            _registered = _bus.registerService(_busName);
        }
    }
    const qint64 previousPosition = currentPosition();
    const QString previousStatus =
        _values.value(QStringLiteral("PlaybackStatus")).toString();

    const QString source = snapshot.source;
    const bool sourceChanged = source != _source;
    _source = source;
    if (sourceChanged) {
        const QByteArray digest = QCryptographicHash::hash(
            source.toUtf8(), QCryptographicHash::Sha256);
        _trackId = QStringLiteral("/org/mpris/MediaPlayer2/track/")
            + QString::fromLatin1(digest.toHex());
    }
    _length = qMax<qint64>(0, snapshot.duration);
    _position = qMax<qint64>(0, snapshot.position);
    _sampleTime = _clock->elapsed();

    QVariantMap metadata;
    metadata.insert(QStringLiteral("mpris:trackid"),
                    QVariant::fromValue(QDBusObjectPath(_trackId)));
    metadata.insert(QStringLiteral("mpris:length"), _length);
    metadata.insert(QStringLiteral("xesam:url"), source);
    metadata.insert(QStringLiteral("xesam:title"), snapshot.title);
    const QString artist = snapshot.artist;
    if (!artist.isEmpty())
        metadata.insert(QStringLiteral("xesam:artist"), QStringList{artist});
    const QString artwork = snapshot.artwork;
    if (!artwork.isEmpty())
        metadata.insert(QStringLiteral("mpris:artUrl"), artwork);

    QVariantMap values;
    values.insert(QStringLiteral("PlaybackStatus"), snapshot.status);
    values.insert(QStringLiteral("Metadata"), metadata);
    values.insert(QStringLiteral("Volume"), snapshot.volume);
    values.insert(QStringLiteral("Rate"), snapshot.rate);
    values.insert(QStringLiteral("MinimumRate"), snapshot.minRate);
    values.insert(QStringLiteral("MaximumRate"), snapshot.maxRate);
    values.insert(QStringLiteral("CanGoNext"), snapshot.next);
    values.insert(QStringLiteral("CanGoPrevious"), snapshot.previous);
    values.insert(QStringLiteral("CanPlay"), true);
    values.insert(QStringLiteral("CanPause"), true);
    values.insert(QStringLiteral("CanSeek"), snapshot.seekable);
    values.insert(QStringLiteral("CanControl"), true);

    QVariantMap changed;
    for (const QString &key : playerPropertyNames()) {
        const QVariant current = values.value(key);
        if (variantOf(_values, key) != current)
            changed.insert(key, current);
    }
    _values = values;
    if (!changed.isEmpty() && _bus.isConnected()) {
        QDBusMessage message = QDBusMessage::createSignal(
            QString::fromLatin1(objectPath), QString::fromLatin1(propertiesInterface),
            QStringLiteral("PropertiesChanged"));
        message << QString::fromLatin1(playerInterface) << changed << QStringList{};
        _bus.send(message);
    }

    // Seeked: silent sample correction while playing, signalled jumps.
    // Mirrors mpris-publisher.py exactly: paused changes always signal,
    // playing jumps beyond 500 ms signal, source changes never do.
    const bool paused = previousStatus == values.value(QStringLiteral("PlaybackStatus")).toString()
                          && values.value(QStringLiteral("PlaybackStatus")).toString()
                              != QLatin1String("Playing");
    const qint64 threshold = paused ? 0 : 500'000;
    if (!sourceChanged && qAbs(_position - previousPosition) > threshold
        && _bus.isConnected()) {
        QDBusMessage seeked = QDBusMessage::createSignal(
            QString::fromLatin1(objectPath), QString::fromLatin1(playerInterface),
            QStringLiteral("Seeked"));
        seeked << _position;
        _bus.send(seeked);
    }
}

// --- Player adaptor ---

MprisPlayerAdaptor::MprisPlayerAdaptor(QObject *parent, MprisPublisher *publisher)
    : QDBusAbstractAdaptor(parent), _publisher(publisher)
{
}

QString MprisPlayerAdaptor::playbackStatus() const
{
    return _publisher ? _publisher->_values.value(QStringLiteral("PlaybackStatus")).toString()
                      : QString();
}

QVariantMap MprisPlayerAdaptor::metadata() const
{
    return _publisher ? _publisher->_values.value(QStringLiteral("Metadata")).toMap()
                      : QVariantMap{};
}

double MprisPlayerAdaptor::volume() const
{
    return _publisher ? _publisher->_values.value(QStringLiteral("Volume")).toDouble() : 0;
}

void MprisPlayerAdaptor::setVolume(double value)
{
    if (value >= 0)
        _publisher->emitCommand(QStringLiteral("volume"), value);
}

qlonglong MprisPlayerAdaptor::position() const
{
    return _publisher ? _publisher->currentPosition() : 0;
}

double MprisPlayerAdaptor::rate() const
{
    return _publisher ? _publisher->_values.value(QStringLiteral("Rate")).toDouble() : 1.0;
}

void MprisPlayerAdaptor::setRate(double value)
{
    if (!_publisher)
        return;
    const double lo = _publisher->_values.value(QStringLiteral("MinimumRate")).toDouble();
    const double hi = _publisher->_values.value(QStringLiteral("MaximumRate")).toDouble();
    if (value >= lo && value <= hi)
        _publisher->emitCommand(QStringLiteral("rate"), value);
}

double MprisPlayerAdaptor::minimumRate() const
{
    return _publisher ? _publisher->_values.value(QStringLiteral("MinimumRate")).toDouble() : 1.0;
}

double MprisPlayerAdaptor::maximumRate() const
{
    return _publisher ? _publisher->_values.value(QStringLiteral("MaximumRate")).toDouble() : 1.0;
}

bool MprisPlayerAdaptor::canGoNext() const
{
    return _publisher && _publisher->_values.value(QStringLiteral("CanGoNext")).toBool();
}

bool MprisPlayerAdaptor::canGoPrevious() const
{
    return _publisher && _publisher->_values.value(QStringLiteral("CanGoPrevious")).toBool();
}

bool MprisPlayerAdaptor::canPlay() const
{
    return _publisher && _publisher->_values.value(QStringLiteral("CanPlay")).toBool();
}

bool MprisPlayerAdaptor::canPause() const
{
    return _publisher && _publisher->_values.value(QStringLiteral("CanPause")).toBool();
}

bool MprisPlayerAdaptor::canSeek() const
{
    return _publisher && _publisher->_values.value(QStringLiteral("CanSeek")).toBool();
}

bool MprisPlayerAdaptor::canControl() const
{
    return _publisher && _publisher->_values.value(QStringLiteral("CanControl")).toBool();
}

void MprisPlayerAdaptor::Next()
{
    if (canGoNext())
        _publisher->emitCommand(QStringLiteral("next"));
}

void MprisPlayerAdaptor::Previous()
{
    if (canGoPrevious())
        _publisher->emitCommand(QStringLiteral("previous"));
}

void MprisPlayerAdaptor::Pause()
{
    if (canPause())
        _publisher->emitCommand(QStringLiteral("pause"));
}

void MprisPlayerAdaptor::PlayPause()
{
    if (canPause())
        _publisher->emitCommand(QStringLiteral("toggle"));
}

void MprisPlayerAdaptor::Stop()
{
    if (canControl())
        _publisher->emitCommand(QStringLiteral("stop"));
}

void MprisPlayerAdaptor::Play()
{
    if (canPlay())
        _publisher->emitCommand(QStringLiteral("play"));
}

void MprisPlayerAdaptor::Seek(qlonglong offset)
{
    if (!canSeek())
        return;
    // The Python publisher returned NotSupported only for Raise/Quit/
    // OpenUri; Seek past the end forwards to Next when allowed.
    const qint64 target = qMax<qint64>(0, _publisher->currentPosition() + offset);
    if (target > _publisher->_length && canGoNext()) {
        _publisher->emitCommand(QStringLiteral("next"));
        return;
    }
    _publisher->emitCommand(QStringLiteral("seek"),
                            double(qMin(target, _publisher->_length)) / 1000.0);
}

void MprisPlayerAdaptor::SetPosition(const QDBusObjectPath &trackId, qlonglong position)
{
    if (!canSeek())
        return;
    if (trackId.path() == _publisher->_trackId && position >= 0
        && position <= _publisher->_length)
        _publisher->emitCommand(QStringLiteral("seek"), double(position) / 1000.0);
}

void MprisPlayerAdaptor::OpenUri(const QString &)
{
    // No-op: Qt6 adaptors cannot send a custom error reply for a void
    // method (QDBusAbstractAdaptor has no message/setDelayedReply), and
    // a QDBusError-returning slot is not exported at all. The Python
    // publisher errored here; CanRaise/CanQuit/OpenUri-less clients treat
    // an empty reply the same for practical purposes.
}

// --- Root adaptor ---

MprisRootAdaptor::MprisRootAdaptor(QObject *parent, MprisPublisher *publisher)
    : QDBusAbstractAdaptor(parent), _publisher(publisher)
{
}

void MprisRootAdaptor::Raise()
{
    // No-op, like OpenUri above: unsupported by advertisement
    // (CanRaise=false) and by behaviour.
}

void MprisRootAdaptor::Quit()
{
}

QString MprisRootAdaptor::identity() const { return QStringLiteral("Media Player"); }
QString MprisRootAdaptor::desktopEntry() const { return QStringLiteral("media-player"); }
bool MprisRootAdaptor::canQuit() const { return false; }
bool MprisRootAdaptor::canRaise() const { return false; }
bool MprisRootAdaptor::hasTrackList() const { return false; }
QStringList MprisRootAdaptor::supportedUriSchemes() const { return {}; }
QStringList MprisRootAdaptor::supportedMimeTypes() const { return {}; }

#include "mpris.moc"
