#include "service.h"

#include <vb/image/image.h>
#include <vb/mediainfo/mediainfo.h>

#include <QCryptographicHash>
#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonDocument>
#include <QNetworkReply>
#include <QNetworkRequest>
#include <QRegularExpression>
#include <QSaveFile>
#include <QRunnable>
#include <QStandardPaths>
#include <QThread>
#include <cstdio>
#include <QUrl>
#include <QUrlQuery>

#include <algorithm>
#include <cmath>
#include <memory>

namespace vb::mpd {

namespace {

QString codeForError(const Error &error)
{
    if (!error.valid)
        return QStringLiteral("failed");
    if (error.message == QLatin1String("cancelled"))
        return QStringLiteral("cancelled");
    if (error.message.startsWith(QStringLiteral("stale-")))
        return QStringLiteral("stale");
    if (error.message == QLatin1String("deadline"))
        return QStringLiteral("timeout");
    if (error.message == QLatin1String("response-too-large")
        || error.message == QLatin1String("Oversized response from MPD"))
        return QStringLiteral("response-too-large");
    return error.code >= 0 ? QStringLiteral("mpd-error") : QStringLiteral("unavailable");
}

bool validLyricsSource(const QString &mode)
{
    return mode == QLatin1String("embedded-first") || mode == QLatin1String("api-first")
        || mode == QLatin1String("embedded") || mode == QLatin1String("api")
        || mode == QLatin1String("off");
}

bool validArtworkMode(const QString &mode)
{
    return mode == QLatin1String("mpd-first") || mode == QLatin1String("local-first")
        || mode == QLatin1String("off");
}

QString expandHome(const QString &path)
{
    if (path == QLatin1String("~"))
        return QStandardPaths::writableLocation(QStandardPaths::HomeLocation);
    if (path.startsWith(QStringLiteral("~/")))
        return QStandardPaths::writableLocation(QStandardPaths::HomeLocation) + path.mid(1);
    return path;
}

QString sniffExtension(const QByteArray &data, const QString &serverMime)
{
    auto startsWith = [&data](const QByteArray &prefix) { return data.startsWith(prefix); };
    if (data.size() >= 3 && static_cast<unsigned char>(data[0]) == 0xFF
        && static_cast<unsigned char>(data[1]) == 0xD8 && static_cast<unsigned char>(data[2]) == 0xFF)
        return QStringLiteral("jpg");
    if (startsWith("\x89PNG\r\n\x1a\n"))
        return QStringLiteral("png");
    if (startsWith("GIF87a") || startsWith("GIF89a"))
        return QStringLiteral("gif");
    if (data.size() >= 12 && data.left(4) == "RIFF" && data.mid(8, 4) == "WEBP")
        return QStringLiteral("webp");
    if (data.size() >= 12 && data.mid(4, 4) == "ftyp"
        && (data.mid(8, 4) == "avif" || data.mid(8, 4) == "avis"))
        return QStringLiteral("avif");
    if (serverMime == QLatin1String("image/png"))
        return QStringLiteral("png");
    if (serverMime == QLatin1String("image/webp"))
        return QStringLiteral("webp");
    if (serverMime == QLatin1String("image/gif"))
        return QStringLiteral("gif");
    if (serverMime == QLatin1String("image/avif"))
        return QStringLiteral("avif");
    return QStringLiteral("jpg");
}

bool isImagePath(const QString &path)
{
    static const QStringList exts = {QStringLiteral(".jpg"), QStringLiteral(".jpeg"),
                                     QStringLiteral(".png"), QStringLiteral(".webp"),
                                     QStringLiteral(".gif"), QStringLiteral(".avif"),
                                     QStringLiteral(".bmp")};
    for (const QString &ext : exts) {
        if (path.endsWith(ext, Qt::CaseInsensitive))
            return true;
    }
    return false;
}

// Recursive search of a MediaInfo full-JSON document for a lyrics string.
QString findLyricsValue(const QJsonValue &value)
{
    if (value.isObject()) {
        const QJsonObject object = value.toObject();
        for (auto it = object.constBegin(); it != object.constEnd(); ++it) {
            if (it.key().contains(QStringLiteral("lyric"), Qt::CaseInsensitive)) {
                const QString text = it.value().toString();
                if (!text.trimmed().isEmpty())
                    return text;
            }
        }
        for (auto it = object.constBegin(); it != object.constEnd(); ++it) {
            const QString found = findLyricsValue(it.value());
            if (!found.isEmpty())
                return found;
        }
    } else if (value.isArray()) {
        for (const QJsonValue &item : value.toArray()) {
            const QString found = findLyricsValue(item);
            if (!found.isEmpty())
                return found;
        }
    }
    return QString();
}

QString readTextFileCapped(const QString &path, qint64 cap)
{
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly))
        return QString();
    const QByteArray data = file.read(qMin<qint64>(cap, file.size()));
    return QString::fromUtf8(data);
}

Error localError(const QString &message)
{
    Error error;
    error.valid = true;
    error.message = message;
    return error;
}

QString sha1Hex(const QString &text)
{
    return QString::fromLatin1(QCryptographicHash::hash(text.toUtf8(), QCryptographicHash::Sha1).toHex());
}

QString normalizeArtistName(const QString &name)
{
    QString out = name.trimmed().toLower();
    out.replace(QRegularExpression(QStringLiteral("\\s+")), QStringLiteral(" "));
    return out.trimmed();
}

bool validMbid(const QString &text)
{
    static const QRegularExpression re(
        QStringLiteral("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"));
    return re.match(text).hasMatch();
}

const QStringList &artworkExtensions()
{
    static const QStringList exts = {QStringLiteral("jpg"), QStringLiteral("png"),
                                     QStringLiteral("webp"), QStringLiteral("gif"),
                                     QStringLiteral("avif"), QStringLiteral("bmp")};
    return exts;
}

// Worker job base: carries a cancellation flag that lives in the Service
// registry; the flag is shared so queued jobs can be cancelled by key.
struct FlaggedJob : public QRunnable {
    std::shared_ptr<std::atomic<bool>> cancel;
    bool isCancelled() const { return cancel && cancel->load(); }
};

} // namespace

Service::Service(QObject *parent)
    : QObject(parent)
{
    if (const QString envBase = qEnvironmentVariable("VB_FANART_BASE_URL"); !envBase.isEmpty())
        _fanartBaseUrl = envBase;
    if (const QString envBase = qEnvironmentVariable("VB_MB_BASE_URL"); !envBase.isEmpty())
        _mbBaseUrl = envBase;
    if (const QString envBase = qEnvironmentVariable("VB_AUDIODB_BASE_URL"); !envBase.isEmpty())
        _audiodbBaseUrl = envBase;
    _bannerGateTimer.setSingleShot(true);
    connect(&_bannerGateTimer, &QTimer::timeout, this, [this] { pumpBannerHttpQueue(); });
    const int cpus = qMax(1, QThread::idealThreadCount());
    _interactivePool.setMaxThreadCount(cpus >= 4 ? 2 : 1);
    _bgPool.setMaxThreadCount(1);
    _interactivePool.setExpiryTimeout(30000);
    _bgPool.setExpiryTimeout(30000);

    _snapTimer.setSingleShot(true);
    _snapTimer.setInterval(80);
    connect(&_snapTimer, &QTimer::timeout, this, [this] { onSnapTimer(); });
    _snapRetryTimer.setSingleShot(true);
    _snapRetryTimer.setInterval(300);
    _recentSaveTimer.setSingleShot(true);
    _recentSaveTimer.setInterval(2000);
    connect(&_recentSaveTimer, &QTimer::timeout, this, [this] { persistRecentPlays(); });
    connect(&_snapRetryTimer, &QTimer::timeout, this, [this] {
        if (_snapRetryMask != 0 && !_snapInFlight) {
            const quint32 mask = _snapRetryMask;
            _snapRetryMask = 0;
            launchRefresh(mask);
        }
    });

    _indexTimer.setSingleShot(true);
    connect(&_indexTimer, &QTimer::timeout, this, [this] { startIndexBuild(); });

    _client.connected = [this](const QString &) {
        requestRefresh(FragFull);
        // A different server's index must never answer for this one; a
        // reconnect to the same endpoint keeps serving the old index
        // until the rebuild commits.
        if (_client.endpointKey() != _indexEndpoint) {
            _index.reset();
            _indexEndpoint = _client.endpointKey();
        }
        _indexRetries = 0;
        scheduleIndexBuild(0);
    };
    _client.disconnected = [this](const QString &reason) {
        // Retire any build in flight; its pages were settled by the lane.
        ++_indexGen;
        _indexBuilding = false;
        _indexStaging.reset();
        _indexTimer.stop();
        _snapInFlight = false;
        _snapDirty = 0;
        _snapRetryMask = 0;
        _snapTimer.stop();
        _snapRetryTimer.stop();
        _lastSnapshot = QJsonObject{
            {QStringLiteral("connected"), false},
            {QStringLiteral("serverVersion"), _client.serverVersion()},
            {QStringLiteral("error"), reason},
            {QStringLiteral("status"), QJsonObject{}},
            {QStringLiteral("currentSong"), QJsonValue::Null},
            {QStringLiteral("nextSong"), QJsonValue::Null},
            {QStringLiteral("outputs"), QJsonArray{}},
            {QStringLiteral("stats"), QJsonObject{}},
        };
        emitChanged({});
    };
    _client.idleChanged = [this](const QStringList &subsystems) {
        quint32 mask = 0;
        for (const QString &subsystem : subsystems) {
            if (!_pendingSubsystems.contains(subsystem))
                _pendingSubsystems.append(subsystem);
            if (subsystem == QLatin1String("player"))
                mask |= FragStatus | FragCurrentSong | FragNextSong;
            else if (subsystem == QLatin1String("playlist"))
                mask |= FragStatus | FragCurrentSong | FragNextSong | FragQueueVer;
            else if (subsystem == QLatin1String("options") || subsystem == QLatin1String("mixer")
                     || subsystem == QLatin1String("replay_gain"))
                mask |= FragStatus;
            else if (subsystem == QLatin1String("output"))
                mask |= FragOutputs;
            else if (subsystem == QLatin1String("database") || subsystem == QLatin1String("update"))
                mask |= FragStats;
            else if (subsystem == QLatin1String("stored_playlist"))
                mask |= FragPlaylists;
            else if (subsystem == QLatin1String("partition"))
                mask |= FragFull;
            else if (subsystem == QLatin1String("message")) {
                // Message delivery is not a snapshot fragment.
            } else {
                // sticker and unknown subsystems invalidate nothing visible.
            }
        }
        if (subsystems.contains(QStringLiteral("message")))
            fetchMessages();
        // `update` precedes `database` while a scan runs; only the latter
        // means the song set changed. Debounced: rescans emit bursts.
        if (subsystems.contains(QStringLiteral("database")))
            scheduleIndexBuild(250);
        if (mask != 0)
            requestRefresh(mask);
    };
}

Service::~Service()
{
    shutdownWorkers();
    _interactivePool.waitForDone();
    _bgPool.waitForDone();
}

void Service::requestEof()
{
    _eof = true;
    shutdownWorkers();
    _client.shutdown();
    QTimer::singleShot(0, this, [this] {
        if (_drained)
            _drained();
    });
}

Service::Done Service::doneFor(const QJsonValue &id) const
{
    return [this, id](bool ok, const QJsonObject &result, const QString &code, const QString &message) {
        if (!_responder)
            return;
        if (ok)
            _responder(id, vb::ipc::Reply::ok(result));
        else
            _responder(id, vb::ipc::Reply::fail(code.isEmpty() ? QStringLiteral("failed") : code,
                                                message.isEmpty() ? QStringLiteral("The operation failed.")
                                                                  : message));
    };
}

void Service::emitEvent(const QJsonObject &event)
{
    if (_eventSink)
        _eventSink(event);
}

void Service::emitChanged(const QStringList &subsystems)
{
    QJsonArray subs;
    for (const QString &subsystem : subsystems)
        subs.append(subsystem);
    emitEvent(QJsonObject{
        {QStringLiteral("event"), QStringLiteral("changed")},
        {QStringLiteral("subsystems"), subs},
        {QStringLiteral("snapshot"), _lastSnapshot},
    });
}

void Service::publishSnapshot(QJsonObject snapshot, const QStringList &subsystems)
{
    QJsonObject revs;
    for (auto it = _revs.constBegin(); it != _revs.constEnd(); ++it)
        revs.insert(it.key(), it.value());
    snapshot.insert(QStringLiteral("revs"), revs);
    snapshot.insert(QStringLiteral("lanes"), QJsonObject{
        {QStringLiteral("control"), _client.isConnected()},
        {QStringLiteral("query"), _client.queryReady()},
        {QStringLiteral("idle"), _client.idleReady()},
        {QStringLiteral("artwork"), _client.artReady()},
    });
    if (!_degradedFrags.isEmpty()) {
        QJsonArray degraded;
        for (const QString &frag : _degradedFrags)
            degraded.append(frag);
        snapshot.insert(QStringLiteral("degraded"), degraded);
    }
    _lastSnapshot = snapshot;
    emitChanged(subsystems);
}

void Service::fetchMessages()
{
    _client.execQuery(QStringLiteral("readmessages"), {},
                      [this](const Response &response) {
                          if (!response.ok)
                              return;
                          for (const QJsonValue &raw :
                               recordsToJson(response.entries, {QStringLiteral("channel")})) {
                              const QJsonObject message = raw.toObject();
                              emitEvent(QJsonObject{
                                  {QStringLiteral("event"), QStringLiteral("message")},
                                  {QStringLiteral("channel"), message.value(QStringLiteral("channel"))},
                                  {QStringLiteral("text"), message.value(QStringLiteral("message"))},
                              });
                          }
                      });
}

void Service::requestRefresh(quint32 mask)
{
    if (!_client.isConnected() || mask == 0)
        return;
    _snapDirty |= mask;
    if (_snapInFlight || _snapTimer.isActive())
        return;
    // First-event coalescing: start the bounded window once; later
    // wakeups during the window only accumulate dirty bits, they do
    // not extend the deadline.
    _snapTimer.start();
}

void Service::scheduleSnapTimer()
{
    if (!_snapInFlight && !_snapTimer.isActive() && _snapDirty != 0)
        _snapTimer.start();
}

void Service::onSnapTimer()
{
    if (_snapInFlight || _snapDirty == 0)
        return;
    const quint32 mask = _snapDirty;
    _snapDirty = 0;
    launchRefresh(mask);
}

void Service::launchRefresh(quint32 mask)
{
    if (!_client.isConnected()) {
        _snapInFlight = false;
        return;
    }
    _snapInFlight = true;
    _snapInFlightMask = mask;
    const int seq = ++_snapSeq;

    QList<SnapshotCmd> cmds;
    auto add = [&cmds](const QString &verb, quint32 frag, const QString &name) {
        cmds.append(SnapshotCmd{{verb}, frag, name});
    };
    if (mask & FragStatus)
        add(QStringLiteral("status"), FragStatus, QStringLiteral("status"));
    if (mask & FragCurrentSong)
        add(QStringLiteral("currentsong"), FragCurrentSong, QStringLiteral("currentSong"));
    if (mask & FragStatus)
        add(QStringLiteral("replay_gain_status"), FragStatus, QStringLiteral("status"));
    if (mask & FragOutputs)
        add(QStringLiteral("outputs"), FragOutputs, QStringLiteral("outputs"));
    if (mask & FragStats)
        add(QStringLiteral("stats"), FragStats, QStringLiteral("stats"));

    const QStringList subsystems = _pendingSubsystems;
    _pendingSubsystems.clear();

    auto finish = [this, seq, mask, subsystems, cmds](bool ok, const QList<Response> &results,
                                                      const Error &error) {
        if (seq != _snapSeq) {
            _snapInFlight = false;
            return;
        }
        _snapInFlight = false;
        finishRefresh(mask, ok, results, cmds, error, subsystems);
    };

    if (cmds.isEmpty()) {
        // Only non-batch fragments (e.g. stored playlists): the snapshot
        // object is unchanged; the event itself carries the invalidation.
        _snapInFlight = false;
        finishRefresh(mask, true, {}, cmds, Error{}, subsystems);
        return;
    }

    QList<QStringList> batch;
    for (const SnapshotCmd &c : cmds)
        batch.append(c.argv);
    _client.execBatch(batch, finish);
}

// The fragment-aware completion path: apply whatever subcommands returned
// results (command_list_ok_begin yields the prefix before an ACK), keep
// last-good values for the rest, and schedule one bounded retry for the
// missing fragments instead of discarding the whole snapshot.
void Service::finishRefresh(quint32 mask, bool ok, const QList<Response> &results,
                            const QList<SnapshotCmd> &cmds, const Error &error,
                            const QStringList &subsystems)
{
    QJsonObject snapshot = _lastSnapshot.isEmpty()
        ? QJsonObject{{QStringLiteral("connected"), _client.isConnected()},
                      {QStringLiteral("serverVersion"), _client.serverVersion()},
                      {QStringLiteral("status"), QJsonObject{}},
                      {QStringLiteral("currentSong"), QJsonValue::Null},
                      {QStringLiteral("nextSong"), QJsonValue::Null},
                      {QStringLiteral("outputs"), QJsonArray{}},
                      {QStringLiteral("stats"), QJsonObject{}}}
        : _lastSnapshot;
    snapshot.insert(QStringLiteral("connected"), _client.isConnected());
    snapshot.insert(QStringLiteral("serverVersion"), _client.serverVersion());

    quint32 covered = 0;
    quint32 failedMask = 0;
    QStringList failedNames;
    Entries statusEntries;
    Entries gainEntries;
    bool gainOk = false;

    for (int i = 0; i < cmds.size(); ++i) {
        const SnapshotCmd &c = cmds.at(i);
        if (i >= results.size() || !results.at(i).ok) {
            failedMask |= c.frag;
            if (!failedNames.contains(c.fragName))
                failedNames.append(c.fragName);
            continue;
        }
        covered |= c.frag;
        if (!_degradedFrags.isEmpty())
            _degradedFrags.removeAll(c.fragName);
        const Entries &e = results.at(i).entries;
        if (c.argv.first() == QLatin1String("status")) {
            statusEntries = e;
            QJsonObject status = entriesToObject(e);
            status.insert(QStringLiteral("repeat"), boolValue(e, QStringLiteral("repeat")));
            status.insert(QStringLiteral("random"), boolValue(e, QStringLiteral("random")));
            auto modeOf = [&e](const QString &key) {
                const QString raw = firstValue(e, key, QStringLiteral("0"));
                if (raw == QLatin1String("oneshot"))
                    return QStringLiteral("oneshot");
                return (raw == QLatin1String("1")
                        || raw.compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0)
                    ? QStringLiteral("on")
                    : QStringLiteral("off");
            };
            const QString singleMode = modeOf(QStringLiteral("single"));
            const QString consumeMode = modeOf(QStringLiteral("consume"));
            status.insert(QStringLiteral("singleMode"), singleMode);
            status.insert(QStringLiteral("single"), singleMode != QLatin1String("off"));
            status.insert(QStringLiteral("consumeMode"), consumeMode);
            status.insert(QStringLiteral("consume"), consumeMode != QLatin1String("off"));
            double elapsed = doubleValue(e, QStringLiteral("elapsed"), -1);
            double duration = doubleValue(e, QStringLiteral("duration"), -1);
            const QString timePair = firstValue(e, QStringLiteral("time"));
            if (!timePair.isEmpty()) {
                const QStringList parts = timePair.split(QLatin1Char(':'));
                if (parts.size() == 2) {
                    if (elapsed < 0)
                        elapsed = parts.at(0).toDouble();
                    if (duration < 0)
                        duration = parts.at(1).toDouble();
                }
            }
            status.insert(QStringLiteral("elapsed"), elapsed < 0 ? 0 : elapsed);
            status.insert(QStringLiteral("duration"), duration < 0 ? 0 : duration);
            if (!status.contains(QStringLiteral("volume")))
                status.insert(QStringLiteral("volume"), -1);
            if (!firstValue(e, QStringLiteral("mixrampdb")).isEmpty())
                status.insert(QStringLiteral("mixrampdb"),
                              doubleValue(e, QStringLiteral("mixrampdb")));
            status.insert(QStringLiteral("crossfadeSec"),
                          intValue(e, QStringLiteral("xfade"), 0));
            // Preserve previously refreshed fragments merged into status
            // (replay gain arrives in its own subcommand below).
            QJsonObject previous = snapshot.value(QStringLiteral("status")).toObject();
            for (auto it = previous.constBegin(); it != previous.constEnd(); ++it) {
                if (it.key().startsWith(QStringLiteral("replayGain"))
                    && !status.contains(it.key()))
                    status.insert(it.key(), it.value());
            }
            snapshot.insert(QStringLiteral("status"), status);
        } else if (c.argv.first() == QLatin1String("currentsong")) {
            snapshot.insert(QStringLiteral("currentSong"),
                            e.isEmpty() ? QJsonValue(QJsonValue::Null)
                                        : QJsonValue(entriesToObject(e)));
        } else if (c.argv.first() == QLatin1String("replay_gain_status")) {
            gainEntries = e;
            gainOk = true;
        } else if (c.argv.first() == QLatin1String("outputs")) {
            QJsonArray outputs;
            for (const Entries &record : splitRecords(e, {QStringLiteral("outputid")})) {
                outputs.append(QJsonObject{
                    {QStringLiteral("id"), intValue(record, QStringLiteral("outputid"))},
                    {QStringLiteral("name"), firstValue(record, QStringLiteral("outputname"))},
                    {QStringLiteral("enabled"), boolValue(record, QStringLiteral("outputenabled"))},
                    {QStringLiteral("plugin"), firstValue(record, QStringLiteral("plugin"))},
                });
            }
            snapshot.insert(QStringLiteral("outputs"), outputs);
        } else if (c.argv.first() == QLatin1String("stats")) {
            snapshot.insert(QStringLiteral("stats"), entriesToObject(e));
        }
    }

    // Replay-gain fields ride the status fragment.
    if ((mask & FragStatus) && gainOk) {
        QJsonObject status = snapshot.value(QStringLiteral("status")).toObject();
        status.insert(QStringLiteral("replayGainMode"),
                      firstValue(gainEntries, QStringLiteral("replay_gain_mode"), QStringLiteral("off")));
        status.insert(QStringLiteral("replayGainPreamp"),
                      firstValue(gainEntries, QStringLiteral("replay_gain_preamp")).isEmpty()
                          ? QJsonValue(QJsonValue::Null)
                          : QJsonValue(doubleValue(gainEntries, QStringLiteral("replay_gain_preamp"))));
        status.insert(QStringLiteral("replayGainMissingPreamp"),
                      firstValue(gainEntries, QStringLiteral("replay_gain_missing_preamp")).isEmpty()
                          ? QJsonValue(QJsonValue::Null)
                          : QJsonValue(doubleValue(gainEntries, QStringLiteral("replay_gain_missing_preamp"))));
        snapshot.insert(QStringLiteral("status"), status);
    }

    if (!ok && results.isEmpty() && _client.isConnected()) {
        // Total batch failure with no usable fragment: keep last-good
        // state, mark degraded, and retry once (below). Only a fresh
        // install with no prior snapshot publishes the error shape.
        if (_lastSnapshot.isEmpty()) {
            snapshot.insert(QStringLiteral("error"), error.describe());
        }
    } else {
        snapshot.remove(QStringLiteral("error"));
    }

    // Fragment revisions: bump when the published fragment actually changed.
    auto bumpRev = [this](QJsonObject &snap, const QString &key) {
        const QJsonValue before = _lastSnapshot.value(key);
        const QJsonValue after = snap.value(key);
        if (before != after)
            _revs[key] = _revs.value(key, 0) + 1;
    };
    if (mask & FragStatus)
        bumpRev(snapshot, QStringLiteral("status"));
    if (mask & FragCurrentSong)
        bumpRev(snapshot, QStringLiteral("currentSong"));
    if (mask & FragOutputs)
        bumpRev(snapshot, QStringLiteral("outputs"));
    if (mask & FragStats)
        bumpRev(snapshot, QStringLiteral("stats"));

    for (const QString &name : failedNames) {
        if (!_degradedFrags.contains(name))
            _degradedFrags.append(name);
    }

    // Next-song resolution (only when requested and status is fresh).
    const int nextId = (mask & (FragNextSong | FragStatus))
        ? intValue(statusEntries, QStringLiteral("nextsongid"), -1)
        : -1;
    auto emitNow = [this, snapshot, subsystems](QJsonValue nextSong, bool hasNextKey) {
        QJsonObject snap = snapshot;
        notePlayStart(snap);
        if (hasNextKey) {
            snap.insert(QStringLiteral("nextSong"), nextSong);
            const QJsonValue before = _lastSnapshot.value(QStringLiteral("nextSong"));
            if (before != nextSong)
                _revs[QStringLiteral("nextSong")] = _revs.value(QStringLiteral("nextSong"), 0) + 1;
        }
        publishSnapshot(snap, subsystems);
    };
    if (nextId < 0) {
        if (mask & FragNextSong)
            emitNow(QJsonValue(QJsonValue::Null), true);
        else
            emitNow(QJsonValue(), false);
    } else {
        const int seqAtStart = _snapSeq;
        _client.exec(QStringLiteral("playlistid"), {QString::number(nextId)},
                     [this, emitNow, seqAtStart](const Response &response) {
                         if (seqAtStart != _snapSeq)
                             return; // a newer refresh superseded this one
                         emitNow(response.ok && !response.entries.isEmpty()
                                     ? QJsonValue(entriesToObject(response.entries))
                                     : QJsonValue(QJsonValue::Null),
                                 true);
                     });
    }

    // Bounded single retry for fragments the batch could not deliver.
    if (failedMask != 0 && !_snapRetryTimer.isActive()) {
        _snapRetryMask = failedMask;
        _snapRetryTimer.start();
    }

    // Dirty accumulated during flight gets an immediate follow-up.
    if (_snapDirty != 0) {
        const quint32 dirty = _snapDirty & ~failedMask;
        _snapDirty = 0;
        if (dirty != 0)
            launchRefresh(dirty);
    }
}

