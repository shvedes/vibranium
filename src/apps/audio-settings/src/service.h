#pragma once

#include "equalizer.h"
#include "graph.h"

#include <QJsonObject>
#include <QObject>
#include <QTimer>
#include <vb/ipc/reply.h>

#include <functional>

// The audio-settings service: IPC dispatch over the PipeWire graph, and the
// equalizer's persistent lifecycle (state file, presets, filter-chain
// config, systemd user unit, smart-filter metadata, live parameters).
//
// The equalizer is session-persistent by design: it is not owned by the
// settings window. This service therefore outlives the window for as long
// as the shell keeps it started, and the QML facade starts it lazily (first
// window open, or first equalizer activation) and stops it only when the
// window is closed *and* the equalizer is off. See ARCHITECTURE.md.

namespace vb::audio {

class Service : public QObject {
public:
    enum class Mode { Mixer, RouteVisit, Coordinator };

    explicit Service(Mode mode = Mode::Mixer);
    ~Service() override;

    void startGraph();
    int prepareEqualizer();

    void setResponder(std::function<void(QJsonValue id, vb::ipc::Reply reply)> responder)
    {
        _responder = std::move(responder);
    }
    void setEventSink(std::function<void(const AudioEvent &event)> sink) { _eventSink = std::move(sink); }
    void setDrained(std::function<void()> drained) { _drained = std::move(drained); }

    vb::ipc::Reply handle(const QJsonObject &request);
    void requestEof();
    bool shutdownRequested() const { return _shutdown; }
    bool busy() const;
    int workerCount() const;

    bool readOnly() const { return _readOnly; }
    bool eqWriteAllowed() const { return !_readOnly && !_eqClientOnly && _writerSelf; }
    bool writerSelf() const { return _writerSelf; }
    QString lockError() const { return _lockError; }
    bool acquireWriterLock();
    void setEqClientOnly(bool clientOnly) { _eqClientOnly = clientOnly; }
    bool eqWorkPending() const;
    bool eqWanted() const { return _enabled && !_output.isEmpty(); }
    bool loopbackWanted() const { return _loopbackWanted; }
    void setLoopbackWanted(bool wanted) { _loopbackKnown = true; _loopbackWanted = wanted; }
    void setPublicationLoopback(bool known, bool wanted);
    void reconcileLoopback();
    bool loopbackOperationInFlight() const;
    QString stateJson();
    void reloadState();

    // Test seam: point persistence at a temporary tree.
    void setStatePaths(const QString &configDir, const QString &runtimeDir);

private:
    using Done = Graph::Done;

    void emitEvent(const AudioEvent &event);
    void onGraphEvent(const GraphEvent &event);
    void replyLater(const QJsonValue &id, Done done);

    // equalizer persistence
    QString configDirPath() const;
    QString runtimeDirPath() const;
    QString stateFilePath() const;
    QString chainConfigPath() const;
    bool loadState(bool keepOnFailure = false);
    void schedulePersist();
    void persistNow();
    QJsonArray scanPresets();
    QJsonObject presetEntry(const QString &name, const QJsonObject &document, bool valid, const QString &reason);
    QJsonObject eqStateJson(const QString &note = {});
    void publishEqState(const QString &note = {});
    void runLoopbackReconcile();

    // equalizer lifecycle
    void ensureChain();
    bool adoptFilterNode();
    void applyEqParams();
    void flushEqParams();
    void systemdUnit(const QString &verb, std::function<void(bool ok, const QString &error)> done);
    void writeChainConfig();

    const Mode _mode;
    bool _readOnly = false;
    bool _eqClientOnly = false;
    bool _writerSelf = false;
    int _writerLockFd = -1;
    QString _lockError;
    QByteArray _lastStateBytes;
    bool _loopbackKnown = false;
    bool _loopbackWanted = false;
    bool _loopbackInFlight = false;
    bool _loopbackPending = false;
    QString _loopbackSourceRef;
    QString _loopbackSinkRef;
    QString _loopbackError;
    Graph _graph;
    bool _graphStarted = false;
    std::function<void(QJsonValue, vb::ipc::Reply)> _responder;
    std::function<void(const AudioEvent &)> _eventSink;
    std::function<void()> _drained;
    bool _shutdown = false;
    bool _eof = false;

    GraphEvent _lastGraphSnapshot;
    bool _hasGraphSnapshot = false;

    // desired equalizer state (persisted), mirroring the session document
    equalizer::Ladder _ladder;
    double _limiter = 0;
    double _preamp = 0;
    QString _activePreset;
    QStringList _favorites;
    QString _output;
    QString _outputLabel;
    bool _enabled = true;

    // live equalizer state
    QString _eqNodeRef;
    bool _eqLive = false;
    bool _eqStarting = false;
    bool _eqParamsBusy = false;
    bool _eqParamsPending = false;
    QString _eqError;
    bool _stageMigrationTried = false;
    int _chainRestarts = 0;
    bool _chainStartWaited = false;

    QTimer _persistTimer;
    QTimer _loopbackTimer; // coalesces event bursts into one reconcile pass
    QTimer _eqProbeTimer; // bounded fallback only; graph events are primary
    int _probeTries = 0;
    QString _configOverride;
    QString _runtimeOverride;
};

} // namespace vb::audio
