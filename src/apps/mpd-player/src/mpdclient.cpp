#include "mpdclient.h"

#include <QLocalSocket>
#include <QRegularExpression>
#include <QTcpSocket>

#include <algorithm>
#include <cstdio>

namespace vb::mpd {

namespace {

const QStringList kIdleSubsystems = {
    QStringLiteral("player"), QStringLiteral("playlist"), QStringLiteral("options"),
    QStringLiteral("mixer"), QStringLiteral("output"), QStringLiteral("database"),
    QStringLiteral("update"), QStringLiteral("stored_playlist"), QStringLiteral("partition"),
    QStringLiteral("sticker"), QStringLiteral("message"), QStringLiteral("replay_gain"),
};

constexpr qsizetype kMaxGreetingBytes = 4 * 1024;
constexpr qsizetype kMaxRxBytes = 16 * 1024 * 1024;
constexpr qint64 kDefaultMaxWireBytes = 16 * 1024 * 1024;
constexpr qsizetype kMaxProtocolLineBytes = 8 * 1024 * 1024;
constexpr qint64 kMaxQueuedWireBytesPerLane = 16 * 1024 * 1024;
constexpr int kMaxBinaryChunkBytes = 8 * 1024 * 1024;
constexpr int kLinesPerTurn = 8192;

// Read once: the per-line receive loops used to query the environment
// (a locked getenv) for every protocol line.
bool debugEnabled()
{
    static const bool enabled = qEnvironmentVariableIsSet("VB_MPD_DEBUG");
    return enabled;
}
constexpr int kOperationDeadlineMs = 120000;

const QHash<QString, QString> &knownKeyMap()
{
    static const QHash<QString, QString> map = {
        {QStringLiteral("file"), QStringLiteral("file")},
        {QStringLiteral("duration"), QStringLiteral("duration")},
        {QStringLiteral("time"), QStringLiteral("time")},
        {QStringLiteral("last-modified"), QStringLiteral("lastModified")},
        {QStringLiteral("album"), QStringLiteral("album")},
        {QStringLiteral("albumartist"), QStringLiteral("albumArtist")},
        {QStringLiteral("album_sort"), QStringLiteral("albumSort")},
        {QStringLiteral("artist"), QStringLiteral("artist")},
        {QStringLiteral("artist_sort"), QStringLiteral("artistSort")},
        {QStringLiteral("composer"), QStringLiteral("composer")},
        {QStringLiteral("performer"), QStringLiteral("performer")},
        {QStringLiteral("conductor"), QStringLiteral("conductor")},
        {QStringLiteral("genre"), QStringLiteral("genre")},
        {QStringLiteral("title"), QStringLiteral("title")},
        {QStringLiteral("track"), QStringLiteral("track")},
        {QStringLiteral("disc"), QStringLiteral("disc")},
        {QStringLiteral("date"), QStringLiteral("date")},
        {QStringLiteral("label"), QStringLiteral("label")},
        {QStringLiteral("comment"), QStringLiteral("comment")},
        {QStringLiteral("name"), QStringLiteral("name")},
        {QStringLiteral("pos"), QStringLiteral("pos")},
        {QStringLiteral("id"), QStringLiteral("id")},
        {QStringLiteral("playlist"), QStringLiteral("playlist")},
        {QStringLiteral("directory"), QStringLiteral("directory")},
    };
    return map;
}

const QHash<QString, bool> &numericKeys()
{
    static const QHash<QString, bool> keys = {
        {QStringLiteral("duration"), true}, {QStringLiteral("time"), true},
        {QStringLiteral("elapsed"), true}, {QStringLiteral("bitrate"), true},
        {QStringLiteral("pos"), true}, {QStringLiteral("id"), true},
        {QStringLiteral("volume"), true}, {QStringLiteral("playlist"), true},
        {QStringLiteral("playlistlength"), true}, {QStringLiteral("song"), true},
        {QStringLiteral("songid"), true}, {QStringLiteral("nextsong"), true},
        {QStringLiteral("nextsongid"), true}, {QStringLiteral("uptime"), true},
        {QStringLiteral("playtime"), true}, {QStringLiteral("artists"), true},
        {QStringLiteral("albums"), true}, {QStringLiteral("songs"), true},
        {QStringLiteral("db_update"), true}, {QStringLiteral("db_playtime"), true},
        {QStringLiteral("crossfade"), true}, {QStringLiteral("mixrampdelay"), true},
        {QStringLiteral("outputid"), true}, {QStringLiteral("size"), true},
        {QStringLiteral("binary"), true},
    };
    return keys;
}

bool isNumericKey(const QString &canonical, const QString &rawKey)
{
    return numericKeys().contains(canonical) || numericKeys().contains(rawKey);
}

// "key: value" or "key:value" -> (key, value-with-one-leading-space-trimmed).
QPair<QString, QString> splitPair(const QString &line)
{
    const int colon = line.indexOf(QLatin1Char(':'));
    if (colon < 0)
        return {line.trimmed(), QString()};
    QString value = line.mid(colon + 1);
    if (value.startsWith(QLatin1Char(' ')))
        value.remove(0, 1);
    return {line.left(colon).trimmed(), value};
}

QByteArray buildWire(const QString &verb, const QStringList &args)
{
    QString line = verb;
    for (const QString &arg : args) {
        line += QLatin1Char(' ');
        line += quoteArg(arg);
    }
    line += QLatin1Char('\n');
    return line.toUtf8();
}

Error localError(const QString &message)
{
    Error error;
    error.valid = true;
    error.message = message;
    return error;
}

QJsonValue jsonValueFor(const QString &canonical, const QString &rawKey, const QString &text)
{
    if (isNumericKey(canonical, rawKey)) {
        bool ok = false;
        const double number = text.toDouble(&ok);
        return ok ? QJsonValue(number) : QJsonValue(text);
    }
    return QJsonValue(text);
}

void insertIntoObject(QJsonObject &object, const QString &key, const QJsonValue &value)
{
    auto existing = object.find(key);
    if (existing == object.end()) {
        object.insert(key, value);
    } else if (existing->isArray()) {
        QJsonArray array = existing->toArray();
        array.append(value);
        object.insert(key, array);
    } else {
        object.insert(key, QJsonArray{*existing, value});
    }
}

} // namespace

QString Error::describe() const
{
    if (!valid)
        return QString();
    if (code >= 0) {
        QString out = QStringLiteral("ACK [%1@%2]").arg(code).arg(offset);
        if (!command.isEmpty())
            out += QStringLiteral(" {") + command + QLatin1Char('}');
        if (!message.isEmpty())
            out += QLatin1Char(' ') + message;
        return out;
    }
    return message;
}

QString quoteArg(const QString &arg)
{
    QString out;
    out.reserve(arg.size() + 2);
    out += QLatin1Char('"');
    for (const QChar ch : arg) {
        // The protocol is line-based: a literal CR/LF inside an argument
        // would terminate the command and inject a second one. Fold every
        // C0 control except tab to a space; MPD arguments never need them.
        if ((ch.unicode() < 0x20 && ch != QLatin1Char('\t')) || ch.unicode() == 0x7f) {
            out += QLatin1Char(' ');
            continue;
        }
        if (ch == QLatin1Char('\\') || ch == QLatin1Char('"'))
            out += QLatin1Char('\\');
        out += ch;
    }
    out += QLatin1Char('"');
    return out;
}

QString formatNumber(double value)
{
    if (value == 0)
        return QStringLiteral("0");
    QString text = QString::number(value, 'f', 3);
    while (text.endsWith(QLatin1Char('0')))
        text.chop(1);
    if (text.endsWith(QLatin1Char('.')))
        text.chop(1);
    return text;
}

bool parseAckLine(const QString &line, Error *error)
{
    static const QRegularExpression re(
        QStringLiteral("^ACK \\[(\\d+)@(\\d+)\\](?: \\{([^}]*)\\})?(?: (.*))?$"));
    const QRegularExpressionMatch match = re.match(line);
    if (!match.hasMatch())
        return false;
    if (error != nullptr) {
        error->valid = true;
        error->code = match.captured(1).toInt();
        error->offset = match.captured(2).toInt();
        error->command = match.captured(3);
        error->message = match.captured(4);
    }
    return true;
}

QString firstValue(const Entries &entries, const QString &key, const QString &fallback)
{
    for (const auto &pair : entries) {
        if (pair.first.compare(key, Qt::CaseInsensitive) == 0)
            return pair.second;
    }
    return fallback;
}

QStringList allValues(const Entries &entries, const QString &key)
{
    QStringList out;
    for (const auto &pair : entries) {
        if (pair.first.compare(key, Qt::CaseInsensitive) == 0)
            out.append(pair.second);
    }
    return out;
}

double doubleValue(const Entries &entries, const QString &key, double fallback)
{
    const QString text = firstValue(entries, key);
    if (text.isEmpty())
        return fallback;
    bool ok = false;
    const double value = text.toDouble(&ok);
    return ok ? value : fallback;
}

int intValue(const Entries &entries, const QString &key, int fallback)
{
    return int(qRound(doubleValue(entries, key, fallback)));
}

bool boolValue(const Entries &entries, const QString &key, bool fallback)
{
    const QString text = firstValue(entries, key);
    if (text.isEmpty())
        return fallback;
    return text == QLatin1String("1") || text.compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0;
}

QList<Entries> splitRecords(const Entries &entries, const QStringList &startKeys)
{
    QList<Entries> records;
    for (const auto &pair : entries) {
        bool starts = false;
        for (const QString &key : startKeys) {
            if (pair.first.compare(key, Qt::CaseInsensitive) == 0) {
                starts = true;
                break;
            }
        }
        if (starts || records.isEmpty())
            records.append(Entries{});
        records.last().append(pair);
    }
    return records;
}

QString canonicalKey(const QString &mpdKey)
{
    // Tag names are a closed, small vocabulary in practice; cache the
    // canonicalization (the fallback path regex-splits per call).
    static thread_local QHash<QString, QString> cache;
    if (cache.size() > 4096)
        cache.clear();
    const auto cached = cache.constFind(mpdKey);
    if (cached != cache.constEnd())
        return cached.value();
    QString out;
    auto known = knownKeyMap().constFind(mpdKey.toLower());
    if (known != knownKeyMap().constEnd()) {
        out = known.value();
    } else {
        const QStringList words = mpdKey.split(QRegularExpression(QStringLiteral("[_-]")),
                                               Qt::SkipEmptyParts);
        if (words.isEmpty()) {
            out = mpdKey.toLower();
        } else {
            out = words.first().toLower();
            for (int i = 1; i < words.size(); ++i) {
                const QString word = words.at(i).toLower();
                if (!word.isEmpty())
                    out += word.at(0).toUpper() + word.mid(1);
            }
        }
    }
    cache.insert(mpdKey, out);
    return out;
}

bool isNumericEntryKey(const QString &canonical, const QString &rawKey)
{
    return isNumericKey(canonical, rawKey);
}

QJsonObject entriesToObject(const Entries &entries)
{
    QJsonObject object;
    for (const auto &pair : entries) {
        const QString key = canonicalKey(pair.first);
        insertIntoObject(object, key, jsonValueFor(key, pair.first, pair.second));
    }
    return object;
}

QJsonArray recordsToJson(const Entries &entries, const QStringList &startKeys)
{
    // One pass: accumulate the current record's entries and convert on the
    // boundary, avoiding the intermediate QList<Entries> copy of the whole
    // response that splitRecords+entriesToObject would materialize.
    QJsonArray out;
    Entries current;
    auto flush = [&] {
        if (!current.isEmpty()) {
            out.append(entriesToObject(current));
            current.clear();
        }
    };
    for (const auto &pair : entries) {
        bool starts = false;
        for (const QString &key : startKeys) {
            if (pair.first.compare(key, Qt::CaseInsensitive) == 0) {
                starts = true;
                break;
            }
        }
        if (starts && !current.isEmpty())
            flush();
        current.append(pair);
    }
    flush();
    return out;
}

QStringList buildFilterArgs(const QList<QPair<QString, QString>> &conditions,
                            const QString &op, bool *ok)
{
    static const QRegularExpression tagRe(QStringLiteral("^[A-Za-z][A-Za-z0-9_]*$"));
    QStringList args;
    if (op != QLatin1String("contains") && op != QLatin1String("==")
        && op != QLatin1String("!=") && op != QLatin1String("!contains")) {
        if (ok != nullptr)
            *ok = false;
        return args;
    }
    for (const auto &condition : conditions) {
        if (!tagRe.match(condition.first).hasMatch()) {
            if (ok != nullptr)
                *ok = false;
            return QStringList{};
        }
        QString escaped = condition.second;
        escaped.replace(QLatin1Char('\\'), QStringLiteral("\\\\"));
        escaped.replace(QLatin1Char('\''), QStringLiteral("\\'"));
        args.append(QStringLiteral("(%1 %2 '%3')").arg(condition.first, op, escaped));
    }
    if (ok != nullptr)
        *ok = true;
    return args;
}

QString buildRange(qint64 start, qint64 endExclusive)
{
    return endExclusive >= 0 ? QStringLiteral("%1:%2").arg(start).arg(endExclusive)
                             : QStringLiteral("%1:").arg(start);
}

// --- Client -----------------------------------------------------------------

Client::Client(QObject *parent)
    : QObject(parent)
    , _idleSubs(kIdleSubsystems)
{
    for (TextLane *lane : {&_ctrl, &_query}) {
        lane->ioTimer.setSingleShot(true);
        lane->retryTimer.setSingleShot(true);
    }
    connect(&_ctrl.ioTimer, &QTimer::timeout, this, [this] {
        closeSocket(_ctrl.sock);
        onTextDisconnected(SockKind::Control, QStringLiteral("MPD timed out waiting for a reply"));
    });
    connect(&_query.ioTimer, &QTimer::timeout, this, [this] {
        closeSocket(_query.sock);
        onTextDisconnected(SockKind::Query, QStringLiteral("MPD timed out waiting for a reply"));
    });
    connect(&_ctrl.retryTimer, &QTimer::timeout, this, [this] {
        if (_configured && !_shutdown && !_ctrl.ready && _ctrl.sock.device == nullptr)
            openSocket(_ctrl.sock, SockKind::Control);
    });
    _query.retryTimer.setInterval(2000);
    connect(&_query.retryTimer, &QTimer::timeout, this, [this] {
        if (_configured && !_shutdown && !_query.ready && _query.sock.device == nullptr
            && _ctrl.ready)
            openSocket(_query.sock, SockKind::Query);
    });
    _idleRetryTimer.setSingleShot(true);
    _idleRetryTimer.setInterval(2000);
    connect(&_idleRetryTimer, &QTimer::timeout, this, [this] {
        if (_ctrl.ready && _configured && !_shutdown && _idle.device == nullptr)
            openSocket(_idle, SockKind::Idle);
    });
    _artTimer.setSingleShot(true);
    connect(&_artTimer, &QTimer::timeout, this, [this] {
        closeSocket(_art);
        onArtDisconnected(QStringLiteral("MPD timed out waiting for artwork"));
    });
    _artRetryTimer.setSingleShot(true);
    _artRetryTimer.setInterval(2000);
    connect(&_artRetryTimer, &QTimer::timeout, this, [this] {
        if (_configured && !_shutdown && !_artReady && _art.device == nullptr && _ctrl.ready)
            openSocket(_art, SockKind::Artwork);
    });
    _artWaitTimer.setSingleShot(true);
    connect(&_artWaitTimer, &QTimer::timeout, this, [this] {
        closeSocket(_art);
        onArtDisconnected(QStringLiteral("Artwork connection timed out"));
    });
    _deadlineTimer.setInterval(1000);
    connect(&_deadlineTimer, &QTimer::timeout, this, [this] { checkDeadlines(); });
    _deadlineTimer.start();
}

Client::~Client()
{
    _shutdown = true;
    closeSocket(_ctrl.sock);
    closeSocket(_query.sock);
    closeSocket(_idle);
    closeSocket(_art);
}

void Client::configure(const Config &config)
{
    _shutdown = false;
    if (_configured && config.sameConnection(_config)
        && (_ctrl.ready || _ctrl.sock.device != nullptr || _ctrl.retryTimer.isActive())) {
        _config = config;
        return;
    }
    _config = config;
    _configured = true;
    _endpointGen++;
    _partitionGen++;
    _selectedPartition.clear();
    _capabilities.clear();
    _capsKnown = false;
    _backoffMs = 1000;
    _ctrl.retryTimer.stop();
    _query.retryTimer.stop();
    _ctrl.ioTimer.stop();
    _query.ioTimer.stop();
    _idleRetryTimer.stop();
    _artRetryTimer.stop();
    _artWaitTimer.stop();
    closeSocket(_ctrl.sock);
    closeSocket(_query.sock);
    closeSocket(_idle);
    closeSocket(_art);
    _ctrl.ready = false;
    _query.ready = false;
    _artReady = false;
    _ctrl.sock.pendingPartition.clear();
    _query.sock.pendingPartition.clear();
    _idle.pendingPartition.clear();
    _art.pendingPartition.clear();
    failLane(_ctrl, QStringLiteral("MPD connection reconfigured"));
    failLane(_query, QStringLiteral("MPD connection reconfigured"));
    failArtworkAll(QStringLiteral("MPD connection reconfigured"));
    openSocket(_ctrl.sock, SockKind::Control);
}

void Client::reconnectNow()
{
    if (!_configured || _shutdown)
        return;
    _endpointGen++;
    _capabilities.clear();
    _capsKnown = false;
    _backoffMs = 1000;
    _ctrl.retryTimer.stop();
    _query.retryTimer.stop();
    _ctrl.ioTimer.stop();
    _query.ioTimer.stop();
    _idleRetryTimer.stop();
    _artRetryTimer.stop();
    _artWaitTimer.stop();
    closeSocket(_ctrl.sock);
    closeSocket(_query.sock);
    closeSocket(_idle);
    closeSocket(_art);
    _ctrl.ready = false;
    _query.ready = false;
    _artReady = false;
    failLane(_ctrl, QStringLiteral("MPD connection restarted"));
    failLane(_query, QStringLiteral("MPD connection restarted"));
    failArtworkAll(QStringLiteral("MPD connection restarted"));
    openSocket(_ctrl.sock, SockKind::Control);
}

void Client::disconnectNow()
{
    _configured = false;
    _ctrl.retryTimer.stop();
    _query.retryTimer.stop();
    _idleRetryTimer.stop();
    _ctrl.ioTimer.stop();
    _query.ioTimer.stop();
    _artRetryTimer.stop();
    _artWaitTimer.stop();
    closeSocket(_ctrl.sock);
    closeSocket(_query.sock);
    closeSocket(_idle);
    closeSocket(_art);
    const bool wasReady = _ctrl.ready;
    _ctrl.ready = false;
    _query.ready = false;
    _artReady = false;
    failLane(_ctrl, QStringLiteral("Disconnected from MPD"));
    failLane(_query, QStringLiteral("Disconnected from MPD"));
    failArtworkAll(QStringLiteral("Disconnected from MPD"));
    if (wasReady && disconnected)
        disconnected(QStringLiteral("Disconnected"));
}

void Client::shutdown()
{
    _shutdown = true;
    disconnectNow();
    _shutdown = true;
}

Error Client::generationError(const Pending &pending) const
{
    if (pending.endpointGen != _endpointGen)
        return localError(QStringLiteral("stale-endpoint"));
    if (pending.partitionGen != _partitionGen)
        return localError(QStringLiteral("stale-partition"));
    return localError(QStringLiteral("cancelled"));
}

void Client::enqueue(TextLane &lane, std::unique_ptr<Pending> pending)
{
    if (!pending->replaceKey.isEmpty())
        cancelQueued(pending->replaceKey);
    // Bounded admission per lane: beyond the cap the newest operation is
    // rejected busy (settled exactly once) instead of queueing without end.
    qint64 queuedBytes = lane.active ? lane.active->wire.size() : 0;
    for (const auto &queued : lane.queue)
        queuedBytes += queued->wire.size();
    if (lane.queue.size() >= 1024 || queuedBytes + pending->wire.size() > kMaxQueuedWireBytesPerLane) {
        const Error busy = localError(QStringLiteral("busy"));
        if (pending->kind == Pending::Kind::Batch) {
            if (pending->batchCallback)
                pending->batchCallback(false, {}, busy);
        } else if (pending->kind == Pending::Kind::PartitionSwitch) {
            if (pending->partitionDone)
                pending->partitionDone(false, busy);
        } else if (pending->callback) {
            pending->callback(Response{false, {}, busy});
        }
        return;
    }
    lane.queue.push_back(std::move(pending));
    sendNext(lane);
}

void Client::exec(const QString &verb, const QStringList &args, Callback callback)
{
    exec(verb, args, std::move(callback), Lane::Control);
}

void Client::exec(const QString &verb, const QStringList &args, Callback callback,
                  Lane lane, const QString &replaceKey, qint64 maxWireBytes)
{
    if (_shutdown || !_configured) {
        if (callback)
            callback(Response{false, {}, localError(QStringLiteral("Not connected to MPD"))});
        return;
    }
    auto pending = std::make_unique<Pending>();
    pending->kind = Pending::Kind::Simple;
    pending->callback = std::move(callback);
    pending->wire = buildWire(verb, args);
    pending->lane = lane;
    pending->replaceKey = replaceKey;
    pending->endpointGen = _endpointGen;
    pending->partitionGen = _partitionGen;
    pending->maxWireBytes = maxWireBytes > 0 ? maxWireBytes : kDefaultMaxWireBytes;
    enqueue(lane == Lane::Query ? _query : _ctrl, std::move(pending));
}

void Client::execQuery(const QString &verb, const QStringList &args, Callback callback,
                       const QString &replaceKey, qint64 maxWireBytes)
{
    exec(verb, args, std::move(callback), Lane::Query, replaceKey, maxWireBytes);
}

void Client::execRaw(const QString &line, Callback callback, Lane lane, qint64 maxWireBytes)
{
    if (_shutdown || !_configured) {
        if (callback)
            callback(Response{false, {}, localError(QStringLiteral("Not connected to MPD"))});
        return;
    }
    auto pending = std::make_unique<Pending>();
    pending->kind = Pending::Kind::Simple;
    pending->callback = std::move(callback);
    pending->wire = line.toUtf8();
    if (!pending->wire.endsWith('\n'))
        pending->wire += '\n';
    pending->lane = lane;
    pending->endpointGen = _endpointGen;
    pending->partitionGen = _partitionGen;
    pending->maxWireBytes = maxWireBytes > 0 ? maxWireBytes : kDefaultMaxWireBytes;
    enqueue(lane == Lane::Query ? _query : _ctrl, std::move(pending));
}

void Client::execBatch(const QList<QStringList> &commands, BatchCallback callback)
{
    execBatch(commands, std::move(callback), Lane::Control);
}

void Client::execBatch(const QList<QStringList> &commands, BatchCallback callback, Lane lane,
                       qint64 maxWireBytes)
{
    if (_shutdown || !_configured) {
        if (callback)
            callback(false, {}, localError(QStringLiteral("Not connected to MPD")));
        return;
    }
    auto pending = std::make_unique<Pending>();
    pending->kind = Pending::Kind::Batch;
    pending->batchCallback = std::move(callback);
    QByteArray wire = "command_list_ok_begin\n";
    for (const QStringList &command : commands) {
        if (command.isEmpty())
            continue;
        wire += buildWire(command.first(), command.mid(1));
    }
    wire += "command_list_end\n";
    pending->wire = wire;
    pending->lane = lane;
    pending->endpointGen = _endpointGen;
    pending->partitionGen = _partitionGen;
    pending->maxWireBytes = maxWireBytes > 0 ? maxWireBytes : kDefaultMaxWireBytes;
    enqueue(lane == Lane::Query ? _query : _ctrl, std::move(pending));
}

void Client::execBinary(const QString &verb, const QStringList &args, BinaryCallback callback)
{
    if (_shutdown || !_configured) {
        if (callback)
            callback(false, {}, -1, {}, localError(QStringLiteral("Not connected to MPD")));
        return;
    }
    auto pending = std::make_unique<Pending>();
    pending->kind = Pending::Kind::Binary;
    pending->binaryCallback = std::move(callback);
    pending->wire = buildWire(verb, args);
    pending->endpointGen = _endpointGen;
    pending->partitionGen = _partitionGen;
    qint64 artQueuedBytes = _artActive ? _artActive->wire.size() : 0;
    for (const auto &queued : _artQueue)
        artQueuedBytes += queued->wire.size();
    if (_artQueue.size() >= 64 || artQueuedBytes + pending->wire.size() > kMaxQueuedWireBytesPerLane) {
        if (callback)
            callback(false, {}, -1, {}, localError(QStringLiteral("busy")));
        return;
    }
    _artQueue.push_back(std::move(pending));
    if (!_artReady && _config.timeoutMs > 0) {
        _artWaitTimer.setInterval(qMax(3000, _config.timeoutMs));
        _artWaitTimer.stop();
        _artWaitTimer.start();
    }
    sendNextArtwork();
}

int Client::cancelQueued(const QString &replaceKey)
{
    if (replaceKey.isEmpty())
        return 0;
    int affected = 0;
    const Error cancelled = localError(QStringLiteral("cancelled"));
    for (TextLane *lane : {&_ctrl, &_query}) {
        std::deque<std::unique_ptr<Pending>> kept;
        while (!lane->queue.empty()) {
            auto pending = std::move(lane->queue.front());
            lane->queue.pop_front();
            if (pending->replaceKey == replaceKey) {
                affected++;
                if (pending->kind == Pending::Kind::Batch) {
                    if (pending->batchCallback)
                        pending->batchCallback(false, {}, cancelled);
                } else if (pending->callback) {
                    pending->callback(Response{false, {}, cancelled});
                }
                // dropped pending frees its wire/callbacks here
            } else {
                kept.push_back(std::move(pending));
            }
        }
        lane->queue = std::move(kept);
        if (lane->active && lane->active->replaceKey == replaceKey) {
            lane->active->suppressed = true;
            affected++;
        }
    }
    return affected;
}

void Client::switchPartition(const QString &name, PartitionDone done)
{
    if (_shutdown || !_configured || !_ctrl.ready) {
        if (done)
            done(false, localError(QStringLiteral("Not connected to MPD")));
        return;
    }
    auto pending = std::make_unique<Pending>();
    pending->kind = Pending::Kind::PartitionSwitch;
    pending->partitionDone = std::move(done);
    pending->partitionName = name;
    pending->wire = buildWire(QStringLiteral("partition"), {name});
    pending->lane = Lane::Control;
    pending->endpointGen = _endpointGen;
    pending->partitionGen = _partitionGen;
    pending->maxWireBytes = kDefaultMaxWireBytes;
    enqueue(_ctrl, std::move(pending));
}

void Client::reseatLanesForPartition()
{
    // Called after Control acknowledged the new partition. Query/Idle/
    // Artwork are closed and reopened; their pendingPartition is applied
    // after greeting+auth before they are marked ready again. In-flight
    // work on those lanes settles as stale-partition exactly once.
    const Error stale = localError(QStringLiteral("stale-partition"));
    // Mark lanes not-ready before settling so re-entrant exec calls from
    // fail callbacks queue instead of writing to the dying sockets.
    _query.ready = false;
    _artReady = false;
    failLane(_query, stale.message);
    failArtworkAll(stale.message);

    _query.sock.pendingPartition = _selectedPartition;
    _idle.pendingPartition = _selectedPartition;
    _art.pendingPartition = _selectedPartition;

    closeSocket(_query.sock);
    closeSocket(_idle);
    closeSocket(_art);
    _idleRetryTimer.stop();
    _artRetryTimer.stop();

    if (_configured && !_shutdown) {
        openSocket(_query.sock, SockKind::Query);
        openSocket(_idle, SockKind::Idle);
        openSocket(_art, SockKind::Artwork);
    }
}

void Client::openSocket(Sock &sock, SockKind kind)
{
    closeSocket(sock);
    sock.rx.clear();
    sock.stage = Stage::Greeting;
    sock.greetingRead = false;
    sock.idleSubsystems.clear();
    if (kind == SockKind::Artwork) {
        _artBinaryLimitPending = false;
        _artYieldPending = false;
        _artLinesThisTurn = 0;
    }

    auto onDisconnected = [this, &sock, kind] {
        QString reason;
        if (sock.tcp != nullptr)
            reason = sock.tcp->errorString();
        else if (sock.local != nullptr)
            reason = sock.local->errorString();
        if (reason.isEmpty())
            reason = QStringLiteral("MPD connection lost");
        if (kind == SockKind::Idle)
            onIdleDisconnected();
        else if (kind == SockKind::Artwork)
            onArtDisconnected(reason);
        else
            onTextDisconnected(kind, reason);
    };
    auto onReadyRead = [this, &sock, kind] {
        if (sock.device == nullptr)
            return;
        sock.rx += sock.device->readAll();
        if (sock.rx.size() > kMaxRxBytes) {
            // Unbounded buffering is a protocol violation we cannot
            // resynchronize from; drop this lane (not the group, unless
            // it is Control).
            if (kind == SockKind::Idle) {
                onIdleDisconnected();
            } else if (kind == SockKind::Artwork) {
                onArtDisconnected(QStringLiteral("Oversized artwork response from MPD"));
            } else {
                onTextDisconnected(kind, QStringLiteral("Oversized response from MPD"));
            }
            return;
        }
        if (kind == SockKind::Idle) {
            processIdle();
        } else if (kind == SockKind::Artwork) {
            noteArtActivity();
            processArtwork();
        } else if (kind == SockKind::Control) {
            noteActivity(_ctrl);
            processText(_ctrl, kind);
        } else {
            noteActivity(_query);
            processText(_query, kind);
        }
    };

    if (_config.usesUnixSocket()) {
        auto *local = new QLocalSocket(this);
        sock.local = local;
        sock.device = local;
        connect(local, &QLocalSocket::readyRead, onReadyRead);
        connect(local, &QLocalSocket::disconnected, onDisconnected);
        local->connectToServer(_config.socketPath);
    } else {
        auto *tcp = new QTcpSocket(this);
        sock.tcp = tcp;
        sock.device = tcp;
        connect(tcp, &QTcpSocket::readyRead, onReadyRead);
        connect(tcp, &QTcpSocket::disconnected, onDisconnected);
        tcp->connectToHost(_config.host, quint16(qBound(0, _config.port, 65535)));
    }
}

void Client::closeSocket(Sock &sock)
{
    // deleteLater, never delete: a socket can be closed from inside its own
    // readyRead/disconnected emission (the idle ACK and greeting-failure
    // paths), and Qt re-enters the sender's internals after the slot
    // returns. Deferred deletion keeps the object alive until the current
    // emission has unwound; our pointers are nulled here regardless.
    if (sock.tcp != nullptr) {
        QTcpSocket *tcp = sock.tcp;
        sock.tcp = nullptr;
        tcp->disconnect();
        tcp->close();
        tcp->deleteLater();
    }
    if (sock.local != nullptr) {
        QLocalSocket *local = sock.local;
        sock.local = nullptr;
        local->disconnect();
        local->close();
        local->deleteLater();
    }
    sock.device = nullptr;
    sock.rx.clear();
}

void Client::writeLine(Sock &sock, const QByteArray &line)
{
    if (sock.device == nullptr || !sock.device->isOpen())
        return;
    QByteArray data = line;
    if (!data.endsWith('\n'))
        data += '\n';
    sock.device->write(data);
}

void Client::noteActivity(TextLane &lane)
{
    if (lane.active && _config.timeoutMs > 0) {
        lane.ioTimer.setInterval(qMax(1000, _config.timeoutMs));
        lane.ioTimer.start();
    }
}

void Client::sendNext(TextLane &lane)
{
    bool isCtrl = &lane == &_ctrl;
    Sock &sock = lane.sock;
    if (lane.active || lane.queue.empty() || !lane.ready || sock.device == nullptr)
        return;
    lane.active = std::move(lane.queue.front());
    lane.queue.pop_front();
    if (debugEnabled())
        std::fprintf(stderr, "[mpd tx%s] %s", isCtrl ? "" : "q", lane.active->wire.constData());
    sock.device->write(lane.active->wire);
    noteActivity(lane);
}

void Client::finishActive(TextLane &lane, const Response &response)
{
    std::unique_ptr<Pending> done = std::move(lane.active);
    lane.active = nullptr;
    lane.ioTimer.stop();
    if (!done)
        return;

    const bool stale = done->endpointGen != _endpointGen || done->partitionGen != _partitionGen;
    const bool isSwitch = done->kind == Pending::Kind::PartitionSwitch;
    Response effective = response;
    if ((stale && !isSwitch) || done->suppressed) {
        effective.ok = false;
        effective.error = done->suppressed && !stale ? localError(QStringLiteral("cancelled"))
                                                     : generationError(*done);
    }

    if (done->kind == Pending::Kind::Batch) {
        QList<Response> results = done->batchResults;
        BatchCallback callback = done->batchCallback;
        const bool ok = effective.ok;
        const Error error = effective.error;
        // Release `done` before the callback so re-entrant exec sees the
        // idle parser state.
        done.reset();
        if (callback)
            callback(ok, results, error);
    } else if (done->kind == Pending::Kind::PartitionSwitch) {
        PartitionDone callback = done->partitionDone;
        const QString name = done->partitionName;
        const bool ok = effective.ok;
        const Error error = effective.error;
        done.reset();
        if (ok) {
            _selectedPartition = name;
            _partitionGen++;
            reseatLanesForPartition();
            if (connected && _ctrl.ready)
                connected(_serverVersion);
            requestCapabilities();
        }
        if (callback)
            callback(ok, error);
    } else {
        Callback callback = done->callback;
        done.reset();
        if (callback)
            callback(effective);
    }
    sendNext(lane);
}

void Client::failLane(TextLane &lane, const QString &reason)
{
    std::deque<std::unique_ptr<Pending>> drained;
    if (lane.active)
        drained.push_back(std::move(lane.active));
    lane.active = nullptr;
    while (!lane.queue.empty()) {
        drained.push_back(std::move(lane.queue.front()));
        lane.queue.pop_front();
    }
    lane.ioTimer.stop();
    const Error error = localError(reason);
    for (auto &pending : drained) {
        if (pending->kind == Pending::Kind::Batch) {
            if (pending->batchCallback)
                pending->batchCallback(false, pending->batchResults, error);
        } else if (pending->kind == Pending::Kind::PartitionSwitch) {
            if (pending->partitionDone)
                pending->partitionDone(false, error);
        } else if (pending->callback) {
            pending->callback(Response{false, pending->entries, error});
        }
    }
}

void Client::onTextDisconnected(SockKind kind, const QString &reason)
{
    if (debugEnabled())
        std::fprintf(stderr, "[mpd disconnect %d] %s\n", int(kind), qPrintable(reason));
    if (kind == SockKind::Query) {
        if (_query.sock.device == nullptr && !_query.ready && !_query.active && _query.queue.empty())
            return;
        _query.ready = false;
        _lastError = reason;
        _query.ioTimer.stop();
        closeSocket(_query.sock);
        failLane(_query, reason);
        if (_configured && !_shutdown && _ctrl.ready)
            _query.retryTimer.start();
        return;
    }
    // Control: group failure.
    if (_ctrl.sock.device == nullptr && !_ctrl.ready && !_ctrl.active && _ctrl.queue.empty())
        return;
    const bool wasReady = _ctrl.ready;
    _ctrl.ready = false;
    _lastError = reason;
    _ctrl.ioTimer.stop();
    closeSocket(_ctrl.sock);
    closeSocket(_query.sock);
    closeSocket(_idle);
    closeSocket(_art);
    _query.ready = false;
    _artReady = false;
    _idleRetryTimer.stop();
    _artRetryTimer.stop();
    failLane(_ctrl, reason);
    failLane(_query, reason);
    failArtworkAll(reason);
    if (disconnected && (wasReady || _configured))
        disconnected(reason);
    if (_configured && !_shutdown && !_ctrl.retryTimer.isActive()) {
        _ctrl.retryTimer.setInterval(_backoffMs);
        _ctrl.retryTimer.start();
        _backoffMs = qMin(_backoffMs * 2, 30000);
    }
}

void Client::onIdleDisconnected()
{
    closeSocket(_idle);
    if (_ctrl.ready && _configured && !_shutdown)
        _idleRetryTimer.start();
}

void Client::startIdle()
{
    if (!_configured || _shutdown || _idle.device != nullptr)
        return;
    openSocket(_idle, SockKind::Idle);
}

void Client::startQuery()
{
    if (!_configured || _shutdown || _query.sock.device != nullptr)
        return;
    openSocket(_query.sock, SockKind::Query);
}

void Client::armIdleSocket()
{
    _idle.idleSubsystems.clear();
    QString line = QStringLiteral("idle");
    for (const QString &subsystem : _idleSubs)
        line += QLatin1Char(' ') + subsystem;
    writeLine(_idle, line.toUtf8());
}

void Client::requestCapabilities()
{
    if (!_configured || _shutdown || !_ctrl.ready || _capsKnown)
        return;
    if (_ctrl.active && _ctrl.active->kind == Pending::Kind::Simple
        && _ctrl.active->replaceKey == QLatin1String("__capabilities__"))
        return;
    auto pending = std::make_unique<Pending>();
    pending->kind = Pending::Kind::Simple;
    pending->lane = Lane::Control;
    pending->replaceKey = QStringLiteral("__capabilities__");
    pending->endpointGen = _endpointGen;
    pending->partitionGen = _partitionGen;
    pending->wire = QByteArrayLiteral("commands\n");
    pending->callback = [this](const Response &response) {
        if (response.ok) {
            _capabilities.clear();
            for (const auto &pair : response.entries)
                if (pair.first.compare(QStringLiteral("command"), Qt::CaseInsensitive) == 0)
                    _capabilities.insert(pair.second.trimmed().toLower());
            _capsKnown = true;
        }
    };
    _ctrl.queue.push_back(std::move(pending));
    sendNext(_ctrl);
}

void Client::finishGreeting(Sock &sock, SockKind kind)
{
    if (!sock.pendingPartition.isEmpty()) {
        sock.stage = Stage::Partition;
        writeLine(sock, buildWire(QStringLiteral("partition"), {sock.pendingPartition}));
        return;
    }
    sock.stage = Stage::Ready;
    if (kind == SockKind::Control) {
        _ctrl.ready = true;
        _backoffMs = 1000;
        if (connected)
            connected(_serverVersion);
        startQuery();
        startArtwork();
        startIdle();
        requestCapabilities();
        sendNext(_ctrl);
    } else if (kind == SockKind::Query) {
        _query.ready = true;
        _query.retryTimer.stop();
        sendNext(_query);
    } else if (kind == SockKind::Artwork) {
        _artReady = true;
        _artWaitTimer.stop();
        _artRetryTimer.stop();
        // Negotiate larger binary chunks where supported. The OK/ACK reply
        // is consumed by processArtwork via _artBinaryLimitPending.
        writeLine(sock, QByteArrayLiteral("binarylimit 4194304"));
        _artBinaryLimitPending = true;
        sendNextArtwork();
    } else {
        armIdleSocket();
    }
}

// Returns true when the line was greeting/auth/partition traffic.
bool Client::handleGreetingLine(Sock &sock, SockKind kind, const QString &line)
{
    const bool isCtrl = kind == SockKind::Control;
    const bool isQuery = kind == SockKind::Query;
    const bool isArt = kind == SockKind::Artwork;
    auto fail = [&](const QString &reason) {
        if (isCtrl || isQuery)
            onTextDisconnected(kind, reason);
        else if (isArt)
            onArtDisconnected(reason);
        else
            onIdleDisconnected();
    };
    if (sock.stage == Stage::Greeting) {
        if (line.startsWith(QLatin1String("OK MPD"))) {
            if (isCtrl) {
                const QString version = line.mid(6).trimmed();
                _serverVersion = version.isEmpty() ? QStringLiteral("unknown") : version;
            }
            if (!_config.password.isEmpty()) {
                sock.stage = Stage::Auth;
                writeLine(sock, ("password " + quoteArg(_config.password)).toUtf8());
            } else {
                finishGreeting(sock, kind);
            }
            return true;
        }
        Error error;
        if (parseAckLine(line, &error)) {
            fail(QStringLiteral("MPD refused the connection: ") + error.describe());
            return true;
        }
        return true; // greeting noise is not command traffic
    }
    if (sock.stage == Stage::Auth) {
        if (line == QLatin1String("OK")) {
            finishGreeting(sock, kind);
            return true;
        }
        Error error;
        if (parseAckLine(line, &error)) {
            fail(QStringLiteral("MPD password rejected: ") + error.describe());
            return true;
        }
        return true;
    }
    if (sock.stage == Stage::Partition) {
        if (line == QLatin1String("OK")) {
            sock.pendingPartition.clear();
            sock.stage = Stage::Ready;
            if (isCtrl) {
                _ctrl.ready = true;
                _backoffMs = 1000;
                if (connected)
                    connected(_serverVersion);
                startQuery();
                startArtwork();
                startIdle();
                requestCapabilities();
                sendNext(_ctrl);
            } else if (isQuery) {
                _query.ready = true;
                sendNext(_query);
            } else if (isArt) {
                _artReady = true;
                _artWaitTimer.stop();
                writeLine(sock, QByteArrayLiteral("binarylimit 4194304"));
                _artBinaryLimitPending = true;
                sendNextArtwork();
            } else {
                armIdleSocket();
            }
            return true;
        }
        Error error;
        if (parseAckLine(line, &error)) {
            fail(QStringLiteral("MPD partition selection rejected: ") + error.describe());
            return true;
        }
        return true;
    }
    return false;
}

void Client::processText(TextLane &lane, SockKind kind)
{
    Sock &sock = lane.sock;
    lane.linesThisTurn = 0;
    while (true) {
        if (sock.stage != Stage::Ready) {
            if (sock.rx.size() > kMaxGreetingBytes && sock.rx.indexOf('\n') < 0) {
                onTextDisconnected(kind, QStringLiteral("Oversized greeting from MPD"));
                return;
            }
            const int newline = sock.rx.indexOf('\n');
            if (newline < 0)
                return;
            QString line = QString::fromUtf8(sock.rx.left(newline));
            sock.rx.remove(0, newline + 1);
            if (line.endsWith(QLatin1Char('\r')))
                line.chop(1);
            handleGreetingLine(sock, kind, line);
            if (sock.device == nullptr)
                return;
            continue;
        }

        const int newline = sock.rx.indexOf('\n');
        if ((newline < 0 && sock.rx.size() > kMaxProtocolLineBytes)
            || newline > kMaxProtocolLineBytes) {
            const Error tooLarge = localError(QStringLiteral("response-too-large"));
            if (lane.active)
                finishActive(lane, Response{false, lane.active->entries, tooLarge});
            onTextDisconnected(kind, QStringLiteral("Oversized response from MPD"));
            return;
        }
        if (newline < 0)
            return;
        // Bounded turn: resume from a scheduled continuation so a huge
        // response cannot monopolize the event loop. Checked BEFORE the
        // line is consumed: the line stays buffered for the continuation
        // (consuming it first silently dropped one line per yield — a
        // merged song record, or a lost OK that hung the request).
        if (lane.linesThisTurn >= kLinesPerTurn) {
            if (!lane.yieldPending) {
                lane.yieldPending = true;
                QTimer::singleShot(0, this, [this, kind] {
                    TextLane &l = kind == SockKind::Query ? _query : _ctrl;
                    l.yieldPending = false;
                    if (l.sock.device != nullptr)
                        processText(l, kind);
                });
            }
            return;
        }
        ++lane.linesThisTurn;
        if (lane.active) {
            lane.active->wireBytes += qsizetype(newline + 1);
            if (lane.active->wireBytes > lane.active->maxWireBytes) {
                const Error tooLarge = localError(QStringLiteral("response-too-large"));
                finishActive(lane, Response{false, lane.active ? lane.active->entries : Entries{}, tooLarge});
                onTextDisconnected(kind, QStringLiteral("Oversized response from MPD"));
                return;
            }
        }

        QString line = QString::fromUtf8(sock.rx.constData(), newline);
        sock.rx.remove(0, newline + 1);
        if (line.endsWith(QLatin1Char('\r')))
            line.chop(1);
        if (debugEnabled())
            std::fprintf(stderr, "[mpd rx] %s\n", qPrintable(line.left(120)));

        if (lane.active == nullptr)
            continue; // stray line between commands

        Pending *pending = lane.active.get();

        if (line == QLatin1String("OK")) {
            Response done;
            done.ok = true;
            done.entries = pending->entries;
            finishActive(lane, done);
            continue;
        }
        if (line == QLatin1String("list_OK") && pending->kind == Pending::Kind::Batch) {
            Response result;
            result.ok = true;
            result.entries = pending->entries;
            pending->entries.clear();
            pending->batchResults.append(result);
            continue;
        }
        if (line.startsWith(QLatin1String("ACK "))) {
            Error ack;
            if (parseAckLine(line, &ack)) {
                Response done;
                done.ok = false;
                done.entries = pending->entries;
                done.error = ack;
                finishActive(lane, done);
                continue;
            }
        }
        pending->entries.append(splitPair(line));
        if (pending->entries.size() > 1000000) {
            const Error tooLarge = localError(QStringLiteral("response-too-large"));
            Entries partial = pending->entries;
            finishActive(lane, Response{false, partial, tooLarge});
            onTextDisconnected(kind, QStringLiteral("Oversized response from MPD"));
            return;
        }
    }
}

void Client::startArtwork()
{
    if (!_configured || _shutdown || _art.device != nullptr)
        return;
    openSocket(_art, SockKind::Artwork);
}

void Client::noteArtActivity()
{
    if (_artActive && _config.timeoutMs > 0) {
        _artTimer.setInterval(qMax(1000, _config.timeoutMs));
        _artTimer.start();
    }
}

void Client::sendNextArtwork()
{
    if (_artActive || _artQueue.empty() || !_artReady || _art.device == nullptr)
        return;
    _artActive = std::move(_artQueue.front());
    _artQueue.pop_front();
    if (debugEnabled())
        std::fprintf(stderr, "[mpd art tx] %s", _artActive->wire.constData());
    _art.device->write(_artActive->wire);
    noteArtActivity();
}

void Client::finishArtworkActive(const Response &response)
{
    std::unique_ptr<Pending> done = std::move(_artActive);
    _artActive = nullptr;
    _artTimer.stop();
    if (!done)
        return;
    BinaryCallback callback = done->binaryCallback;
    QByteArray data = done->binaryData;
    const qint64 total = done->binaryTotal;
    const QString mime = done->binaryMime;
    bool ok = response.ok;
    Error error = response.error;
    if (done->endpointGen != _endpointGen || done->partitionGen != _partitionGen) {
        ok = false;
        error = generationError(*done);
        data.clear();
    }
    done.reset();
    if (callback)
        callback(ok, data, total, mime, error);
    sendNextArtwork();
}

void Client::failArtworkAll(const QString &reason)
{
    std::deque<std::unique_ptr<Pending>> drained;
    if (_artActive)
        drained.push_back(std::move(_artActive));
    _artActive = nullptr;
    while (!_artQueue.empty()) {
        drained.push_back(std::move(_artQueue.front()));
        _artQueue.pop_front();
    }
    _artTimer.stop();
    _artWaitTimer.stop();
    const Error error = localError(reason);
    for (auto &pending : drained) {
        if (pending->binaryCallback)
            pending->binaryCallback(false, pending->binaryData, pending->binaryTotal,
                                     pending->binaryMime, error);
    }
}

void Client::onArtDisconnected(const QString &reason)
{
    if (debugEnabled())
        std::fprintf(stderr, "[mpd art disconnect] %s\n", qPrintable(reason));
    if (_art.device == nullptr && !_artReady && !_artActive && _artQueue.empty())
        return;
    _artReady = false;
    _artBinaryLimitPending = false;
    closeSocket(_art);
    failArtworkAll(reason);
    if (_configured && !_shutdown && _ctrl.ready)
        _artRetryTimer.start();
}

// Drives the dedicated artwork socket as a state machine. Each pass of the
// loop consumes one text line, or, while a binary chunk is being read, as many
// raw bytes as are buffered (up to the bytes still expected), and then either
// `continue`s to look for more or `return`s to wait for the next readyRead.
// Order matters: greeting, then the binarylimit reply, then raw binary
// payload, then text lines.
void Client::processArtwork()
{
    _artLinesThisTurn = 0;
    while (true) {
        Pending *active = _artActive.get();

        // Step 1: the socket has not finished its handshake, so the only
        // thing that can arrive is the "OK MPD x.y.z" greeting line.
        if (_art.stage != Stage::Ready) {
            if (_art.rx.size() > kMaxGreetingBytes && _art.rx.indexOf('\n') < 0) {
                onArtDisconnected(QStringLiteral("Oversized greeting from MPD"));
                return;
            }
            const int newline = _art.rx.indexOf('\n');
            if (newline < 0)
                return;
            QString line = QString::fromUtf8(_art.rx.left(newline));
            _art.rx.remove(0, newline + 1);
            if (line.endsWith(QLatin1Char('\r')))
                line.chop(1);
            handleGreetingLine(_art, SockKind::Artwork, line);
            if (_art.device == nullptr)
                return;
            continue;
        }

        // Step 2: the reply to our `binarylimit` command (OK or ACK) sits in
        // front of any albumart chunk and carries nothing we need.
        if (_artBinaryLimitPending) {
            // Consume the binarylimit reply (OK or ACK) before any chunk.
            const int newline = _art.rx.indexOf('\n');
            if (newline < 0)
                return;
            QString line = QString::fromUtf8(_art.rx.left(newline));
            _art.rx.remove(0, newline + 1);
            _artBinaryLimitPending = false;
            continue;
        }

        // Step 3: a `binary: N` header was seen, so the next N bytes are raw
        // image data that may contain newlines and must not be parsed as
        // lines. Accumulate until the chunk is complete.
        if (active != nullptr && active->binaryStarted && !active->binaryDone) {
            const int need = active->binaryExpected - int(active->binaryData.size());
            if (need > 0) {
                if (_art.rx.isEmpty())
                    return;
                const int take = qMin(need, int(_art.rx.size()));
                active->binaryData += _art.rx.left(take);
                active->wireBytes += take;
                _art.rx.remove(0, take);
                noteArtActivity();
                if (int(active->binaryData.size()) < active->binaryExpected)
                    continue;
            }
            active->binaryDone = true;
            continue;
        }

        // Step 4: ordinary text protocol lines. A line longer than the cap
        // without a terminator is a protocol violation, not a partial read.
        const int newline = _art.rx.indexOf('\n');
        if (newline < 0) {
            if (_art.rx.size() > kMaxProtocolLineBytes)
                onArtDisconnected(QStringLiteral("Oversized response from MPD"));
            return;
        }
        if (newline > kMaxProtocolLineBytes) {
            if (_artActive)
                finishArtworkActive(Response{false, _artActive->entries,
                                             localError(QStringLiteral("response-too-large"))});
            onArtDisconnected(QStringLiteral("Oversized response from MPD"));
            return;
        }
        // Yield to the event loop after kLinesPerTurn lines so a chatty or
        // hostile server cannot starve the UI thread; resume via a 0ms
        // timer. Checked before the line is consumed (see processText).
        if (_artLinesThisTurn >= kLinesPerTurn) {
            if (!_artYieldPending) {
                _artYieldPending = true;
                QTimer::singleShot(0, this, [this] {
                    _artYieldPending = false;
                    if (_art.device != nullptr)
                        processArtwork();
                });
            }
            return;
        }
        ++_artLinesThisTurn;
        QString line = QString::fromUtf8(_art.rx.left(newline));
        _art.rx.remove(0, newline + 1);
        if (line.endsWith(QLatin1Char('\r')))
            line.chop(1);
        if (debugEnabled())
            std::fprintf(stderr, "[mpd art rx] %s\n", qPrintable(line.left(120)));

        if (_artActive == nullptr)
            continue;

        Pending *pending = _artActive.get();

        // The final chunk was read; only the trailing `type:` metadata and the
        // terminating OK/ACK remain before the request is complete.
        if (pending->binaryDone) {
            if (line.isEmpty())
                continue;
            if (line.startsWith(QLatin1String("type:"))) {
                pending->binaryMime = splitPair(line).second;
                continue;
            }
            if (line == QLatin1String("OK")) {
                finishArtworkActive(Response{true, pending->entries, {}});
            } else {
                Error error;
                if (!parseAckLine(line, &error))
                    error = localError(QStringLiteral("Unexpected line after artwork data: ") + line);
                finishArtworkActive(Response{false, pending->entries, error});
            }
            continue;
        }

        if (line == QLatin1String("OK")) {
            finishArtworkActive(Response{true, pending->entries, {}});
            continue;
        }
        if (line.startsWith(QLatin1String("ACK "))) {
            Error ack;
            if (parseAckLine(line, &ack)) {
                finishArtworkActive(Response{false, pending->entries, ack});
            continue;
            }
        }

        // Header lines of the albumart/readpicture reply: `size`, `type`, any
        // extra key/value pairs, and finally `binary` which switches to Step 3.
        const QPair<QString, QString> pair = splitPair(line);
        if (!pending->binaryStarted) {
            if (pair.first.compare(QStringLiteral("binary"), Qt::CaseInsensitive) == 0) {
                bool ok = false;
                pending->binaryExpected = pair.second.toInt(&ok);
                if (!ok || pending->binaryExpected < 0
                    || pending->binaryExpected > kMaxBinaryChunkBytes) {
                    // Reject negative or oversized lengths before allocating.
                    Response done;
                    done.ok = false;
                    done.entries = pending->entries;
                    done.error = localError(QStringLiteral("Bad binary size from MPD: ") + pair.second);
                    finishArtworkActive(done);
                    onArtDisconnected(QStringLiteral("Artwork protocol violation"));
                    return;
                }
                pending->binaryStarted = true;
                continue;
            }
            if (pair.first.compare(QStringLiteral("size"), Qt::CaseInsensitive) == 0)
                pending->binaryTotal = pair.second.toLongLong();
            else if (pair.first.compare(QStringLiteral("type"), Qt::CaseInsensitive) == 0)
                pending->binaryMime = pair.second;
            else
                pending->entries.append(pair);
            continue;
        }
        pending->entries.append(pair);
    }
}

void Client::processIdle()
{
    while (true) {
        if (_idle.stage != Stage::Ready && _idle.rx.size() > kMaxGreetingBytes
            && _idle.rx.indexOf('\n') < 0) {
            onIdleDisconnected();
            return;
        }
        const int newline = _idle.rx.indexOf('\n');
        if (newline < 0) {
            if (_idle.rx.size() > kMaxProtocolLineBytes)
                onIdleDisconnected();
            return;
        }
        if (newline > kMaxProtocolLineBytes) {
            onIdleDisconnected();
            return;
        }
        QString line = QString::fromUtf8(_idle.rx.left(newline));
        _idle.rx.remove(0, newline + 1);
        if (line.endsWith(QLatin1Char('\r')))
            line.chop(1);

        if (_idle.stage != Stage::Ready) {
            handleGreetingLine(_idle, SockKind::Idle, line);
            if (_idle.device == nullptr)
                return;
            continue;
        }
        if (line == QLatin1String("OK")) {
            const QStringList subsystems = _idle.idleSubsystems;
            _idle.idleSubsystems.clear();
            armIdleSocket();
            if (idleChanged && !subsystems.isEmpty())
                idleChanged(subsystems);
            continue;
        }
        if (line.startsWith(QLatin1String("ACK "))) {
            Error ack;
            if (parseAckLine(line, &ack)) {
                // Some servers reject the whole idle command for one
                // unrecognized subsystem (0.25 ACKs `replay_gain` when no
                // replay-gain handler is configured). Prune that name and
                // re-arm on the same socket instead of disconnect-looping
                // forever, which would silently kill every state snapshot.
                static const QRegularExpression unrecognized(
                    QStringLiteral("Unrecognized idle event: (\\S+)"));
                const QRegularExpressionMatch match = unrecognized.match(ack.message);
                if (match.hasMatch() && _idleSubs.contains(match.captured(1))) {
                    _idleSubs.removeAll(match.captured(1));
                    if (debugEnabled())
                        std::fprintf(stderr, "[mpd idle] pruned subsystem %s\n",
                                     qPrintable(match.captured(1)));
                    armIdleSocket();
                    continue;
                }
                onIdleDisconnected();
                return;
            }
        }
        // Modern MPD prefixes wakeups ("changed: playlist"); older servers
        // send the bare subsystem name. Normalize at the protocol boundary.
        QString subsystem = line.trimmed();
        if (subsystem.startsWith(QLatin1String("changed:")))
            subsystem = subsystem.mid(8).trimmed();
        if (!subsystem.isEmpty())
            _idle.idleSubsystems.append(subsystem);
    }
}

void Client::checkDeadlines()
{
    if (_shutdown || !_configured)
        return;
    const auto now = std::chrono::steady_clock::now();
    auto ageMs = [&now](const Pending &p) {
        return std::chrono::duration_cast<std::chrono::milliseconds>(now - p.createdAt).count();
    };
    for (TextLane *lane : {&_ctrl, &_query}) {
        bool dropLane = false;
        if (lane->active && ageMs(*lane->active) > kOperationDeadlineMs) {
            const Error deadline = localError(QStringLiteral("deadline"));
            finishActive(*lane, Response{false, lane->active->entries, deadline});
            dropLane = true;
        }
        while (!lane->queue.empty() && ageMs(*lane->queue.front()) > kOperationDeadlineMs) {
            auto pending = std::move(lane->queue.front());
            lane->queue.pop_front();
            const Error deadline = localError(QStringLiteral("deadline"));
            if (pending->kind == Pending::Kind::Batch) {
                if (pending->batchCallback)
                    pending->batchCallback(false, {}, deadline);
            } else if (pending->kind == Pending::Kind::PartitionSwitch) {
                if (pending->partitionDone)
                    pending->partitionDone(false, deadline);
            } else if (pending->callback) {
                pending->callback(Response{false, {}, deadline});
            }
        }
        if (dropLane) {
            const SockKind kind = lane == &_ctrl ? SockKind::Control : SockKind::Query;
            onTextDisconnected(kind, QStringLiteral("MPD operation deadline exceeded"));
        }
    }
    if (_artActive && ageMs(*_artActive) > kOperationDeadlineMs) {
        finishArtworkActive(Response{false, {}, localError(QStringLiteral("deadline"))});
        onArtDisconnected(QStringLiteral("Artwork operation deadline exceeded"));
    }
}

} // namespace vb::mpd
