#pragma once

// The one object the C++ entry hands to QML as context
// (vbAudio): the shell.jsonc state import, the session.json
// checkpoint writer, and the argv/probe inputs. The
// window tree stays in QML; this bridge only forwards D-Bus
// requests into named QML functions on the root controller.

#include <QObject>
#include <QString>

class QTimer;

namespace vb::audioapp {

class AudioBridge : public QObject {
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
    // --tab <name> as the first process: open at that tab.
    Q_PROPERTY(QString startTab READ startTab CONSTANT)

public:
    explicit AudioBridge(QObject *parent = nullptr);
    ~AudioBridge() override;

    QString probeMode() const { return _probeMode; }
    QString probeOpenPath() const { return _probeOpenPath; }
    QString driveFile() const { return _driveFile; }
    bool startHidden() const { return _startHidden; }
    bool startNew() const { return _startNew; }
    QString startTab() const { return _startTab; }

    QString _probeMode;
    QString _probeOpenPath;
    QString _driveFile;
    bool _startHidden = false;
    bool _startNew = false;
    QString _startTab;

    bool quitRequested() const { return _quitRequested; }

    // Quit that also lands when QML finishes loading (probes can
    // complete during engine.load's event spins, before exec
    // is entered and a plain Qt.quit would be lost).
    Q_INVOKABLE void quitNow();

    void setRootObject(QObject *root);
    QObject *rootObject() const { return _root; }

    void setPaths(const QString &stateDir, const QString &stateFile,
                  const QString &markerFile, const QString &sessionFile,
                  const QString &shellJsoncFile);

    // One-time import of the shell.jsonc audioSettings section into
    // the app state file. Marker-guarded.
    bool importShellState() const;

    // Session checkpoint: the selected tab only.
    void restoreSessionIfNeeded();
    void writeCleanSession();
    void flushSession();

    // QML entry: the window's sessionKey changed (debounced here).
    Q_INVOKABLE void noteSessionDirty();


private:
    void writeSessionDocument(const QVariantMap &doc) const;

    QTimer *_sessionTimer = nullptr;
    QTimer *_periodicTimer = nullptr;
    QObject *_root = nullptr;
    QString _stateDir;
    QString _stateFile;
    QString _markerFile;
    QString _sessionFile;
    QString _shellJsoncFile;
    bool _quitRequested = false;
};

} // namespace vb::audioapp
