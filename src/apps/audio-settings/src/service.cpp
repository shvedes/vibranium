#include "service.h"

#include <vb/paths/paths.h>

#include <QCoreApplication>
#include <QDBusConnection>
#include <QDBusInterface>
#include <QDBusPendingCall>
#include <QDBusPendingCallWatcher>
#include <QDBusReply>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QSaveFile>
#include <QTemporaryFile>

#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>

namespace vb::audio {

namespace {

vb::ipc::Reply failReply(const QString &code, const QString &message)
{
    return vb::ipc::Reply::fail(code, message);
}

bool writeAtomic(const QString &path, const QByteArray &bytes, QString &error)
{
    QDir dir = QFileInfo(path).absoluteDir();
    if (!dir.exists() && !dir.mkpath(QStringLiteral("."))) {
        error = QStringLiteral("could not create %1").arg(dir.absolutePath());
        return false;
    }
    QSaveFile file(path);
    if (!file.open(QIODevice::WriteOnly)
        || !file.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner)
        || file.write(bytes) != bytes.size() || !file.commit()) {
        error = QStringLiteral("could not write %1: %2").arg(path, file.errorString());
        return false;
    }
    return true;
}

QString readFile(const QString &path)
{
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly))
        return {};
    return QString::fromUtf8(file.readAll());
}

equalizer::Ladder ladderFromArrays(const QJsonArray &bands, const QJsonArray &frequencies, const QJsonArray &qualities)
{
    equalizer::Ladder ladder;
    for (const QJsonValue &v : bands)
        ladder.bands.append(v.toDouble(std::nan("")));
    for (const QJsonValue &v : frequencies)
        ladder.frequencies.append(v.toDouble(std::nan("")));
    for (const QJsonValue &v : qualities)
        ladder.qualities.append(v.toDouble(std::nan("")));
    return equalizer::sortLadder(ladder);
}

double roundTo(double value, double quantum)
{
    return std::round(value / quantum) * quantum;
}

bool isEqCommand(const QString &cmd)
{
    return cmd == QLatin1String("eqGet") || cmd == QLatin1String("eqUpdate")
        || cmd == QLatin1String("eqSetEnabled") || cmd == QLatin1String("eqSetOutput")
        || cmd == QLatin1String("eqRestart") || cmd == QLatin1String("eqPresetList")
        || cmd == QLatin1String("eqPresetSave") || cmd == QLatin1String("eqPresetLoad")
        || cmd == QLatin1String("eqPresetDelete") || cmd == QLatin1String("eqPresetImport")
        || cmd == QLatin1String("eqPresetExport");
}

bool isEqMutation(const QString &cmd)
{
    return cmd == QLatin1String("eqUpdate") || cmd == QLatin1String("eqSetEnabled")
        || cmd == QLatin1String("eqSetOutput") || cmd == QLatin1String("eqRestart")
        || cmd == QLatin1String("eqPresetSave") || cmd == QLatin1String("eqPresetLoad")
        || cmd == QLatin1String("eqPresetDelete") || cmd == QLatin1String("eqPresetImport");
}

template <typename T>
void replaceSnapshotItem(QVector<T> &items, const T &item)
{
    for (T &existing : items) {
        if (existing.id == item.id) {
            existing = item;
            return;
        }
    }
    items.append(item);
}

template <typename T>
void removeSnapshotItem(QVector<T> &items, quint32 id)
{
    for (qsizetype i = 0; i < items.size(); ++i) {
        if (items[i].id == id) {
            items.removeAt(i);
            return;
        }
    }
}

// Keep the stored snapshot current so a later `snapshot` request sees device
// profiles, routes and graph changes that arrived as deltas.
void mergeGraphDelta(GraphEvent &snapshot, const GraphEvent &event)
{
    switch (event.kind) {
    case GraphEventKind::Snapshot:
        snapshot = event;
        break;
    case GraphEventKind::NodeAdded:
    case GraphEventKind::NodeChanged:
        replaceSnapshotItem(snapshot.nodes, event.node);
        break;
    case GraphEventKind::NodeRemoved:
        removeSnapshotItem(snapshot.nodes, event.id);
        break;
    case GraphEventKind::NodeParams:
        for (GraphNode &node : snapshot.nodes) {
            if (node.id != event.id)
                continue;
            node.volumeKnown = event.volumeKnown;
            node.volume = event.volume;
            node.muted = event.muted;
            node.channelVolumes = event.channelVolumes;
            node.channelMap = event.channelMap;
            break;
        }
        break;
    case GraphEventKind::DeviceAdded:
    case GraphEventKind::DeviceChanged:
        replaceSnapshotItem(snapshot.devices, event.device);
        break;
    case GraphEventKind::DeviceRemoved:
        removeSnapshotItem(snapshot.devices, event.id);
        break;
    case GraphEventKind::PortAdded:
    case GraphEventKind::PortChanged:
        replaceSnapshotItem(snapshot.ports, event.port);
        break;
    case GraphEventKind::PortRemoved:
        removeSnapshotItem(snapshot.ports, event.id);
        break;
    case GraphEventKind::LinkAdded:
    case GraphEventKind::LinkChanged:
        replaceSnapshotItem(snapshot.links, event.link);
        break;
    case GraphEventKind::LinkRemoved:
        removeSnapshotItem(snapshot.links, event.id);
        break;
    default:
        break;
    }
}

} // namespace

Service::Service(Mode mode)
    : _mode(mode)
    , _readOnly(mode == Mode::Coordinator)
    , _ladder(equalizer::sortLadder(equalizer::Ladder{equalizer::flatLadder(equalizer::defaultCount),
                                                      equalizer::frequenciesFor(equalizer::defaultCount),
                                                      equalizer::autoQualities(equalizer::defaultCount)}))
{
    _persistTimer.setInterval(400);
    _persistTimer.setSingleShot(true);
    connect(&_persistTimer, &QTimer::timeout, this, [this] {
        persistNow();
        writeChainConfig();
        if (_mode == Mode::Coordinator)
            publishEqState();
    });

    _loopbackTimer.setSingleShot(true);
    _loopbackTimer.setInterval(0);
    connect(&_loopbackTimer, &QTimer::timeout, this, [this] { runLoopbackReconcile(); });

    _eqProbeTimer.setInterval(100);
    connect(&_eqProbeTimer, &QTimer::timeout, this, [this] {
        if (_eqLive || _eqNodeRef.isEmpty() == false) {
            _eqProbeTimer.stop();
            if (_mode == Mode::Coordinator)
                publishEqState();
            return;
        }
        if (_probeTries >= 40) {
            _eqProbeTimer.stop();
            if (_chainRestarts < 2) {
                ++_chainRestarts;
                writeChainConfig();
                systemdUnit(QStringLiteral("RestartUnit"), [this](bool, const QString &) {
                    _probeTries = 0;
                    _eqProbeTimer.start();
                });
            } else {
                _eqStarting = false;
                _eqError = QStringLiteral("the filter chain did not appear");
                publishEqState();
            }
            return;
        }
        ++_probeTries;
        adoptFilterNode();
    });

    if (_mode == Mode::Mixer || _mode == Mode::Coordinator)
        loadState();
}

