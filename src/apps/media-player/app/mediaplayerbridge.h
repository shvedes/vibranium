#pragma once

// The one object the C++ entry hands to QML as context
// (vbMediaPlayer): the shell.jsonc state import, the Annotation1
// session bookkeeping, the session.json checkpoint writer, and
// the argv/probe inputs.
// The window tree itself stays in QML; this bridge only forwards
// D-Bus requests into named QML functions on the root controller
// and answers Finished exactly once per accepted annotation.

#include <QDBusAbstractAdaptor>
#include <QObject>
#include <QString>

#include <functional>

class QTimer;

namespace vb::mediaplayerapp {

class MediaPlayerBridge;

class AnnotationAdaptor : public QDBusAbstractAdaptor {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.vibranium.Annotation1")

public:
    explicit AnnotationAdaptor(MediaPlayerBridge *bridge);

public Q_SLOTS:
    void Begin(const QString &requestId, const QString &sourcePath,
               const QString &savePath, bool &accepted, QString &reason);
Q_SIGNALS:
    void Finished(const QString &requestId, const QString &outcome,
                  const QString &path);

private:
    MediaPlayerBridge *_bridge = nullptr;
};

class MediaPlayerBridge : public QObject {
    Q_OBJECT
    // Pending annotation token (0 = none), read by QML probes.
    Q_PROPERTY(int annotationToken READ annotationToken NOTIFY annotationTokenChanged)
    // Diagnostic modes (argv): "" normal, "open" opens probeOpenPath
    // and quits, "drive" executes a JSON action file. Test builds only
    // exercise these; normal activation never sets them.
    Q_PROPERTY(QString probeMode READ probeMode CONSTANT)
    Q_PROPERTY(QString probeOpenPath READ probeOpenPath CONSTANT)
    Q_PROPERTY(QString driveFile READ driveFile CONSTANT)
    // --toggle as the first process: load hidden instead of mapping.
    Q_PROPERTY(bool startHidden READ startHidden CONSTANT)

public:
    explicit MediaPlayerBridge(QObject *parent = nullptr);
    ~MediaPlayerBridge() override;

    int annotationToken() const { return _pendingToken; }
    QString probeMode() const { return _probeMode; }
    QString probeOpenPath() const { return _probeOpenPath; }
    QString driveFile() const { return _driveFile; }
    bool startHidden() const { return _startHidden; }

    QString _probeMode;
    QString _probeOpenPath;
    QString _driveFile;
    bool _startHidden = false;

    void setRootObject(QObject *root) { _root = root; }
    QObject *rootObject() const { return _root; }

    void setPaths(const QString &stateDir, const QString &stateFile,
                  const QString &markerFile, const QString &sessionFile,
                  const QString &shellJsoncFile);

    // One-time import of the shell.jsonc media sections into the
    // app state file. Marker-guarded: a present marker means the
    // import already ran and the app owns state.json.
    bool importShellState() const;

    // Annotation1 core. Synchronous: validation and
    // reservation complete before the reply, presentation after.
    bool beginAnnotation(const QString &requestId, const QString &sourcePath,
                         const QString &savePath, QString *reason);

    bool quitRequested() const { return _quitRequested; }

    // QML entry points.
    // Quit that also lands when QML finishes loading (probes can
    // complete during engine.load's event spins, before exec
    // is entered and a plain Qt.quit would be lost).
    Q_INVOKABLE void quitNow();
    Q_INVOKABLE void markCleanClose();
    Q_INVOKABLE bool beginAnnotationLocal(const QString &sourcePath,
                                          const QString &savePath);
    Q_INVOKABLE void annotationDone(int token, const QString &savedPath);
    Q_INVOKABLE void annotationCancelled(int token);
    Q_INVOKABLE void noteSessionDirty();
    Q_INVOKABLE void reclaimMemory();

    // Session checkpoint. restoreSessionIfNeeded runs once after
    // the root loads; writeCleanSession on clean exit.
    void restoreSessionIfNeeded();
    void writeCleanSession();
    void flushSession();

Q_SIGNALS:
    void annotationTokenChanged();
    void annotationFinished(const QString &requestId, const QString &outcome,
                            const QString &path);
    void sessionRestored(const QStringList &losses);

private:
    bool invokeRootBool(const char *method, const QVariantList &args) const;
    QString invokeRootString(const char *method) const;
    QVariant invokeRootVariant(const char *method,
                               const QVariantList &args) const;
    void clearPending(bool removeSource);
    void writeSessionDocument(const QVariantMap &doc) const;

    QTimer *_sessionTimer = nullptr;
    QObject *_root = nullptr;
    QString _stateDir;
    QString _stateFile;
    QString _markerFile;
    QString _sessionFile;
    QString _shellJsoncFile;

    QString _pendingRequestId;
    QString _pendingSource;
    QString _pendingSavePath;
    int _pendingToken = 0;
    int _nextToken = 0;
    bool _quitRequested = false;
    bool _cleanCloseStarted = false;
};

} // namespace vb::mediaplayerapp
