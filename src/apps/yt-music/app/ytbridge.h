#pragma once

// The one object the C++ entry hands to QML as context (vbYt): the
// shell.jsonc state import, the presentation's snapshot and state
// probes, and the owner's session.json checkpoint helpers.
//
// Presentation process: captures navigation snapshots and presentation
// state and hands them to the owner through the socket bridge; it never
// writes session.json. Owner process: imports shell state, reads the
// last unclean snapshot, and is the only writer of session.json.

#include <QJsonObject>
#include <QObject>
#include <QString>

#include <functional>

class QTimer;

namespace vb::ytapp {

class YtBridge : public QObject {
    Q_OBJECT
public:
    explicit YtBridge(QObject *parent = nullptr);
    ~YtBridge() override = default;

    void setRootObject(QObject *root);
    QObject *rootObject() const { return _root; }

    void setPaths(const QString &stateDir, const QString &stateFile,
                  const QString &markerFile, const QString &sessionFile,
                  const QString &shellJsoncFile);

    // One-time import of the shell.jsonc ytMusic section into
    // the app state file (07-apps/text-editor.md). Marker-guarded.
    bool importShellState() const;

    // Presentation capture. When a sink is set, snapshots go to the owner
    // and are never written here.
    void setSessionSnapshotSink(std::function<void(const QJsonObject &)> sink);
    void setPresentationStateSink(std::function<void(const QJsonObject &)> sink);
    void flushSession();
    QJsonObject sessionSnapshot() const;

    // Owner checkpoint helpers: the owner is the sole session.json writer.
    QString readUncleanSessionJson() const;
    bool writeUncleanSession(const QJsonObject &snapshot) const;
    void writeCleanSession();

    // QML entry: the window's sessionKey changed (debounced here).
    Q_INVOKABLE void noteSessionDirty();
    Q_INVOKABLE void noteWindowHidden() { emit windowHidden(); }
    Q_INVOKABLE void notePresentationState();

signals:
    void windowHidden();

private:
    void writeSessionDocument(const QJsonObject &doc) const;

    QTimer *_sessionTimer = nullptr;
    QTimer *_periodicTimer = nullptr;
    QObject *_root = nullptr;
    QString _stateDir;
    QString _stateFile;
    QString _markerFile;
    QString _sessionFile;
    QString _shellJsoncFile;
    std::function<void(const QJsonObject &)> _sessionSink;
    std::function<void(const QJsonObject &)> _stateSink;
};

} // namespace vb::ytapp