void Service::startGraph()
{
    _graphStarted = true;
    _graph.setEventSink([this](const GraphEvent &event) { onGraphEvent(event); });
    QString error;
    if (!_graph.start(error)) {
        GraphEvent event;
        event.kind = GraphEventKind::State;
        event.state = QStringLiteral("disconnected");
        event.message = error;
        _graph.postEvent(std::move(event));
    }
}

Service::~Service()
{
    if (eqWriteAllowed() && _persistTimer.isActive()) {
        persistNow();
        writeChainConfig();
    }
    if (_writerLockFd >= 0) {
        ::close(_writerLockFd);
        _writerLockFd = -1;
    }
    if (!_graphStarted)
        return;
    if (_mode == Mode::RouteVisit || _mode == Mode::Coordinator) {
        _graph.stop();
        return;
    }
    // A monitor link this process created outlives its PipeWire connection,
    // so the destroy must reach the daemon before the loop stops. Wait for
    // the core done event of a sync queued behind the disconnect job, bounded
    // by a timeout. This is the backstop; the frontend normally stops it
    // before shutdown. Loopback links belong to the coordinator and are never
    // cut by a mixer process.
    _graph.disconnectOwned(QStringLiteral("monitor"), [](bool, const QString &, const QString &, const QJsonObject &) {});
    _graph.syncAndWait(500);
    _graph.stop();
}

