#pragma once

#include <QByteArray>
#include <QIODevice>
#include <QJsonArray>
#include <QJsonObject>
#include <QList>
#include <QObject>
#include <QPair>
#include <QSet>
#include <QString>
#include <QStringList>
#include <QTimer>

#include <chrono>
#include <deque>
#include <functional>
#include <memory>

class QLocalSocket;
class QTcpSocket;

namespace vb::mpd {

// One MPD error: either a server ACK line ("ACK [code@offset] {command}
// message") or a locally generated failure (not connected, timeout,
// disconnect). `valid` separates "no error" from a zero-coded ACK.
struct Error {
    bool valid = false;
    int code = -1;
    int offset = -1;
    QString command;
    QString message;

    QString describe() const;
};

struct Response {
    bool ok = false;
    // Ordered verbatim "key: value" pairs. Repeated keys are meaningful in
    // the MPD protocol (multi-value tags, one record per song), so nothing
    // collapses them at this layer.
    QList<QPair<QString, QString>> entries;
    Error error;
};

using Entries = QList<QPair<QString, QString>>;
using Callback = std::function<void(const Response &)>;
using BinaryCallback = std::function<void(bool ok, const QByteArray &data, qint64 totalSize,
                                          const QString &mime, const Error &)>;
using BatchCallback = std::function<void(bool ok, const QList<Response> &results, const Error &)>;

struct Config {
    QString host = QStringLiteral("localhost");
    int port = 6600;
    // When non-empty the client dials this Unix socket instead of host/port.
    QString socketPath;
    QString password;
    int timeoutMs = 10000;

    bool usesUnixSocket() const { return !socketPath.isEmpty(); }
    bool sameConnection(const Config &other) const
    {
        return host == other.host && port == other.port && socketPath == other.socketPath
            && password == other.password && timeoutMs == other.timeoutMs;
    }
    // Endpoint identity for cache keys. Never includes the password.
    QString endpointKey() const
    {
        return usesUnixSocket() ? QStringLiteral("unix:") + socketPath
                                : QStringLiteral("tcp:") + host + QLatin1Char(':')
                                      + QString::number(port);
    }
};

// --- pure protocol helpers (unit-tested without a socket) ------------------

// Quote one MPD argument: double-quoted, backslash and quote escaped.
QString quoteArg(const QString &arg);
// Trimmed decimal form for numeric arguments ("5", "0.5", "-2.50" -> "-2.5").
QString formatNumber(double value);
// Parse "ACK [code@offset] {command} message". False when the line is not ACK.
bool parseAckLine(const QString &line, Error *error);

QString firstValue(const Entries &entries, const QString &key, const QString &fallback = {});
QStringList allValues(const Entries &entries, const QString &key);
double doubleValue(const Entries &entries, const QString &key, double fallback = 0);
int intValue(const Entries &entries, const QString &key, int fallback = 0);
bool boolValue(const Entries &entries, const QString &key, bool fallback = false);

// Split a flat response into records. A new record starts at any key in
// `startKeys` (case-insensitive); the first record starts at the first entry.
QList<Entries> splitRecords(const Entries &entries, const QStringList &startKeys);

// Canonical JSON key for an MPD tag: known tags map to their usual camelCase
// ("AlbumArtist" -> "albumArtist"); anything else is first-lowercased after
// splitting on '_'/'-' ("MUSICBRAINZ_TRACKID" -> "musicbrainzTrackid").
QString canonicalKey(const QString &mpdKey);
// True when the MPD entry key holds a number that entriesToObject turns
// into a JSON number rather than a string.
bool isNumericEntryKey(const QString &canonical, const QString &rawKey);

// One record as a JSON object: repeated keys become arrays, well-known
// numeric keys become numbers.
QJsonObject entriesToObject(const Entries &entries);
// Whole response as record objects (see splitRecords).
QJsonArray recordsToJson(const Entries &entries, const QStringList &startKeys);

// Build MPD 0.21+ filter arguments from (tag, value) conditions. MPD ANDs
// multiple filter arguments; a single argument carries one parenthesized
// condition ("(artist contains 'x')"). Tags must be plain identifiers;
// values are single-quoted with backslash escapes. `ok` reports validity.
QStringList buildFilterArgs(const QList<QPair<QString, QString>> &conditions,
                            const QString &op, bool *ok = nullptr);
// "start:end" window argument; end < 0 means open-ended ("start:").
QString buildRange(qint64 start, qint64 endExclusive);

// --- the client -------------------------------------------------------------
//
// Four connections to the same server, all on the caller's (Qt) thread:
//
// - Control: mutations, playback commands and authoritative state reads.
// A FIFO, serialized because MPD answers in order on one connection;
// command_list batches ride this queue (or the Query queue, never split).
// - Query: bulk read-only work (search, library, queue pages, plchanges).
// Supersede-able: queued items can be cancelled by replacement key.
// - Idle: blocks in `idle...` and reports which subsystems changed.
// - Artwork: binary albumart/readpicture chunk loops, so bulk binary
// transfers can never sit ahead of control/search commands.
//
// Endpoint and partition generations fence every operation: bumping a
// generation settles affected pending work exactly once with an error the
// caller can distinguish (see Error messages "cancelled"/"stale-*"), and
// late responses for superseded operations are drained and discarded.
//
// The client never spawns a process and never speaks to anything but the
// configured MPD endpoint. Disconnection of the Control lane fails the
// group; Query/Idle/Artwork drops retry independently. Reconnect uses
// exponential backoff (1 s doubling to 30 s, reset on greeting+auth).
class Client : public QObject {
public:
    explicit Client(QObject *parent = nullptr);
    ~Client() override;

