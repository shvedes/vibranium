#pragma once

// Client for org.vibranium.Daemon1.
//
// Protocol, owned here so every app agrees:
// 1. Subscribe to PropertiesChanged + Committed + NameOwnerChanged
// BEFORE calling Snapshot.
// 2. Apply the snapshot; buffer events that arrive during the
// call and drop those at or below the snapshot revision.
// 3. On Committed(r) with r > last+1 (a gap), on an epoch change,
// or on an owner change: Snapshot again.
// 4. Reads never auto-start the daemon (NO_AUTO_START). With no
// owner the client reads the publication files directly
//: manifest-checked, same revision across
// every file, last-good kept on any mismatch. Writes are the one
// exception: Transact activates the daemon (D-Bus auto-start) so a
// write after an idle exit still lands through the daemon.

#include <QDBusMessage>
#include <QObject>
#include <QString>
#include <QStringList>
#include <QVariantMap>

namespace vb::daemonclient {

class DaemonClient : public QObject {
    Q_OBJECT

public:
    enum class ErrorCode {
        None = 0,
        Invalid = 1,
        Conflict = 2,
        Fault = 3,
        Unavailable = 4,
        Unknown = 5,
    };
    Q_ENUM(ErrorCode)

    explicit DaemonClient(QObject *parent = nullptr);
    ~DaemonClient() override;

    // Subscribe, then snapshot (or load publication files when the
    // name has no owner). Idempotent while started.
    void start();
    void stop();
    bool isStarted() const { return _started; }

    // Re-read: Snapshot when owned, publication files otherwise.
    void refresh();

    // Async Transact. Completion arrives as transactFinished.
    // With no owner the call auto-starts the daemon (D-Bus
    // activation) and writes through it; a read of `available`
    // gates nothing here.
    void transact(quint64 expectedRevision, const QString &domain, const QString &opsJson);

    quint64 revision() const { return _revision; }
    QString epoch() const { return _epoch; }
    QString settings() const { return _settings; }
    QString hypr() const { return _hypr; }
    QString misc() const { return _misc; }
    QString theme() const { return _theme; }
    QString wallpaper() const { return _wallpaper; }
    QString faults() const { return _faults; }
    bool available() const { return _available; }
    bool ready() const { return _ready; }
    // "bus", "files" or "none": where the current values came from.
    QString source() const { return _source; }

    // Publication directory for the files fallback. Defaults to
    // vb::paths::vibraniumRuntime() with /pub appended; overridable
    // for tests.
    void setPublicationDir(const QString &dir) { _pubDir = dir; }
    QString publicationDir() const;

    // Load and manifest-verify the publication files now. Returns
    // false (keeping last-good values) on any mismatch.
    bool loadPublicationFiles();

    static ErrorCode errorFromDBus(const QDBusError &error);
    static QString errorCodeName(ErrorCode code);

Q_SIGNALS:
    void revisionChanged();
    void epochChanged();
    void settingsChanged();
    void hyprChanged();
    void miscChanged();
    void themeChanged();
    void wallpaperChanged();
    void faultsChanged();
    void availableChanged();
    void readyChanged();
    void sourceChanged();
    void committed(quint64 revision, const QStringList &domains);
    void transactFinished(bool ok, quint64 revision, const QString &resultJson, int errorCode,
                          const QString &errorMessage);

private:
    void setAvailable(bool available);
    void setReady(bool ready);
    void setSource(const QString &source);
    void applyBodyMap(quint64 revision, const QString &epoch, const QVariantMap &bodies,
                      const QString &fromSource);
    void applyChangedProperties(const QVariantMap &changed);
    void requestSnapshot();
    void fetchAllProperties();

private Q_SLOTS:
    // QtDBus signal connects are slot-based (no functor overload);
    // these stay private slots reached only through the bus.
    void onPropertiesChanged(const QString &interfaceName, const QVariantMap &changedProperties,
                             const QStringList &invalidatedProperties);
    void onCommitted(quint64 revision, const QStringList &domains);
    void onNameOwnerChanged(const QString &name, const QString &oldOwner,
                            const QString &newOwner);
    void drainBuffered();

private:
    QString _busName = QStringLiteral("org.vibranium.Daemon");
    QString _objectPath = QStringLiteral("/org/vibranium/Daemon1");
    QString _interface = QStringLiteral("org.vibranium.Daemon1");
    QString _pubDir;

    bool _started = false;
    bool _available = false;
    bool _ready = false;
    QString _source = QStringLiteral("none");
    quint64 _revision = 0;
    QString _epoch;
    QString _settings;
    QString _hypr;
    QString _misc;
    QString _theme;
    QString _wallpaper;
    QString _faults;

    bool _snapshotInFlight = false;
    bool _resyncPending = false;
    // Events buffered while a snapshot is in flight: (revision,
    // changed properties) pairs, replayed only when newer than the
    // snapshot they raced with.
    QList<QPair<quint64, QVariantMap>> _bufferedProps;
    QList<quint64> _bufferedCommits;
};

} // namespace vb::daemonclient