bool Service::acquireWriterLock()
{
    if (_writerLockFd >= 0)
        return _writerSelf;
    const QString dir = configDirPath();
    if (!QDir().mkpath(dir)) {
        _lockError = QStringLiteral("could not create %1").arg(dir);
        return false;
    }
    const QByteArray path = QFile::encodeName(dir + QStringLiteral("/.writer.lock"));
    const int fd = ::open(path.constData(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (fd < 0) {
        _lockError = QStringLiteral("could not open %1: %2")
                         .arg(QString::fromLocal8Bit(path), QString::fromLocal8Bit(std::strerror(errno)));
        return false;
    }
    if (::flock(fd, LOCK_EX | LOCK_NB) != 0) {
        _lockError = QStringLiteral("another equalizer writer holds the lock");
        ::close(fd);
        return false;
    }
    _writerLockFd = fd;
    _writerSelf = true;
    if (_mode == Mode::Coordinator)
        _readOnly = false;
    return true;
}

bool Service::eqWorkPending() const
{
    return _persistTimer.isActive() || _eqParamsBusy || _eqParamsPending || _eqStarting
        || _eqProbeTimer.isActive();
}

void Service::setStatePaths(const QString &configDir, const QString &runtimeDir)
{
    _configOverride = configDir;
    _runtimeOverride = runtimeDir;
    if (_mode == Mode::Mixer || _mode == Mode::Coordinator)
        loadState();
}

QString Service::configDirPath() const
{
    if (!_configOverride.isEmpty())
        return _configOverride;
    return QString::fromStdString(vb::paths::configHome())
        + QStringLiteral("/vibranium/equalizer");
}

QString Service::runtimeDirPath() const
{
    if (!_runtimeOverride.isEmpty())
        return _runtimeOverride;
    return QString::fromStdString(vb::paths::vibraniumRuntime());
}

QString Service::stateFilePath() const
{
    return configDirPath() + QStringLiteral("/.state.json");
}

QString Service::chainConfigPath() const
{
    return runtimeDirPath() + QStringLiteral("/eq-chain.conf");
}

int Service::prepareEqualizer()
{
    const QString path = chainConfigPath();
    // A live Settings visit can publish the chain immediately before it
    // requests StartUnit, including before its debounced state write.
    if (QFileInfo::exists(path))
        return 0;
    if (!_enabled || _output.isEmpty())
        return 1; // ExecCondition skips this unit.

    QTemporaryFile staged(path + QStringLiteral(".XXXXXX"));
    const QByteArray config = equalizer::chainConfig(
        _output, _ladder, _enabled, _limiter, _preamp).toUtf8();
    if (QDir().mkpath(QFileInfo(path).absolutePath()) && staged.open()
        && staged.write(config) == config.size() && staged.flush()) {
        // A concurrent visit's newer config takes precedence.
        if (::link(QFile::encodeName(staged.fileName()).constData(),
                   QFile::encodeName(path).constData()) == 0 || errno == EEXIST)
            return 0;
    }
    std::fprintf(stderr, "vb-app-audio-settings: could not prepare %s\n", qPrintable(path));
    return 255; // ExecCondition marks operational failures as failed.
}

void Service::emitEvent(const AudioEvent &event)
{
    if (_eventSink)
        _eventSink(event);
}

void Service::onGraphEvent(const GraphEvent &event)
{
    const bool snapshot = event.kind == GraphEventKind::Snapshot;
    const bool nodeAdded = event.kind == GraphEventKind::NodeAdded;
    const bool nodeChanged = event.kind == GraphEventKind::NodeChanged;
    const bool nodeRemoved = event.kind == GraphEventKind::NodeRemoved;
    if (snapshot || _hasGraphSnapshot)
        mergeGraphDelta(_lastGraphSnapshot, event);
    if (snapshot)
        _hasGraphSnapshot = true;

    if (_mode == Mode::RouteVisit) {
        emitEvent(AudioEvent::fromGraph(event));
        return;
    }
    if (_mode == Mode::Coordinator) {
        if (snapshot || nodeAdded || nodeChanged || nodeRemoved)
            adoptFilterNode();
        if (snapshot || nodeAdded)
            ensureChain();
        if (_loopbackKnown) {
            if (snapshot || nodeAdded || nodeRemoved
                || event.kind == GraphEventKind::DeviceAdded
                || event.kind == GraphEventKind::DeviceRemoved
                || event.kind == GraphEventKind::PortAdded
                || event.kind == GraphEventKind::PortRemoved) {
                reconcileLoopback();
            } else if (event.kind == GraphEventKind::MetadataChanged) {
                if (event.metadataName == QLatin1String("default")
                    && (event.key == QLatin1String("default.audio.source")
                        || event.key == QLatin1String("default.audio.sink")))
                    reconcileLoopback();
            } else if (event.kind == GraphEventKind::LinkChanged || event.kind == GraphEventKind::LinkAdded) {
                if (event.link.owner == QLatin1String("loopback")) {
                    if (!_loopbackWanted)
                        reconcileLoopback();
                    else
                        publishEqState();
                }
            } else if (event.kind == GraphEventKind::LinkRemoved) {
                if (event.owner == QLatin1String("loopback") || _loopbackWanted)
                    reconcileLoopback();
            }
        }
        emitEvent(AudioEvent::fromGraph(event));
        return;
    }
    if (snapshot) {
        adoptFilterNode();
        // A saved target that appears with the snapshot starts the chain
        // through the same ensure path; graph membership is the readiness
        // edge, not a clock.
        ensureChain();
    } else if (nodeAdded || nodeChanged || nodeRemoved) {
        adoptFilterNode();
        if (nodeAdded)
            ensureChain();
    }
    // Forward everything else (and the snapshot itself) to the frontend.
    emitEvent(AudioEvent::fromGraph(event));
}

void Service::requestEof()
{
    _eof = true;
    if (_persistTimer.isActive() && eqWriteAllowed())
        persistNow();
    if (_drained)
        _drained();
}

bool Service::busy() const
{
    return _eqParamsBusy;
}

bool Service::loopbackOperationInFlight() const
{
    return _loopbackInFlight || _loopbackPending;
}

void Service::setPublicationLoopback(bool known, bool wanted)
{
    if (_mode != Mode::Coordinator || !known)
        return;
    const bool changed = !_loopbackKnown || _loopbackWanted != wanted;
    _loopbackKnown = true;
    _loopbackWanted = wanted;
    if (changed)
        publishEqState();
    reconcileLoopback();
}

void Service::reconcileLoopback()
{
    if (_mode != Mode::Coordinator || !_loopbackKnown)
        return;
    if (_loopbackInFlight) {
        _loopbackPending = true;
        return;
    }
    if (!_loopbackTimer.isActive())
        _loopbackTimer.start();
}

void Service::runLoopbackReconcile()
{
    if (_mode != Mode::Coordinator || !_loopbackKnown || _loopbackInFlight)
        return;
    if (!_graph.ready()) {
        if (_loopbackPending) {
            _loopbackPending = false;
            publishEqState();
        }
        return;
    }
    const int observed = _graph.ownedLinkCount(QStringLiteral("loopback"));
    const int pending = _graph.loopbackPendingCount();
    if (!_loopbackWanted && pending > 0) {
        // A recent enable is still binding its link globals. Wait for the
        // link events to adopt them, then remove them as owned links.
        _loopbackPending = true;
        return;
    }
    if (!_loopbackWanted && observed == 0) {
        const bool hadPending = _loopbackPending;
        _loopbackPending = false;
        const bool changed = !_loopbackError.isEmpty() || !_loopbackSourceRef.isEmpty()
            || !_loopbackSinkRef.isEmpty();
        _loopbackSourceRef.clear();
        _loopbackSinkRef.clear();
        _loopbackError.clear();
        if (changed || hadPending)
            publishEqState();
        return;
    }
    _loopbackInFlight = true;
    _loopbackPending = false;
    const bool opWanted = _loopbackWanted;
    const QString sourceRef = opWanted ? _loopbackSourceRef : QString();
    const QString sinkRef = opWanted ? _loopbackSinkRef : QString();
    const bool hadEndpointRefs = !sourceRef.isEmpty() || !sinkRef.isEmpty();
    _graph.loopbackSet(opWanted, sourceRef, sinkRef,
                      [this, opWanted, hadEndpointRefs](bool ok, const QString &code,
                                                       const QString &message,
                                                       const QJsonObject &result) {
        _loopbackInFlight = false;
        if (ok) {
            _loopbackError.clear();
            if (opWanted) {
                const QString nextSource = result.value(QStringLiteral("sourceRef")).toString();
                const QString nextSink = result.value(QStringLiteral("sinkRef")).toString();
                if (!nextSource.isEmpty())
                    _loopbackSourceRef = nextSource;
                if (!nextSink.isEmpty())
                    _loopbackSinkRef = nextSink;
            } else {
                _loopbackSourceRef.clear();
                _loopbackSinkRef.clear();
            }
        } else if (code == QLatin1String("not-found") && hadEndpointRefs) {
            // The stored endpoints expired with their nodes; resolve the
            // current defaults once instead of retrying the dead refs.
            _loopbackSourceRef.clear();
            _loopbackSinkRef.clear();
            _loopbackError.clear();
            _loopbackPending = true;
        } else {
            _loopbackError = message.isEmpty() ? code : message;
        }
        if (_loopbackPending || _loopbackWanted != opWanted) {
            _loopbackPending = true;
            reconcileLoopback();
        }
        publishEqState();
    });
}

int Service::workerCount() const
{
    return _graph.running() ? 1 : 0;
}

// --- equalizer: persistence ---

bool Service::loadState(bool keepOnFailure)
{
    const QString text = readFile(stateFilePath());
    if (text.isEmpty()) {
        if (keepOnFailure)
            return false;
        _ladder = equalizer::sortLadder(equalizer::Ladder{equalizer::flatLadder(equalizer::defaultCount),
                                                          equalizer::frequenciesFor(equalizer::defaultCount),
                                                          equalizer::autoQualities(equalizer::defaultCount)});
        _limiter = 0;
        _preamp = 0;
        _activePreset.clear();
        _favorites.clear();
        _output.clear();
        _outputLabel.clear();
        _enabled = true;
        _lastStateBytes.clear();
        return true;
    }
    const QJsonDocument doc = QJsonDocument::fromJson(text.toUtf8());
    if (!doc.isObject())
        return false;
    const QJsonObject state = doc.object();
    _ladder = ladderFromArrays(state.value(QStringLiteral("bands")).toArray(),
                               state.value(QStringLiteral("frequencies")).toArray(),
                               state.value(QStringLiteral("qualities")).toArray());
    _limiter = equalizer::clampLimiter(state.value(QStringLiteral("limiter")).toDouble(0));
    _preamp = equalizer::clampPreamp(state.value(QStringLiteral("preamp")).toDouble(0));
    _activePreset = state.value(QStringLiteral("active")).toString();
    _favorites = equalizer::normalizeFavorites(state.value(QStringLiteral("favorites")).toArray());
    _output = state.value(QStringLiteral("output")).toString();
    _outputLabel = state.value(QStringLiteral("outputLabel")).toString();
    _enabled = state.contains(QStringLiteral("enabled")) ? state.value(QStringLiteral("enabled")).toBool()
                                                          : !_output.isEmpty();
    _lastStateBytes = text.toUtf8();
    return true;
}

void Service::schedulePersist()
{
    if (!eqWriteAllowed())
        return;
    _persistTimer.start();
}

void Service::persistNow()
{
    if (!eqWriteAllowed())
        return;
    const equalizer::Ladder ladder = equalizer::sortLadder(_ladder);
    QJsonObject state;
    state.insert(QStringLiteral("bands"), [&] {
        QJsonArray out;
        for (double v : ladder.bands)
            out.append(v);
        return out;
    }());
    state.insert(QStringLiteral("frequencies"), [&] {
        QJsonArray out;
        for (double v : ladder.frequencies)
            out.append(v);
        return out;
    }());
    state.insert(QStringLiteral("qualities"), [&] {
        QJsonArray out;
        for (double v : ladder.qualities)
            out.append(v);
        return out;
    }());
    state.insert(QStringLiteral("limiter"), _limiter);
    state.insert(QStringLiteral("preamp"), _preamp);
    state.insert(QStringLiteral("active"), _activePreset);
    QJsonArray favorites;
    for (const QString &name : _favorites)
        favorites.append(name);
    state.insert(QStringLiteral("favorites"), favorites);
    state.insert(QStringLiteral("output"), _output);
    state.insert(QStringLiteral("outputLabel"), _outputLabel);
    state.insert(QStringLiteral("enabled"), _enabled);

    QString error;
    const QByteArray bytes = QJsonDocument(state).toJson(QJsonDocument::Indented) + '\n';
    if (!writeAtomic(stateFilePath(), bytes, error))
        _eqError = error;
    else
        _lastStateBytes = bytes;
}

QJsonArray Service::scanPresets()
{
    QJsonArray out;
    const QDir dir(configDirPath());
    const QStringList files = dir.entryList({QStringLiteral("*.json")}, QDir::Files, QDir::Name);
    for (const QString &file : files) {
        if (file.startsWith(QLatin1Char('.')))
            continue;
        const QString name = equalizer::presetFromFileName(file);
        if (name.isEmpty())
            continue;
        const QString text = readFile(dir.absoluteFilePath(file));
        const equalizer::PresetCurve curve = equalizer::parsePresetText(text);
        out.append(presetEntry(name, {}, curve.ok, curve.reason));
    }
    return out;
}

QJsonObject Service::presetEntry(const QString &name, const QJsonObject &, bool valid, const QString &reason)
{
    QJsonObject entry;
    entry.insert(QStringLiteral("name"), name);
    entry.insert(QStringLiteral("file"), equalizer::presetFileName(name));
    entry.insert(QStringLiteral("valid"), valid);
    entry.insert(QStringLiteral("reason"), reason);
    if (valid) {
        const QString text = readFile(configDirPath() + QLatin1Char('/') + equalizer::presetFileName(name));
        const equalizer::PresetCurve curve = equalizer::parsePresetText(text);
        if (curve.ok) {
            entry.insert(QStringLiteral("limiter"), curve.limiter);
            entry.insert(QStringLiteral("preamp"), curve.preamp);
            entry.insert(QStringLiteral("bands"), [&] {
                QJsonArray a;
                for (double v : curve.ladder.bands)
                    a.append(v);
                return a;
            }());
            entry.insert(QStringLiteral("frequencies"), [&] {
                QJsonArray a;
                for (double v : curve.ladder.frequencies)
                    a.append(v);
                return a;
            }());
            entry.insert(QStringLiteral("qualities"), [&] {
                QJsonArray a;
                for (double v : curve.ladder.qualities)
                    a.append(v);
                return a;
            }());
        }
    }
    return entry;
}

QJsonObject Service::eqStateJson(const QString &note)
{
    QJsonObject state;
    QJsonObject desired;
    const equalizer::Ladder ladder = equalizer::sortLadder(_ladder);
    desired.insert(QStringLiteral("bands"), [&] {
        QJsonArray a;
        for (double v : ladder.bands)
            a.append(v);
        return a;
    }());
    desired.insert(QStringLiteral("frequencies"), [&] {
        QJsonArray a;
        for (double v : ladder.frequencies)
            a.append(v);
        return a;
    }());
    desired.insert(QStringLiteral("qualities"), [&] {
        QJsonArray a;
        for (double v : ladder.qualities)
            a.append(v);
        return a;
    }());
    desired.insert(QStringLiteral("limiter"), _limiter);
    desired.insert(QStringLiteral("preamp"), _preamp);
    desired.insert(QStringLiteral("enabled"), _enabled);
    desired.insert(QStringLiteral("output"), _output);
    desired.insert(QStringLiteral("outputLabel"), _outputLabel);
    desired.insert(QStringLiteral("activePreset"), _activePreset);
    QJsonArray favorites;
    for (const QString &name : _favorites)
        favorites.append(name);
    desired.insert(QStringLiteral("favorites"), favorites);
    state.insert(QStringLiteral("desired"), desired);
    state.insert(QStringLiteral("writer"), _writerSelf ? QStringLiteral("self") : QStringLiteral("other"));
    state.insert(QStringLiteral("live"), _eqLive);
    state.insert(QStringLiteral("starting"), _eqStarting);
    state.insert(QStringLiteral("nodeRef"), _eqNodeRef);
    state.insert(QStringLiteral("error"), _eqError);
    state.insert(QStringLiteral("paramsBusy"), _eqParamsBusy);
    state.insert(QStringLiteral("loopback"), _loopbackWanted);
    const int loopbackLinks = _graph.ownedLinkCount(QStringLiteral("loopback"));
    state.insert(QStringLiteral("loopbackLive"), loopbackLinks > 0);
    state.insert(QStringLiteral("loopbackLinks"), loopbackLinks);
    state.insert(QStringLiteral("loopbackError"), _loopbackError);
    if (!note.isEmpty())
        state.insert(QStringLiteral("note"), note);
    state.insert(QStringLiteral("presets"), scanPresets());
    return state;
}

void Service::publishEqState(const QString &note)
{
    emitEvent(AudioEvent::fromEqState(eqStateJson(note)));
}

QString Service::stateJson()
{
    return QString::fromUtf8(QJsonDocument(eqStateJson()).toJson(QJsonDocument::Compact));
}

void Service::reloadState()
{
    const QString text = readFile(stateFilePath());
    if (!text.isEmpty() && text.toUtf8() == _lastStateBytes)
        return;
    loadState(true);
    publishEqState();
}

// --- equalizer: lifecycle ---

void Service::writeChainConfig()
{
    if (!eqWriteAllowed())
        return;
    if (_output.isEmpty())
        return;
    QString error;
    const QString text = equalizer::chainConfig(_output, _ladder, _enabled, _limiter, _preamp);
    writeAtomic(chainConfigPath(), text.toUtf8(), error);
    if (!error.isEmpty())
        _eqError = error;
}

void Service::systemdUnit(const QString &verb, std::function<void(bool, const QString &)> done)
{
    if (!eqWriteAllowed()) {
        if (done)
            done(false, QStringLiteral("read-only"));
        return;
    }
    const QString unit = QStringLiteral("vibranium-equalizer.service");
    QDBusInterface iface(QStringLiteral("org.freedesktop.systemd1"), QStringLiteral("/org/freedesktop/systemd1"),
                         QStringLiteral("org.freedesktop.systemd1.Manager"), QDBusConnection::sessionBus());
    if (!iface.isValid()) {
        if (done)
            done(false, QStringLiteral("the session bus is unavailable"));
        return;
    }
    QDBusPendingCall call = iface.asyncCall(verb, unit, QStringLiteral("replace"));
    auto *watcher = new QDBusPendingCallWatcher(call, this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [watcher, done](QDBusPendingCallWatcher *self) {
        QDBusReply<QDBusObjectPath> reply = *self;
        const bool ok = reply.isValid();
        const QString error = ok ? QString{} : reply.error().message();
        watcher->deleteLater();
        if (done)
            done(ok, error);
    });
}

void Service::ensureChain()
{
    if (!eqWriteAllowed())
        return;
    if (!eqWanted() || _eqLive || _eqStarting)
        return;
    if (!_graph.ready())
        return;
    if (!_graph.nodePresent(_output))
        return;
    if (adoptFilterNode())
        return;
    _eqStarting = true;
    _probeTries = 0;
    writeChainConfig();
    systemdUnit(QStringLiteral("StartUnit"), [this](bool ok, const QString &error) {
        if (!ok) {
            _eqStarting = false;
            _eqError = error.isEmpty() ? QStringLiteral("could not start the equalizer service") : error;
            publishEqState();
            return;
        }
        if (!_eqLive)
            _eqProbeTimer.start();
        publishEqState();
    });
    publishEqState();
}

bool Service::adoptFilterNode()
{
    QString ref;
    QString nodeId;
    bool hasLimiter = false;
    bool hasPreamp = false;
    bool infoReady = false;
    const bool found = _graph.findFilterNode(ref, nodeId, hasLimiter, hasPreamp, infoReady);
    if (!found) {
        if (!_eqNodeRef.isEmpty()) {
            // The adopted node retired (service restart, crash, reload).
            _eqNodeRef.clear();
            _eqLive = false;
            _eqStarting = false;
            _eqParamsBusy = false;
            publishEqState(QStringLiteral("chain node went away"));
            if (eqWriteAllowed() && !_output.isEmpty())
                ensureChain();
        }
        return false;
    }
    if (!infoReady) {
        // The node's info props (which carry the limiter/preamp
        // markers) have not merged yet: absence proves nothing, and
        // treating it as a pre-stage chain restarted a healthy
        // filter on every backend launch — WirePlumber then paused
        // every player linked through it. Defer: ensureChain's probe
        // retries adoption until the info event lands.
        return false;
    }
    if (!hasLimiter || !hasPreamp) {
        if (!eqWriteAllowed()) {
            _eqLive = false;
            _eqStarting = false;
            _eqError = QStringLiteral("the running chain lacks limiter/preamp stages");
            publishEqState();
            return false;
        }
        if (!_stageMigrationTried) {
            // A resident chain from before the limiter/preamp stages cannot
            // accept the live writes. Restart it once on the new config.
            _stageMigrationTried = true;
            writeChainConfig();
            systemdUnit(QStringLiteral("RestartUnit"), [this](bool ok, const QString &) {
                if (ok) {
                    _probeTries = 0;
                    _eqProbeTimer.start();
                }
            });
        }
        return false;
    }
    if (_eqLive && _eqNodeRef == ref)
        return true;
    _eqNodeRef = ref;
    _eqLive = true;
    _eqStarting = false;
    _probeTries = 0;
    _chainRestarts = 0;
    _eqError.clear();
    _eqProbeTimer.stop();
    if (eqWriteAllowed()) {
        if (!_output.isEmpty()) {
            _graph.setFilterTarget(_eqNodeRef, _output, [](bool, const QString &, const QString &, const QJsonObject &) {});
            _graph.setFilterDisabled(_eqNodeRef, !_enabled, [](bool, const QString &, const QString &, const QJsonObject &) {});
        }
        applyEqParams();
    }
    publishEqState();
    return true;
}

void Service::applyEqParams()
{
    if (!eqWriteAllowed()) {
        _eqParamsPending = false;
        return;
    }
    if (!_enabled || _eqNodeRef.isEmpty()) {
        _eqParamsPending = false;
        return;
    }
    if (_eqParamsBusy) {
        // Latest value wins: the in-flight write reads nothing, the pending
        // flag re-runs this with the then-current ladder. No queue grows.
        _eqParamsPending = true;
        return;
    }
    _eqParamsBusy = true;
    _eqParamsPending = false;
    const equalizer::Ladder ladder = equalizer::sortLadder(_ladder);
    QHash<QString, double> controls;
    for (int i = 0; i < ladder.bands.size(); ++i) {
        const double freq = equalizer::clampFrequency(ladder.frequencies[i]);
        const double q = roundTo(equalizer::clampQuality(ladder.qualities[i]), 0.001);
        const double gain = roundTo(equalizer::clampGain(ladder.bands[i]), 0.001);
        const QString baseL = QStringLiteral("b%1L:").arg(i);
        const QString baseR = QStringLiteral("b%1R:").arg(i);
        controls.insert(baseL + QStringLiteral("Freq"), freq);
        controls.insert(baseL + QStringLiteral("Q"), q);
        controls.insert(baseL + QStringLiteral("Gain"), gain);
        controls.insert(baseR + QStringLiteral("Freq"), freq);
        controls.insert(baseR + QStringLiteral("Q"), q);
        controls.insert(baseR + QStringLiteral("Gain"), gain);
    }
    const double ceiling = roundTo(equalizer::limiterAmplitude(_limiter), 0.000001);
    controls.insert(QStringLiteral("lL:Min"), -ceiling);
    controls.insert(QStringLiteral("lL:Max"), ceiling);
    controls.insert(QStringLiteral("lR:Min"), -ceiling);
    controls.insert(QStringLiteral("lR:Max"), ceiling);
    const double preamp = roundTo(equalizer::preampLinear(_preamp), 0.000001);
    controls.insert(QStringLiteral("pL:Mult"), preamp);
    controls.insert(QStringLiteral("pR:Mult"), preamp);

    _graph.setFilterControls(_eqNodeRef, controls, [this](bool ok, const QString &, const QString &message, const QJsonObject &) {
        _eqParamsBusy = false;
        if (!ok)
            _eqError = message;
        if (_eqParamsPending) {
            _eqParamsPending = false;
            applyEqParams();
        }
        publishEqState();
    });
}

void Service::flushEqParams()
{
    applyEqParams();
}

namespace {

QJsonObject desiredJson(const Service *service, const equalizer::Ladder &ladder, double limiter, double preamp,
                        bool enabled, const QString &output, const QString &outputLabel,
                        const QString &activePreset, const QStringList &favorites)
{
    Q_UNUSED(service)
    QJsonObject desired;
    desired.insert(QStringLiteral("bands"), [&] {
        QJsonArray a;
        for (double v : ladder.bands)
            a.append(v);
        return a;
    }());
    desired.insert(QStringLiteral("frequencies"), [&] {
        QJsonArray a;
        for (double v : ladder.frequencies)
            a.append(v);
        return a;
    }());
    desired.insert(QStringLiteral("qualities"), [&] {
        QJsonArray a;
        for (double v : ladder.qualities)
            a.append(v);
        return a;
    }());
    desired.insert(QStringLiteral("limiter"), limiter);
    desired.insert(QStringLiteral("preamp"), preamp);
    desired.insert(QStringLiteral("enabled"), enabled);
    desired.insert(QStringLiteral("output"), output);
    desired.insert(QStringLiteral("outputLabel"), outputLabel);
    desired.insert(QStringLiteral("activePreset"), activePreset);
    QJsonArray favs;
    for (const QString &name : favorites)
        favs.append(name);
    desired.insert(QStringLiteral("favorites"), favs);
    return desired;
}

} // namespace

vb::ipc::Reply Service::handle(const QJsonObject &request)
{
    const QString cmd = request.value(QStringLiteral("cmd")).toString();
    const QJsonValue id = request.value(QStringLiteral("id"));

    if (_mode == Mode::RouteVisit && cmd != QLatin1String("routeStream")
        && cmd != QLatin1String("ping") && cmd != QLatin1String("snapshot")) {
        if (cmd == QLatin1String("shutdown")) {
            _shutdown = true;
            return vb::ipc::Reply::ok();
        }
        return failReply(QStringLiteral("unknown-command"), QStringLiteral("Unknown command: %1").arg(cmd));
    }
    if (_mode == Mode::Coordinator) {
        const bool allowed = cmd == QLatin1String("ping") || cmd == QLatin1String("snapshot")
            || cmd == QLatin1String("eqGet") || cmd == QLatin1String("shutdown")
            || (eqWriteAllowed() && isEqCommand(cmd));
        if (!allowed)
            return failReply(QStringLiteral("read-only"), QStringLiteral("The audio coordinator is read-only."));
    }
    if (_eqClientOnly && isEqMutation(cmd))
        return failReply(QStringLiteral("read-only"), QStringLiteral("The equalizer is read-only."));

    auto async = [this, id](Done done) {
        // Graph completions arrive on the Qt thread through the drain, so a
        // plain responder call here is thread-correct.
        return done;
    };
    Q_UNUSED(async);

    auto graphDone = [this, id](bool ok, const QString &code, const QString &message, const QJsonObject &result) {
        if (!_responder)
            return;
        if (ok)
            _responder(id, vb::ipc::Reply::ok(result));
        else
            _responder(id, failReply(code.isEmpty() ? QStringLiteral("failed") : code,
                                     message.isEmpty() ? QStringLiteral("The operation failed.") : message));
    };

    if (cmd == QLatin1String("ping")) {
        return vb::ipc::Reply::ok(QJsonObject{{QStringLiteral("pong"), true},
                                              {QStringLiteral("graphReady"), _graph.ready()},
                                              {QStringLiteral("eqLive"), _eqLive}});
    }
    if (cmd == QLatin1String("shutdown")) {
        _shutdown = true;
        if (eqWriteAllowed()) {
            persistNow();
            writeChainConfig();
        }
        if (_mode == Mode::Mixer)
            _graph.disconnectOwned(QStringLiteral("monitor"), [](bool, const QString &, const QString &, const QJsonObject &) {});
        QTimer::singleShot(_mode == Mode::Coordinator ? 0 : 150, this, [this] {
            if (_drained)
                _drained();
        });
        return vb::ipc::Reply::ok();
    }
    if (cmd == QLatin1String("snapshot")) {
        if (!_hasGraphSnapshot)
            return failReply(QStringLiteral("unavailable"), QStringLiteral("The audio graph is still initializing."));
        QJsonObject result;
        result.insert(QStringLiteral("snapshot"), graphEventToJsonObject(_lastGraphSnapshot));
        result.insert(QStringLiteral("eq"), desiredJson(this, equalizer::sortLadder(_ladder), _limiter, _preamp,
                                                        _enabled, _output, _outputLabel, _activePreset, _favorites));
        result.insert(QStringLiteral("eqLive"), _eqLive);
        result.insert(QStringLiteral("eqNodeRef"), _eqNodeRef);
        return vb::ipc::Reply::ok(result);
    }
    if (cmd == QLatin1String("setVolume")) {
        Graph::VolumeRequest volume;
        volume.ref = request.value(QStringLiteral("ref")).toString();
        if (request.contains(QStringLiteral("volume"))) {
            volume.hasVolume = true;
            volume.volume = request.value(QStringLiteral("volume")).toDouble();
        }
        if (request.contains(QStringLiteral("channels"))) {
            volume.hasChannels = true;
            for (const QJsonValue &v : request.value(QStringLiteral("channels")).toArray())
                volume.channels.append(v.toDouble());
        }
        if (request.contains(QStringLiteral("muted"))) {
            volume.hasMuted = true;
            volume.muted = request.value(QStringLiteral("muted")).toBool();
        }
        if (volume.ref.isEmpty() || (!volume.hasVolume && !volume.hasChannels && !volume.hasMuted))
            return failReply(QStringLiteral("invalid-argument"), QStringLiteral("A node reference and a level are required."));
        _graph.setVolume(volume, graphDone);
        return vb::ipc::Reply{};
    }
    if (cmd == QLatin1String("setDefault")) {
        const QString ref = request.value(QStringLiteral("ref")).toString();
        const bool isSink = request.value(QStringLiteral("isSink")).toBool(true);
        if (ref.isEmpty())
            return failReply(QStringLiteral("invalid-argument"), QStringLiteral("A device reference is required."));
        _graph.setDefault(ref, isSink, graphDone);
        return vb::ipc::Reply{};
    }
    if (cmd == QLatin1String("routeStream")) {
        const QString streamRef = request.value(QStringLiteral("streamRef")).toString();
        const QString deviceRef = request.value(QStringLiteral("deviceRef")).toString();
        const bool capture = request.value(QStringLiteral("capture")).toBool(false);
        if (streamRef.isEmpty() || deviceRef.isEmpty())
            return failReply(QStringLiteral("invalid-argument"), QStringLiteral("A stream and a device reference are required."));
        _graph.routeStream(streamRef, deviceRef, capture, graphDone);
        return vb::ipc::Reply{};
    }
    if (cmd == QLatin1String("setProfile")) {
        const QString ref = request.value(QStringLiteral("deviceRef")).toString();
        const int index = int(request.value(QStringLiteral("index")).toDouble(-1));
        if (ref.isEmpty() || index < 0)
            return failReply(QStringLiteral("invalid-argument"), QStringLiteral("A device reference and a profile index are required."));
        _graph.setProfile(ref, index, graphDone);
        return vb::ipc::Reply{};
    }
    if (cmd == QLatin1String("setRoute")) {
        const QString ref = request.value(QStringLiteral("deviceRef")).toString();
        const int index = int(request.value(QStringLiteral("index")).toDouble(-1));
        const int direction = int(request.value(QStringLiteral("direction")).toDouble(0));
        if (ref.isEmpty() || index < 0)
            return failReply(QStringLiteral("invalid-argument"), QStringLiteral("A device reference and a route index are required."));
        _graph.setRoute(ref, index, direction, graphDone);
        return vb::ipc::Reply{};
    }
    if (cmd == QLatin1String("connectPorts")) {
        const QJsonArray pairs = request.value(QStringLiteral("pairs")).toArray();
        const QString owner = request.value(QStringLiteral("owner")).toString(QStringLiteral("graph"));
        if (pairs.isEmpty())
            return failReply(QStringLiteral("invalid-argument"), QStringLiteral("No port pairs to connect."));
        _graph.connectPorts(pairs, owner, graphDone);
        return vb::ipc::Reply{};
    }
    if (cmd == QLatin1String("disconnectLinks")) {
        const QJsonArray links = request.value(QStringLiteral("links")).toArray();
        if (links.isEmpty())
            return failReply(QStringLiteral("invalid-argument"), QStringLiteral("No links to disconnect."));
        _graph.disconnectLinks(links, graphDone);
        return vb::ipc::Reply{};
    }
    if (cmd == QLatin1String("disconnectOwned")) {
        const QString owner = request.value(QStringLiteral("owner")).toString();
        if (owner.isEmpty())
            return failReply(QStringLiteral("invalid-argument"), QStringLiteral("An owner is required."));
        _graph.disconnectOwned(owner, graphDone);
        return vb::ipc::Reply{};
    }
    if (cmd == QLatin1String("monitorStart")) {
        const QString deviceRef = request.value(QStringLiteral("deviceRef")).toString();
        const QString sinkRef = request.value(QStringLiteral("sinkRef")).toString();
        if (deviceRef.isEmpty())
            return failReply(QStringLiteral("invalid-argument"), QStringLiteral("An input device reference is required."));
        _graph.monitorStart(deviceRef, sinkRef, graphDone);
        return vb::ipc::Reply{};
    }
    if (cmd == QLatin1String("monitorStop")) {
        _graph.monitorStop(graphDone);
        return vb::ipc::Reply{};
    }

    // --- equalizer ---
    if (cmd == QLatin1String("eqGet")) {
        QJsonObject result;
        result.insert(QStringLiteral("desired"),
                      desiredJson(this, equalizer::sortLadder(_ladder), _limiter, _preamp, _enabled, _output,
                                  _outputLabel, _activePreset, _favorites));
        result.insert(QStringLiteral("live"), _eqLive);
        result.insert(QStringLiteral("starting"), _eqStarting);
        result.insert(QStringLiteral("nodeRef"), _eqNodeRef);
        result.insert(QStringLiteral("error"), _eqError);
        result.insert(QStringLiteral("presets"), scanPresets());
        return vb::ipc::Reply::ok(result);
    }
    if (cmd == QLatin1String("eqUpdate")) {
        bool curveChanged = false;
        if (request.contains(QStringLiteral("bands")) || request.contains(QStringLiteral("frequencies"))
            || request.contains(QStringLiteral("qualities")) || request.contains(QStringLiteral("limiter"))
            || request.contains(QStringLiteral("preamp"))) {
            curveChanged = true;
            const equalizer::Ladder incoming = ladderFromArrays(
                request.value(QStringLiteral("bands")).toArray(QJsonArray{}),
                request.value(QStringLiteral("frequencies")).toArray(QJsonArray{}),
                request.value(QStringLiteral("qualities")).toArray(QJsonArray{}));
            // A partial update carries the ladder beside the value it moves;
            // the facade always sends the full ladder, so absence of a field
            // means "keep", not "flatten".
            _ladder.bands = request.contains(QStringLiteral("bands")) ? incoming.bands : _ladder.bands;
            _ladder.frequencies =
                request.contains(QStringLiteral("frequencies")) ? incoming.frequencies : _ladder.frequencies;
            _ladder.qualities = request.contains(QStringLiteral("qualities")) ? incoming.qualities : _ladder.qualities;
            _ladder = equalizer::sortLadder(_ladder);
            if (request.contains(QStringLiteral("limiter")))
                _limiter = equalizer::clampLimiter(request.value(QStringLiteral("limiter")).toDouble(_limiter));
            if (request.contains(QStringLiteral("preamp")))
                _preamp = equalizer::clampPreamp(request.value(QStringLiteral("preamp")).toDouble(_preamp));
        }
        if (request.contains(QStringLiteral("activePreset")))
            _activePreset = request.value(QStringLiteral("activePreset")).toString();
        if (request.contains(QStringLiteral("favorites")))
            _favorites = equalizer::normalizeFavorites(request.value(QStringLiteral("favorites")).toArray());
        const bool wasEnabled = _enabled;
        QString newOutput = _output;
        QString newLabel = _outputLabel;
        if (request.contains(QStringLiteral("output")))
            newOutput = request.value(QStringLiteral("output")).toString();
        if (request.contains(QStringLiteral("outputLabel")))
            newLabel = request.value(QStringLiteral("outputLabel")).toString();
        const bool outputChanged = newOutput != _output;
        if (outputChanged || newLabel != _outputLabel) {
            _output = newOutput;
            _outputLabel = newLabel;
        }
        _enabled = request.value(QStringLiteral("enabled")).toBool(outputChanged || _enabled);
        const bool enabledChanged = _enabled != wasEnabled;
        schedulePersist();
        if (outputChanged) {
            if (_eqLive && !_eqNodeRef.isEmpty()) {
                _graph.setFilterTarget(_eqNodeRef, _output, [](bool, const QString &, const QString &, const QJsonObject &) {});
                _graph.setFilterDisabled(_eqNodeRef, !_enabled, [](bool, const QString &, const QString &, const QJsonObject &) {});
                // Move application streams onto the new physical device; the
                // smart filter intercepts them on the way in.
                for (const GraphNode &node : _lastGraphSnapshot.nodes) {
                    if (node.name == _output) {
                        _graph.moveAppStreams(node.ref,
                                              [](bool, const QString &, const QString &, const QJsonObject &) {});
                        break;
                    }
                }
            } else {
                ensureChain();
            }
        } else if (enabledChanged) {
            if (_eqLive && !_eqNodeRef.isEmpty())
                _graph.setFilterDisabled(_eqNodeRef, !_enabled, [](bool, const QString &, const QString &, const QJsonObject &) {});
            else if (_enabled)
                ensureChain();
        }
        if (curveChanged || (enabledChanged && _enabled))
            applyEqParams();
        publishEqState();
        return vb::ipc::Reply::ok(QJsonObject{{QStringLiteral("desired"),
                                                desiredJson(this, equalizer::sortLadder(_ladder), _limiter, _preamp,
                                                            _enabled, _output, _outputLabel, _activePreset, _favorites)},
                                               {QStringLiteral("live"), _eqLive}});
    }
    if (cmd == QLatin1String("eqSetEnabled")) {
        const bool enabled = request.value(QStringLiteral("enabled")).toBool(_enabled);
        if (enabled != _enabled) {
            _enabled = enabled;
            schedulePersist();
            if (_eqLive && !_eqNodeRef.isEmpty())
                _graph.setFilterDisabled(_eqNodeRef, !_enabled, [](bool, const QString &, const QString &, const QJsonObject &) {});
            else if (_enabled)
                ensureChain();
            if (_enabled)
                applyEqParams();
            publishEqState();
        }
        return vb::ipc::Reply::ok();
    }
    if (cmd == QLatin1String("eqSetOutput")) {
        const QString name = request.value(QStringLiteral("name")).toString();
        const QString label = request.value(QStringLiteral("label")).toString(name);
        if (name.isEmpty())
            return failReply(QStringLiteral("invalid-argument"), QStringLiteral("An output name is required."));
        QJsonObject update;
        update.insert(QStringLiteral("cmd"), QStringLiteral("eqUpdate"));
        update.insert(QStringLiteral("output"), name);
        update.insert(QStringLiteral("outputLabel"), label);
        if (request.contains(QStringLiteral("id")))
            update.insert(QStringLiteral("id"), request.value(QStringLiteral("id")));
        // Route through eqUpdate so persist/retarget/move runs once.
        return handle(update);
    }
    if (cmd == QLatin1String("eqRestart")) {
        writeChainConfig();
        systemdUnit(QStringLiteral("RestartUnit"), [this](bool ok, const QString &error) {
            if (!ok) {
                _eqError = error;
            } else {
                _eqNodeRef.clear();
                _eqLive = false;
                _eqStarting = true;
                _probeTries = 0;
                _eqProbeTimer.start();
            }
            publishEqState();
        });
        return vb::ipc::Reply::ok(QJsonObject{{QStringLiteral("submitted"), true}});
    }
    if (cmd == QLatin1String("eqPresetList")) {
        return vb::ipc::Reply::ok(QJsonObject{{QStringLiteral("presets"), scanPresets()},
                                              {QStringLiteral("favorites"), [&] {
                                                   QJsonArray a;
                                                   for (const QString &n : _favorites)
                                                       a.append(n);
                                                   return a;
                                               }()}});
    }
    if (cmd == QLatin1String("eqPresetSave")) {
        const QString presetId = equalizer::presetId(request.value(QStringLiteral("name")).toString());
        if (presetId.isEmpty())
            return failReply(QStringLiteral("invalid-argument"), QStringLiteral("preset name is not usable"));
        QString error;
        const QString path = configDirPath() + QLatin1Char('/') + equalizer::presetFileName(presetId);
        const QString text = equalizer::presetDocument(_ladder, _limiter, _preamp);
        if (!writeAtomic(path, text.toUtf8(), error))
            return failReply(QStringLiteral("failed"), error.isEmpty() ? QStringLiteral("could not write preset") : error);
        _activePreset = presetId;
        persistNow();
        publishEqState();
        return vb::ipc::Reply::ok(QJsonObject{{QStringLiteral("entry"), presetEntry(presetId, {}, true, {})}});
    }
    if (cmd == QLatin1String("eqPresetLoad")) {
        const QString presetId = equalizer::presetId(request.value(QStringLiteral("name")).toString());
        if (presetId.isEmpty())
            return failReply(QStringLiteral("invalid-argument"), QStringLiteral("preset is not in the list"));
        const QString path = configDirPath() + QLatin1Char('/') + equalizer::presetFileName(presetId);
        const equalizer::PresetCurve curve = equalizer::parsePresetText(readFile(path));
        if (!curve.ok)
            return failReply(QStringLiteral("invalid-preset"), QStringLiteral("preset is invalid: %1").arg(curve.reason));
        _ladder = curve.ladder;
        _limiter = curve.limiter;
        _preamp = curve.preamp;
        _activePreset = presetId;
        schedulePersist();
        applyEqParams();
        publishEqState();
        return vb::ipc::Reply::ok(QJsonObject{{QStringLiteral("entry"), presetEntry(presetId, {}, true, {})},
                                              {QStringLiteral("desired"),
                                               desiredJson(this, _ladder, _limiter, _preamp, _enabled, _output,
                                                           _outputLabel, _activePreset, _favorites)}});
    }
    if (cmd == QLatin1String("eqPresetDelete")) {
        const QString presetId = equalizer::presetId(request.value(QStringLiteral("name")).toString());
        if (presetId.isEmpty())
            return failReply(QStringLiteral("invalid-argument"), QStringLiteral("preset is not in the list"));
        const QString path = configDirPath() + QLatin1Char('/') + equalizer::presetFileName(presetId);
        if (!QFile::remove(path) && QFile::exists(path))
            return failReply(QStringLiteral("failed"), QStringLiteral("could not remove preset"));
        _favorites.removeAll(presetId);
        if (_activePreset == presetId)
            _activePreset.clear();
        persistNow();
        publishEqState();
        return vb::ipc::Reply::ok();
    }
    if (cmd == QLatin1String("eqPresetImport")) {
        const QString presetId = equalizer::presetId(request.value(QStringLiteral("name")).toString());
        if (presetId.isEmpty())
            return failReply(QStringLiteral("invalid-argument"), QStringLiteral("preset name is not usable"));
        const equalizer::PresetCurve curve =
            equalizer::parsePresetText(request.value(QStringLiteral("text")).toString());
        if (!curve.ok)
            return failReply(QStringLiteral("invalid-preset"), QStringLiteral("preset is invalid: %1").arg(curve.reason));
        QString error;
        const QString path = configDirPath() + QLatin1Char('/') + equalizer::presetFileName(presetId);
        if (!writeAtomic(path, equalizer::presetDocument(curve.ladder, curve.limiter, curve.preamp).toUtf8(), error))
            return failReply(QStringLiteral("failed"), error);
        publishEqState();
        return vb::ipc::Reply::ok(QJsonObject{{QStringLiteral("entry"), presetEntry(presetId, {}, true, {})}});
    }
    if (cmd == QLatin1String("eqPresetExport")) {
        const QString presetId = equalizer::presetId(request.value(QStringLiteral("name")).toString());
        if (presetId.isEmpty())
            return failReply(QStringLiteral("invalid-argument"), QStringLiteral("preset is not in the list"));
        const QString path = configDirPath() + QLatin1Char('/') + equalizer::presetFileName(presetId);
        if (!QFile::exists(path))
            return failReply(QStringLiteral("not-found"), QStringLiteral("no such preset"));
        return vb::ipc::Reply::ok(QJsonObject{{QStringLiteral("name"), presetId},
                                              {QStringLiteral("text"), readFile(path)}});
    }

    return failReply(QStringLiteral("unknown-command"), QStringLiteral("Unknown command: %1").arg(cmd));
}

} // namespace vb::audio

