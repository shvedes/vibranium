#pragma once

// The one object the C++ entry hands to QML as context
// (vbFileManager): the shell.jsonc state import, the session.json
// checkpoint writer, Caps Lock
// tracking from native key modifiers, and the FileManager1 name
// hosting. The facade root (FileManagerApp.qml) hangs off `app`
// once it is created; window QML reads the facade through it
// exactly as it read the shell singleton.

#include <QObject>
#include <QString>

class QEvent;
class QTimer;

namespace vb::filemanagerapp {

class FileManager1Service;

class FileManagerBridge : public QObject {
    Q_OBJECT
    // The facade root object (set after engine load). Null before.
    Q_PROPERTY(QObject *app READ app WRITE setApp NOTIFY appChanged)
    // Caps Lock as observed from native key modifiers (XKB Lock
    // bit). False until the first key event after focus-in: the
    // plain-Qt host has no Lock query, so the indicator follows
    // the real keyboard state from the first keystroke on.
    Q_PROPERTY(bool capsLock READ capsLock NOTIFY capsLockChanged)
    // Diagnostic modes (argv): "" normal, "open" opens probeOpenPath
    // and quits, "drive" executes a JSON action file.
    Q_PROPERTY(QString probeMode READ probeMode CONSTANT)
    Q_PROPERTY(QString probeOpenPath READ probeOpenPath CONSTANT)
    Q_PROPERTY(QString driveFile READ driveFile CONSTANT)
    // --toggle as the first process: load hidden instead of mapping.
    Q_PROPERTY(bool startHidden READ startHidden CONSTANT)
    // --new as the first process: start with a fresh window.
    Q_PROPERTY(bool startNew READ startNew CONSTANT)
    // --new-window as the first process: like --new.
    Q_PROPERTY(bool startNewWindow READ startNewWindow CONSTANT)

public:
    explicit FileManagerBridge(QObject *parent = nullptr);
    ~FileManagerBridge() override;

    QObject *app() const { return _app; }
    void setApp(QObject *app);

    bool capsLock() const { return _capsLock; }
    // The window's caps-toggle request. There is no portable way
    // to flip the compositor's XKB Lock state from a client, so
    // this is a no-op: the indicator keeps following the physical
    // keyboard (the accepted degradation from the salvage notes).
    Q_INVOKABLE void toggleCapsLock();

    QString probeMode() const { return _probeMode; }
    QString probeOpenPath() const { return _probeOpenPath; }
    QString driveFile() const { return _driveFile; }
    bool startHidden() const { return _startHidden; }
    bool startNew() const { return _startNew; }
    bool startNewWindow() const { return _startNewWindow; }

    QString _probeMode;
    QString _probeOpenPath;
    QString _driveFile;
    bool _startHidden = false;
    bool _startNew = false;
    bool _startNewWindow = false;

    bool quitRequested() const { return _quitRequested; }

    // Quit that also lands when QML finishes loading (probes can
    // complete during engine.load's event spins, before exec
    // is entered and a plain Qt.quit would be lost).
    Q_INVOKABLE void quitNow();

    // Install the application event filter that tracks Caps Lock.
    // Called from the host body once QGuiApplication exists.
    void installCapsFilter();

    // Claim org.freedesktop.FileManager1 for this process and wire
    // its calls into the facade. False (logged) when another owner
    // already holds the name; the app runs without it then.
    bool startFileManager1();

    void setRootObject(QObject *root) { _root = root; }
    QObject *rootObject() const { return _root; }

    void setPaths(const QString &stateDir, const QString &stateFile,
                  const QString &markerFile, const QString &sessionFile,
                  const QString &shellJsoncFile);

    // One-time import of the shell.jsonc fileManager sections
    // (fileManager + fileManagerSession) into the app state file.
    // Marker-guarded.
    bool importShellState() const;

    // Session checkpoint: a small record plus the facade's own
    // stored window sessions (which the ShellState section already
    // persists per window). In-flight operations are not resumed
    // and are named as losses on the next start.
    void restoreSessionIfNeeded();
    void writeCleanSession();
    void flushSession();

    // QML entry: the facade's sessionKey changed (debounced here).
    Q_INVOKABLE void noteSessionDirty();

Q_SIGNALS:
    void appChanged();
    void capsLockChanged();

protected:
    bool eventFilter(QObject *watched, QEvent *event) override;

private:
    void setCapsLock(bool on);
    void writeSessionDocument(const QVariantMap &doc) const;

    QTimer *_sessionTimer = nullptr;
    QTimer *_periodicTimer = nullptr;
    QObject *_root = nullptr;
    QObject *_app = nullptr;
    FileManager1Service *_fm1 = nullptr;
    QString _stateDir;
    QString _stateFile;
    QString _markerFile;
    QString _sessionFile;
    QString _shellJsoncFile;
    bool _quitRequested = false;
    bool _capsLock = false;
    bool _capsFilterInstalled = false;
};

} // namespace vb::filemanagerapp