// --- library index -------------------------------------------------------

void Service::scheduleIndexBuild(int delayMs)
{
    if (_shutdown)
        return;
    _indexTimer.start(qMax(0, delayMs));
}

void Service::startIndexBuild()
{
    if (_shutdown || !_client.isConfigured())
        return;
    const int generation = ++_indexGen;
    _indexBuilding = true;
    _indexError.clear();
    _indexStaging = std::make_unique<LibraryIndex>();
    _indexBuildStartMs = QDateTime::currentMSecsSinceEpoch();
    fetchIndexPage(generation, 0);
}

void Service::fetchIndexPage(int generation, int offset)
{
    // One page at a time on the Query lane: an interactive read queued
    // behind the build waits for at most one page (~25 ms per 1000 songs
    // on a local server), never for the whole library.
    _client.execQuery(
        QStringLiteral("search"),
        {QStringLiteral("(base '')"), QStringLiteral("window"),
         buildRange(offset, offset + kIndexPageSongs)},
        [this, generation, offset](const Response &response) {
            if (generation != _indexGen || !_indexStaging)
                return;
            if (!response.ok) {
                failIndexBuild(generation, response.error.describe());
                return;
            }
            const int added = _indexStaging->addRecords(response.entries, kIndexMaxSongs);
            if (added < 0) {
                failIndexBuild(generation, QStringLiteral("too-large"));
                return;
            }
            if (added >= kIndexPageSongs) {
                fetchIndexPage(generation, offset + added);
                return;
            }
            // Short page = end of the database. Cross-check the total
            // against the server's own count before committing, so a
            // truncated page can never publish a silently partial index.
            _client.execQuery(QStringLiteral("count"), {QStringLiteral("(base '')")},
                              [this, generation](const Response &count) {
                if (generation != _indexGen || !_indexStaging)
                    return;
                const int expected = count.ok ? intValue(count.entries, QStringLiteral("songs"), -1) : -1;
                if (expected >= 0 && expected != _indexStaging->songCount()) {
                    failIndexBuild(generation, QStringLiteral("incomplete: %1 of %2 songs")
                                                   .arg(_indexStaging->songCount()).arg(expected));
                    return;
                }
                commitIndex(generation);
            }, QStringLiteral("lib:index"));
        },
        QStringLiteral("lib:index"), 16 * 1024 * 1024);
}

void Service::commitIndex(int generation)
{
    if (generation != _indexGen || !_indexStaging)
        return;
    _indexStaging->finalize();
    _index = std::shared_ptr<const LibraryIndex>(_indexStaging.release());
    _indexBuilding = false;
    _indexRetries = 0;
    _indexBuiltMs = QDateTime::currentMSecsSinceEpoch();
    _indexBuildMs = double(_indexBuiltMs - _indexBuildStartMs);
    emitLibraryEvent();
}

void Service::failIndexBuild(int generation, const QString &reason)
{
    if (generation != _indexGen)
        return;
    _indexBuilding = false;
    _indexStaging.reset();
    _indexError = reason;
    // Oversized libraries stay on the MPD paths for the session; other
    // failures (lane drop, partition reseat) retry with bounded backoff.
    if (reason != QLatin1String("too-large") && _indexRetries < 4 && !_shutdown) {
        const int delay = 1000 << _indexRetries;
        ++_indexRetries;
        scheduleIndexBuild(delay);
    }
    emitLibraryEvent();
}

QJsonObject Service::libraryStatusJson() const
{
    QJsonObject status{
        {QStringLiteral("ready"), _index != nullptr},
        {QStringLiteral("building"), _indexBuilding},
        {QStringLiteral("revision"), double(_indexBuiltMs)},
    };
    if (_index) {
        status.insert(QStringLiteral("songs"), _index->songCount());
        status.insert(QStringLiteral("albums"), _index->albumCount());
        status.insert(QStringLiteral("artists"), _index->artistCount());
        status.insert(QStringLiteral("genres"), _index->genreCount());
        status.insert(QStringLiteral("buildMs"), _indexBuildMs);
    }
    if (!_indexError.isEmpty())
        status.insert(QStringLiteral("error"), _indexError);
    return status;
}

void Service::emitLibraryEvent()
{
    QJsonObject event = libraryStatusJson();
    event.insert(QStringLiteral("event"), QStringLiteral("library"));
    emitEvent(event);
}

void Service::runObject(const QString &verb, const QStringList &args, Done done, Client::Lane lane,
                        const QString &replaceKey)
{
    auto execFn = [this, lane, replaceKey](const QString &v, const QStringList &a, Callback cb) {
        if (lane == Client::Lane::Query)
            _client.execQuery(v, a, std::move(cb), replaceKey);
        else
            _client.exec(v, a, std::move(cb));
    };
    execFn(verb, args, [done](const Response &response) {
        if (!done)
            return;
        if (response.ok)
            done(true, entriesToObject(response.entries), {}, {});
        else
            done(false, {}, codeForError(response.error), response.error.describe());
    });
}

void Service::runSongs(const QString &verb, const QStringList &args, Done done,
                       Client::Lane lane, const QStringList &startKeys, const QString &replaceKey)
{
    auto execFn = [this, lane, replaceKey](const QString &v, const QStringList &a, Callback cb) {
        if (lane == Client::Lane::Query)
            _client.execQuery(v, a, std::move(cb), replaceKey, 8 * 1024 * 1024);
        else
            _client.exec(v, a, std::move(cb), Client::Lane::Control, replaceKey, 8 * 1024 * 1024);
    };
    execFn(verb, args, [done, startKeys](const Response &response) {
        if (!done)
            return;
        if (response.ok)
            done(true, QJsonObject{{QStringLiteral("songs"), recordsToJson(response.entries, startKeys)}},
                 {}, {});
        else
            done(false, {}, codeForError(response.error), response.error.describe());
    });
}

void Service::runOk(const QString &verb, const QStringList &args, Done done, Client::Lane lane)
{
    runObject(verb, args, done, lane);
}

void Service::runThenRefresh(const QString &verb, const QStringList &args, Done done, quint32 mask)
{
    _client.exec(verb, args, [this, done, mask](const Response &response) {
        if (response.ok)
            requestRefresh(mask);
        if (!done)
            return;
        if (response.ok)
            done(true, entriesToObject(response.entries), {}, {});
        else
            done(false, {}, codeForError(response.error), response.error.describe());
    });
}

QString Service::replaceKeyOf(const QJsonObject &request) const
{
    return request.value(QStringLiteral("replaceKey")).toString();
}

// --- artwork ----------------------------------------------------------------

QString Service::cacheDirPath() const
{
    if (!_cacheDirOverride.isEmpty())
        return _cacheDirOverride;
    QString base = qEnvironmentVariable("VIBRANIUM_CACHE");
    if (base.isEmpty()) {
        base = QStandardPaths::writableLocation(QStandardPaths::HomeLocation)
            + QStringLiteral("/.cache/vibranium");
    }
    return base + QStringLiteral("/mpd-player/artwork");
}

QString Service::cacheDirV2() const
{
    return cacheDirPath() + QStringLiteral("/v2");
}

QString Service::artworkIdentity(const QString &uri) const
{
    return sha1Hex(_client.endpointKey() + QLatin1Char('|') + uri);
}

QString Service::artworkCacheProbe(const QString &identityKey) const
{
    const QString dirPath = cacheDirV2();
    for (const QString &ext : artworkExtensions()) {
        const QString candidate = dirPath + QLatin1Char('/') + identityKey + QLatin1Char('.') + ext;
        const QFileInfo info(candidate);
        if (info.isFile() && info.size() > 0)
            return candidate;
    }
    return QString();
}

bool Service::artworkNegativeHit(const QString &fetchKey)
{
    const auto it = _artNegative.constFind(fetchKey);
    if (it == _artNegative.constEnd())
        return false;
    if (QDateTime::currentMSecsSinceEpoch() > it.value()) {
        _artNegative.remove(fetchKey);
        return false;
    }
    return true;
}

void Service::artworkNegativeStore(const QString &fetchKey)
{
    if (_artNegative.size() > 1024)
        _artNegative.clear();
    _artNegative.insert(fetchKey, QDateTime::currentMSecsSinceEpoch() + 10 * 60 * 1000);
}

std::optional<QString> Service::localArtworkPath(const QString &uri) const
{
    const QString path = localPathFor(uri);
    if (path.isEmpty())
        return std::nullopt;
    const QFileInfo info(path);
    if (info.isFile() && isImagePath(path))
        return path;
    if (!info.isFile())
        return std::nullopt;
    const QString dir = info.absolutePath();
    static const QStringList stems = {QStringLiteral("cover"), QStringLiteral("folder"),
                                      QStringLiteral("album"), QStringLiteral("front"),
                                      QStringLiteral("albumart"), QStringLiteral("coverart")};
    static const QStringList exts = {QStringLiteral(".jpg"), QStringLiteral(".jpeg"),
                                     QStringLiteral(".png"), QStringLiteral(".webp"),
                                     QStringLiteral(".gif"), QStringLiteral(".avif")};
    for (const QString &stem : stems) {
        for (const QString &ext : exts) {
            const QString candidate = dir + QLatin1Char('/') + stem + ext;
            if (QFileInfo::exists(candidate))
                return candidate;
        }
    }
    return std::nullopt;
}

void Service::stepArtwork(const QString &uri, std::shared_ptr<ArtState> state, ArtBodyDone bodyDone)
{
    if (!state || state->finished)
        return;
    if (state->cancelled) {
        state->finished = true;
        bodyDone(false, {}, {}, {}, localError(QStringLiteral("cancelled")));
        return;
    }
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
                             std::chrono::steady_clock::now() - state->started)
                             .count();
    if (elapsed > 30000) {
        state->finished = true;
        bodyDone(false, {}, {}, {}, localError(QStringLiteral("Artwork download deadline exceeded")));
        return;
    }
    _client.execBinary(state->verb, {uri, QString::number(state->buffer.size())},
                       [this, uri, state, bodyDone](bool ok, const QByteArray &chunk,
                                                    qint64 total, const QString &chunkMime,
                                                    const Error &error) {
                           constexpr qint64 kMaxArtworkBytes = 32 * 1024 * 1024;
                           if (!ok) {
                               state->finished = true;
                               // albumart covers the common case; servers
                               // without it still serve the embedded
                               // picture through readpicture.
                               if (state->verb == QLatin1String("albumart") && state->buffer.isEmpty()
                                   && !state->cancelled) {
                                   state->verb = QStringLiteral("readpicture");
                                   state->finished = false;
                                   stepArtwork(uri, state, bodyDone);
                               } else {
                                   bodyDone(false, {}, {}, {}, error);
                               }
                               return;
                           }
                           if (!chunkMime.isEmpty())
                               state->mime = chunkMime;
                           if (total > kMaxArtworkBytes) {
                               state->finished = true;
                               bodyDone(false, {}, {}, {},
                                        localError(QStringLiteral("Artwork exceeds 32 MiB")));
                               return;
                           }
                           if (state->cancelled) {
                               state->finished = true;
                               bodyDone(false, {}, {}, {}, localError(QStringLiteral("cancelled")));
                               return;
                           }
                           // Enforce the cap on actually accumulated bytes,
                           // independent of the advertised total.
                           if (state->buffer.size() + chunk.size() > kMaxArtworkBytes) {
                               state->finished = true;
                               bodyDone(false, {}, {}, {},
                                        localError(QStringLiteral("Artwork exceeds 32 MiB")));
                               return;
                           }
                           state->buffer.append(chunk);
                           if (total == 0 && state->buffer.isEmpty()) {
                               state->finished = true;
                               bodyDone(false, {}, {}, {},
                                        localError(QStringLiteral("Artwork is empty")));
                               return;
                           }
                           if ((total >= 0 && state->buffer.size() >= total)
                               || (total < 0 && chunk.isEmpty())) {
                               if (total >= 0 && state->buffer.size() > total)
                                   state->buffer.resize(int(total));
                               state->finished = true;
                               const QByteArray data = state->buffer;
                               const QString mime = state->mime;
                               const QString verb = state->verb;
                               bodyDone(true, data, mime, verb, {});
                               return;
                           }
                           if (chunk.isEmpty()) {
                               state->finished = true;
                               bodyDone(false, {}, {}, {},
                                        localError(QStringLiteral("Artwork download stalled")));
                               return;
                           }
                           stepArtwork(uri, state, bodyDone);
                       });
}

void Service::fetchViaMpd(const QString &uri, std::shared_ptr<ArtState> state, ArtBodyDone bodyDone)
{
    _artStateRegistry.push_back(state);
    if (_artStateRegistry.size() > 4096)
        _artStateRegistry.removeIf([](const std::weak_ptr<ArtState> &w) { return w.expired(); });
    state->verb = QStringLiteral("albumart");
    stepArtwork(uri, std::move(state), std::move(bodyDone));
}

int Service::debugLiveArtStates()
{
    _artStateRegistry.removeIf([](const std::weak_ptr<ArtState> &w) { return w.expired(); });
    return int(_artStateRegistry.size());
}

void Service::debugSetCacheBudgets(qint64 maxBytes, int maxFiles, int triggerFiles)
{
    _cacheMaxBytes = maxBytes;
    _cacheMaxFiles = maxFiles;
    _cacheTriggerFiles = triggerFiles;
}

void Service::shutdownWorkers()
{
    if (_workersStopped)
        return;
    _workersStopped = true;
    _workersAlive.store(false);
    // Settle waiting publications as cancelled and drop their jobs (they
    // never started, so no byte accounting was taken for them).
    for (PubRequest &req : _pubWaitQueue) {
        delete req.job;
        auto it = _artFlights.find(req.fetchKey);
        if (it != _artFlights.end()) {
            ArtFlight *flight = it.value();
            const Error cancelled = localError(QStringLiteral("cancelled"));
            // completeFlight removes the flight and settles subscribers.
            completeFlight(flight, false, cancelled);
        }
    }
    _pubWaitQueue.clear();
    // Settle thumbnail subscribers; queued jobs are cleared below and
    // will not run, running jobs deliver into the (still alive) guard.
    for (auto it = _thumbFlights.begin(); it != _thumbFlights.end(); ++it) {
        const QString key = it.key();
        if (auto cancel = _jobCancels.value(QStringLiteral("thumb:") + key))
            cancel->store(true);
    }
    _interactivePool.clear();
    _bgPool.clear();
}

QString Service::recentPlaysPath() const
{
    return QFileInfo(cacheDirPath()).absolutePath() + QStringLiteral("/recently-played.json");
}

void Service::ensureRecentPlaysLoaded()
{
    if (_recentPlaysLoaded)
        return;
    _recentPlaysLoaded = true;
    QFile file(recentPlaysPath());
    if (!file.open(QIODevice::ReadOnly))
        return;
    const QJsonDocument doc = QJsonDocument::fromJson(file.readAll());
    if (!doc.isObject())
        return;
    for (const QJsonValue &value : doc.object().value(QStringLiteral("plays")).toArray()) {
        const QJsonObject o = value.toObject();
        PlayRecord rec;
        rec.file = o.value(QStringLiteral("file")).toString();
        rec.title = o.value(QStringLiteral("title")).toString();
        rec.artist = o.value(QStringLiteral("artist")).toString();
        rec.album = o.value(QStringLiteral("album")).toString();
        rec.albumArtist = o.value(QStringLiteral("albumArtist")).toString();
        rec.duration = o.value(QStringLiteral("duration")).toDouble(0);
        rec.playedAtMs = qint64(o.value(QStringLiteral("playedAt")).toDouble(0));
        if (!rec.file.isEmpty() && rec.playedAtMs > 0)
            _recentPlays.append(rec);
        if (_recentPlays.size() >= 50)
            break;
    }
}

void Service::persistRecentPlays()
{
    QJsonArray plays;
    for (const PlayRecord &rec : _recentPlays) {
        plays.append(QJsonObject{
            {QStringLiteral("file"), rec.file},
            {QStringLiteral("title"), rec.title},
            {QStringLiteral("artist"), rec.artist},
            {QStringLiteral("album"), rec.album},
            {QStringLiteral("albumArtist"), rec.albumArtist},
            {QStringLiteral("duration"), rec.duration},
            {QStringLiteral("playedAt"), double(rec.playedAtMs)},
        });
    }
    const QByteArray bytes = QJsonDocument(QJsonObject{{QStringLiteral("plays"), plays}})
                                 .toJson(QJsonDocument::Compact);
    const QString path = recentPlaysPath();
    struct SaveJob final : public FlaggedJob {
        QString path;
        QByteArray bytes;
        void run() override
        {
            if (isCancelled())
                return;
            QDir().mkpath(QFileInfo(path).absolutePath());
            QSaveFile file(path);
            if (file.open(QIODevice::WriteOnly) && file.write(bytes) == bytes.size())
                file.commit();
        }
    };
    auto *save = new SaveJob();
    save->path = path;
    save->bytes = bytes;
    save->cancel = std::make_shared<std::atomic<bool>>(false);
    _bgPool.start(save);
}

void Service::notePlayStart(const QJsonObject &snapshot)
{
    if (!snapshot.value(QStringLiteral("connected")).toBool(false))
        return;
    const QJsonObject status = snapshot.value(QStringLiteral("status")).toObject();
    if (status.value(QStringLiteral("state")).toString() != QLatin1String("play"))
        return;
    const double elapsed = status.value(QStringLiteral("elapsed")).toDouble(-1);
    if (elapsed < 0 || elapsed > 10.0)
        return; // only observe genuine starts, not mid-song snapshots/reconnects
    const QJsonObject song = snapshot.value(QStringLiteral("currentSong")).toObject();
    const QString file = song.value(QStringLiteral("file")).toString();
    if (file.isEmpty())
        return;
    const QString key = file + QLatin1Char('|')
        + QString::number(qint64(status.value(QStringLiteral("songid")).toDouble(-1)));
    if (key == _lastPlayKey)
        return;
    _lastPlayKey = key;
    ensureRecentPlaysLoaded();
    PlayRecord rec;
    rec.file = file;
    rec.title = song.value(QStringLiteral("title")).toString();
    rec.artist = song.value(QStringLiteral("artist")).toString();
    if (rec.artist.isEmpty())
        rec.artist = song.value(QStringLiteral("albumArtist")).toString();
    rec.album = song.value(QStringLiteral("album")).toString();
    rec.albumArtist = song.value(QStringLiteral("albumArtist")).toString();
    rec.duration = song.value(QStringLiteral("duration")).toDouble(0);
    rec.playedAtMs = QDateTime::currentMSecsSinceEpoch();
    _recentPlays.removeIf([&file](const PlayRecord &r) { return r.file == file; });
    _recentPlays.prepend(rec);
    while (_recentPlays.size() > 50)
        _recentPlays.removeLast();
    _recentSaveTimer.start();
}

void Service::cacheMaintenance()
{
    if (_cacheSwept)
        return;
    _cacheSwept = true;
    struct SweepJob final : public FlaggedJob {
        QString root;
        qint64 maxBytes = 512 * 1024 * 1024;
        int maxFiles = 20000;
        void run() override
        {
            if (isCancelled())
                return;
            const QString v2 = root + QStringLiteral("/v2");
            // Abandoned staging files (temp publications/thumbs) older
            // than an hour are removed first; live publications use
            // fresh temp names and are never matched by age.
            const QDateTime cutoff = QDateTime::currentDateTime().addSecs(-3600);
            for (const QString &sub : {v2, v2 + QStringLiteral("/thumbs"), v2 + QStringLiteral("/banners")}) {
                QDir d(sub);
                if (!d.exists())
                    continue;
                for (const QFileInfo &info : d.entryInfoList(QDir::Files)) {
                    if (info.fileName().contains(QStringLiteral(".tmp"))
                        && info.lastModified() < cutoff)
                        QFile::remove(info.absoluteFilePath());
                }
            }
            QDir dir(v2);
            if (!dir.exists())
                return;
            QFileInfoList entries = dir.entryInfoList(QDir::Files);
            entries += QDir(v2 + QStringLiteral("/banners")).entryInfoList(QDir::Files);
            qint64 totalBytes = 0;
            for (const QFileInfo &info : entries)
                totalBytes += info.size();
            const qint64 kMaxBytes = maxBytes;
            const int kMaxFiles = maxFiles;
            if (totalBytes <= kMaxBytes && entries.size() <= kMaxFiles)
                return;
            QFileInfoList sorted = entries;
            std::sort(sorted.begin(), sorted.end(),
                      [](const QFileInfo &a, const QFileInfo &b) {
                          return a.lastModified() < b.lastModified();
                      });
            int remaining = sorted.size();
            for (const QFileInfo &info : sorted) {
                if (totalBytes <= kMaxBytes && remaining <= kMaxFiles)
                    break;
                if (QFile::remove(info.absoluteFilePath())) {
                    totalBytes -= info.size();
                    remaining--;
                }
            }
        }
    };
    auto *sweep = new SweepJob();
    sweep->root = cacheDirPath();
    sweep->maxBytes = _cacheMaxBytes;
    sweep->maxFiles = _cacheMaxFiles;
    sweep->cancel = std::make_shared<std::atomic<bool>>(false);
    _bgPool.start(sweep);
}

