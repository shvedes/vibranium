#pragma once

#include "backendtypes.h"

#include <QDBusAbstractAdaptor>
#include <QDBusConnection>
#include <QDBusError>
#include <QDBusObjectPath>
#include <QHash>
#include <QObject>
#include <QString>
#include <QVariantMap>

#include <functional>

// Derived MPRIS publisher. The frontend's Qt Multimedia player is the
// sole authority on playback; this object consumes its snapshots,
// extrapolates Position between them, deduplicates property changes,
// and bridges D-Bus commands back as IPC events. It stores no
// authoritative playback state of its own.
class MprisPublisher : public QObject {
public:
    explicit MprisPublisher(QObject *parent = nullptr);
    ~MprisPublisher() override;

    void setCommandSink(std::function<void(const QString &action, double value)> sink)
    {
        _sink = std::move(sink);
    }

    // One frontend snapshot: {source, duration(us), position(us), title,
    // artist, artwork, status, volume, rate, minRate, maxRate, next,
    // previous, seekable}.
    void publish(const MprisSnapshot &snapshot);

    bool registered() const { return _registered; }

private:
    friend class MprisPlayerAdaptor;
    friend class MprisRootAdaptor;

    qint64 currentPosition() const;
    void emitCommand(const QString &action, double value = 0);

    QDBusConnection _bus;
    QObject *_rootObject = nullptr;
    bool _registered = false;
    QString _busName;
    QString _source;
    QString _trackId;
    qint64 _length = 0;
    qint64 _position = 0;
    double _sampleTime = 0; // QElapsedTimer msecs at sample
    class QElapsedTimer *_clock = nullptr;
    QVariantMap _values; // last published Player properties (minus Position)
    std::function<void(const QString &, double)> _sink;
};

class MprisPlayerAdaptor : public QDBusAbstractAdaptor {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.mpris.MediaPlayer2.Player")

public:
    MprisPlayerAdaptor(QObject *parent, MprisPublisher *publisher);
    ~MprisPlayerAdaptor() override = default;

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
    // Properties live outside the slots section: QtDBus exports them from
    // the adaptor's meta-object either way.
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
    ~MprisRootAdaptor() override = default;

public slots:
    void Raise();
    void Quit();

public:
    Q_PROPERTY(QString Identity READ identity)
    QString identity() const;
    Q_PROPERTY(QString DesktopEntry READ desktopEntry)
    QString desktopEntry() const;
    Q_PROPERTY(bool CanQuit READ canQuit)
    bool canQuit() const;
    Q_PROPERTY(bool CanRaise READ canRaise)
    bool canRaise() const;
    Q_PROPERTY(bool HasTrackList READ hasTrackList)
    bool hasTrackList() const;
    Q_PROPERTY(QStringList SupportedUriSchemes READ supportedUriSchemes)
    QStringList supportedUriSchemes() const;
    Q_PROPERTY(QStringList SupportedMimeTypes READ supportedMimeTypes)
    QStringList supportedMimeTypes() const;

private:
    MprisPublisher *_publisher;
};
