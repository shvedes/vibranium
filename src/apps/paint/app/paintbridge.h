#pragma once

// The one object the C++ entry hands to QML as context
// (vbPaint): the shell.jsonc state import, the session.json
// checkpoint writer, and the argv/probe inputs. The
// window tree stays in QML; this bridge only forwards D-Bus
// requests into named QML functions on the root controller.

#include <QObject>
#include <QString>

class QTimer;

namespace vb::paintapp {

class PaintBridge : public QObject {
    Q_OBJECT
    // Diagnostic modes (argv): "" normal, "open" opens probeOpenPath
    // and quits, "drive" executes a JSON action file.
    Q_PROPERTY(QString probeMode READ probeMode CONSTANT)
    Q_PROPERTY(QString probeOpenPath READ probeOpenPath CONSTANT)
    Q_PROPERTY(QString driveFile READ driveFile CONSTANT)
    // --toggle as the first process: load hidden instead of mapping.
    Q_PROPERTY(bool startHidden READ startHidden CONSTANT)
    // --new as the first process: start with a fresh document.
    Q_PROPERTY(bool startNew READ startNew CONSTANT)

public:
    explicit PaintBridge(QObject *parent = nullptr);
    ~PaintBridge() override;

    QString probeMode() const { return _probeMode; }
    QString probeOpenPath() const { return _probeOpenPath; }
    QString driveFile() const { return _driveFile; }
    bool startHidden() const { return _startHidden; }
    bool startNew() const { return _startNew; }

    QString _probeMode;
    QString _probeOpenPath;
    QString _driveFile;
    bool _startHidden = false;
    bool _startNew = false;

    bool quitRequested() const { return _quitRequested; }

    // Quit that also lands when QML finishes loading (probes can
    // complete during engine.load's event spins, before exec
    // is entered and a plain Qt.quit would be lost).
    Q_INVOKABLE void quitNow();

    void setRootObject(QObject *root) { _root = root; }
    QObject *rootObject() const { return _root; }

    void setPaths(const QString &stateDir, const QString &stateFile,
                  const QString &markerFile, const QString &sessionFile,
                  const QString &shellJsoncFile);

    // One-time import of the shell.jsonc paint section into
    // the app state file. Marker-guarded.
    bool importShellState() const;

    // Session checkpoint. The record is tiny plus a session.png
    // temp (8 MiB budget); a truncated artwork is a named loss,
    // never a silently blank clean document.
    void restoreSessionIfNeeded();
    void writeCleanSession();
    void flushSession();

    // QML entry: the window's sessionKey changed (debounced here).
    Q_INVOKABLE void noteSessionDirty();


private:
    void writeSessionDocument(const QVariantMap &doc) const;

    QTimer *_sessionTimer = nullptr;
    QObject *_root = nullptr;
    QString _stateDir;
    QString _stateFile;
    QString _markerFile;
    QString _sessionFile;
    QString _shellJsoncFile;
    bool _quitRequested = false;
};

} // namespace vb::paintapp