void Service::pumpPubQueue()
{
    while (!_pubWaitQueue.isEmpty()) {
        PubRequest &head = _pubWaitQueue.first();
        const qint64 kMaxPubBytes = 64 * 1024 * 1024;
        if (_pubInFlightBytes > 0 && _pubInFlightBytes + head.bytes > kMaxPubBytes)
            break;
        _pubInFlightBytes += head.bytes;
        QRunnable *job = head.job;
        const bool priority = head.priority;
        _pubWaitQueue.removeFirst();
        if (priority)
            _interactivePool.start(job);
        else
            _bgPool.start(job);
    }
}

void Service::ensureThumbnail(const QString &srcPath, const QString &identityKey, int edge,
                              bool priority, ThumbDone callback)
{
    if (edge <= 0 || srcPath.isEmpty()) {
        if (callback)
            callback(false, srcPath, {});
        return;
    }
    if (!_thumbFlights.contains(identityKey + QLatin1Char('|') + QString::number(edge))
        && _thumbFlights.size() >= 256) {
        if (callback)
            callback(false, QString(), QStringLiteral("busy"));
        return;
    }
    const QString thumbKey = identityKey + QLatin1Char('|') + QString::number(edge);
    const QString dirPath = cacheDirV2() + QStringLiteral("/thumbs");
    const QString outPath = dirPath + QLatin1Char('/') + sha1Hex(thumbKey) + QStringLiteral(".jpg");

    auto &subs = _thumbFlights[thumbKey];
    subs.push_back(callback);
    if (subs.size() > 1)
        return; // a generation job for this thumbnail is already running

    if (!vb::image::available()) {
        auto done = _thumbFlights.take(thumbKey);
        for (auto &cb : done)
            if (cb) cb(false, srcPath, {});
        return;
    }

    auto cancel = std::make_shared<std::atomic<bool>>(false);
    _jobCancels.insert(QStringLiteral("thumb:") + thumbKey, cancel);
    QPointer<Service> guard(this);
    struct Job final : public FlaggedJob {
        QString src;
        QString out;
        QString tmpOut;
        int edge = 0;
        QPointer<Service> guard;
        QString thumbKey;
        void run() override
        {
            if (isCancelled()) {
                deliverToGuard(false, src, {});
                return;
            }
            QDir().mkpath(QFileInfo(tmpOut).absolutePath());
            QString error;
            bool ok = false;
            // Decode-safety gate on the source itself: an oversized or
            // undecodable original must never fall back to the frontend
            // decoder. 36 MP bounds worst-case decoded memory to roughly
            // 144 MB at 4 bytes/px while covering hi-res scans
            // (6000x6000); beyond that the bounded error wins.
            vb::image::Info srcInfo;
            const bool srcProbeOk = vb::image::probe(src, &srcInfo, &error) && srcInfo.width > 0;
            if (!srcProbeOk) {
                deliverToGuard(false, QString(), QStringLiteral("Artwork image corrupt"));
                return;
            }
            if (qint64(srcInfo.width) * qint64(srcInfo.height) > 36000000LL) {
                deliverToGuard(false, QString(), QStringLiteral("Artwork image too large"));
                return;
            }
            // Validate an existing thumbnail by probing; regenerate when
            // missing or undecodable. Publish via temp+rename so readers
            // never see a partial file.
            const QFileInfo existing(out);
            if (existing.isFile() && existing.size() > 0) {
                vb::image::Info info;
                if (vb::image::probe(out, &info, &error) && info.width > 0) {
                    ok = true;
                    deliverToGuard(true, out, {});
                    return;
                }
                QFile::remove(out);
            }
            ok = vb::image::thumbnail(src, edge, tmpOut, 82, &error);
            if (ok) {
                QFile::remove(out);
                ok = QFile::rename(tmpOut, out);
            } else {
                QFile::remove(tmpOut);
            }
            // Source probed sound and bounded: a thumbnail failure here is
            // transient/encode-side, so the (bounded) original is a safe
            // fallback for the frontend's scaled decode.
            deliverToGuard(ok, ok ? out : src, {});
        }
        void deliverToGuard(bool ok, const QString &result, const QString &fatalReason)
        {
            const QString key = thumbKey;
            QPointer<Service> g = guard;
            QObject *target = g.data();
            if (!target)
                return;
            QMetaObject::invokeMethod(target, [g, key, ok, result, fatalReason] {
                if (!g)
                    return;
                g->_jobCancels.remove(QStringLiteral("thumb:") + key);
                const auto subs = g->_thumbFlights.take(key);
                for (const auto &cb : subs)
                    if (cb) cb(ok, result, fatalReason);
            }, Qt::QueuedConnection);
        }
    };
    auto *job = new Job();
    job->src = srcPath;
    job->out = outPath;
    job->tmpOut = outPath + QStringLiteral(".tmp");
    job->edge = edge;
    job->guard = guard;
    job->thumbKey = thumbKey;
    job->cancel = cancel;
    if (priority)
        _interactivePool.start(job);
    else
        _bgPool.start(job);
}

void Service::completeFlight(ArtFlight *flight, bool ok, const Error &error)
{
    const QList<ArtSubscriber> subs = flight->subs;
    const QString fetchKey = flight->fetchKey;
    const QString path = flight->path;
    const QString source = flight->source;
    const QString mime = flight->mime;
    const double size = flight->size;
    const QString uri = flight->uri;
    _artFlights.remove(fetchKey);
    for (auto it = _artRequestKeys.begin(); it != _artRequestKeys.end(); ) {
        if (it.value() == fetchKey)
            it = _artRequestKeys.erase(it);
        else
            ++it;
    }
    delete flight;
    for (const ArtSubscriber &sub : subs) {
        if (!sub.done)
            continue;
        if (!ok) {
            sub.done(false, {}, error);
            continue;
        }
        if (sub.edge <= 0) {
            sub.done(true,
                     QJsonObject{{QStringLiteral("path"), path},
                                 {QStringLiteral("thumbPath"), path},
                                 {QStringLiteral("uri"), uri},
                                 {QStringLiteral("source"), source},
                                 {QStringLiteral("mime"), mime},
                                 {QStringLiteral("size"), size}},
                     {});
            continue;
        }
        QString identity = artworkIdentity(uri);
        if (source == QLatin1String("local")) {
            const QFileInfo li(path);
            identity = sha1Hex(path + QLatin1Char('|') + QString::number(li.lastModified().toMSecsSinceEpoch())
                               + QLatin1Char('|') + QString::number(li.size()));
        }
        ensureThumbnail(path, identity, sub.edge, sub.priority,
                        [sub, path, uri, source, mime, size](bool thumbOk, const QString &thumb,
                                                             const QString &fatalReason) {
                            if (thumb.isEmpty()) {
                                // Oversized/corrupt source: never hand the
                                // original to the frontend decoder.
                                sub.done(false, {},
                                         localError(fatalReason.isEmpty()
                                                        ? QStringLiteral("Artwork image too large or corrupt")
                                                        : fatalReason));
                                return;
                            }
                            sub.done(true,
                                     QJsonObject{{QStringLiteral("path"), path},
                                                 {QStringLiteral("thumbPath"), thumbOk ? thumb : path},
                                                 {QStringLiteral("uri"), uri},
                                                 {QStringLiteral("source"), source},
                                                 {QStringLiteral("mime"), mime},
                                                 {QStringLiteral("size"), size}},
                                     {});
                        });
    }
}

void Service::failFlight(ArtFlight *flight, const Error &error, bool definitiveAbsence)
{
    if (definitiveAbsence)
        artworkNegativeStore(flight->fetchKey);
    completeFlight(flight, false, error);
}

void Service::cancelArtFlight(const QString &requestKey)
{
    const auto it = _artRequestKeys.constFind(requestKey);
    if (it == _artRequestKeys.constEnd())
        return;
    const QString fetchKey = it.value();
    _artRequestKeys.remove(requestKey);
    auto fit = _artFlights.find(fetchKey);
    if (fit == _artFlights.end())
        return;
    ArtFlight *flight = fit.value();
    if (flight->state)
        flight->state->cancelled = true;
    for (int i = _pubWaitQueue.size() - 1; i >= 0; --i) {
        if (_pubWaitQueue.at(i).fetchKey == fetchKey) {
            delete _pubWaitQueue.at(i).job;
            _pubWaitQueue.removeAt(i);
        }
    }
    for (const ArtSubscriber &sub : flight->subs) {
        if (sub.requestKey == requestKey && sub.edge > 0) {
            if (auto flag = _jobCancels.value(
                    QStringLiteral("thumb:") + fetchKey + QLatin1Char('|') + QString::number(sub.edge)))
                flag->store(true);
        }
    }
    // Settle only subscribers carrying this requestKey; others continue.
    QList<ArtSubscriber> kept;
    QList<ArtSubscriber> dropped;
    for (const ArtSubscriber &sub : flight->subs) {
        if (sub.requestKey == requestKey)
            dropped.append(sub);
        else
            kept.append(sub);
    }
    flight->subs = kept;
    const Error cancelled = localError(QStringLiteral("cancelled"));
    for (const ArtSubscriber &sub : dropped) {
        if (sub.done)
            sub.done(false, {}, cancelled);
    }
    if (flight->subs.isEmpty() && !flight->resolved) {
        // Nobody waits: cancel the transfer outright (state flag stops the
        // chunk loop at the next callback; the flight record is dropped
        // when the terminal callback arrives or immediately if idle).
        if (!flight->state || flight->state->finished) {
            _artFlights.remove(fetchKey);
            delete flight;
        }
    }
}

void Service::requestArtwork(const QString &uri, int edge, bool priority, bool fresh,
                             const QString &requestKey, ArtworkDone done)
{
    if (uri.isEmpty()) {
        done(false, {}, localError(QStringLiteral("Artwork needs a track URI")));
        return;
    }
    if (_artworkMode == QLatin1String("off")) {
        done(false, {}, localError(QStringLiteral("Artwork is disabled in settings")));
        return;
    }
    cacheMaintenance();
    if (_cacheBytesSinceSweep > 64 * 1024 * 1024 || _cacheFilesSinceSweep > _cacheTriggerFiles) {
        _cacheBytesSinceSweep = 0;
        _cacheFilesSinceSweep = 0;
        _cacheSwept = false;
        cacheMaintenance();
    }
    const QString fetchKey = artworkIdentity(uri);
    const QString flightKey = fetchKey;

    auto fit = _artFlights.find(flightKey);
    if (fit != _artFlights.end()) {
        if (fit.value()->subs.size() >= 64) {
            done(false, {}, localError(QStringLiteral("busy")));
            return;
        }
        fit.value()->subs.append(ArtSubscriber{std::move(done), edge, priority, requestKey});
        if (!requestKey.isEmpty())
            _artRequestKeys.insert(requestKey, flightKey);
        return;
    }

    if (!fresh && artworkNegativeHit(fetchKey)) {
        // The negative entry means "server said no art" — local art may
        // still exist. Serve it without a server round trip.
        if (const std::optional<QString> local = localArtworkPath(uri)) {
            const QFileInfo info(*local);
            auto *flight = new ArtFlight();
            flight->fetchKey = flightKey;
            flight->uri = uri;
            flight->resolved = true;
            flight->path = *local;
            flight->source = QStringLiteral("local");
            flight->size = double(info.size());
            flight->subs.append(ArtSubscriber{std::move(done), edge, priority, requestKey});
            completeFlight(flight, true, {});
            return;
        }
        done(false, {}, localError(QStringLiteral("No artwork available")));
        return;
    }

    auto *flight = new ArtFlight();
    flight->fetchKey = flightKey;
    flight->uri = uri;
    flight->subs.append(ArtSubscriber{std::move(done), edge, priority, requestKey});
    _artFlights.insert(flightKey, flight);
    if (!requestKey.isEmpty())
        _artRequestKeys.insert(requestKey, flightKey);

    if (!fresh) {
        // Local-first checks the local source before any remote cache.
        if (_artworkMode == QLatin1String("local-first") && tryLocalAfterFetch(flight))
            return;
        const QString cached = artworkCacheProbe(fetchKey);
        if (!cached.isEmpty()) {
            const QFileInfo info(cached);
            flight->resolved = true;
            flight->path = cached;
            flight->source = QStringLiteral("cache");
            flight->size = double(info.size());
            completeFlight(flight, true, {});
            return;
        }
        // Local before network in both modes: a music-directory file is
        // served in place instead of being transferred over MPD and
        // copied into the cache. (Cache probe above already ran, so
        // previously fetched remote art still wins over local files.)
        if (tryLocalAfterFetch(flight))
            return;
    } else {
        // Fresh fetch: evict probed cache files first (frontend decode
        // recovery), then refetch. Bounded: caller retries once.
        for (const QString &ext : artworkExtensions())
            QFile::remove(cacheDirV2() + QLatin1Char('/') + fetchKey + QLatin1Char('.') + ext);
    }
    if (_artworkMode == QLatin1String("local-first") && tryLocalAfterFetch(flight))
        return;

    auto state = std::make_shared<ArtState>();
    flight->state = state;
    fetchViaMpd(uri, state,
                [this, flight](bool ok, const QByteArray &data, const QString &mime,
                               const QString &source, const Error &error) {
                    if (ok) {
                        // Publication (atomic write + thumbs) runs in a
                        // worker; bytes move by value into the job.
                        const QString fetchKeyInner = flight->fetchKey;
                        const QByteArray bytes = data;
                        QPointer<Service> guard(this);
                        struct PubJob final : public FlaggedJob {
                            QString fetchKey;
                            QString uri;
                            QByteArray bytes;
                            QString mime;
                            QString source;
                            QString dirPath;
                            QPointer<Service> guard;
                            void run() override
                            {
                                if (isCancelled())
                                    return;
                                QDir().mkpath(dirPath);
                                const QString ext = sniffExtension(bytes, mime);
                                const QString path =
                                    dirPath + QLatin1Char('/') + fetchKey + QLatin1Char('.') + ext;
                                bool stored = false;
                                QString finalPath;
                                {
                                    QSaveFile file(path);
                                    if (file.open(QIODevice::WriteOnly)
                                        && file.write(bytes) == bytes.size() && file.commit()) {
                                        stored = true;
                                        finalPath = path;
                                    }
                                }
                                int outcome = stored ? 0 : 1; // 0 ok, 1 corrupt/store-fail, 2 oversized
                                if (stored) {
                                    vb::image::Info info;
                                    QString probeError;
                                    const bool probeOk =
                                        vb::image::probe(finalPath, &info, &probeError) && info.width > 0;
                                    if (!probeOk) {
                                        QFile::remove(finalPath);
                                        outcome = 1;
                                    } else if (qint64(info.width) * qint64(info.height) > 36000000LL) {
                                        QFile::remove(finalPath);
                                        outcome = 2;
                                    }
                                }
                                const bool okk = outcome == 0;
                                const int outcomeValue = outcome;
                                QPointer<Service> g = guard;
                                const QString pp = finalPath;
                                const QByteArray bb = bytes;
                                const QString mm = mime;
                                const QString ss = source;
                                const QString fk = fetchKey;
                                const QString uu = uri;
                                QMetaObject::invokeMethod(g.data(),
                                                          [g, fk, okk, outcomeValue, pp, bb, mm, ss, uu] {
                                                              if (!g)
                                                                  return;
                                                              g->_pubInFlightBytes -= bb.size();
                                                              if (g->_pubInFlightBytes < 0)
                                                                  g->_pubInFlightBytes = 0;
                                                              g->pumpPubQueue();
                                                              auto it = g->_artFlights.find(fk);
                                                              if (it == g->_artFlights.end())
                                                                  return;
                                                              ArtFlight *fl = it.value();
                                                              if (okk) {
                                                                  g->_cacheBytesSinceSweep += bb.size();
                                                                  g->_cacheFilesSinceSweep++;
                                                                  fl->resolved = true;
                                                                  fl->path = pp;
                                                                  fl->source = ss;
                                                                  fl->mime = mm;
                                                                  fl->size = double(bb.size());
                                                                  g->completeFlight(fl, true, {});
                                                              } else if (outcomeValue == 2) {
                                                                  if (!g->tryLocalAfterFetch(fl))
                                                                      g->failFlight(fl, localError(QStringLiteral("Artwork image too large")), true);
                                                              } else if (!g->tryLocalAfterFetch(fl)) {
                                                                  g->failFlight(fl, localError(QStringLiteral("Artwork image corrupt")), false);
                                                              }
                                                          },
                                                          Qt::QueuedConnection);
                            }
                        };
                        auto *pub = new PubJob();
                        pub->fetchKey = fetchKeyInner;
                        pub->uri = flight->uri;
                        pub->bytes = bytes;
                        pub->mime = mime;
                        pub->source = source;
                        pub->dirPath = cacheDirV2();
                        pub->guard = guard;
                        pub->cancel = std::make_shared<std::atomic<bool>>(false);
                        const bool anyPriority =
                            std::any_of(flight->subs.begin(), flight->subs.end(),
                                        [](const ArtSubscriber &s) { return s.priority; });
                        if (_pubWaitQueue.size() >= 32) {
                            delete pub;
                            failFlight(flight, localError(QStringLiteral("busy")), false);
                            return;
                        }
                        _pubWaitQueue.append(PubRequest{pub, fetchKeyInner, bytes.size(), anyPriority});
                        pumpPubQueue();
                        return;
                    }
                    // Fetch failed: local fallback (mpd-first), else fail.
                    // Definitive absence = server ACK (code >= 0).
                    const bool definitive = error.code >= 0;
                    if (!tryLocalAfterFetch(flight))
                        failFlight(flight, error.valid ? error
                                                       : localError(QStringLiteral("No artwork available")),
                                   definitive);
                });
}

// Helper used by the publication job completion (defined out-of-line to
// keep the lambda above readable): local fallback after a failed store.
bool Service::tryLocalAfterFetch(ArtFlight *flight)
{
    if (const std::optional<QString> local = localArtworkPath(flight->uri)) {
        const QFileInfo info(*local);
        flight->resolved = true;
        flight->path = *local;
        flight->source = QStringLiteral("local");
        flight->size = double(info.size());
        completeFlight(flight, true, {});
        return true;
    }
    return false;
}

// --- artist banners (fanart.tv) ---------------------------------------------
//
// Provider contract: fanart.tv /v3.2/music/{mbid} needs a user-supplied
// API key (never embedded, never logged); name-only artists resolve via
// MusicBrainz search with an exact-match guard. All banner HTTP runs
// through one gate (serialized, spaced; MusicBrainz >=1.1 s apart) and
// never touches the MPD lanes. Positive results persist under
// v2/banners/; definitive absence is negatively cached in memory;
// transport/429/cancel failures never are.

QString Service::bannersDirPath() const
{
    return cacheDirV2() + QStringLiteral("/banners");
}

QString Service::bannerCacheProbe(const QString &identity) const
{
    const QString dirPath = bannersDirPath();
    const QString base = sha1Hex(identity);
    for (const QString &ext : artworkExtensions()) {
        const QString candidate = dirPath + QLatin1Char('/') + base + QLatin1Char('.') + ext;
        const QFileInfo info(candidate);
        if (info.isFile() && info.size() > 0)
            return candidate;
    }
    return QString();
}

void Service::acquireBannerSlot(std::function<void()> task, bool musicBrainz)
{
    _bannerHttpQueue.append({std::move(task), musicBrainz});
    pumpBannerHttpQueue();
}

void Service::pumpBannerHttpQueue()
{
    if (_bannerHttpBusy || _bannerHttpQueue.isEmpty())
        return;
    auto &head = _bannerHttpQueue.first();
    const qint64 now = QDateTime::currentMSecsSinceEpoch();
    const qint64 earliest = head.second ? _lastMbCallMs + 1100 : _bannerNextAllowedMs;
    if (now < earliest) {
        _bannerGateTimer.start(int(earliest - now));
        return;
    }
    auto task = std::move(head.first);
    const bool isMb = head.second;
    _bannerHttpQueue.removeFirst();
    _bannerHttpBusy = true;
    if (isMb)
        _lastMbCallMs = now;
    _bannerNextAllowedMs = now + 350;
    task();
}

void Service::releaseBannerSlot()
{
    _bannerHttpBusy = false;
    pumpBannerHttpQueue();
}

void Service::bannerHttpGet(const std::shared_ptr<BannerFlight> &flight, const QUrl &url,
                            const QList<QPair<QString, QString>> &headers, qint64 capBytes,
                            std::function<void(bool, int, const QByteArray &, int)> done)
{
    QNetworkRequest request(url);
    request.setRawHeader("User-Agent", "vibranium-mpd-player/1.0");
    for (const auto &header : headers)
        request.setRawHeader(header.first.toUtf8(), header.second.toUtf8());
    QNetworkReply *reply = _net.get(request);
    flight->httpReply = reply;
    QTimer::singleShot(15000, reply, &QNetworkReply::abort);
    auto body = std::make_shared<QByteArray>();
    auto tooLarge = std::make_shared<bool>(false);
    connect(reply, &QNetworkReply::readyRead, this, [reply, body, tooLarge, capBytes] {
        if (*tooLarge)
            return;
        QByteArray chunk = reply->read(64 * 1024);
        if (body->size() + chunk.size() > capBytes) {
            *tooLarge = true;
            reply->abort();
            return;
        }
        body->append(chunk);
    });
    connect(reply, &QNetworkReply::finished, this,
            [this, flight, reply, body, tooLarge, done] {
                if (flight->httpReply == reply)
                    flight->httpReply = nullptr;
                const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
                int retryAfter = 0;
                const QByteArray ra = reply->rawHeader("Retry-After");
                if (!ra.isEmpty())
                    retryAfter = ra.toInt();
                const bool transportOk =
                    reply->error() == QNetworkReply::NoError && !*tooLarge;
                reply->deleteLater();
                releaseBannerSlot();
                done(transportOk, status, *body, retryAfter);
            });
}