    Client(const Client &) = delete;
    Client &operator=(const Client &) = delete;

    enum class Lane { Control, Query };

    std::function<void(const QString &serverVersion)> connected;
    std::function<void(const QString &reason)> disconnected;
    std::function<void(const QStringList &subsystems)> idleChanged;

    // (Re)point the client. A changed connection target drops the current
    // sockets, bumps the endpoint generation and restarts backoff; an
    // unchanged one is a no-op besides re-arming a stopped client.
    void configure(const Config &config);
    void reconnectNow();
    // Close all sockets and stop reconnecting until the next configure.
    void disconnectNow();
    void shutdown();

    bool isConnected() const { return _ctrl.ready; }
    bool queryReady() const { return _query.ready; }
    bool idleReady() const { return _idle.device != nullptr && _idle.stage == Stage::Ready; }
    bool artReady() const { return _artReady; }
    bool isConfigured() const { return _configured; }
    QString serverVersion() const { return _serverVersion; }
    QString lastError() const { return _lastError; }
    QString endpointKey() const { return _config.endpointKey(); }
    const Config &config() const { return _config; }
    int endpointGeneration() const { return _endpointGen; }
    int partitionGeneration() const { return _partitionGen; }
    QString selectedPartition() const { return _selectedPartition; }

    // Capability discovery (`commands` verb), per endpoint generation.
    bool capabilitiesKnown() const { return _capsKnown; }
    bool hasCapability(const QString &verb) const { return _capabilities.contains(verb); }

    // One command on the Control lane (default) or Query lane.
    // `replaceKey` enables supersession of still-queued work with the same
    // key via cancelQueued. Arguments are quoted uniformly.
    void exec(const QString &verb, const QStringList &args, Callback callback);
    void exec(const QString &verb, const QStringList &args, Callback callback,
              Lane lane, const QString &replaceKey = {}, qint64 maxWireBytes = 0);
    void execQuery(const QString &verb, const QStringList &args, Callback callback,
                   const QString &replaceKey = {}, qint64 maxWireBytes = 0);
    // One verbatim command line (the raw-command escape hatch). The caller
    // owns validation; the line must carry no newline. `maxWireBytes` bounds
    // the materialized response; exceeding it fails the operation and drops
    // the lane connection (protocol state cannot be resynchronized safely).
    void execRaw(const QString &line, Callback callback, Lane lane = Lane::Control,
                 qint64 maxWireBytes = 0);
    // command_list_ok_begin/end batch on one lane. Each entry is verb +
    // arguments. Partial results before an ACK are returned with ok=false.
    void execBatch(const QList<QStringList> &commands, BatchCallback callback);
    void execBatch(const QList<QStringList> &commands, BatchCallback callback, Lane lane,
                   qint64 maxWireBytes = 0);
    // One albumart/readpicture chunk request on the artwork connection.
    void execBinary(const QString &verb, const QStringList &args, BinaryCallback callback);

    // Drop still-queued Control/Query operations carrying `replaceKey`
    // (settled exactly once with a "cancelled" error). Active operations
    // are marked suppressed: their responses drain and the callback fires
    // once with "cancelled" instead of the data. Returns items affected.
    int cancelQueued(const QString &replaceKey);

