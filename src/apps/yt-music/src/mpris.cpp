#include "mpris.h"

#include "actions.h"

#include <QCoreApplication>
#include <QCryptographicHash>
#include <QDBusConnectionInterface>
#include <QElapsedTimer>
#include <QVariantMap>
#include <QUrl>

#include <cmath>

namespace vb::ytmusic {
namespace {
constexpr const char *kObjectPath = "/org/mpris/MediaPlayer2";
constexpr const char *kNoTrack = "/org/mpris/MediaPlayer2/TrackList/NoTrack";

qint64 toMicroseconds(double seconds)
{
    const double limit = 1e12;
    return std::isfinite(seconds) ? qint64(qBound(0.0, seconds, limit) * 1e6) : 0;
}
}

MprisPublisher::MprisPublisher(QObject *parent)
    : QObject(parent)
    , _bus(QDBusConnection::sessionBus())
{
    _rootObject = new QObject(this);
    new MprisRootAdaptor(_rootObject, this);
    _player = new MprisPlayerAdaptor(_rootObject, this);
}

MprisPublisher::~MprisPublisher()
{
    if (_registered)
        _bus.unregisterService(_busName);
    if (_objectRegistered)
        _bus.unregisterObject(QString::fromLatin1(kObjectPath));
}

qint64 MprisPublisher::currentPosition() const
{
    const qint64 pos = _positionSource ? toMicroseconds(_positionSource()) : 0;
    return _length > 0 ? qMin(pos, _length) : pos;
}

void MprisPublisher::refreshCanRaise()
{
    const bool now = _canRaiseSource ? _canRaiseSource() : true;
    if (now == _canRaiseCache)
        return;
    _canRaiseCache = now;
    if (!_registered || !_bus.isConnected())
        return;
    QVariantMap changed;
    changed.insert(QStringLiteral("CanRaise"), now);
    QDBusMessage msg = QDBusMessage::createSignal(
        QStringLiteral("/org/mpris/MediaPlayer2"),
        QStringLiteral("org.freedesktop.DBus.Properties"),
        QStringLiteral("PropertiesChanged"));
    msg << QStringLiteral("org.mpris.MediaPlayer2") << changed << QStringList{};
    _bus.send(msg);
}

void MprisPublisher::seeked(double positionSec)
{
    if (_registered)
        emit _player->Seeked(toMicroseconds(positionSec));
}

void MprisPublisher::emitCommand(const QString &action, double value)
{
    if (_sink)
        _sink(action, value);
}

void MprisPublisher::emitRaise()
{
    if (_raise)
        _raise();
}

QString MprisPublisher::trackObjectPath(quint64 entry, const QString &id)
{
    const QString identity = entry ? QStringLiteral("entry:%1").arg(entry) : id;
    return identity.isEmpty() ? QString::fromLatin1(kNoTrack)
        : QStringLiteral("/org/mpris/MediaPlayer2/track/")
          + QString::fromLatin1(QCryptographicHash::hash(identity.toUtf8(),
                                      QCryptographicHash::Sha256).toHex());
}

void MprisPublisher::publish(const QVariantMap &snapshot, bool next, bool previous)
{
    if (!snapshot.contains(QStringLiteral("state")))
        return;
    if (!_registered && _bus.isConnected()) {
        if (!_objectRegistered)
            _objectRegistered = _bus.registerObject(QString::fromLatin1(kObjectPath), _rootObject,
                                                     QDBusConnection::ExportAdaptors);
        if (_objectRegistered) {
            _busName = QStringLiteral("org.mpris.MediaPlayer2.VibraniumYtMusic");
            _registered = _bus.registerService(_busName);
        }
    }
    if (!_registered)
        return;

    const QString state = snapshot.value(QStringLiteral("state")).toString();
    const QVariantMap track = snapshot.value(QStringLiteral("track")).toMap();
    const QString trackId = track.value(QStringLiteral("id")).toString();
    const quint64 entry = snapshot.value(QStringLiteral("entryId")).toULongLong();
    const QString identity = entry ? QStringLiteral("entry:%1").arg(entry) : trackId;
    if (identity != _trackIdentity || _trackId.isEmpty()) {
        _trackIdentity = identity;
        _trackId = trackObjectPath(entry, trackId);
    }

    _length = toMicroseconds(snapshot.value(QStringLiteral("durationSec")).toDouble());
    const bool seekable = snapshot.value(QStringLiteral("seekable")).toBool();
    const bool wantPlay = snapshot.value(QStringLiteral("wantPlay")).toBool();
    QVariantMap meta;
    if (!identity.isEmpty()) {
        meta.insert(QStringLiteral("mpris:trackid"), QVariant::fromValue(QDBusObjectPath(_trackId)));
        if (_length > 0)
            meta.insert(QStringLiteral("mpris:length"), _length);
        meta.insert(QStringLiteral("xesam:title"), track.value(QStringLiteral("title")).toString());
        QStringList artists;
        const auto credits = track.value(QStringLiteral("artists")).toList();
        for (const auto &credit : credits) {
            const QString name = credit.toMap().value(QStringLiteral("name")).toString();
            if (!name.isEmpty())
                artists.append(name);
        }
        if (artists.isEmpty()) {
            const QString artist = track.value(QStringLiteral("artist")).toString();
            if (!artist.isEmpty())
                artists.append(artist);
        }
        if (!artists.isEmpty())
            meta.insert(QStringLiteral("xesam:artist"), artists);
        const QString album = track.value(QStringLiteral("album")).toString();
        if (!album.isEmpty())
            meta.insert(QStringLiteral("xesam:album"), album);
        const QString art = track.value(QStringLiteral("artworkPath")).toString();
        if (!art.isEmpty())
            meta.insert(QStringLiteral("mpris:artUrl"), QUrl::fromLocalFile(art).toString(QUrl::FullyEncoded));
        if (snapshot.value(QStringLiteral("providerMode")).toString() == QLatin1String("innertube")
            && track.value(QStringLiteral("kind")).toString() == QLatin1String("track")) {
            const QString url = actions::shareUrl(QStringLiteral("track"), trackId);
            if (!url.isEmpty())
                meta.insert(QStringLiteral("xesam:url"), url);
        }
    }

    QVariantMap changed;
    auto offer = [&changed, this](const QString &key, const QVariant &value) {
        if (_values.value(key) != value) {
            changed.insert(key, value);
            _values.insert(key, value);
        }
    };
    const bool stopped = state == QLatin1String("idle") || state == QLatin1String("ended")
        || state == QLatin1String("error");
    offer(QStringLiteral("PlaybackStatus"),
          stopped ? QStringLiteral("Stopped")
                  : wantPlay ? QStringLiteral("Playing") : QStringLiteral("Paused"));
    offer(QStringLiteral("Metadata"), QVariant(meta));
    const QVariant volumeValue = snapshot.value(QStringLiteral("volume"));
    const double level = volumeValue.isValid() ? volumeValue.toDouble() : 1.0;
    const bool muted = snapshot.value(QStringLiteral("muted")).toBool();
    offer(QStringLiteral("Volume"), QVariant(muted ? 0.0 : level));
    offer(QStringLiteral("LoopStatus"),
          QVariant(snapshot.value(QStringLiteral("repeat")).toString() == QLatin1String("all")
                       ? QStringLiteral("Playlist")
                       : snapshot.value(QStringLiteral("repeat")).toString()
                               == QLatin1String("one")
                           ? QStringLiteral("Track")
                           : QStringLiteral("None")));
    offer(QStringLiteral("Shuffle"), QVariant(snapshot.value(QStringLiteral("shuffle")).toBool()));
    // A provider without a playback capability (no authorized source)
    // must not advertise transport that can only fail. Snapshots that
    // carry no capabilities keep the previous behaviour.
    const bool playback = snapshot.value(QStringLiteral("capabilities")).toMap()
                              .value(QStringLiteral("playback"), true).toBool();
    offer(QStringLiteral("CanGoNext"), playback && next);
    offer(QStringLiteral("CanGoPrevious"), playback && (previous || seekable));
    offer(QStringLiteral("CanPlay"), playback && (!identity.isEmpty() || next));
    offer(QStringLiteral("CanPause"), !identity.isEmpty());
    offer(QStringLiteral("CanSeek"), seekable && !stopped);
    if (!changed.isEmpty()) {
        QDBusMessage msg = QDBusMessage::createSignal(
            QString::fromLatin1(kObjectPath), QStringLiteral("org.freedesktop.DBus.Properties"),
            QStringLiteral("PropertiesChanged"));
        msg << QStringLiteral("org.mpris.MediaPlayer2.Player") << changed
            << QStringList{};
        _bus.send(msg);
    }
}

// ---------------------------------------------------------------

MprisPlayerAdaptor::MprisPlayerAdaptor(QObject *parent, MprisPublisher *publisher)
    : QDBusAbstractAdaptor(parent), _publisher(publisher)
{
}

void MprisPlayerAdaptor::Next() { _publisher->emitCommand(QStringLiteral("next")); }
void MprisPlayerAdaptor::Previous() { _publisher->emitCommand(QStringLiteral("previous")); }
void MprisPlayerAdaptor::Pause() { _publisher->emitCommand(QStringLiteral("pause")); }
void MprisPlayerAdaptor::PlayPause() { _publisher->emitCommand(QStringLiteral("togglePlay")); }
void MprisPlayerAdaptor::Stop() { _publisher->emitCommand(QStringLiteral("stop")); }
void MprisPlayerAdaptor::Play() { _publisher->emitCommand(QStringLiteral("play")); }
void MprisPlayerAdaptor::Seek(qlonglong offset)
{
    if (!canSeek())
        return;
    const double target = (double(_publisher->currentPosition()) + double(offset)) / 1e6;
    if (_publisher->_length > 0 && target > double(_publisher->_length) / 1e6)
        _publisher->emitCommand(QStringLiteral("next"));
    else
        _publisher->emitCommand(QStringLiteral("seek"), qMax(0.0, target));
}
void MprisPlayerAdaptor::SetPosition(const QDBusObjectPath &trackId, qlonglong position)
{
    if (!canSeek() || trackId.path() != _publisher->_trackId || position < 0
        || (_publisher->_trackSource && trackId.path() != _publisher->_trackSource())
        || (_publisher->_length > 0 && position > _publisher->_length))
        return;
    _publisher->emitCommand(QStringLiteral("seek"), double(position) / 1e6);
}
void MprisPlayerAdaptor::OpenUri(const QString &) {}
QString MprisPlayerAdaptor::playbackStatus() const
{
    return _publisher->_values.value(QStringLiteral("PlaybackStatus"),
                                     QVariant(QStringLiteral("Stopped")))
        .toString();
}
QVariantMap MprisPlayerAdaptor::metadata() const
{
    return _publisher->_values.value(QStringLiteral("Metadata")).toMap();
}
qlonglong MprisPlayerAdaptor::position() const
{
    return _publisher->currentPosition();
}
double MprisPlayerAdaptor::volume() const
{
    return _publisher->_values.value(QStringLiteral("Volume"), QVariant(1.0)).toDouble();
}
void MprisPlayerAdaptor::setVolume(double value)
{
    if (!std::isfinite(value))
        return;
    _publisher->emitCommand(QStringLiteral("setVolume"), qBound(0.0, value, 1.0));
}
double MprisPlayerAdaptor::rate() const { return 1.0; }
void MprisPlayerAdaptor::setRate(double) {}
double MprisPlayerAdaptor::minimumRate() const { return 1.0; }
double MprisPlayerAdaptor::maximumRate() const { return 1.0; }
bool MprisPlayerAdaptor::canGoNext() const
{
    return _publisher->_values.value(QStringLiteral("CanGoNext")).toBool();
}
bool MprisPlayerAdaptor::canGoPrevious() const
{
    return _publisher->_values.value(QStringLiteral("CanGoPrevious")).toBool();
}
bool MprisPlayerAdaptor::canPlay() const
{
    return _publisher->_values.value(QStringLiteral("CanPlay")).toBool();
}
bool MprisPlayerAdaptor::canPause() const
{
    return _publisher->_values.value(QStringLiteral("CanPause")).toBool();
}
bool MprisPlayerAdaptor::canSeek() const
{
    return _publisher->_values.value(QStringLiteral("CanSeek"), QVariant(false)).toBool();
}
bool MprisPlayerAdaptor::canControl() const { return true; }
QString MprisPlayerAdaptor::loopStatus() const
{
    return _publisher->_values.value(QStringLiteral("LoopStatus"),
                                     QVariant(QStringLiteral("None")))
        .toString();
}
void MprisPlayerAdaptor::setLoopStatus(const QString &value)
{
    // Route through the same coordinator action as IPC setRepeat
    // (encoded 0/1/2 = None/Playlist/Track for the numeric sink).
    const double code = value == QLatin1String("Playlist") ? 1.0
        : value == QLatin1String("Track") ? 2.0 : 0.0;
    _publisher->emitCommand(QStringLiteral("setRepeat"), code);
}
bool MprisPlayerAdaptor::shuffle() const
{
    return _publisher->_values.value(QStringLiteral("Shuffle"), QVariant(false)).toBool();
}
void MprisPlayerAdaptor::setShuffle(bool value)
{
    _publisher->emitCommand(QStringLiteral("setShuffle"), value ? 1.0 : 0.0);
}

// ---------------------------------------------------------------

MprisRootAdaptor::MprisRootAdaptor(QObject *parent, MprisPublisher *publisher)
    : QDBusAbstractAdaptor(parent), _publisher(publisher)
{
}
void MprisRootAdaptor::Raise() { _publisher->emitRaise(); }
void MprisRootAdaptor::Quit() { _publisher->emitCommand(QStringLiteral("quit")); }
bool MprisRootAdaptor::canRaise() const
{
    return _publisher->_canRaiseSource ? _publisher->_canRaiseSource() : true;
}
bool MprisRootAdaptor::canQuit() const { return true; }
bool MprisRootAdaptor::canSetFullscreen() const { return false; }
bool MprisRootAdaptor::hasTrackList() const { return false; }
QStringList MprisRootAdaptor::supportedUriSchemes() const { return {}; }
QStringList MprisRootAdaptor::supportedMimeTypes() const { return {}; }
QString MprisRootAdaptor::desktopEntry() const { return QStringLiteral("yt-music"); }
QString MprisRootAdaptor::identity() const { return QStringLiteral("YouTube Music"); }

} // namespace vb::ytmusic