void Service::completeBannerFlight(const std::shared_ptr<BannerFlight> &flight, bool ok,
                                   const QJsonObject &result, const Error &error)
{
    const QList<ArtSubscriber> subs = flight->subs;
    _bannerFlights.remove(flight->identity);
    for (const QString &key : _bannerRequestKeys.keys())
        if (_bannerRequestKeys.value(key) == flight->identity)
            _bannerRequestKeys.remove(key);
    for (const ArtSubscriber &sub : subs) {
        if (!sub.done)
            continue;
        if (!ok) {
            sub.done(false, {}, error);
            continue;
        }
        if (sub.edge <= 0) {
            sub.done(true, result, {});
            continue;
        }
        const QString path = result.value(QStringLiteral("path")).toString();
        ensureThumbnail(path, QStringLiteral("banner:") + flight->identity, sub.edge, sub.priority,
                        [sub, result](bool thumbOk, const QString &thumb, const QString &fatalReason) {
                            if (thumb.isEmpty()) {
                                sub.done(false, {},
                                         localError(fatalReason.isEmpty()
                                                        ? QStringLiteral("Artist banner image too large or corrupt")
                                                        : fatalReason));
                                return;
                            }
                            QJsonObject out = result;
                            out.insert(QStringLiteral("thumbPath"), thumbOk ? thumb : result.value(QStringLiteral("path")).toString());
                            sub.done(true, out, {});
                        });
    }
}

void Service::failBannerFlight(const std::shared_ptr<BannerFlight> &flight, const Error &error,
                               bool definitiveAbsence)
{
    if (definitiveAbsence)
        artworkNegativeStore(QStringLiteral("banner:") + flight->identity);
    completeBannerFlight(flight, false, {}, error);
}

void Service::cancelBannerFlight(const QString &requestKey)
{
    const auto it = _bannerRequestKeys.constFind(requestKey);
    if (it == _bannerRequestKeys.constEnd())
        return;
    const QString identity = it.value();
    _bannerRequestKeys.remove(requestKey);
    auto fit = _bannerFlights.find(identity);
    if (fit == _bannerFlights.end())
        return;
    auto flight = fit.value();
    flight->cancelled = true;
    QList<ArtSubscriber> kept;
    QList<ArtSubscriber> dropped;
    for (const ArtSubscriber &sub : flight->subs) {
        if (sub.requestKey == requestKey)
            dropped.append(sub);
        else
            kept.append(sub);
    }
    flight->subs = kept;
    const Error cancelled = localError(QStringLiteral("cancelled"));
    for (const ArtSubscriber &sub : dropped)
        if (sub.done)
            sub.done(false, {}, cancelled);
    if (flight->subs.isEmpty()) {
        if (flight->httpReply)
            flight->httpReply->abort();
        // Terminal now: removes the flight so later requests for this
        // identity start fresh instead of attaching to a dead flight.
        // Late stage callbacks bail on `cancelled` without re-settling.
        completeBannerFlight(flight, false, {}, cancelled);
    }
}

void Service::bannerStageMusicBrainz(const std::shared_ptr<BannerFlight> &flight)
{
    auto start = [this, flight] {
        if (flight->cancelled) {
            releaseBannerSlot();
            return;
        }
        QUrl url(_mbBaseUrl + QStringLiteral("/artist/"));
        QUrlQuery query;
        query.addQueryItem(QStringLiteral("query"),
                           QStringLiteral("artist:\"%1\"").arg(flight->artist));
        query.addQueryItem(QStringLiteral("fmt"), QStringLiteral("json"));
        query.addQueryItem(QStringLiteral("limit"), QStringLiteral("10"));
        url.setQuery(query);
        bannerHttpGet(flight, url, {}, 1024 * 1024,
                      [this, flight](bool transportOk, int status, const QByteArray &body, int) {
                          if (flight->cancelled)
                              return;
                          if (!transportOk || status != 200) {
                              failBannerFlight(flight, localError(QStringLiteral("Artist lookup failed")), false);
                              return;
                          }
                          const QJsonDocument doc = QJsonDocument::fromJson(body);
                          const QJsonArray artists = doc.object().value(QStringLiteral("artists")).toArray();
                          const QString wanted = normalizeArtistName(flight->artist);
                          QString foundMbid;
                          int exactMatches = 0;
                          for (const QJsonValue &value : artists) {
                              const QJsonObject entry = value.toObject();
                              if (normalizeArtistName(entry.value(QStringLiteral("name")).toString()) == wanted) {
                                  exactMatches++;
                                  foundMbid = entry.value(QStringLiteral("id")).toString();
                              }
                          }
                          if (exactMatches != 1 || !validMbid(foundMbid)) {
                              failBannerFlight(flight, localError(QStringLiteral("No unambiguous artist match")), true);
                              return;
                          }
                          flight->mbid = foundMbid;
                          if (_bannerMbidByName.size() > 1024)
                              _bannerMbidByName.clear();
                          _bannerMbidByName.insert(normalizeArtistName(flight->artist),
                                                   foundMbid.toLower());
                          const QString newIdentity = flight->provider + QStringLiteral("|mbid:") + foundMbid.toLower();
                          // A previous visit may have cached under the mbid
                          // identity: serve it without provider calls.
                          if (const QString cached = bannerCacheProbe(newIdentity); !cached.isEmpty()) {
                              const QFileInfo info(cached);
                              for (auto it = _bannerRequestKeys.begin()
                                   ; it != _bannerRequestKeys.end(); ++it)
                                  if (it.value() == flight->identity)
                                      it.value() = newIdentity;
                              _bannerFlights.remove(flight->identity);
                              flight->identity = newIdentity;
                              _bannerFlights.insert(flight->identity, flight);
                              QJsonObject result{
                                  {QStringLiteral("path"), cached},
                                  {QStringLiteral("thumbPath"), cached},
                                  {QStringLiteral("provider"), QStringLiteral("fanart.tv")},
                                  {QStringLiteral("artist"), flight->artist},
                                  {QStringLiteral("mbid"), foundMbid},
                                  {QStringLiteral("size"), double(info.size())},
                              };
                              completeBannerFlight(flight, true, result, {});
                              return;
                          }
                          for (auto it = _bannerRequestKeys.begin(); it != _bannerRequestKeys.end(); ++it)
                              if (it.value() == flight->identity)
                                  it.value() = newIdentity;
                          _bannerFlights.remove(flight->identity);
                          flight->identity = newIdentity;
                          _bannerFlights.insert(flight->identity, flight);
                          bannerStageFanart(flight);
                      });
    };
    acquireBannerSlot(std::move(start), true);
}

void Service::bannerStageFanart(const std::shared_ptr<BannerFlight> &flight)
{
    auto start = [this, flight] {
        if (flight->cancelled) {
            releaseBannerSlot();
            return;
        }
        const QUrl url(QStringLiteral("%1/music/%2").arg(_fanartBaseUrl, flight->mbid));
        bannerHttpGet(flight, url, {{QStringLiteral("api-key"), _fanartApiKey}}, 1024 * 1024,
                      [this, flight](bool transportOk, int status, const QByteArray &body,
                                     int retryAfterSec) {
                          if (flight->cancelled)
                              return;
                          if (status == 429 && flight->retries429 < 2) {
                              flight->retries429++;
                              const int delayMs = qBound(1, retryAfterSec, 60) * 1000;
                              QTimer::singleShot(delayMs, this,
                                                  [this, flight] { bannerStageFanart(flight); });
                              return;
                          }
                          if (status == 401 || status == 403) {
                              failBannerFlight(flight,
                                               localError(QStringLiteral("fanart.tv API key rejected")), false);
                              return;
                          }
                          if (!transportOk || status != 200) {
                              if (status == 404) {
                                  failBannerFlight(flight, localError(QStringLiteral("No artist banner available")), true);
                              } else {
                                  failBannerFlight(flight, localError(QStringLiteral("Artist banner lookup failed")), false);
                              }
                              return;
                          }
                          const QJsonDocument doc = QJsonDocument::fromJson(body);
                          const QJsonObject root = doc.object();
                          auto pickUrl = [&root](const QString &field) {
                              const QJsonArray items = root.value(field).toArray();
                              QString bestUrl;
                              int bestLikes = -1;
                              qint64 bestWidth = -1;
                              for (const QJsonValue &item : items) {
                                  const QJsonObject o = item.toObject();
                                  const QString candidateUrl = o.value(QStringLiteral("url")).toString();
                                  if (candidateUrl.isEmpty())
                                      continue;
                                  const int likes = o.value(QStringLiteral("likes")).toString().toInt();
                                  const qint64 width = o.value(QStringLiteral("width")).toString().toLongLong();
                                  if (likes > bestLikes || (likes == bestLikes && width > bestWidth)) {
                                      bestLikes = likes;
                                      bestWidth = width;
                                      bestUrl = candidateUrl;
                                  }
                              }
                              return bestUrl;
                          };
                          QString imageUrl = pickUrl(QStringLiteral("artistbackground"));
                          if (imageUrl.isEmpty())
                              imageUrl = pickUrl(QStringLiteral("musicbanner"));
                          if (imageUrl.isEmpty()) {
                              failBannerFlight(flight, localError(QStringLiteral("No artist banner available")), true);
                              return;
                          }
                          bannerStageDownload(flight, imageUrl);
                      });
    };
    acquireBannerSlot(std::move(start), false);
}


void Service::bannerStageAudioDb(const std::shared_ptr<BannerFlight> &flight, bool byMbid)
{
    auto start = [this, flight, byMbid] {
        if (flight->cancelled) {
            releaseBannerSlot();
            return;
        }
        QUrl url;
        if (byMbid) {
            url = QUrl(QStringLiteral("%1/artist-mb.php?i=%2").arg(_audiodbBaseUrl, flight->mbid));
        } else {
            QUrlQuery query;
            query.addQueryItem(QStringLiteral("s"), flight->artist);
            url = QUrl(_audiodbBaseUrl + QStringLiteral("/search.php"));
            url.setQuery(query);
        }
        bannerHttpGet(flight, url, {}, 1024 * 1024,
                      [this, flight, byMbid](bool transportOk, int status, const QByteArray &body, int) {
                          if (flight->cancelled)
                              return;
                          if (!transportOk || status != 200) {
                              failBannerFlight(flight, localError(QStringLiteral("Artist banner lookup failed")), false);
                              return;
                          }
                          const QJsonDocument doc = QJsonDocument::fromJson(body);
                          const QJsonArray artists = doc.object().value(QStringLiteral("artists")).toArray();
                          const QJsonObject entry = artists.isEmpty() ? QJsonObject{} : artists.first().toObject();
                          if (entry.isEmpty()) {
                              failBannerFlight(flight, localError(QStringLiteral("No artist banner available")), true);
                              return;
                          }
                          const QString wanted = normalizeArtistName(flight->artist);
                          const QString foundName = entry.value(QStringLiteral("strArtist")).toString();
                          const QString foundMbid = entry.value(QStringLiteral("strMusicBrainzID")).toString();
                          if (byMbid) {
                              // MBID lookup must echo the same MBID when the
                              // provider reports one; a mismatch means the
                              // record is not the artist we asked for.
                              if (!foundMbid.isEmpty() && validMbid(foundMbid)
                                  && foundMbid.compare(flight->mbid, Qt::CaseInsensitive) != 0) {
                                  failBannerFlight(flight, localError(QStringLiteral("No unambiguous artist match")), true);
                                  return;
                              }
                          } else {
                              // Name search (free tier returns at most one):
                              // accept only an exact normalized-name match.
                              if (normalizeArtistName(foundName) != wanted) {
                                  failBannerFlight(flight, localError(QStringLiteral("No unambiguous artist match")), true);
                                  return;
                              }
                              if (validMbid(foundMbid)) {
                                  if (_bannerMbidByName.size() > 1024)
                                      _bannerMbidByName.clear();
                                  _bannerMbidByName.insert(wanted, foundMbid.toLower());
                                  flight->mbid = foundMbid.toLower();
                                  const QString newIdentity = flight->provider + QStringLiteral("|mbid:") + flight->mbid;
                                  for (auto it = _bannerRequestKeys.begin(); it != _bannerRequestKeys.end(); ++it)
                                      if (it.value() == flight->identity)
                                          it.value() = newIdentity;
                                  _bannerFlights.remove(flight->identity);
                                  flight->identity = newIdentity;
                                  _bannerFlights.insert(flight->identity, flight);
                                  if (const QString cached = bannerCacheProbe(newIdentity); !cached.isEmpty()) {
                                      const QFileInfo info(cached);
                                      QJsonObject result{
                                          {QStringLiteral("path"), cached},
                                          {QStringLiteral("thumbPath"), cached},
                                          {QStringLiteral("provider"), flight->provider},
                                          {QStringLiteral("artist"), flight->artist},
                                          {QStringLiteral("mbid"), flight->mbid},
                                          {QStringLiteral("size"), double(info.size())},
                                      };
                                      completeBannerFlight(flight, true, result, {});
                                      return;
                                  }
                              }
                          }
                          QString imageUrl = entry.value(QStringLiteral("strArtistFanart")).toString();
                          if (imageUrl.isEmpty())
                              imageUrl = entry.value(QStringLiteral("strArtistWideThumb")).toString();
                          if (imageUrl.isEmpty()) {
                              failBannerFlight(flight, localError(QStringLiteral("No artist banner available")), true);
                              return;
                          }
                          bannerStageDownload(flight, imageUrl);
                      });
    };
    // TheAudioDB free tier allows ~30 requests/minute per IP: space these
    // like MusicBrainz calls (≥1.1 s apart through the shared gate).
    acquireBannerSlot(std::move(start), true);
}

// Final stage of an artist-banner flight: download the image, then validate
// and store it on a worker thread, then publish the result on the service
// thread. The download waits for a rate-limit slot (acquireBannerSlot) so the
// provider's per-IP quota is respected.
void Service::bannerStageDownload(const std::shared_ptr<BannerFlight> &flight, const QString &url)
{
    auto start = [this, flight, url] {
        // The flight may have been cancelled while it waited for its slot;
        // give the slot back so queued flights are not stalled.
        if (flight->cancelled) {
            releaseBannerSlot();
            return;
        }
        bannerHttpGet(flight, QUrl(url), {}, 16 * 1024 * 1024,
                      [this, flight](bool transportOk, int status, const QByteArray &body, int) {
                          if (flight->cancelled)
                              return;
                          if (!transportOk || status != 200) {
                              failBannerFlight(flight, localError(QStringLiteral("Artist banner download failed")), false);
                              return;
                          }
                          // Everything the worker needs is copied by value: the
                          // flight and the service may change before it runs.
                          const QString identity = flight->identity;
                          const QString dirPath = bannersDirPath();
                          // Worker job: write the file atomically, check that it
                          // decodes and is not absurdly large, then hand the
                          // outcome back to the service thread.
                          struct PubJob final : public FlaggedJob {
                              QString dirPath;
                              QString identity;
                              QByteArray bytes;
                              QString artist;
                              QString mbid;
                              QString provider;
                              QPointer<Service> guard;
                              void run() override
                              {
                                  if (isCancelled())
                                      return;
                                  QDir().mkpath(dirPath);
                                  const QString ext = sniffExtension(bytes, QString());
                                  const QString path = dirPath + QLatin1Char('/')
                                      + sha1Hex(identity) + QLatin1Char('.') + ext;
                                  // outcome: 0 = stored, 1 = write or decode failure,
                                  // 2 = image exceeds the pixel budget.
                                  int outcome = 1;
                                  {
                                      // QSaveFile writes to a temp file and renames on
                                      // commit, so readers never see a partial banner.
                                      QSaveFile file(path);
                                      if (file.open(QIODevice::WriteOnly)
                                          && file.write(bytes) == bytes.size() && file.commit()) {
                                          outcome = 0;
                                      }
                                  }
                                  if (outcome == 0) {
                                      vb::image::Info info;
                                      QString probeError;
                                      const bool probeOk =
                                          vb::image::probe(path, &info, &probeError) && info.width > 0;
                                      if (!probeOk) {
                                          QFile::remove(path);
                                          outcome = 1;
                                      // 36 megapixels: refuse decompression-bomb sized images.
                                      } else if (qint64(info.width) * qint64(info.height) > 36000000LL) {
                                          QFile::remove(path);
                                          outcome = 2;
                                      }
                                  }
                                  // Copy results into plain locals: the lambda below runs
                                  // later on the service thread, after this job is gone.
                                  const int outcomeValue = outcome;
                                  const QString finalPath = outcomeValue == 0 ? path : QString();
                                  const QString idCopy = identity;
                                  const QString artistCopy = artist;
                                  const QString mbidCopy = mbid;
                                  const QString providerCopy = provider;
                                  const double size = double(bytes.size());
                                  QPointer<Service> g = guard;
                                  if (QObject *target = g.data()) {
                                      QMetaObject::invokeMethod(target,
                                          [g, idCopy, outcomeValue, finalPath, artistCopy, mbidCopy, providerCopy, size] {
                                              // The service or the flight may be gone by now.
                                              if (!g)
                                                  return;
                                              auto it = g->_bannerFlights.find(idCopy);
                                              if (it == g->_bannerFlights.end())
                                                  return;
                                              auto fl = it.value();
                                              if (outcomeValue == 0) {
                                                  g->_cacheBytesSinceSweep++;
                                                  g->_cacheFilesSinceSweep++;
                                                  QJsonObject result{
                                                      {QStringLiteral("path"), finalPath},
                                                      {QStringLiteral("thumbPath"), finalPath},
                                                      {QStringLiteral("provider"), providerCopy},
                                                      {QStringLiteral("artist"), artistCopy},
                                                      {QStringLiteral("mbid"), mbidCopy},
                                                      {QStringLiteral("size"), size},
                                                  };
                                                  g->completeBannerFlight(fl, true, result, {});
                                              } else if (outcomeValue == 2) {
                                                  g->failBannerFlight(fl, localError(QStringLiteral("Artist banner image too large")), true);
                                              } else {
                                                  g->failBannerFlight(fl, localError(QStringLiteral("Artist banner image corrupt")), false);
                                              }
                                          }, Qt::QueuedConnection);
                                  }
                              }
                          };
                          // The pool takes ownership of the job. Run it on the
                          // interactive pool if any subscriber is waiting on screen,
                          // otherwise on the background pool.
                          auto *pub = new PubJob();
                          pub->dirPath = dirPath;
                          pub->identity = identity;
                          pub->bytes = body;
                          pub->artist = flight->artist;
                          pub->mbid = flight->mbid;
                          pub->provider = flight->provider;
                          pub->guard = QPointer<Service>(this);
                          pub->cancel = std::make_shared<std::atomic<bool>>(false);
                          const bool anyPriority =
                              std::any_of(flight->subs.begin(), flight->subs.end(),
                                          [](const ArtSubscriber &s) { return s.priority; });
                          if (anyPriority)
                              _interactivePool.start(pub);
                          else
                              _bgPool.start(pub);
                      });
    };
    acquireBannerSlot(std::move(start), false);
}

void Service::requestArtistBanner(const QString &artist, const QString &mbidHint, int edge,
                                  bool priority, const QString &requestKey, BannerDone done)
{
    if (!_artistBannersEnabled) {
        done(false, {}, localError(QStringLiteral("Artist banners are disabled")));
        return;
    }
    // Provider choice: fanart.tv when the user supplied a key, otherwise
    // TheAudioDB's public test key (no signup). Both are MBID-keyed with
    // exact-name fallback; see bannerStageAudioDb.
    const QString provider = !_fanartApiKey.isEmpty() ? QStringLiteral("fanart.tv")
                                                      : QStringLiteral("theaudiodb");
    const QString artistName = artist.trimmed();
    if (artistName.isEmpty()) {
        done(false, {}, localError(QStringLiteral("Artist banners need an artist name")));
        return;
    }
    QString mbid = validMbid(mbidHint) ? mbidHint.toLower() : QString();
    if (mbid.isEmpty()) {
        const QString alias = _bannerMbidByName.value(normalizeArtistName(artistName));
        if (validMbid(alias))
            mbid = alias;
    }
    const QString identity = !mbid.isEmpty()
        ? provider + QStringLiteral("|mbid:") + mbid
        : provider + QStringLiteral("|name:") + normalizeArtistName(artistName);

    if (auto fit = _bannerFlights.find(identity); fit != _bannerFlights.end()) {
        if (fit.value()->subs.size() >= 64) {
            done(false, {}, localError(QStringLiteral("busy")));
            return;
        }
        fit.value()->subs.append(ArtSubscriber{std::move(done), edge, priority, requestKey});
        if (!requestKey.isEmpty())
            _bannerRequestKeys.insert(requestKey, identity);
        return;
    }
    if (artworkNegativeHit(QStringLiteral("banner:") + identity)) {
        done(false, {}, localError(QStringLiteral("No artist banner available")));
        return;
    }
    auto flight = std::make_shared<BannerFlight>();
    flight->provider = provider;
    flight->identity = identity;
    flight->artist = artistName;
    flight->mbid = mbid;
    flight->subs.append(ArtSubscriber{std::move(done), edge, priority, requestKey});
    _bannerFlights.insert(identity, flight);
    if (!requestKey.isEmpty())
        _bannerRequestKeys.insert(requestKey, identity);

    if (const QString cached = bannerCacheProbe(identity); !cached.isEmpty()) {
        const QFileInfo info(cached);
        QJsonObject result{
            {QStringLiteral("path"), cached},
            {QStringLiteral("thumbPath"), cached},
            {QStringLiteral("provider"), provider},
            {QStringLiteral("artist"), artistName},
            {QStringLiteral("mbid"), mbid},
            {QStringLiteral("size"), double(info.size())},
        };
        completeBannerFlight(flight, true, result, {});
        return;
    }
    if (provider == QLatin1String("fanart.tv")) {
        if (!mbid.isEmpty())
            bannerStageFanart(flight);
        else
            bannerStageMusicBrainz(flight);
    } else {
        bannerStageAudioDb(flight, !mbid.isEmpty());
    }
}


// --- configuration discovery --------------------------------------------------

