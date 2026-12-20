#pragma once

// Native MPRIS publisher (org.mpris.MediaPlayer2.VibraniumYtMusic).
// Consumes coordinator snapshots, deduplicates property changes, and
// routes D-Bus commands back through the same coordinator actions the
// frontend IPC uses. It owns no playback state of its own.

#include <QDBusAbstractAdaptor>
#include <QDBusConnection>
#include <QDBusObjectPath>
#include <QObject>
#include <QString>
#include <QVariantMap>

#include <functional>

namespace vb::ytmusic {

class MprisPlayerAdaptor;

class MprisPublisher : public QObject {
    Q_OBJECT
public:
    explicit MprisPublisher(QObject *parent = nullptr);
    ~MprisPublisher() override;

    using CommandSink = std::function<void(const QString &action, double value)>;
    void setCommandSink(CommandSink sink) { _sink = std::move(sink); }
    using RaiseSink = std::function<void()>;
    void setRaiseSink(RaiseSink sink) { _raise = std::move(sink); }
    using CanRaiseSource = std::function<bool()>;
    void setCanRaiseSource(CanRaiseSource source) { _canRaiseSource = std::move(source); }
    void refreshCanRaise();
    using PositionSource = std::function<double()>;
    void setPositionSource(PositionSource source) { _positionSource = std::move(source); }
    using TrackSource = std::function<QString()>;
    void setTrackSource(TrackSource source) { _trackSource = std::move(source); }
    static QString trackObjectPath(quint64 entry, const QString &id);

    void publish(const QVariantMap &snapshot, bool next, bool previous);
    void seeked(double positionSec);
    bool registered() const { return _registered; }

private:
    friend class MprisPlayerAdaptor;
    friend class MprisRootAdaptor;
    qint64 currentPosition() const;
    void emitCommand(const QString &action, double value = 0);
    void emitRaise();

    QDBusConnection _bus;
    QObject *_rootObject = nullptr;
    MprisPlayerAdaptor *_player = nullptr;
    bool _objectRegistered = false;
    bool _registered = false;
    QString _busName;
    QString _trackId;
    QString _trackIdentity;
    qint64 _length = 0;
    QVariantMap _values;
    CommandSink _sink;
    RaiseSink _raise;
    PositionSource _positionSource;
    CanRaiseSource _canRaiseSource;
    bool _canRaiseCache = true;
    TrackSource _trackSource;
};

class MprisPlayerAdaptor : public QDBusAbstractAdaptor {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.mpris.MediaPlayer2.Player")
public:
    MprisPlayerAdaptor(QObject *parent, MprisPublisher *publisher);
public slots:
    void Next();
    void Previous();
    void Pause();
    void PlayPause();
    void Stop();
    void Play();
    void Seek(qlonglong offset);
    void SetPosition(const QDBusObjectPath &trackId, qlonglong position);
    void OpenUri(const QString &uri);
public:
    Q_PROPERTY(QString PlaybackStatus READ playbackStatus)
    QString playbackStatus() const;
    Q_PROPERTY(QVariantMap Metadata READ metadata)
    QVariantMap metadata() const;
    Q_PROPERTY(double Volume READ volume WRITE setVolume)
    double volume() const;
    void setVolume(double value);
    Q_PROPERTY(qlonglong Position READ position)
    qlonglong position() const;
    Q_PROPERTY(double Rate READ rate WRITE setRate)
    double rate() const;
    void setRate(double value);
    Q_PROPERTY(double MinimumRate READ minimumRate)
    double minimumRate() const;
    Q_PROPERTY(double MaximumRate READ maximumRate)
    double maximumRate() const;
    Q_PROPERTY(bool CanGoNext READ canGoNext)
    bool canGoNext() const;
    Q_PROPERTY(bool CanGoPrevious READ canGoPrevious)
    bool canGoPrevious() const;
    Q_PROPERTY(bool CanPlay READ canPlay)
    bool canPlay() const;
    Q_PROPERTY(bool CanPause READ canPause)
    bool canPause() const;
    Q_PROPERTY(bool CanSeek READ canSeek)
    bool canSeek() const;
    Q_PROPERTY(bool CanControl READ canControl)
    bool canControl() const;
    Q_PROPERTY(QString LoopStatus READ loopStatus WRITE setLoopStatus)
    QString loopStatus() const;
    void setLoopStatus(const QString &value);
    Q_PROPERTY(bool Shuffle READ shuffle WRITE setShuffle)
    bool shuffle() const;
    void setShuffle(bool value);
signals:
    void Seeked(qlonglong position);
private:
    MprisPublisher *_publisher;
};

class MprisRootAdaptor : public QDBusAbstractAdaptor {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.mpris.MediaPlayer2")
public:
    MprisRootAdaptor(QObject *parent, MprisPublisher *publisher);
public slots:
    void Raise();
    void Quit();
public:
    Q_PROPERTY(bool CanRaise READ canRaise)
    bool canRaise() const;
    Q_PROPERTY(bool CanQuit READ canQuit)
    bool canQuit() const;
    Q_PROPERTY(bool CanSetFullscreen READ canSetFullscreen)
    bool canSetFullscreen() const;
    Q_PROPERTY(bool HasTrackList READ hasTrackList)
    bool hasTrackList() const;
    Q_PROPERTY(QStringList SupportedUriSchemes READ supportedUriSchemes)
    QStringList supportedUriSchemes() const;
    Q_PROPERTY(QStringList SupportedMimeTypes READ supportedMimeTypes)
    QStringList supportedMimeTypes() const;
    Q_PROPERTY(QString DesktopEntry READ desktopEntry)
    QString desktopEntry() const;
    Q_PROPERTY(QString Identity READ identity)
    QString identity() const;
private:
    MprisPublisher *_publisher;
};

} // namespace vb::ytmusic