    // Switch partition on Control, then re-seat Query/Idle/Artwork into the
    // same partition before admitting new work there. done(ok) reports the
    // Control-side selection; lane reseats proceed regardless of later
    // lane failures (each lane retries independently into the partition).
    using PartitionDone = std::function<void(bool ok, const Error &)>;
    void switchPartition(const QString &name, PartitionDone done);

private:
    enum class Stage { Greeting, Auth, Partition, Ready };

    struct Pending {
        enum class Kind { Simple, Batch, Binary, PartitionSwitch } kind = Kind::Simple;
        Callback callback;
        BatchCallback batchCallback;
        BinaryCallback binaryCallback;
        PartitionDone partitionDone;
        QString partitionName;
        QByteArray wire;
        QList<Response> batchResults;
        Entries entries;
        Lane lane = Lane::Control;
        QString replaceKey;
        int endpointGen = 0;
        int partitionGen = 0;
        qint64 wireBytes = 0;
        qint64 maxWireBytes = 32 * 1024 * 1024;
        bool suppressed = false;
        std::chrono::steady_clock::time_point createdAt = std::chrono::steady_clock::now();
        // Binary state (Kind::Binary).
        bool binaryStarted = false;
        bool binaryDone = false;
        qint64 binaryTotal = -1;
        int binaryExpected = 0;
        QByteArray binaryData;
        QString binaryMime;
    };

    struct Sock {
        QIODevice *device = nullptr;
        QTcpSocket *tcp = nullptr;
        QLocalSocket *local = nullptr;
        QByteArray rx;
        Stage stage = Stage::Greeting;
        bool greetingRead = false;
        QStringList idleSubsystems;
        QString pendingPartition; // applied after auth, before Ready
    };

    enum class SockKind { Control, Query, Idle, Artwork };

    struct TextLane {
        Sock sock;
        bool ready = false;
        std::unique_ptr<Pending> active;
        std::deque<std::unique_ptr<Pending>> queue;
        QTimer ioTimer;
        QTimer retryTimer;
        int linesThisTurn = 0;
        bool yieldPending = false;
    };

    void openSocket(Sock &sock, SockKind kind);
    void closeSocket(Sock &sock);
    void writeLine(Sock &sock, const QByteArray &line);
    void startIdle();
    void armIdleSocket();
    void startArtwork();
    void startQuery();
    void requestCapabilities();
    void reseatLanesForPartition();
    void noteActivity(TextLane &lane);
    void sendNext(TextLane &lane);
    void finishActive(TextLane &lane, const Response &response);
    void failLane(TextLane &lane, const QString &reason);
    void onTextDisconnected(SockKind kind, const QString &reason);
    void onIdleDisconnected();
    void processText(TextLane &lane, SockKind kind);
    void processIdle();
    void processArtwork();
    void sendNextArtwork();
    void finishArtworkActive(const Response &response);
    void failArtworkAll(const QString &reason);
    void onArtDisconnected(const QString &reason);
    void noteArtActivity();
    bool handleGreetingLine(Sock &sock, SockKind kind, const QString &line);
    void finishGreeting(Sock &sock, SockKind kind);
    void checkDeadlines();
    void enqueue(TextLane &lane, std::unique_ptr<Pending> pending);
    Error generationError(const Pending &pending) const;

    Config _config;
    bool _configured = false;
    bool _shutdown = false;
    QString _serverVersion;
    QString _lastError;
    int _backoffMs = 1000;
    int _endpointGen = 0;
    int _partitionGen = 0;
    QString _selectedPartition;
    QSet<QString> _capabilities;
    bool _capsKnown = false;

    TextLane _ctrl;
    TextLane _query;

    Sock _idle;
    // Idle subsystems actually subscribed; unrecognized names are pruned
    // at runtime when the server ACKs the idle command for them.
    QStringList _idleSubs;
    Sock _art;
    bool _artReady = false;
    bool _artBinaryLimitPending = false;
    bool _artYieldPending = false;
    int _artLinesThisTurn = 0;

    std::unique_ptr<Pending> _artActive;
    std::deque<std::unique_ptr<Pending>> _artQueue;

    QTimer _idleRetryTimer;
    QTimer _artTimer;
    QTimer _artRetryTimer;
    QTimer _artWaitTimer;
    QTimer _deadlineTimer;
};

} // namespace vb::mpd
