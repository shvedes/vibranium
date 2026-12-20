#pragma once

#include "backendtypes.h"

#include <QHash>
#include <QJsonArray>
#include <QJsonObject>
#include <QObject>
#include <QSocketNotifier>
#include <QString>
#include <QVector>

#include <atomic>
#include <deque>
#include <functional>
#include <mutex>

struct pw_context;
struct pw_core;
struct pw_loop;
struct pw_registry;
struct pw_thread_loop;
struct spa_dict;
struct spa_pod;

namespace vb::audio {

// The authoritative audio graph, owned by one PipeWire client connection.
//
// Threading: the PipeWire thread loop runs on its own thread. Every registry
// and parameter callback, and every operation job (submitted from the Qt
// thread through pw_loop_invoke), executes there with the loop locked.
// Results and frontend events cross to the Qt thread through a mutex queue
// plus a wake pipe; nothing on the PipeWire thread touches Qt event
// machinery, builds JSON for the frontend beyond the typed event values the
// callbacks themselves fill, or blocks.
//
// Identity: every global gets a reference "epoch:id:serial". The serial
// increments each time an id is (re)Added, so a numeric PipeWire id that is
// reused after removal can never validate a stale operation; the epoch
// increments on every (re)connection, so a reference minted before a daemon
// restart validates nothing after it.
//
// The initial enumeration has a synchronization boundary: events are
// buffered until the core sync for the registry burst completes, then one
// coherent snapshot is published. Before that boundary the frontend sees
// "initializing", never a partial graph dressed as a complete one.
class Graph : public QObject {
public:
    using Done = std::function<void(bool ok, const QString &code, const QString &message, const QJsonObject &result)>;
    using EventSink = std::function<void(const GraphEvent &event)>;

    explicit Graph(QObject *parent = nullptr);
    ~Graph() override;

    Graph(const Graph &) = delete;
    Graph &operator=(const Graph &) = delete;

    // Start the PipeWire thread loop and connection. Returns false only for
    // local setup failure; a daemon that is absent or dies later surfaces as
    // a "graphState" event so the frontend can show an honest state.
    bool start(QString &error);
    void stop();
    // Wait until the PipeWire core answers a sync posted after all jobs that
    // were queued before this call, or until timeoutMs passes. Qt thread
    // only. Returns true when the matching core done event arrived.
    bool syncAndWait(int timeoutMs);
    bool running() const { return _running; }
    bool ready() const { return _ready.load(); }

    void setEventSink(EventSink sink) { _sink = std::move(sink); }
    // Qt thread: deliver everything the PipeWire thread queued.
    void drainEvents();

    // --- operations (any thread; marshaled onto the PipeWire loop) ---
    struct VolumeRequest {
        QString ref;
        bool hasVolume = false;
        double volume = 0;
        bool hasChannels = false;
        QVector<double> channels;
        bool hasMuted = false;
        bool muted = false;
    };
    void setVolume(const VolumeRequest &request, Done done);
    void setDefault(const QString &ref, bool isSink, Done done);
    void routeStream(const QString &streamRef, const QString &deviceRef, bool capture, Done done);
    void setProfile(const QString &deviceRef, int profileIndex, Done done);
    void setRoute(const QString &deviceRef, int routeIndex, int direction, Done done);
    // pairs: [{outputNode, outputPort, inputNode, inputPort}] with node refs
    // and numeric port ids. owner tags the links for later owned teardown.
    void connectPorts(const QJsonArray &pairs, const QString &owner, Done done);
    void disconnectLinks(const QJsonArray &linkRefs, Done done);
    void disconnectOwned(const QString &owner, Done done);
    // Monitor / loopback: backend-side pairing and ownership. sinkRef may be
    // empty for the monitor, meaning the current effective default sink.
    void monitorStart(const QString &deviceRef, const QString &sinkRef, Done done);
    void monitorStop(Done done);
    void loopbackSet(bool enabled, Done done);
    void loopbackSet(bool enabled, const QString &sourceRef, const QString &sinkRef, Done done);
    // Move every application playback stream (one carrying an
    // application.name, excluding the equalizer's own playback leg) onto a
    // device through target.object metadata. This is the equalizer's
    // output-change pass, without a Pulse index anywhere.
    void moveAppStreams(const QString &deviceRef, Done done);
    // Live filter-chain controls on one node: name -> float, applied as one
    // Props parameter. Latest-value coalescing is the caller's (service)
    // contract; this only submits.
    void setFilterControls(const QString &nodeRef, const QHash<QString, double> &controls, Done done);
    // Smart-filter metadata on the "filters" metadata object.
    void setFilterDisabled(const QString &nodeRef, bool disabled, Done done);
    void setFilterTarget(const QString &nodeRef, const QString &targetName, Done done);

    // Synchronous state for the service's equalizer adoption check. Called on
    // the Qt thread; takes the state mutex briefly and copies facts out.
    bool findFilterNode(QString &refOut, QString &nodeIdOut, bool &hasLimiter, bool &hasPreamp,
                        bool &infoReady);
    bool nodePresent(const QString &name) const;
    QString defaultSinkName() const;
    QString defaultSourceName() const;
    // "epoch:id:serial" for a live node id, "" when absent. For tests and
    // for mapping a frontend node id onto a backend reference.
    QString refForNodeId(quint32 id) const;
    // Number of live (or pending) links currently recorded for an owner.
    int ownedLinkCount(const QString &owner) const;
    // Pending loopback creations not yet bound to a link global.
    int loopbackPendingCount() const;

    // Internal plumbing, used by the PipeWire-thread callbacks in graph.cpp.
    struct Impl;
    void postEvent(GraphEvent event);
    void wake();

private:
    Impl *_impl = nullptr;
    bool _running = false;
    std::atomic<bool> _ready{false};

    // Wake pipe: PipeWire thread writes, Qt thread drains.
    int _wakeRead = -1;
    int _wakeWrite = -1;
    QSocketNotifier *_wakeNotifier = nullptr;
    EventSink _sink;

    struct Queued {
        GraphEvent event;
        bool hasEvent = false;
        Done done;
        bool ok = false;
        QString code;
        QString message;
        QJsonObject result;
        bool hasDone = false;
    };
    std::mutex _queueMutex;
    std::deque<Queued> _queue;

    void postDone(Done done, bool ok, QString code, QString message, QJsonObject result = {});
    void submit(std::function<void()> job); // runs on the PipeWire loop
};

} // namespace vb::audio