const Service::MpdConf &Service::mpdConf() const
{
    if (_confRead)
        return _conf;
    _confRead = true;
    // First existing candidate wins, in MPD's own search order: an explicit
    // $MPD_CONFIG, then $XDG_CONFIG_HOME/mpd/mpd.conf, then the $HOME
    // fallbacks (~/.config/mpd/mpd.conf, ~/.mpdconf). Parsed once; blank
    // settings fields fall back to these values and explicit settings
    // always win over them.
    QStringList candidates;
    const QString envConfig = qEnvironmentVariable("MPD_CONFIG");
    if (!envConfig.isEmpty())
        candidates.append(envConfig);
    QString configHome = qEnvironmentVariable("XDG_CONFIG_HOME");
    const QString home = QStandardPaths::writableLocation(QStandardPaths::HomeLocation);
    if (configHome.isEmpty())
        configHome = home + QStringLiteral("/.config");
    candidates.append(configHome + QStringLiteral("/mpd/mpd.conf"));
    candidates.append(home + QStringLiteral("/.config/mpd/mpd.conf"));
    candidates.append(home + QStringLiteral("/.mpdconf"));

    for (const QString &path : candidates) {
        QFile file(path);
        if (!file.open(QIODevice::ReadOnly))
            continue;
        _conf.configPath = path;
        const QStringList lines = QString::fromUtf8(file.readAll()).split(QLatin1Char('\n'));
        auto valueOf = [&lines](const QString &key) {
            static const QString pattern = QStringLiteral(R"re(^\s*%1\s+(?:"([^"]*)"|([^\s#]+)))re");
            const QRegularExpression re(pattern.arg(QRegularExpression::escape(key)));
            for (const QString &line : lines) {
                const QRegularExpressionMatch match = re.match(line);
                if (match.hasMatch())
                    return match.captured(1).isEmpty() ? match.captured(2) : match.captured(1);
            }
            return QString();
        };
        _conf.musicDirectory = expandHome(valueOf(QStringLiteral("music_directory")));
        const QString bind = valueOf(QStringLiteral("bind_to_address"));
        if (bind.startsWith(QLatin1Char('/')))
            _conf.socketPath = expandHome(bind);
        else
            _conf.bindAddress = bind;
        _conf.port = valueOf(QStringLiteral("port")).toInt();
        QString password = valueOf(QStringLiteral("password"));
        const int at = password.indexOf(QLatin1Char('@'));
        if (at > 0)
            password.truncate(at);
        _conf.password = password;
        break;
    }
    return _conf;
}

Config Service::resolvedConfig(const Config &base) const
{
    Config out = base;
    const MpdConf &conf = mpdConf();
    if (out.socketPath.isEmpty() && out.host.isEmpty() && out.port <= 0
        && !conf.socketPath.isEmpty())
        out.socketPath = conf.socketPath;
    if (out.host.isEmpty()) {
        const QString envHost = qEnvironmentVariable("MPD_HOST");
        if (!envHost.isEmpty()) {
            out.host = envHost;
        } else if (!conf.bindAddress.isEmpty()
                   && conf.bindAddress != QLatin1String("any")
                   && conf.bindAddress != QLatin1String("*")
                   && conf.bindAddress != QLatin1String("0.0.0.0")) {
            out.host = conf.bindAddress;
        } else {
            out.host = QStringLiteral("localhost");
        }
    }
    if (out.port <= 0) {
        const int envPort = qEnvironmentVariable("MPD_PORT").toInt();
        out.port = envPort > 0 ? envPort : (conf.port > 0 ? conf.port : 6600);
    }
    if (out.password.isEmpty()) {
        const QString envPassword = qEnvironmentVariable("MPD_PASSWORD");
        out.password = !envPassword.isEmpty() ? envPassword : conf.password;
    }
    if (out.timeoutMs <= 0)
        out.timeoutMs = 10000;
    return out;
}

QString Service::configuredMusicDirectory() const
{
    if (!_musicDirectory.isEmpty())
        return _musicDirectory;
    return mpdConf().musicDirectory;
}

QString Service::localPathFor(const QString &uri) const
{
    if (uri.isEmpty())
        return QString();
    if (uri.startsWith(QStringLiteral("file://")))
        return QUrl(uri).toLocalFile();
    if (QDir::isAbsolutePath(uri))
        return QDir::cleanPath(uri);
    const QString musicDir = configuredMusicDirectory();
    if (musicDir.isEmpty())
        return QString();
    return QDir::cleanPath(musicDir + QLatin1Char('/') + uri);
}

QList<vb::lyrics::Candidate> Service::sidecarCandidates(const QString &localPath) const
{
    QList<vb::lyrics::Candidate> out;
    const QFileInfo info(localPath);
    if (!info.isFile())
        return out;
    const QString dir = info.absolutePath();
    const QString stem = info.completeBaseName();
    const QStringList sidecars = {
        dir + QLatin1Char('/') + stem + QStringLiteral(".lrc"),
        localPath + QStringLiteral(".lrc"),
        dir + QLatin1Char('/') + stem + QStringLiteral(".txt"),
    };
    for (const QString &sidecar : sidecars) {
        if (!QFileInfo::exists(sidecar))
            continue;
        const QString text = readTextFileCapped(sidecar, 2 * 1024 * 1024);
        if (auto candidate = vb::lyrics::classify(text))
            out.append(*candidate);
        break; // the first existing sidecar is the sidecar
    }
    return out;
}

std::optional<vb::lyrics::Candidate> Service::mediaInfoCandidate(const QString &localPath) const
{
    if (!vb::mediainfo::available())
        return std::nullopt;
    QByteArray json;
    if (!vb::mediainfo::mediaInfoFullJson(localPath, &json))
        return std::nullopt;
    const QJsonDocument doc = QJsonDocument::fromJson(json);
    const QString text = findLyricsValue(doc.object());
    if (text.isEmpty())
        return std::nullopt;
    return vb::lyrics::classify(text);
}

QList<vb::lyrics::Candidate> Service::embeddedLocalCandidates(const QString &localPath) const
{
    QList<vb::lyrics::Candidate> out = sidecarCandidates(localPath);
    if (auto candidate = mediaInfoCandidate(localPath))
        out.append(*candidate);
    return out;
}

void Service::fetchLrcLib(const QString &title, const QString &artist, const QString &album,
                          double durationSec,
                          std::function<void(std::optional<vb::lyrics::Candidate>, bool)> callback,
                          const QString &replyKey)
{
    if (title.trimmed().isEmpty()) {
        callback(std::nullopt, true);
        return;
    }
    QUrlQuery query;
    query.addQueryItem(QStringLiteral("track_name"), title);
    if (!artist.trimmed().isEmpty())
        query.addQueryItem(QStringLiteral("artist_name"), artist);
    if (!album.trimmed().isEmpty())
        query.addQueryItem(QStringLiteral("album_name"), album);
    QUrl url(QStringLiteral("https://lrclib.net/api/search"));
    url.setQuery(query);
    QNetworkRequest request(url);
    request.setRawHeader("User-Agent", "vibranium-mpd-player/1.0");
    QNetworkReply *reply = _net.get(request);
    if (!replyKey.isEmpty())
        _lyricsReplies.insert(replyKey, reply);
    QTimer::singleShot(8000, reply, &QNetworkReply::abort);
    constexpr qint64 kMaxBody = 4 * 1024 * 1024;
    auto body = std::make_shared<QByteArray>();
    auto tooLarge = std::make_shared<bool>(false);
    connect(reply, &QNetworkReply::readyRead, this, [reply, body, tooLarge] {
        if (*tooLarge)
            return;
        QByteArray chunk = reply->read(64 * 1024);
        if (body->size() + chunk.size() > kMaxBody) {
            *tooLarge = true;
            reply->abort();
            return;
        }
        body->append(chunk);
    });
    connect(reply, &QNetworkReply::finished, this, [this, reply, body, tooLarge, durationSec, callback, replyKey] {
        if (!replyKey.isEmpty())
            _lyricsReplies.remove(replyKey);
        const bool transportOk = reply->error() == QNetworkReply::NoError && !*tooLarge;
        reply->deleteLater();
        if (!transportOk) {
            callback(std::nullopt, false);
            return;
        }
        const QJsonDocument doc = QJsonDocument::fromJson(*body);
        if (!doc.isArray()) {
            callback(std::nullopt, false);
            return;
        }
        // Parsing/classifying every candidate is CPU work: keep it off
        // the event thread (the streaming body cap already bounds input).
        struct ParseJob final : public FlaggedJob {
            QJsonArray payload;
            double durationSec = 0;
            QPointer<Service> guard;
            std::function<void(std::optional<vb::lyrics::Candidate>, bool)> callback;
            void run() override
            {
                auto candidate = vb::lyrics::fromLrcLibPayload(payload, durationSec);
                QPointer<Service> g = guard;
                auto cb = callback;
                if (QObject *target = g.data()) {
                    QMetaObject::invokeMethod(target,
                                              [cb, candidate] { cb(candidate, true); },
                                              Qt::QueuedConnection);
                }
            }
        };
        auto *job = new ParseJob();
        job->payload = doc.array();
        job->durationSec = durationSec;
        job->guard = QPointer<Service>(this);
        job->callback = callback;
        job->cancel = std::make_shared<std::atomic<bool>>(false);
        _interactivePool.start(job);
    });
}

void Service::lyricsCachePut(const QString &key, const QJsonObject &result)
{
    const qint64 cost = qMax<qint64>(256, QJsonDocument(result).toJson(QJsonDocument::Compact).size());
    if (auto it = _lyricsCache.find(key); it != _lyricsCache.end()) {
        _lyricsCacheBytes -= qMax<qint64>(256, QJsonDocument(it.value()).toJson(QJsonDocument::Compact).size());
        it.value() = result;
    } else {
        _lyricsCache.insert(key, result);
    }
    _lyricsCacheOrder.removeAll(key);
    _lyricsCacheOrder.append(key);
    _lyricsCacheBytes += cost;
    while (!_lyricsCacheOrder.isEmpty()
           && (_lyricsCacheOrder.size() > 128 || _lyricsCacheBytes > 8 * 1024 * 1024)) {
        const QString oldest = _lyricsCacheOrder.takeFirst();
        const auto it = _lyricsCache.constFind(oldest);
        if (it != _lyricsCache.constEnd()) {
            _lyricsCacheBytes -= qMax<qint64>(256, QJsonDocument(it.value()).toJson(QJsonDocument::Compact).size());
            _lyricsCache.remove(oldest);
        }
    }
    if (_lyricsCacheBytes < 0)
        _lyricsCacheBytes = 0;
}

void Service::lyricsSettle(const QString &key, bool ok, const QJsonObject &result,
                           const QString &code, const QString &message)
{
    const QList<Done> dones = _lyricsInFlight.take(key);
    for (const Done &done : dones) {
        if (done)
            done(ok, result, code, message);
    }
}

void Service::onLyricsLocalDone(int generation, QList<vb::lyrics::Candidate> candidates)
{
    auto stateIt = _lyricsJobs.find(generation);
    if (stateIt == _lyricsJobs.end())
        return;
    auto state = stateIt.value();
    _lyricsJobs.remove(generation);
    _jobCancels.remove(QStringLiteral("lyrics:") + state->key);

    if (state->cancel && state->cancel->load()) {
        lyricsSettle(state->key, false, {}, QStringLiteral("cancelled"), QStringLiteral("cancelled"));
        return;
    }
    if (!_lyricsInFlight.contains(state->key))
        return; // already settled (e.g. api-first won) — result cached by caller paths

    auto pickEmbedded = [](const QList<vb::lyrics::Candidate> &list) -> std::optional<vb::lyrics::Candidate> {
        for (const vb::lyrics::Candidate &candidate : list) {
            if (candidate.synced)
                return candidate;
        }
        if (!list.isEmpty())
            return list.first();
        return std::nullopt;
    };
    const std::optional<vb::lyrics::Candidate> picked = pickEmbedded(candidates);

    auto settleOk = [this, state](const QJsonObject &result) {
        lyricsCachePut(state->key, result);
        lyricsSettle(state->key, true, result, {}, {});
    };

    if (state->mode == QLatin1String("embedded")) {
        settleOk(picked ? vb::lyrics::toJson(*picked, QStringLiteral("embedded"))
                        : vb::lyrics::noneJson(QStringLiteral("embedded")));
        return;
    }
    if (state->mode == QLatin1String("api-first")) {
        // Local ran as fallback after an API miss/failure (see resolveLyrics).
        if (picked)
            settleOk(vb::lyrics::toJson(*picked, QStringLiteral("embedded")));
        else if (state->apiTransportFailed)
            lyricsSettle(state->key, false, {}, QStringLiteral("lyrics-unavailable"),
                         QStringLiteral("Could not fetch lyrics from LRCLIB"));
        else
            settleOk(vb::lyrics::noneJson(state->mode));
        return;
    }
    // embedded-first
    if (picked) {
        settleOk(vb::lyrics::toJson(*picked, QStringLiteral("embedded")));
        return;
    }
    fetchLrcLib(state->title, state->artist, state->album, state->durationSec,
                [this, state, settleOk](std::optional<vb::lyrics::Candidate> candidate, bool transportOk) {
                    if (candidate) {
                        settleOk(vb::lyrics::toJson(*candidate, QStringLiteral("api")));
                    } else if (!transportOk) {
                        lyricsSettle(state->key, false, {}, QStringLiteral("lyrics-unavailable"),
                                     QStringLiteral("Could not fetch lyrics from LRCLIB"));
                    } else {
                        settleOk(vb::lyrics::noneJson(state->mode));
                    }
                });
}

void Service::resolveLyrics(const QJsonObject &request, Done done)
{
    const QString uri = request.value(QStringLiteral("uri")).toString();
    const QString title = request.value(QStringLiteral("title")).toString();
    const QString artist = request.value(QStringLiteral("artist")).toString();
    const QString album = request.value(QStringLiteral("album")).toString();
    const double durationSec = request.value(QStringLiteral("duration")).toDouble(0);
    QString mode = request.value(QStringLiteral("sourceMode")).toString();
    mode = validLyricsSource(mode) ? mode : _lyricsSource;
    const QString key = _client.endpointKey() + QLatin1Char('|') + uri + QLatin1Char('|')
        + title + QLatin1Char('|') + artist + QLatin1Char('|') + album + QLatin1Char('|')
        + QString::number(qRound(durationSec)) + QLatin1Char('|') + mode;
    const QString tagText = vb::lyrics::embeddedFromTags(request.value(QStringLiteral("tags")).toObject());

    // Supersede the previous track's acquisition (cancel its local job and
    // abort its HTTP reply; subscribers settle as cancelled exactly once
    // when the terminal callbacks run).
    if (!_lyricsCurrentKey.isEmpty() && _lyricsCurrentKey != key) {
        if (auto it = _jobCancels.find(QStringLiteral("lyrics:") + _lyricsCurrentKey);
            it != _jobCancels.end() && it.value())
            it.value()->store(true);
        if (auto rit = _lyricsReplies.find(_lyricsCurrentKey); rit != _lyricsReplies.end() && rit.value())
            rit.value()->abort();
    }
    _lyricsCurrentKey = key;

    if (const auto cached = _lyricsCache.constFind(key); cached != _lyricsCache.constEnd()) {
        if (done)
            done(true, cached.value(), {}, {});
        return;
    }
    _lyricsInFlight[key].append(done);
    if (_lyricsInFlight[key].size() > 1)
        return; // duplicate acquisition: the in-flight owner settles us too

    if (mode == QLatin1String("off")) {
        const QJsonObject result = vb::lyrics::noneJson(QStringLiteral("off"));
        lyricsCachePut(key, result);
        lyricsSettle(key, true, result, {}, {});
        return;
    }

    auto settleOk = [this, key](const QJsonObject &result) {
        lyricsCachePut(key, result);
        lyricsSettle(key, true, result, {}, {});
    };

    // Local-candidate worker: [tags, find, sidecar, mediainfo] in order,
    // skipping later stages once a synced candidate exists (the first
    // synced candidate wins, so later embedded stages cannot change the
    // outcome). Runs off the event thread.
    auto launchLocal = [this, uri, title, artist, album, durationSec, mode, key, tagText](
                           const QString &findText, bool apiTransportFailed) {
        auto state = std::make_shared<LyricsLocalState>();
        state->key = key;
        state->generation = ++_lyricsGen;
        state->mode = mode;
        state->uri = uri;
        state->title = title;
        state->artist = artist;
        state->album = album;
        state->durationSec = durationSec;
        state->tagText = tagText;
        state->findText = findText;
        state->apiTransportFailed = apiTransportFailed;
        state->cancel = std::make_shared<std::atomic<bool>>(false);
        _jobCancels.insert(QStringLiteral("lyrics:") + key, state->cancel);
        _lyricsJobs.insert(state->generation, state);
        const QString localPath = localPathFor(uri);
        struct Job final : public FlaggedJob {
            QString tagText;
            QString findText;
            QString localPath;
            int generation = 0;
            QPointer<Service> guard;
            void run() override
            {
                QList<vb::lyrics::Candidate> candidates;
                auto hasSynced = [&candidates] {
                    for (const auto &c : candidates)
                        if (c.synced)
                            return true;
                    return false;
                };
                if (!tagText.isEmpty()) {
                    if (auto c = vb::lyrics::classify(tagText))
                        candidates.append(*c);
                }
                if (!findText.isEmpty()) {
                    if (auto c = vb::lyrics::classify(findText))
                        candidates.append(*c);
                }
                if (!hasSynced() && !isCancelled()) {
                    const QFileInfo info(localPath);
                    if (info.isFile()) {
                        const QString dir = info.absolutePath();
                        const QString stem = info.completeBaseName();
                        const QStringList sidecars = {
                            dir + QLatin1Char('/') + stem + QStringLiteral(".lrc"),
                            localPath + QStringLiteral(".lrc"),
                            dir + QLatin1Char('/') + stem + QStringLiteral(".txt"),
                        };
                        for (const QString &sidecar : sidecars) {
                            if (!QFileInfo::exists(sidecar))
                                continue;
                            const QString text = readTextFileCapped(sidecar, 2 * 1024 * 1024);
                            if (auto c = vb::lyrics::classify(text))
                                candidates.append(*c);
                            break;
                        }
                    }
                }
                if (!hasSynced() && !isCancelled() && vb::mediainfo::available()) {
                    QByteArray json;
                    if (vb::mediainfo::mediaInfoFullJson(localPath, &json)) {
                        const QJsonDocument doc = QJsonDocument::fromJson(json);
                        const QString text = findLyricsValue(doc.object());
                        if (!text.isEmpty()) {
                            if (auto c = vb::lyrics::classify(text))
                                candidates.append(*c);
                        }
                    }
                }
                QPointer<Service> g = guard;
                const int generationCopy = generation;
                if (QObject *target = g.data()) {
                    QMetaObject::invokeMethod(target,
                                              [g, generationCopy, candidates] {
                                                  if (g)
                                                      g->onLyricsLocalDone(generationCopy, candidates);
                                              },
                                              Qt::QueuedConnection);
                }
            }
        };
        auto *job = new Job();
        job->tagText = tagText;
        job->findText = findText;
        job->localPath = localPath;
        job->generation = state->generation;
        job->guard = QPointer<Service>(this);
        job->cancel = state->cancel;
        _interactivePool.start(job);
    };

    // Server-tag leg (Query lane), then the local worker.
    auto findThenLocal = [this, uri, tagText, launchLocal](bool apiTransportFailed) {
        if (!tagText.isEmpty() || uri.isEmpty()) {
            launchLocal(QString(), apiTransportFailed);
            return;
        }
        bool filterOk = false;
        const QStringList filterArgs = buildFilterArgs(
            {{QStringLiteral("file"), uri}}, QStringLiteral("=="), &filterOk);
        if (!filterOk) {
            launchLocal(QString(), apiTransportFailed);
            return;
        }
        QStringList args = filterArgs;
        args.append(QStringLiteral("window"));
        args.append(QStringLiteral("0:1"));
        _client.execQuery(QStringLiteral("find"), args,
                          [launchLocal, apiTransportFailed](const Response &response) {
                              QString findText;
                              if (response.ok) {
                                  const QList<Entries> records =
                                      splitRecords(response.entries, {QStringLiteral("file")});
                                  if (!records.isEmpty())
                                      findText = vb::lyrics::embeddedFromTags(entriesToObject(records.first()));
                              }
                              launchLocal(findText, apiTransportFailed);
                          });
    };

    if (mode == QLatin1String("api")) {
        // API only: no find leg, no local extraction at all.
        fetchLrcLib(title, artist, album, durationSec,
                    [this, key, mode, settleOk](std::optional<vb::lyrics::Candidate> candidate,
                                                bool transportOk) {
                        if (candidate) {
                            settleOk(vb::lyrics::toJson(*candidate, QStringLiteral("api")));
                        } else if (!transportOk) {
                            lyricsSettle(key, false, {}, QStringLiteral("lyrics-unavailable"),
                                         QStringLiteral("Could not fetch lyrics from LRCLIB"));
                        } else {
                            settleOk(vb::lyrics::noneJson(mode));
                        }
                    }, key);
        return;
    }

    if (mode == QLatin1String("api-first")) {
        // API first; embedded fallback (find leg + local worker) only on miss.
        fetchLrcLib(title, artist, album, durationSec,
                    [this, key, settleOk, findThenLocal](std::optional<vb::lyrics::Candidate> candidate,
                                                         bool transportOk) {
                        if (candidate) {
                            settleOk(vb::lyrics::toJson(*candidate, QStringLiteral("api")));
                            return;
                        }
                        findThenLocal(!transportOk);
                    }, key);
        return;
    }

    findThenLocal(false);
}

// --- dispatch ----------------------------------------------------------------

vb::ipc::Reply Service::handle(const QJsonObject &request)
{
    const QString cmd = request.value(QStringLiteral("cmd")).toString();
    const QJsonValue id = request.value(QStringLiteral("id"));
    const Done done = doneFor(id);
    const QString replaceKey = replaceKeyOf(request);

    auto str = [&request](const QString &key, const QString &fallback = {}) {
        return request.value(key).toString(fallback);
    };
    auto num = [&request](const QString &key, double fallback = 0) {
        return request.value(key).toDouble(fallback);
    };
    auto integer = [&request](const QString &key, int fallback = 0) {
        return int(qRound(request.value(key).toDouble(fallback)));
    };
    auto failNow = [](const QString &code, const QString &message) {
        return vb::ipc::Reply::fail(code, message);
    };
    const Client::Lane Q = Client::Lane::Query;

    if (cmd == QLatin1String("ping")) {
        return vb::ipc::Reply::ok(QJsonObject{
            {QStringLiteral("pong"), true},
            {QStringLiteral("connected"), _client.isConnected()},
            {QStringLiteral("queryReady"), _client.queryReady()},
            {QStringLiteral("idleReady"), _client.idleReady()},
            {QStringLiteral("artworkReady"), _client.artReady()},
            {QStringLiteral("serverVersion"), _client.serverVersion()},
        });
    }
    if (cmd == QLatin1String("shutdown")) {
        _shutdown = true;
        shutdownWorkers();
        _client.shutdown();
        QTimer::singleShot(50, this, [this] {
            if (_drained)
                _drained();
        });
        return vb::ipc::Reply::ok();
    }
    if (cmd == QLatin1String("configure")) {
        Config config;
        config.host = str(QStringLiteral("host"));
        config.port = integer(QStringLiteral("port"), 0);
        config.socketPath = str(QStringLiteral("socketPath"));
        config.password = str(QStringLiteral("password"));
        config.timeoutMs = integer(QStringLiteral("timeoutMs"), 0);
        const QString musicDir = str(QStringLiteral("musicDirectory"));
        _musicDirectory = musicDir.isEmpty() ? QString() : expandHome(musicDir);
        const QString lyricsSource = str(QStringLiteral("lyricsSource"));
        if (validLyricsSource(lyricsSource))
            _lyricsSource = lyricsSource;
        const QString artworkMode = str(QStringLiteral("artworkMode"));
        if (validArtworkMode(artworkMode))
            _artworkMode = artworkMode;
        {
            const bool bannersEnabled = request.value(QStringLiteral("artistBanners")).toBool(false);
            _fanartApiKey = str(QStringLiteral("fanartApiKey")).trimmed();
            if (_artistBannersEnabled && !bannersEnabled) {
                // Feature off: settle every flight as cancelled and abort
                // in-flight HTTP. Cached banners are preserved on disk.
                const auto flights = _bannerFlights.values();
                _bannerFlights.clear();
                _bannerRequestKeys.clear();
                for (const auto &flight : flights) {
                    flight->cancelled = true;
                    if (flight->httpReply)
                        flight->httpReply->abort();
                    const Error cancelled = localError(QStringLiteral("cancelled"));
                    for (const ArtSubscriber &sub : flight->subs)
                        if (sub.done)
                            sub.done(false, {}, cancelled);
                }
            }
            _artistBannersEnabled = bannersEnabled;
        }
        const Config resolved = resolvedConfig(config);
        // Endpoint-aware cache identity: only an endpoint change (not a
        // preferences-only configure) invalidates lyrics/album-resolver
        // and negative-artwork state.
        const QString endpointKey = resolved.endpointKey();
        if (endpointKey != _lyricsEndpointKey) {
            _lyricsEndpointKey = endpointKey;
            _lyricsCache.clear();
            _lyricsCacheOrder.clear();
            _lyricsCacheBytes = 0;
            _albumResolver.clear();
            _artNegative.clear();
        }
        _client.configure(resolved);
        return vb::ipc::Reply::ok(QJsonObject{
            {QStringLiteral("configured"), true},
            {QStringLiteral("effectiveHost"),
             resolved.usesUnixSocket() ? resolved.socketPath : resolved.host},
            {QStringLiteral("effectivePort"), resolved.port},
            {QStringLiteral("hasPassword"), !resolved.password.isEmpty()},
            {QStringLiteral("musicDirectory"), configuredMusicDirectory()},
            {QStringLiteral("configPath"), mpdConf().configPath},
        });
    }
    if (cmd == QLatin1String("disconnect")) {
        _client.disconnectNow();
        return vb::ipc::Reply::ok();
    }
    if (cmd == QLatin1String("reconnect")) {
        _client.reconnectNow();
        return vb::ipc::Reply::ok();
    }
    if (cmd == QLatin1String("snapshot")) {
        requestRefresh(FragFull);
        QJsonObject result{{QStringLiteral("snapshot"), _lastSnapshot}};
        if (_snapInFlight || _snapDirty != 0)
            result.insert(QStringLiteral("stale"), true);
        return vb::ipc::Reply::ok(result);
    }
    if (cmd == QLatin1String("cancelRead")) {
        const QString key = str(QStringLiteral("replaceKey"));
        int dropped = 0;
        if (!key.isEmpty()) {
            dropped += _client.cancelQueued(key);
            if (key.startsWith(QLatin1String("art:"))) {
                cancelArtFlight(key.mid(4));
                dropped++;
            }
            if (key.startsWith(QLatin1String("banner:"))) {
                cancelBannerFlight(key.mid(7));
                dropped++;
            }
        }
        return vb::ipc::Reply::ok(QJsonObject{{QStringLiteral("dropped"), dropped}});
    }

    // Playback transport (Control lane; runThenRefresh refreshes via the
    // snapshot coordinator after the mutation ACK).
    if (cmd == QLatin1String("play")) {
        runThenRefresh(QStringLiteral("play"), {}, done);
        return {};
    }
    if (cmd == QLatin1String("pause")) {
        const QString mode = str(QStringLiteral("mode"), QStringLiteral("toggle"));
        QStringList args;
        if (mode == QLatin1String("pause"))
            args = {QStringLiteral("1")};
        else if (mode == QLatin1String("play"))
            args = {QStringLiteral("0")};
        runThenRefresh(QStringLiteral("pause"), args, done);
        return {};
    }
    if (cmd == QLatin1String("stop")) {
        runThenRefresh(QStringLiteral("stop"), {}, done);
        return {};
    }
    if (cmd == QLatin1String("next")) {
        runThenRefresh(QStringLiteral("next"), {}, done);
        return {};
    }
    if (cmd == QLatin1String("previous")) {
        runThenRefresh(QStringLiteral("previous"), {}, done);
        return {};
    }
    if (cmd == QLatin1String("seekCur")) {
        const double seconds = num(QStringLiteral("seconds"));
        const bool relative = request.value(QStringLiteral("relative")).toBool(false);
        QString arg = relative
            ? QStringLiteral("%1%2").arg(seconds < 0 ? QLatin1Char('-') : QLatin1Char('+'))
                  .arg(formatNumber(std::fabs(seconds)))
            : formatNumber(seconds);
        runThenRefresh(QStringLiteral("seekcur"), {arg}, done);
        return {};
    }
    if (cmd == QLatin1String("seekId")) {
        const int songId = integer(QStringLiteral("songId"), -1);
        if (songId < 0)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A song id is required."));
        runThenRefresh(QStringLiteral("seekid"),
                       {QString::number(songId), formatNumber(num(QStringLiteral("seconds")))},
                       done);
        return {};
    }
    if (cmd == QLatin1String("playPos")) {
        // Dependent chain stays on Control: position lookup then playid.
        const int pos = integer(QStringLiteral("pos"), -1);
        if (pos < 0)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A position is required."));
        _client.exec(QStringLiteral("playlistinfo"), {buildRange(pos, pos + 1)},
                     [this, done, pos](const Response &response) {
                         const QList<Entries> records =
                             splitRecords(response.entries, {QStringLiteral("file")});
                         const int songId = records.isEmpty()
                             ? -1
                             : intValue(records.first(), QStringLiteral("id"), -1);
                         if (!response.ok || songId < 0) {
                             if (done)
                                 done(false, {}, codeForError(response.error),
                                      response.ok
                                          ? QStringLiteral("No song at position %1").arg(pos)
                                          : response.error.describe());
                             return;
                         }
                         runThenRefresh(QStringLiteral("playid"), {QString::number(songId)}, done);
                     });
        return {};
    }
    if (cmd == QLatin1String("playId")) {
        const int songId = integer(QStringLiteral("songId"), -1);
        if (songId < 0)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A song id is required."));
        runThenRefresh(QStringLiteral("playid"), {QString::number(songId)}, done);
        return {};
    }
    if (cmd == QLatin1String("setVolume")) {
        const int volume = qBound(0, integer(QStringLiteral("volume"), -1), 100);
        if (volume < 0)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A volume is required."));
        runThenRefresh(QStringLiteral("setvol"), {QString::number(volume)}, done, FragStatus);
        return {};
    }

    // Playback options.
    if (cmd == QLatin1String("setRepeat")) {
        runThenRefresh(QStringLiteral("repeat"),
                       {request.value(QStringLiteral("on")).toBool(false) ? QStringLiteral("1")
                                                                          : QStringLiteral("0")},
                       done, FragStatus);
        return {};
    }
    if (cmd == QLatin1String("setRandom")) {
        runThenRefresh(QStringLiteral("random"),
                       {request.value(QStringLiteral("on")).toBool(false) ? QStringLiteral("1")
                                                                          : QStringLiteral("0")},
                       done, FragStatus);
        return {};
    }
    if (cmd == QLatin1String("setSingle") || cmd == QLatin1String("setConsume")) {
        const QString mode = str(QStringLiteral("mode"), QStringLiteral("off"));
        if (mode != QLatin1String("off") && mode != QLatin1String("on")
            && mode != QLatin1String("oneshot"))
            return failNow(QStringLiteral("invalid-argument"),
                           QStringLiteral("Mode must be off, on or oneshot."));
        const QString verb = cmd == QLatin1String("setSingle") ? QStringLiteral("single")
                                                               : QStringLiteral("consume");
        const QString arg = mode == QLatin1String("off") ? QStringLiteral("0")
                              : mode == QLatin1String("on") ? QStringLiteral("1")
                                                            : QStringLiteral("oneshot");
        runThenRefresh(verb, {arg}, done, FragStatus);
        return {};
    }
    if (cmd == QLatin1String("setCrossfade")) {
        runThenRefresh(QStringLiteral("crossfade"),
                       {QString::number(qBound(0, integer(QStringLiteral("seconds")), 3600))}, done, FragStatus);
        return {};
    }
    if (cmd == QLatin1String("setMixRampDb")) {
        runThenRefresh(QStringLiteral("mixrampdb"), {formatNumber(num(QStringLiteral("db")))}, done, FragStatus);
        return {};
    }
    if (cmd == QLatin1String("setMixRampDelay")) {
        runThenRefresh(QStringLiteral("mixrampdelay"),
                       {formatNumber(qMax(0.0, num(QStringLiteral("seconds"))))}, done, FragStatus);
        return {};
    }
    if (cmd == QLatin1String("setReplayGainMode")) {
        const QString mode = str(QStringLiteral("mode"));
        if (mode != QLatin1String("off") && mode != QLatin1String("track")
            && mode != QLatin1String("album"))
            return failNow(QStringLiteral("invalid-argument"),
                           QStringLiteral("Replay gain mode must be off, track or album."));
        runThenRefresh(QStringLiteral("replay_gain_mode"), {mode}, done, FragStatus);
        return {};
    }
    if (cmd == QLatin1String("setReplayGainPreamp")) {
        runThenRefresh(QStringLiteral("replay_gain_preamp"),
                       {formatNumber(num(QStringLiteral("db")))}, done, FragStatus);
        return {};
    }
    if (cmd == QLatin1String("setReplayGainMissingPreamp")) {
        runThenRefresh(QStringLiteral("replay_gain_missing_preamp"),
                       {formatNumber(num(QStringLiteral("db")))}, done, FragStatus);
        return {};
    }

    // Queue reads (Query lane; supersede-able by replaceKey).
    if (cmd == QLatin1String("playlist")) {
        const int offset = qBound(0, integer(QStringLiteral("offset")), 1000000000);
        const int limit = qBound(1, integer(QStringLiteral("limit"), 200), 5000);
        runSongs(QStringLiteral("playlistinfo"), {buildRange(offset, offset + limit)}, done, Q,
                 {QStringLiteral("file")}, replaceKey);
        return {};
    }
    if (cmd == QLatin1String("playlistChanges")) {
        const int version = integer(QStringLiteral("version"), 0);
        const int offset = qBound(0, integer(QStringLiteral("offset")), 1000000000);
        const int limit = qBound(1, integer(QStringLiteral("limit"), 200), 5000);
        if (_client.capabilitiesKnown() && !_client.hasCapability(QStringLiteral("plchanges")))
            return failNow(QStringLiteral("unsupported-command"),
                           QStringLiteral("This MPD server has no plchanges command."));
        // Version bracket in one server-side batch: status is read first,
        // so the committed version never claims data older than itself.
        // plchanges evaluated after status can only be fresher than the
        // label, which the next sync harmlessly re-reads.
        const QList<QStringList> batch = {
            {QStringLiteral("status")},
            {QStringLiteral("plchanges"), QString::number(version), buildRange(offset, offset + limit)},
        };
        _client.execBatch(batch, [done, version](bool ok, const QList<Response> &results, const Error &error) {
            if (!done)
                return;
            if (!ok || results.size() < 2) {
                done(false, {}, codeForError(error), error.describe());
                return;
            }
            const int newVersion = intValue(results.at(0).entries, QStringLiteral("playlist"), version);
            const int length = intValue(results.at(0).entries, QStringLiteral("playlistlength"), -1);
            done(true, QJsonObject{
                {QStringLiteral("songs"), recordsToJson(results.at(1).entries, {QStringLiteral("file")})},
                {QStringLiteral("version"), newVersion},
                {QStringLiteral("length"), length}}, {}, {});
        }, Q, 8 * 1024 * 1024);
        return {};
    }
    if (cmd == QLatin1String("playlistId")) {
        const int songId = integer(QStringLiteral("songId"), -1);
        if (songId < 0)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A song id is required."));
        runSongs(QStringLiteral("playlistid"), {QString::number(songId)}, done, Q);
        return {};
    }
    if (cmd == QLatin1String("recentTracks")) {
        const int limit = qBound(1, integer(QStringLiteral("limit"), 8), 100);
        if (_index) {
            return vb::ipc::Reply::ok(QJsonObject{
                {QStringLiteral("songs"), _index->songsJson(_index->recentlyAdded(limit), 0, limit)},
                {QStringLiteral("sorted"), true},
                {QStringLiteral("source"), QStringLiteral("index")}});
        }
        const QString range = buildRange(0, limit);
        auto deliver = [done](const Response &response, bool sorted) {
            if (!done)
                return;
            if (response.ok) {
                done(true, QJsonObject{
                    {QStringLiteral("songs"), recordsToJson(response.entries, {QStringLiteral("file")})},
                    {QStringLiteral("sorted"), sorted}}, {}, {});
            } else {
                done(false, {}, codeForError(response.error), response.error.describe());
            }
        };
        _client.execQuery(QStringLiteral("search"),
                          {QStringLiteral("(base '')"), QStringLiteral("sort"),
                           QStringLiteral("-added"), QStringLiteral("window"), range},
                          [this, done, deliver, range, replaceKey](const Response &response) {
                              if (response.ok) {
                                  deliver(response, true);
                                  return;
                              }
                              // Sort unsupported on this server: truthful unsorted fallback.
                              _client.execQuery(QStringLiteral("search"),
                                                  {QStringLiteral("(base '')"),
                                                   QStringLiteral("window"), range},
                                                  [deliver](const Response &retry) { deliver(retry, false); },
                                                  replaceKey);
                          }, replaceKey);
        return {};
    }

    if (cmd == QLatin1String("recentlyPlayed")) {
        // Backend-tracked play starts (MPD has no history API). Records
        // refresh metadata via one Query-lane find batch; entries whose
        // files left the DB fall back to the fields captured at play time.
        ensureRecentPlaysLoaded();
        const int limit = qBound(1, integer(QStringLiteral("limit"), 8), 50);
        const QList<PlayRecord> records = _recentPlays.mid(0, limit);
        if (records.isEmpty()) {
            if (done)
                done(true, QJsonObject{{QStringLiteral("songs"), QJsonArray{}},
                                       {QStringLiteral("tracked"), false}}, {}, {});
            return {};
        }
        QList<QStringList> commands;
        for (const PlayRecord &rec : records) {
            bool filterOk = false;
            const QStringList filterArgs = buildFilterArgs(
                {{QStringLiteral("file"), rec.file}}, QStringLiteral("=="), &filterOk);
            QStringList args = filterArgs;
            args.append(QStringLiteral("window"));
            args.append(QStringLiteral("0:1"));
            commands.append(QStringList{QStringLiteral("find")} + args);
        }
        _client.execBatch(commands,
                          [this, done, records, limit](bool ok, const QList<Response> &results,
                                                       const Error &error) {
                              QJsonArray songs;
                              for (int i = 0; i < records.size(); ++i) {
                                  const PlayRecord &rec = records.at(i);
                                  QJsonObject song;
                                  if (i < results.size() && results.at(i).ok
                                      && !results.at(i).entries.isEmpty()) {
                                      song = entriesToObject(results.at(i).entries);
                                  } else {
                                      song = QJsonObject{
                                          {QStringLiteral("file"), rec.file},
                                          {QStringLiteral("title"), rec.title},
                                          {QStringLiteral("artist"), rec.artist},
                                          {QStringLiteral("album"), rec.album},
                                          {QStringLiteral("albumArtist"), rec.albumArtist},
                                          {QStringLiteral("duration"), rec.duration},
                                      };
                                  }
                                  song.insert(QStringLiteral("playedAt"),
                                                QDateTime::fromMSecsSinceEpoch(rec.playedAtMs)
                                                    .toString(Qt::ISODate));
                                  songs.append(song);
                              }
                              if (done)
                                  done(true, QJsonObject{{QStringLiteral("songs"), songs},
                                                         {QStringLiteral("tracked"), true},
                                                         {QStringLiteral("complete"), ok}}, {}, {});
                              Q_UNUSED(limit)
                              Q_UNUSED(error)
                          }, Q, 8 * 1024 * 1024);
        return {};
    }

    // Queue mutations (Control lane).
    if (cmd == QLatin1String("add")) {
        const QString uri = str(QStringLiteral("uri"));
        if (uri.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A URI is required."));
        runObject(QStringLiteral("add"), {uri}, done);
        return {};
    }
    if (cmd == QLatin1String("addId")) {
        const QString uri = str(QStringLiteral("uri"));
        if (uri.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A URI is required."));
        QStringList args = {uri};
        const int position = integer(QStringLiteral("position"), -1);
        if (position >= 0)
            args.append(QString::number(position));
        runObject(QStringLiteral("addid"), args, done);
        return {};
    }
    if (cmd == QLatin1String("insert")) {
        const QString uri = str(QStringLiteral("uri"));
        if (uri.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A URI is required."));
        QStringList args = {uri};
        const int position = integer(QStringLiteral("position"), -1);
        if (position >= 0)
            args.append(QString::number(position));
        runObject(QStringLiteral("addid"), args, done);
        return {};
    }
    if (cmd == QLatin1String("insertId")) {
        const QString uri = str(QStringLiteral("uri"));
        if (uri.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A URI is required."));
        const int afterId = integer(QStringLiteral("afterId"), -1);
        if (afterId < 0) {
            runObject(QStringLiteral("addid"), {uri}, done);
            return {};
        }
        _client.exec(QStringLiteral("playlistid"), {QString::number(afterId)},
                     [this, done, uri](const Response &response) {
                         if (!response.ok || response.entries.isEmpty()) {
                             if (done)
                                 done(false, {}, codeForError(response.error),
                                      response.error.describe().isEmpty()
                                          ? QStringLiteral("Anchor song is not in the queue")
                                          : response.error.describe());
                             return;
                         }
                         const int pos = intValue(response.entries, QStringLiteral("pos"), -1);
                         if (pos < 0) {
                             if (done)
                                 done(false, {}, QStringLiteral("unavailable"),
                                      QStringLiteral("Anchor song has no queue position"));
                             return;
                         }
                         runObject(QStringLiteral("addid"), {uri, QString::number(pos + 1)}, done);
                     });
        return {};
    }
    if (cmd == QLatin1String("deleteAt")) {
        runOk(QStringLiteral("delete"), {QString::number(integer(QStringLiteral("pos"), -1))}, done);
        return {};
    }
    if (cmd == QLatin1String("deleteId")) {
        const int songId = integer(QStringLiteral("songId"), -1);
        if (songId < 0)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A song id is required."));
        runOk(QStringLiteral("deleteid"), {QString::number(songId)}, done);
        return {};
    }
    if (cmd == QLatin1String("movePos")) {
        runOk(QStringLiteral("move"),
              {QString::number(integer(QStringLiteral("from"), -1)),
               QString::number(integer(QStringLiteral("to"), -1))},
              done);
        return {};
    }
    if (cmd == QLatin1String("moveId")) {
        runOk(QStringLiteral("moveid"),
              {QString::number(integer(QStringLiteral("fromId"), -1)),
               QString::number(integer(QStringLiteral("toId"), -1))},
              done);
        return {};
    }
    if (cmd == QLatin1String("swapId")) {
        runOk(QStringLiteral("swapid"),
              {QString::number(integer(QStringLiteral("id1"), -1)),
               QString::number(integer(QStringLiteral("id2"), -1))},
              done);
        return {};
    }
    if (cmd == QLatin1String("clearQueue")) {
        runOk(QStringLiteral("clear"), {}, done);
        return {};
    }
    if (cmd == QLatin1String("shuffleQueue")) {
        QStringList args;
        const int from = integer(QStringLiteral("from"), -1);
        const int to = integer(QStringLiteral("to"), -1);
        if (from >= 0)
            args = {buildRange(from, to)};
        runOk(QStringLiteral("shuffle"), args, done);
        return {};
    }
    if (cmd == QLatin1String("addTag")) {
        const QString tag = str(QStringLiteral("tag"));
        if (tag.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A tag is required."));
        const int songId = integer(QStringLiteral("songId"), -1);
        if (songId < 0)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A song id is required."));
        runOk(QStringLiteral("addtagid"),
              {QString::number(songId), tag, str(QStringLiteral("value"))},
              done);
        return {};
    }
    if (cmd == QLatin1String("clearTag")) {
        const int songId = integer(QStringLiteral("songId"), -1);
        if (songId < 0)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A song id is required."));
        QStringList args = {QString::number(songId)};
        const QString tag = str(QStringLiteral("tag"));
        if (!tag.isEmpty())
            args.append(tag);
        runOk(QStringLiteral("cleartagid"), args, done);
        return {};
    }
    if (cmd == QLatin1String("addMany")) {
        const QJsonArray urisArr = request.value(QStringLiteral("uris")).toArray();
        if (urisArr.isEmpty() || urisArr.size() > 100000)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A URI list is required."));
        QStringList uris;
        for (const QJsonValue &v : urisArr) {
            const QString u = v.toString();
            if (!u.isEmpty())
                uris.append(u);
        }
        if (uris.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A URI list is required."));
        const bool playFirst = request.value(QStringLiteral("playFirst")).toBool(false);
        auto step = std::make_shared<std::function<void(int)>>();
        auto firstId = std::make_shared<int>(-1);
        auto added = std::make_shared<int>(0);
        *step = [this, uris, step, firstId, added, playFirst, done](int at) {
            if (at >= uris.size()) {
                requestRefresh(FragQueueVer | FragStatus | FragCurrentSong | FragNextSong);
                if (playFirst && *firstId >= 0) {
                    runThenRefresh(QStringLiteral("playid"), {QString::number(*firstId)},
                                   [done, added, firstId](bool ok, const QJsonObject &, const QString &code,
                                                          const QString &message) {
                                       if (done)
                                           done(ok, QJsonObject{{QStringLiteral("added"), *added},
                                                                {QStringLiteral("firstId"), *firstId}},
                                                code, message);
                                   });
                } else if (done) {
                    done(true, QJsonObject{{QStringLiteral("added"), *added},
                                           {QStringLiteral("firstId"), *firstId}}, {}, {});
                }
                return;
            }
            QList<QStringList> commands;
            const int end = qMin(at + 100, uris.size());
            for (int i = at; i < end; ++i) {
                if (i == 0 && playFirst)
                    commands.append({QStringLiteral("addid"), uris.at(i)});
                else
                    commands.append({QStringLiteral("add"), uris.at(i)});
            }
            const int batchCount = commands.size();
            _client.execBatch(commands,
                              [step, added, firstId, at, end, batchCount](bool ok,
                                                                          const QList<Response> &results,
                                                                          const Error &) {
                                  if (ok) {
                                      *added += batchCount;
                                      if (at == 0 && !results.isEmpty())
                                          *firstId = intValue(results.first().entries, QStringLiteral("id"), -1);
                                  } else {
                                      *added += int(results.size());
                                      if (at == 0 && !results.isEmpty())
                                          *firstId = intValue(results.first().entries, QStringLiteral("id"), -1);
                                  }
                                  (*step)(end);
                              });
        };
        (*step)(0);
        return {};
    }
    if (cmd == QLatin1String("searchAdd")) {
        const QString expression = str(QStringLiteral("expression"));
        if (expression.trimmed().isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A filter expression is required."));
        if (_client.capabilitiesKnown() && !_client.hasCapability(QStringLiteral("searchadd")))
            return failNow(QStringLiteral("unsupported-command"),
                           QStringLiteral("This MPD server has no searchadd command."));
        _client.exec(QStringLiteral("status"), {},
                     [this, done, expression](const Response &statusResponse) {
                         const int fromLen = statusResponse.ok
                             ? intValue(statusResponse.entries, QStringLiteral("playlistlength"), 0) : 0;
                         _client.exec(QStringLiteral("searchadd"), {expression},
                                      [this, done, fromLen](const Response &addResponse) {
                                          if (!addResponse.ok) {
                                              if (done)
                                                  done(false, {}, codeForError(addResponse.error),
                                                       addResponse.error.describe());
                                              return;
                                          }
                                          _client.exec(QStringLiteral("status"), {},
                                                       [this, done, fromLen](const Response &after) {
                                                           const int toLen = after.ok
                                                               ? intValue(after.entries, QStringLiteral("playlistlength"), fromLen)
                                                               : fromLen;
                                                           requestRefresh(FragQueueVer | FragStatus);
                                                           if (done)
                                                               done(true, QJsonObject{
                                                                   {QStringLiteral("from"), fromLen},
                                                                   {QStringLiteral("added"), toLen - fromLen}}, {}, {});
                                                       });
                                      });
                     });
        return {};
    }

    // Database search and browsing (Query lane).
    // --- library index commands ------------------------------------------
    // Served synchronously from the committed index; before the first
    // commit (or for libraries over the index cap) they fall back to MPD
    // with the same reply shape and `source: "mpd"`.
    if (cmd == QLatin1String("libraryStatus"))
        return vb::ipc::Reply::ok(libraryStatusJson());
    if (cmd == QLatin1String("librarySearch")) {
        const QString query = str(QStringLiteral("query")).trimmed();
        const QString tag = str(QStringLiteral("tag"), QStringLiteral("any"));
        const int offset = qBound(0, integer(QStringLiteral("offset")), 1000000000);
        const int limit = qBound(1, integer(QStringLiteral("limit"), 200), 5000);
        const LibraryIndex::Sort sort = LibraryIndex::parseSort(str(QStringLiteral("sort")));
        const bool desc = request.value(QStringLiteral("desc")).toBool(false);
        if (query.isEmpty()) {
            return vb::ipc::Reply::ok(QJsonObject{
                {QStringLiteral("songs"), QJsonArray{}}, {QStringLiteral("total"), 0},
                {QStringLiteral("offset"), offset}, {QStringLiteral("source"),
                 _index ? QStringLiteral("index") : QStringLiteral("mpd")}});
        }
        if (_index) {
            if (std::optional<QList<int>> hits = _index->search(query, tag)) {
                _index->sortSongs(*hits, sort, desc);
                return vb::ipc::Reply::ok(QJsonObject{
                    {QStringLiteral("songs"), _index->songsJson(*hits, offset, limit)},
                    {QStringLiteral("total"), int(hits->size())},
                    {QStringLiteral("offset"), offset},
                    {QStringLiteral("sorted"), sort != LibraryIndex::Sort::None},
                    {QStringLiteral("source"), QStringLiteral("index")}});
            }
        }
        // MPD fallback. `any` keeps the merged metadata+path semantics in
        // one server batch (one round trip, deduped here); the merged list
        // is windowed after the merge, so each half reads offset+limit.
        const QStringList tags = tag == QLatin1String("any")
            ? QStringList{QStringLiteral("any"), QStringLiteral("file")} : QStringList{tag};
        QList<QStringList> batch;
        for (const QString &t : tags) {
            bool filterOk = false;
            const QStringList filterArgs =
                buildFilterArgs({{t, query}}, QStringLiteral("contains"), &filterOk);
            if (!filterOk)
                return failNow(QStringLiteral("invalid-argument"), QStringLiteral("Invalid search tag."));
            batch.append(QStringList{QStringLiteral("search")} + filterArgs
                         + QStringList{QStringLiteral("window"), buildRange(0, offset + limit)});
        }
        _client.execBatch(batch, [done, offset, limit](bool ok, const QList<Response> &results,
                                                       const Error &error) {
            if (!done)
                return;
            if (results.isEmpty() && !ok) {
                done(false, {}, codeForError(error), error.describe());
                return;
            }
            QJsonArray merged;
            QSet<QString> seen;
            bool full = false;
            for (const Response &part : results) {
                if (!part.ok)
                    continue;
                const QJsonArray songs = recordsToJson(part.entries, {QStringLiteral("file")});
                full = full || songs.size() >= offset + limit;
                for (const QJsonValue &song : songs) {
                    const QString file = song.toObject().value(QStringLiteral("file")).toString();
                    if (seen.contains(file))
                        continue;
                    seen.insert(file);
                    merged.append(song);
                }
            }
            QJsonArray page;
            for (int i = offset; i < merged.size() && i < offset + limit; ++i)
                page.append(merged.at(i));
            done(true, QJsonObject{
                {QStringLiteral("songs"), page},
                {QStringLiteral("total"), full ? -1 : int(merged.size())},
                {QStringLiteral("offset"), offset},
                {QStringLiteral("source"), QStringLiteral("mpd")}}, {}, {});
        }, Q, 16 * 1024 * 1024);
        return {};
    }
    if (cmd == QLatin1String("libraryTracks") && _index) {
        const int offset = qBound(0, integer(QStringLiteral("offset")), 1000000000);
        const int limit = qBound(1, integer(QStringLiteral("limit"), 200), 5000);
        QList<int> all = _index->allSongs();
        const LibraryIndex::Sort sort = LibraryIndex::parseSort(str(QStringLiteral("sort")));
        _index->sortSongs(all, sort, request.value(QStringLiteral("desc")).toBool(false));
        return vb::ipc::Reply::ok(QJsonObject{
            {QStringLiteral("songs"), _index->songsJson(all, offset, limit)},
            {QStringLiteral("total"), int(all.size())},
            {QStringLiteral("offset"), offset},
            {QStringLiteral("sorted"), sort != LibraryIndex::Sort::None},
            {QStringLiteral("source"), QStringLiteral("index")}});
    }
    if (cmd == QLatin1String("libraryAlbums")) {
        if (_index) {
            return vb::ipc::Reply::ok(QJsonObject{
                {QStringLiteral("albums"), _index->albumsJson(str(QStringLiteral("filter")))},
                {QStringLiteral("source"), QStringLiteral("index")}});
        }
        // `list album group albumartist` names every album with its
        // artist in one read (~6 ms for 2k albums) — never a find per tile.
        _client.execQuery(QStringLiteral("list"),
                          {QStringLiteral("album"), QStringLiteral("group"), QStringLiteral("albumartist")},
                          [done](const Response &response) {
            if (!done)
                return;
            if (!response.ok) {
                done(false, {}, codeForError(response.error), response.error.describe());
                return;
            }
            QJsonArray albums;
            QString artist;
            for (const auto &pair : response.entries) {
                if (pair.first.compare(QLatin1String("AlbumArtist"), Qt::CaseInsensitive) == 0) {
                    artist = pair.second;
                } else if (pair.first.compare(QLatin1String("Album"), Qt::CaseInsensitive) == 0
                           && !pair.second.isEmpty()) {
                    albums.append(QJsonObject{{QStringLiteral("album"), pair.second},
                                              {QStringLiteral("artist"), artist},
                                              {QStringLiteral("key"), QString()}});
                }
            }
            done(true, QJsonObject{{QStringLiteral("albums"), albums},
                                   {QStringLiteral("source"), QStringLiteral("mpd")}}, {}, {});
        }, replaceKey);
        return {};
    }
    if (cmd == QLatin1String("libraryArtists") || cmd == QLatin1String("libraryGenres")) {
        const bool artists = cmd == QLatin1String("libraryArtists");
        if (_index) {
            return vb::ipc::Reply::ok(QJsonObject{
                {artists ? QStringLiteral("artists") : QStringLiteral("genres"),
                 _index->namedJson(artists, str(QStringLiteral("filter")))},
                {QStringLiteral("source"), QStringLiteral("index")}});
        }
        const QString kind = artists ? QStringLiteral("artist") : QStringLiteral("genre");
        _client.execQuery(QStringLiteral("list"), {kind}, [done, kind, artists](const Response &response) {
            if (!done)
                return;
            if (!response.ok) {
                done(false, {}, codeForError(response.error), response.error.describe());
                return;
            }
            QJsonArray values;
            for (const auto &pair : response.entries)
                if (pair.first.compare(kind, Qt::CaseInsensitive) == 0 && !pair.second.isEmpty())
                    values.append(QJsonObject{{QStringLiteral("name"), pair.second}});
            done(true, QJsonObject{{artists ? QStringLiteral("artists") : QStringLiteral("genres"), values},
                                   {QStringLiteral("source"), QStringLiteral("mpd")}}, {}, {});
        }, replaceKey);
        return {};
    }
    if (cmd == QLatin1String("collection")) {
        // kind: album (key, else name [+ artist]) | artist | genre.
        const QString kind = str(QStringLiteral("kind"));
        const QString name = str(QStringLiteral("name"));
        const QString key = str(QStringLiteral("key"));
        const QString artist = str(QStringLiteral("artist"));
        const int offset = qBound(0, integer(QStringLiteral("offset")), 1000000000);
        const int limit = qBound(1, integer(QStringLiteral("limit"), 2000), 10000);
        if (kind != QLatin1String("album") && kind != QLatin1String("artist")
            && kind != QLatin1String("genre"))
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("Invalid collection kind."));
        if (name.isEmpty() && key.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A collection name is required."));
        if (_index) {
            QList<int> songs = kind == QLatin1String("album") ? _index->albumSongs(key, name, artist)
                : kind == QLatin1String("artist")              ? _index->artistSongs(name)
                                                               : _index->genreSongs(name);
            QString sortKey = str(QStringLiteral("sort"));
            // Albums read in disc/track order; artists and genres read
            // as a discography (oldest album first, tracks in order).
            if (sortKey.isEmpty() && kind != QLatin1String("album"))
                sortKey = QStringLiteral("date");
            _index->sortSongs(songs, LibraryIndex::parseSort(sortKey),
                              request.value(QStringLiteral("desc")).toBool(false));
            QJsonObject result{
                {QStringLiteral("songs"), _index->songsJson(songs, offset, limit)},
                {QStringLiteral("total"), int(songs.size())},
                {QStringLiteral("offset"), offset},
                {QStringLiteral("source"), QStringLiteral("index")}};
            if (kind == QLatin1String("artist"))
                result.insert(QStringLiteral("albums"), _index->artistAlbumsJson(name));
            return vb::ipc::Reply::ok(result);
        }
        const QString tag = kind == QLatin1String("album") ? QStringLiteral("album") : kind;
        QList<QPair<QString, QString>> conditions = {{tag, name}};
        if (kind == QLatin1String("album") && !artist.isEmpty())
            conditions.append({QStringLiteral("albumartist"), artist});
        bool filterOk = false;
        const QStringList filterArgs = buildFilterArgs(conditions, QStringLiteral("=="), &filterOk);
        if (!filterOk)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("Invalid collection."));
        _client.execQuery(QStringLiteral("find"),
                          filterArgs + QStringList{QStringLiteral("window"), buildRange(offset, offset + limit)},
                          [done, offset, limit, kind](const Response &response) {
            if (!done)
                return;
            if (!response.ok) {
                done(false, {}, codeForError(response.error), response.error.describe());
                return;
            }
            const QJsonArray songs = recordsToJson(response.entries, {QStringLiteral("file")});
            QJsonObject result{
                {QStringLiteral("songs"), songs},
                {QStringLiteral("total"), songs.size() >= limit ? -1 : int(offset + songs.size())},
                {QStringLiteral("offset"), offset},
                {QStringLiteral("source"), QStringLiteral("mpd")}};
            if (kind == QLatin1String("artist")) {
                QJsonArray albums;
                QSet<QString> seen;
                for (const QJsonValue &song : songs) {
                    const QString album = song.toObject().value(QStringLiteral("album")).toString();
                    if (album.isEmpty() || seen.contains(album))
                        continue;
                    seen.insert(album);
                    albums.append(QJsonObject{{QStringLiteral("album"), album},
                                              {QStringLiteral("key"), QString()}});
                }
                result.insert(QStringLiteral("albums"), albums);
            }
            done(true, result, {}, {});
        }, replaceKey, 16 * 1024 * 1024);
        return {};
    }

    // --- queue window and bulk mutations ------------------------------------
    if (cmd == QLatin1String("queueWindow")) {
        // One atomic server batch: MPD runs a command list without
        // interleaving other clients, so the version/length/current labels
        // describe exactly the rows returned (no separate verify read).
        const int offset = qBound(0, integer(QStringLiteral("offset")), 1000000000);
        const int limit = qBound(1, integer(QStringLiteral("limit"), 200), 5000);
        const QList<QStringList> batch = {
            {QStringLiteral("status")},
            {QStringLiteral("playlistinfo"), buildRange(offset, offset + limit)},
        };
        _client.execBatch(batch, [done, offset](bool ok, const QList<Response> &results,
                                                const Error &error) {
            if (!done)
                return;
            if (!ok || results.size() < 2) {
                done(false, {}, codeForError(error), error.describe());
                return;
            }
            const Entries &status = results.at(0).entries;
            done(true, QJsonObject{
                {QStringLiteral("songs"), recordsToJson(results.at(1).entries, {QStringLiteral("file")})},
                {QStringLiteral("offset"), offset},
                {QStringLiteral("version"), intValue(status, QStringLiteral("playlist"), -1)},
                {QStringLiteral("length"), intValue(status, QStringLiteral("playlistlength"), 0)},
                {QStringLiteral("currentId"), intValue(status, QStringLiteral("songid"), -1)},
                {QStringLiteral("currentPos"), intValue(status, QStringLiteral("song"), -1)},
            }, {}, {});
        }, Q, 8 * 1024 * 1024);
        return {};
    }
    if (cmd == QLatin1String("queueClear")) {
        // keepCurrent: everything but the playing/paused entry goes in at
        // most two range deletes (tail first so the head range stays
        // valid) — one round trip instead of one deleteid per entry.
        const bool keepCurrent = request.value(QStringLiteral("keepCurrent")).toBool(false);
        if (!keepCurrent) {
            runThenRefresh(QStringLiteral("clear"), {}, done);
            return {};
        }
        _client.exec(QStringLiteral("status"), {}, [this, done](const Response &response) {
            if (!response.ok) {
                if (done)
                    done(false, {}, codeForError(response.error), response.error.describe());
                return;
            }
            const QString state = firstValue(response.entries, QStringLiteral("state"));
            const int pos = intValue(response.entries, QStringLiteral("song"), -1);
            const int length = intValue(response.entries, QStringLiteral("playlistlength"), 0);
            if (state == QLatin1String("stop") || pos < 0) {
                runThenRefresh(QStringLiteral("clear"), {}, done);
                return;
            }
            QList<QStringList> deletes;
            if (pos + 1 < length)
                deletes.append({QStringLiteral("delete"), buildRange(pos + 1, -1)});
            if (pos > 0)
                deletes.append({QStringLiteral("delete"), buildRange(0, pos)});
            if (deletes.isEmpty()) {
                if (done)
                    done(true, QJsonObject{{QStringLiteral("removed"), 0}}, {}, {});
                return;
            }
            const int removed = length - 1;
            _client.execBatch(deletes, [this, done, removed](bool ok, const QList<Response> &,
                                                              const Error &error) {
                if (ok)
                    requestRefresh(FragMutationBasic);
                if (!done)
                    return;
                if (ok)
                    done(true, QJsonObject{{QStringLiteral("removed"), removed}}, {}, {});
                else
                    done(false, {}, codeForError(error), error.describe());
            });
        });
        return {};
    }
    if (cmd == QLatin1String("queueRemove")) {
        const QJsonArray ids = request.value(QStringLiteral("ids")).toArray();
        QList<QStringList> deletes;
        for (const QJsonValue &id : ids) {
            const int songId = int(qRound(id.toDouble(-1)));
            if (songId >= 0)
                deletes.append({QStringLiteral("deleteid"), QString::number(songId)});
        }
        if (deletes.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("Song ids are required."));
        if (deletes.size() > 10000)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("Too many ids."));
        const int count = int(deletes.size());
        _client.execBatch(deletes, [this, done, count](bool ok, const QList<Response> &,
                                                       const Error &error) {
            if (ok)
                requestRefresh(FragMutationBasic);
            if (!done)
                return;
            if (ok)
                done(true, QJsonObject{{QStringLiteral("removed"), count}}, {}, {});
            else
                done(false, {}, codeForError(error), error.describe());
        });
        return {};
    }
    if (cmd == QLatin1String("queueMove")) {
        const int songId = integer(QStringLiteral("songId"), -1);
        const int to = integer(QStringLiteral("to"), -1);
        if (songId < 0 || to < 0)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A song id and target are required."));
        runThenRefresh(QStringLiteral("moveid"), {QString::number(songId), QString::number(to)}, done,
                       FragMutationBasic);
        return {};
    }

    if (cmd == QLatin1String("search") || cmd == QLatin1String("find")
        || cmd == QLatin1String("libraryTracks")) {
        QStringList args;
        const int offset = qBound(0, integer(QStringLiteral("offset")), 1000000000);
        const int limit = qBound(1, integer(QStringLiteral("limit"), 200), 5000);
        if (cmd == QLatin1String("libraryTracks")) {
            args = {QStringLiteral("(base '')"), QStringLiteral("window"),
                    buildRange(offset, offset + limit)};
        } else {
            QString tag = str(QStringLiteral("tag"), QStringLiteral("any"));
            const QString query = str(QStringLiteral("query"));
            const QString op = cmd == QLatin1String("find") ? QStringLiteral("==")
                                                             : QStringLiteral("contains");
            bool filterOk = false;
            const QStringList filterArgs = buildFilterArgs({{tag, query}}, op, &filterOk);
            if (!filterOk)
                return failNow(QStringLiteral("invalid-argument"),
                               QStringLiteral("Invalid search tag."));
            args = filterArgs;
            args.append(QStringLiteral("window"));
            args.append(buildRange(offset, offset + limit));
        }
        runSongs(cmd == QLatin1String("find") ? QStringLiteral("find") : QStringLiteral("search"),
                 args, done, Q, {QStringLiteral("file")}, replaceKey);
        return {};
    }
    if (cmd == QLatin1String("searchExpression")) {
        const QString expression = str(QStringLiteral("expression"));
        if (expression.trimmed().isEmpty())
            return failNow(QStringLiteral("invalid-argument"),
                           QStringLiteral("A filter expression is required."));
        const int offset = qBound(0, integer(QStringLiteral("offset")), 1000000000);
        const int limit = qBound(1, integer(QStringLiteral("limit"), 200), 5000);
        runSongs(QStringLiteral("search"),
                 {expression, QStringLiteral("window"), buildRange(offset, offset + limit)}, done, Q,
                 {QStringLiteral("file")}, replaceKey);
        return {};
    }
    if (cmd == QLatin1String("libraryList")) {
        const QString kind = str(QStringLiteral("kind"));
        static const QRegularExpression tagRe(QStringLiteral("^[A-Za-z][A-Za-z0-9_]*$"));
        if (!tagRe.match(kind).hasMatch())
            return failNow(QStringLiteral("invalid-argument"),
                           QStringLiteral("Invalid list kind."));
        QStringList args = {kind};
        const QString group = str(QStringLiteral("group"));
        if (!group.isEmpty())
            args.append(group);
        _client.execQuery(QStringLiteral("list"), args, [done, kind](const Response &response) {
            if (!done)
                return;
            if (!response.ok) {
                done(false, {}, codeForError(response.error), response.error.describe());
                return;
            }
            QJsonArray values;
            for (const auto &pair : response.entries) {
                if (pair.first.compare(kind, Qt::CaseInsensitive) == 0)
                    values.append(pair.second);
            }
            done(true, QJsonObject{{QStringLiteral("values"), values}}, {}, {});
        }, replaceKey);
        return {};
    }
    if (cmd == QLatin1String("lsinfo")) {
        const QString uri = str(QStringLiteral("uri"));
        _client.execQuery(QStringLiteral("lsinfo"), uri.isEmpty() ? QStringList{} : QStringList{uri},
                          [done](const Response &response) {
                              if (!done)
                                  return;
                              if (!response.ok) {
                                  done(false, {}, codeForError(response.error), response.error.describe());
                                  return;
                              }
                              const QList<Entries> records = splitRecords(
                                  response.entries,
                                  {QStringLiteral("file"), QStringLiteral("directory"), QStringLiteral("playlist")});
                              QJsonArray files;
                              QJsonArray directories;
                              QJsonArray playlists;
                              for (const Entries &record : records) {
                                  const QJsonObject object = entriesToObject(record);
                                  if (object.contains(QStringLiteral("directory")))
                                      directories.append(object);
                                  else if (object.contains(QStringLiteral("playlist")))
                                      playlists.append(object);
                                  else
                                      files.append(object);
                              }
                              done(true, QJsonObject{{QStringLiteral("files"), files},
                                                       {QStringLiteral("directories"), directories},
                                                       {QStringLiteral("playlists"), playlists}},
                                   {}, {});
                          }, replaceKey);
        return {};
    }
    if (cmd == QLatin1String("count")) {
        const QString tag = str(QStringLiteral("tag"));
        if (tag.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A tag is required."));
        runObject(QStringLiteral("count"), {tag, str(QStringLiteral("value"))}, done, Q);
        return {};
    }
    if (cmd == QLatin1String("updateDatabase")) {
        const QString uri = str(QStringLiteral("uri"));
        runObject(QStringLiteral("update"), uri.isEmpty() ? QStringList{} : QStringList{uri}, done);
        return {};
    }
    if (cmd == QLatin1String("rescanDatabase")) {
        const QString uri = str(QStringLiteral("uri"));
        runObject(QStringLiteral("rescan"), uri.isEmpty() ? QStringList{} : QStringList{uri}, done);
        return {};
    }

    // Stored playlists.
    if (cmd == QLatin1String("listPlaylists")) {
        _client.execQuery(QStringLiteral("listplaylists"), {},
                          [done](const Response &response) {
                              if (!done)
                                  return;
                              if (!response.ok) {
                                  done(false, {}, codeForError(response.error), response.error.describe());
                                  return;
                              }
                              QJsonArray playlists;
                              for (const Entries &record : splitRecords(response.entries,
                                                                        {QStringLiteral("playlist")})) {
                                  playlists.append(QJsonObject{
                                      {QStringLiteral("name"), firstValue(record, QStringLiteral("playlist"))},
                                      {QStringLiteral("lastModified"),
                                       firstValue(record, QStringLiteral("last-modified"))},
                                  });
                              }
                              done(true, QJsonObject{{QStringLiteral("playlists"), playlists}}, {}, {});
                          }, replaceKey);
        return {};
    }
    if (cmd == QLatin1String("listPlaylist")) {
        const QString name = str(QStringLiteral("name"));
        if (name.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A playlist name is required."));
        const int offset = qBound(0, integer(QStringLiteral("offset")), 1000000000);
        const int limit = qBound(1, integer(QStringLiteral("limit"), 200), 5000);
        runSongs(QStringLiteral("listplaylistinfo"), {name, buildRange(offset, offset + limit)}, done, Q,
                 {QStringLiteral("file")}, replaceKey);
        return {};
    }
    if (cmd == QLatin1String("loadPlaylist")) {
        const QString name = str(QStringLiteral("name"));
        const QString mode = str(QStringLiteral("mode"), QStringLiteral("replace"));
        if (name.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A playlist name is required."));
        if (mode == QLatin1String("append")) {
            _client.exec(QStringLiteral("listplaylistinfo"), {name},
                         [this, done](const Response &response) {
                             if (!response.ok) {
                                 if (done)
                                     done(false, {}, codeForError(response.error),
                                          response.error.describe());
                                 return;
                             }
                             QStringList files;
                             for (const Entries &record : splitRecords(response.entries,
                                                                       {QStringLiteral("file")}))
                                 files.append(firstValue(record, QStringLiteral("file")));
                             auto step = std::make_shared<std::function<void(int)>>();
                             auto added = std::make_shared<int>(0);
                             *step = [this, files, step, added, done](int at) {
                                 if (at >= files.size()) {
                                     requestRefresh(FragQueueVer | FragStatus | FragCurrentSong | FragNextSong);
                                     if (done)
                                         done(true, QJsonObject{{QStringLiteral("added"), *added}}, {}, {});
                                     return;
                                 }
                                 QList<QStringList> commands;
                                 const int end = qMin(at + 100, files.size());
                                 for (int i = at; i < end; ++i)
                                     commands.append({QStringLiteral("add"), files.at(i)});
                                 const int batchCount = commands.size();
                                 _client.execBatch(commands,
                                                   [step, added, end, batchCount](bool ok, const QList<Response> &results,
                                                                                  const Error &) {
                                                       if (ok)
                                                           *added += batchCount;
                                                       else
                                                           *added += int(results.size());
                                                       (*step)(end);
                                                   });
                             };
                             (*step)(0);
                         });
            return {};
        }
        QStringList args = {name};
        const int offset = integer(QStringLiteral("offset"), -1);
        const int limit = integer(QStringLiteral("limit"), -1);
        if (offset >= 0)
            args.append(buildRange(offset, limit >= 0 ? offset + limit : -1));
        auto doLoad = [this, done, mode, args] {
            _client.exec(QStringLiteral("load"), args,
                         [this, done, mode](const Response &response) {
                             if (!response.ok) {
                                 if (done)
                                     done(false, {}, codeForError(response.error), response.error.describe());
                                 return;
                             }
                             if (mode != QLatin1String("play")) {
                                 requestRefresh(FragQueueVer | FragStatus | FragCurrentSong | FragNextSong);
                                 if (done)
                                     done(true, {}, {}, {});
                                 return;
                             }
                             _client.exec(QStringLiteral("play"), {},
                                          [this, done](const Response &playResponse) {
                                              requestRefresh(FragQueueVer | FragStatus | FragCurrentSong | FragNextSong);
                                              if (done) {
                                                  if (playResponse.ok)
                                                      done(true, {}, {}, {});
                                                  else
                                                      done(false, {}, codeForError(playResponse.error),
                                                           playResponse.error.describe());
                                              }
                                          });
                         });
        };
        if (mode == QLatin1String("replace") || mode == QLatin1String("play")) {
            _client.exec(QStringLiteral("clear"), {},
                         [this, done, doLoad](const Response &response) {
                             if (!response.ok) {
                                 if (done)
                                     done(false, {}, codeForError(response.error), response.error.describe());
                                 return;
                             }
                             doLoad();
                         });
        } else {
            doLoad();
        }
        return {};
    }
    if (cmd == QLatin1String("savePlaylist")) {
        const QString name = str(QStringLiteral("name"));
        if (name.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A playlist name is required."));
        runOk(QStringLiteral("save"), {name}, done);
        return {};
    }
    if (cmd == QLatin1String("renamePlaylist")) {
        const QString from = str(QStringLiteral("from"));
        const QString to = str(QStringLiteral("to"));
        if (from.isEmpty() || to.isEmpty())
            return failNow(QStringLiteral("invalid-argument"),
                           QStringLiteral("Both playlist names are required."));
        runOk(QStringLiteral("rename"), {from, to}, done);
        return {};
    }
    if (cmd == QLatin1String("deletePlaylist")) {
        const QString name = str(QStringLiteral("name"));
        if (name.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A playlist name is required."));
        runOk(QStringLiteral("rm"), {name}, done);
        return {};
    }

    // Outputs.
    if (cmd == QLatin1String("outputs")) {
        _client.execQuery(QStringLiteral("outputs"), {},
                          [done](const Response &response) {
                              if (!done)
                                  return;
                              if (!response.ok) {
                                  done(false, {}, codeForError(response.error), response.error.describe());
                                  return;
                              }
                              QJsonArray outputs;
                              for (const Entries &record : splitRecords(response.entries,
                                                                        {QStringLiteral("outputid")})) {
                                  outputs.append(QJsonObject{
                                      {QStringLiteral("id"), intValue(record, QStringLiteral("outputid"))},
                                      {QStringLiteral("name"), firstValue(record, QStringLiteral("outputname"))},
                                      {QStringLiteral("enabled"),
                                       boolValue(record, QStringLiteral("outputenabled"))},
                                      {QStringLiteral("plugin"), firstValue(record, QStringLiteral("plugin"))},
                                  });
                              }
                              done(true, QJsonObject{{QStringLiteral("outputs"), outputs}}, {}, {});
                          });
        return {};
    }
    if (cmd == QLatin1String("enableOutput") || cmd == QLatin1String("disableOutput")
        || cmd == QLatin1String("toggleOutput")) {
        const QString verb = cmd == QLatin1String("enableOutput") ? QStringLiteral("enableoutput")
                               : cmd == QLatin1String("disableOutput") ? QStringLiteral("disableoutput")
                                                                       : QStringLiteral("toggleoutput");
        const int outputId = integer(QStringLiteral("outputId"), -1);
        if (outputId < 0)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("An output id is required."));
        runThenRefresh(verb, {QString::number(outputId)}, done, FragOutputs | FragStatus);
        return {};
    }
    if (cmd == QLatin1String("setOutputName")) {
        const int outputId = integer(QStringLiteral("outputId"), -1);
        if (outputId < 0)
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("An output id is required."));
        runThenRefresh(QStringLiteral("outputsetname"),
                       {QString::number(outputId), str(QStringLiteral("name"))}, done,
                       FragOutputs);
        return {};
    }

    // Partitions, neighbors, mounts, messages.
    if (cmd == QLatin1String("partitions")) {
        _client.execQuery(QStringLiteral("listpartitions"), {},
                          [done](const Response &response) {
                              if (!done)
                                  return;
                              if (!response.ok) {
                                  done(false, {}, codeForError(response.error), response.error.describe());
                                  return;
                              }
                              QJsonArray partitions;
                              for (const Entries &record : splitRecords(response.entries,
                                                                        {QStringLiteral("partition")})) {
                                  partitions.append(QJsonObject{
                                      {QStringLiteral("name"), firstValue(record, QStringLiteral("partition"))},
                                      {QStringLiteral("url"), firstValue(record, QStringLiteral("url"))},
                                  });
                              }
                              done(true, QJsonObject{{QStringLiteral("partitions"), partitions}}, {}, {});
                          });
        return {};
    }
    if (cmd == QLatin1String("newPartition")) {
        const QString name = str(QStringLiteral("name"));
        if (name.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A partition name is required."));
        runOk(QStringLiteral("newpartition"), {name}, done);
        return {};
    }
    if (cmd == QLatin1String("deletePartition")) {
        const QString name = str(QStringLiteral("name"));
        if (name.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A partition name is required."));
        runOk(QStringLiteral("delpartition"), {name}, done);
        return {};
    }
    if (cmd == QLatin1String("switchPartition")) {
        const QString name = str(QStringLiteral("name"));
        if (name.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("A partition name is required."));
        _client.switchPartition(name, [this, done](bool ok, const Error &error) {
            if (done) {
                if (ok)
                    done(true, {}, {}, {});
                else
                    done(false, {}, codeForError(error), error.describe());
            }
            if (ok)
                requestRefresh(FragFull);
        });
        return {};
    }
    if (cmd == QLatin1String("neighbors")) {
        _client.execQuery(QStringLiteral("neighbors"), {},
                          [done](const Response &response) {
                              if (!done)
                                  return;
                              if (!response.ok) {
                                  done(false, {}, codeForError(response.error), response.error.describe());
                                  return;
                              }
                              done(true,
                                   QJsonObject{{QStringLiteral("neighbors"),
                                                recordsToJson(response.entries, {QStringLiteral("neighbor")})}},
                                   {}, {});
                          });
        return {};
    }
    if (cmd == QLatin1String("mounts")) {
        _client.execQuery(QStringLiteral("listmounts"), {},
                          [done](const Response &response) {
                              if (!done)
                                  return;
                              if (!response.ok) {
                                  done(false, {}, codeForError(response.error), response.error.describe());
                                  return;
                              }
                              done(true,
                                   QJsonObject{{QStringLiteral("mounts"),
                                                recordsToJson(response.entries, {QStringLiteral("mount")})}},
                                   {}, {});
                          });
        return {};
    }
    if (cmd == QLatin1String("mount")) {
        runOk(QStringLiteral("mount"), {str(QStringLiteral("storage")), str(QStringLiteral("url"))}, done);
        return {};
    }
    if (cmd == QLatin1String("unmount")) {
        runOk(QStringLiteral("unmount"), {str(QStringLiteral("storage"))}, done);
        return {};
    }
    if (cmd == QLatin1String("channels")) {
        _client.execQuery(QStringLiteral("channels"), {},
                          [done](const Response &response) {
                              if (!done)
                                  return;
                              if (!response.ok) {
                                  done(false, {}, codeForError(response.error), response.error.describe());
                                  return;
                              }
                              done(true,
                                   QJsonObject{{QStringLiteral("channels"),
                                                recordsToJson(response.entries, {QStringLiteral("channel")})}},
                                   {}, {});
                          });
        return {};
    }
    if (cmd == QLatin1String("sendMessage")) {
        runOk(QStringLiteral("sendmessage"),
              {str(QStringLiteral("channel")), str(QStringLiteral("message"))}, done);
        return {};
    }
    if (cmd == QLatin1String("readMessages")) {
        _client.execQuery(QStringLiteral("readmessages"), {},
                          [done](const Response &response) {
                              if (!done)
                                  return;
                              if (!response.ok) {
                                  done(false, {}, codeForError(response.error), response.error.describe());
                                  return;
                              }
                              done(true,
                                   QJsonObject{{QStringLiteral("messages"),
                                                recordsToJson(response.entries, {QStringLiteral("channel")})}},
                                   {}, {});
                          });
        return {};
    }

    // Stickers.
    if (cmd == QLatin1String("stickerGet") || cmd == QLatin1String("stickerSet")
        || cmd == QLatin1String("stickerDelete") || cmd == QLatin1String("stickerList")) {
        const QString type = str(QStringLiteral("type"), QStringLiteral("song"));
        const QString uri = str(QStringLiteral("uri"));
        const QString name = str(QStringLiteral("name"));
        if (uri.isEmpty() || (cmd != QLatin1String("stickerList") && name.isEmpty()))
            return failNow(QStringLiteral("invalid-argument"),
                           QStringLiteral("A sticker URI and name are required."));
        if (cmd == QLatin1String("stickerGet")) {
            runObject(QStringLiteral("sticker"), {QStringLiteral("get"), type, uri, name}, done, Q);
        } else if (cmd == QLatin1String("stickerSet")) {
            runObject(QStringLiteral("sticker"),
                      {QStringLiteral("set"), type, uri, name, str(QStringLiteral("value"))}, done);
        } else if (cmd == QLatin1String("stickerDelete")) {
            runObject(QStringLiteral("sticker"),
                      {QStringLiteral("delete"), type, uri, name}, done);
        } else {
            _client.execQuery(QStringLiteral("sticker"), {QStringLiteral("list"), type, uri},
                              [done](const Response &response) {
                                  if (!done)
                                      return;
                                  if (!response.ok) {
                                      done(false, {}, codeForError(response.error), response.error.describe());
                                      return;
                                  }
                                  done(true,
                                       QJsonObject{{QStringLiteral("stickers"),
                                                    entriesToObject(response.entries)}},
                                       {}, {});
                              });
        }
        return {};
    }
    if (cmd == QLatin1String("stickerFind")) {
        QStringList args = {QStringLiteral("find"), str(QStringLiteral("type"), QStringLiteral("song")),
                            str(QStringLiteral("name"))};
        const QString value = str(QStringLiteral("value"));
        if (!value.isEmpty())
            args.append(value);
        runSongs(QStringLiteral("sticker"), args, done, Q);
        return {};
    }

    // Statistics and server facts.
    if (cmd == QLatin1String("stats")) {
        runObject(QStringLiteral("stats"), {}, done, Q);
        return {};
    }
    if (cmd == QLatin1String("serverInfo")) {
        _client.execQuery(QStringLiteral("stats"), {}, [this, done](const Response &statsResponse) {
            QJsonObject result;
            result.insert(QStringLiteral("version"), _client.serverVersion());
            result.insert(QStringLiteral("stats"),
                          statsResponse.ok ? entriesToObject(statsResponse.entries) : QJsonObject{});
            _client.execQuery(QStringLiteral("config"), {}, [done, result](const Response &configResponse) mutable {
                result.insert(QStringLiteral("configPath"),
                              configResponse.ok
                                  ? firstValue(configResponse.entries, QStringLiteral("config"))
                                  : QString());
                if (done)
                    done(true, result, {}, {});
            });
        });
        return {};
    }

    // Artwork and lyrics.
    if (cmd == QLatin1String("artwork")) {
        const QString uri = str(QStringLiteral("uri"));
        const int edge = qBound(0, integer(QStringLiteral("edge"), 0), 1600);
        const bool priority = request.value(QStringLiteral("priority")).toBool(false);
        const bool fresh = request.value(QStringLiteral("fresh")).toBool(false);
        const QString requestKey = str(QStringLiteral("requestKey"));
        requestArtwork(uri, edge, priority, fresh, requestKey,
                       [done](bool ok, const QJsonObject &result, const Error &error) {
                           if (!done)
                               return;
                           if (ok)
                               done(true, result, {}, {});
                           else
                               done(false, {}, codeForError(error),
                                    error.describe().isEmpty() ? QStringLiteral("No artwork available")
                                                               : error.describe());
                       });
        return {};
    }
    if (cmd == QLatin1String("artworkForAlbum")) {
        const QString album = str(QStringLiteral("album"));
        if (album.isEmpty())
            return failNow(QStringLiteral("invalid-argument"), QStringLiteral("An album is required."));
        const QString albumArtist = str(QStringLiteral("albumArtist"));
        const int albumEdge = qBound(0, integer(QStringLiteral("edge"), 0), 1600);
        const bool priority = request.value(QStringLiteral("priority")).toBool(false);
        const bool fresh = request.value(QStringLiteral("fresh")).toBool(false);
        const QString requestKey = str(QStringLiteral("requestKey"));
        const QString resolverKey = _client.endpointKey() + QLatin1Char('|') + album
            + QLatin1Char('|') + albumArtist;
        auto finishOk = [done, album, albumArtist, resolverKey, this](
                            const QString &uri, const QJsonObject &result) {
            _albumResolver.insert(resolverKey, uri);
            if (_albumResolver.size() > 256)
                _albumResolver.remove(_albumResolver.begin().key());
            QJsonObject out = result;
            out.insert(QStringLiteral("album"), album);
            out.insert(QStringLiteral("albumArtist"), albumArtist);
            if (done)
                done(true, out, {}, {});
        };
        auto doFind = [this, done, finishOk, album, albumArtist, albumEdge, priority, fresh, requestKey] {
            QList<QPair<QString, QString>> conditions = {{QStringLiteral("album"), album}};
            if (!albumArtist.isEmpty())
                conditions.append({QStringLiteral("albumartist"), albumArtist});
            bool filterOk = false;
            const QStringList filterArgs = buildFilterArgs(conditions, QStringLiteral("=="), &filterOk);
            if (!filterOk) {
                if (done)
                    done(false, {}, QStringLiteral("invalid-argument"), QStringLiteral("Invalid album filter."));
                return;
            }
            QStringList findArgs = filterArgs;
            findArgs.append(QStringLiteral("window"));
            findArgs.append(QStringLiteral("0:3"));
            _client.execQuery(QStringLiteral("find"), findArgs,
                              [this, done, finishOk, albumEdge, priority, fresh, requestKey](const Response &response) {
                                  const QList<Entries> records =
                                      splitRecords(response.entries, {QStringLiteral("file")});
                                  QStringList uris;
                                  for (const Entries &record : records) {
                                      const QString u = firstValue(record, QStringLiteral("file"));
                                      if (!u.isEmpty())
                                          uris.append(u);
                                  }
                                  if (!response.ok || uris.isEmpty()) {
                                      if (done)
                                          done(false, {}, QStringLiteral("no-artwork"),
                                               QStringLiteral("No track found for this album"));
                                      return;
                                  }
                                  auto attempt = std::make_shared<std::function<void(int, const Error &)>>();
                                  *attempt = [this, done, finishOk, uris, albumEdge, priority, fresh,
                                              requestKey, attempt](int index, const Error &lastError) {
                                      if (index >= uris.size()) {
                                          if (done)
                                              done(false, {}, codeForError(lastError),
                                                   lastError.describe().isEmpty()
                                                       ? QStringLiteral("No artwork available")
                                                       : lastError.describe());
                                          return;
                                      }
                                      const QString uri = uris.at(index);
                                      requestArtwork(uri, albumEdge, priority, fresh, requestKey,
                                                     [finishOk, attempt, index, uri](bool ok, const QJsonObject &result,
                                                                                     const Error &error) {
                                                         if (ok)
                                                             finishOk(uri, result);
                                                         else
                                                             (*attempt)(index + 1, error);
                                                     });
                                  };
                                  (*attempt)(0, Error{});
                              });
        };
        const QString cachedUri = _albumResolver.value(resolverKey);
        if (!cachedUri.isEmpty()) {
            requestArtwork(cachedUri, albumEdge, priority, fresh, requestKey,
                           [doFind, finishOk, cachedUri](bool ok, const QJsonObject &result, const Error &) {
                               if (ok)
                                   finishOk(cachedUri, result);
                               else
                                   doFind();
                           });
            return {};
        }
        doFind();
        return {};
    }
    if (cmd == QLatin1String("artistBanner")) {
        const QString artist = str(QStringLiteral("artist"));
        const int edge = qBound(0, integer(QStringLiteral("edge"), 1600), 1600);
        const bool priority = request.value(QStringLiteral("priority")).toBool(false);
        const QString requestKey = str(QStringLiteral("requestKey"));
        requestArtistBanner(artist, str(QStringLiteral("mbid")), edge, priority, requestKey,
                            [done](bool ok, const QJsonObject &result, const Error &error) {
                                if (!done)
                                    return;
                                if (ok)
                                    done(true, result, {}, {});
                                else
                                    done(false, {}, codeForError(error),
                                         error.describe().isEmpty()
                                             ? QStringLiteral("No artist banner available")
                                             : error.describe());
                            });
        return {};
    }
    if (cmd == QLatin1String("lyrics")) {
        resolveLyrics(request, done);
        return {};
    }

    // Raw command passthrough: classified onto a lane by verb. Known
    // read-only verbs ride Query; mutations and unclassified verbs ride
    // Control. Connection-local verbs that would break group state are
    // refused. Responses are wire-bounded (8 MiB); exceeding the bound
    // fails the operation and drops that lane's connection.
    if (cmd == QLatin1String("rawCommand")) {
        const QString line = str(QStringLiteral("line")).trimmed();
        if (line.isEmpty() || line.contains(QLatin1Char('\n')) || line.contains(QLatin1Char('\r'))
            || line.size() > 4096)
            return failNow(QStringLiteral("invalid-argument"),
                           QStringLiteral("A single-line command is required."));
        const QStringList parts = line.split(QLatin1Char(' '), Qt::SkipEmptyParts);
        const QString verb = parts.isEmpty() ? QString() : parts.first().toLower();
        if (verb == QLatin1String("albumart") || verb == QLatin1String("readpicture"))
            return failNow(QStringLiteral("invalid-argument"),
                           QStringLiteral("Use the artwork command for binary artwork."));
        if (verb == QLatin1String("idle") || verb == QLatin1String("noidle")
            || verb == QLatin1String("close") || verb == QLatin1String("kill")
            || verb == QLatin1String("password") || verb == QLatin1String("partition")
            || verb == QLatin1String("binarylimit") || verb == QLatin1String("command_list_ok_begin")
            || verb == QLatin1String("command_list_end") || verb == QLatin1String("command_list_begin"))
            return failNow(QStringLiteral("invalid-argument"),
                           QStringLiteral("That command would break the player connection."));
        static const QSet<QString> readVerbs = {
            QStringLiteral("status"), QStringLiteral("currentsong"), QStringLiteral("playlistinfo"),
            QStringLiteral("playlist"), QStringLiteral("playlistid"), QStringLiteral("plchanges"),
            QStringLiteral("plchangesposid"), QStringLiteral("search"), QStringLiteral("find"),
            QStringLiteral("list"), QStringLiteral("lsinfo"), QStringLiteral("count"),
            QStringLiteral("stats"), QStringLiteral("outputs"), QStringLiteral("listpartitions"),
            QStringLiteral("listplaylists"), QStringLiteral("listplaylistinfo"),
            QStringLiteral("listmounts"), QStringLiteral("neighbors"), QStringLiteral("channels"),
            QStringLiteral("readmessages"), QStringLiteral("getvol"), QStringLiteral("protocol"),
            QStringLiteral("tagtypes"), QStringLiteral("commands"), QStringLiteral("config"),
            QStringLiteral("decoders"), QStringLiteral("urlhandlers"), QStringLiteral("playlistlength"),
            QStringLiteral("stickernames"), QStringLiteral("stickertypes"),
        };
        bool isRead = readVerbs.contains(verb);
        if (verb == QLatin1String("sticker") && parts.size() >= 2) {
            const QString sub = parts.at(1).toLower();
            isRead = sub == QLatin1String("get") || sub == QLatin1String("list")
                || sub == QLatin1String("find");
        }
        const Client::Lane lane = isRead ? Q : Client::Lane::Control;
        _client.execRaw(line, [this, done, lane](const Response &response) {
            if (lane == Client::Lane::Control && response.ok)
                requestRefresh(FragFull);
            if (!done)
                return;
            if (!response.ok) {
                done(false, {}, codeForError(response.error), response.error.describe());
                return;
            }
            QJsonArray pairs;
            for (const auto &pair : response.entries) {
                if (!pair.first.isEmpty())
                    pairs.append(QJsonObject{{QStringLiteral("k"), pair.first},
                                              {QStringLiteral("v"), pair.second}});
            }
            done(true, QJsonObject{{QStringLiteral("pairs"), pairs}}, {}, {});
        }, lane, 8 * 1024 * 1024);
        return {};
    }

    return failNow(QStringLiteral("unsupported-command"),
                   QStringLiteral("Unknown MPD player command: ") + cmd);
}

} // namespace vb::mpd
