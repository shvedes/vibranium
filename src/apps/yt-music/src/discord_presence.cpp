#include "discord_presence.h"

#include "actions.h"

#include <QCoreApplication>
#include <QDateTime>
#include <QJsonArray>
#include <QJsonDocument>
#include <QSignalBlocker>
#include <QUrl>
#include <QtEndian>

#include <sys/socket.h>
#include <unistd.h>

namespace vb::ytmusic {
namespace {
constexpr auto kApplicationId = "1582049669947588620";
constexpr quint32 kHandshake = 0;
constexpr quint32 kFrame = 1;
constexpr quint32 kClose = 2;
constexpr quint32 kPing = 3;
constexpr quint32 kPong = 4;
constexpr qsizetype kHeaderSize = 8;
constexpr quint32 kMaxPayload = 64 * 1024;
constexpr int kRetryMs = 5000;

QStringList socketPaths()
{
    const QString runtime = qEnvironmentVariable("XDG_RUNTIME_DIR");
    QStringList directories{runtime};
    if (!runtime.isEmpty())
        directories.append(runtime + QStringLiteral("/app/com.discordapp.Discord"));
    directories.append({qEnvironmentVariable("TMPDIR"), qEnvironmentVariable("TMP"),
                        qEnvironmentVariable("TEMP"), QStringLiteral("/tmp")});
    directories.removeAll(QString{});
    directories.removeDuplicates();

    QStringList paths;
    for (const QString &directory : directories) {
        for (int i = 0; i < 10; ++i)
            paths.append(directory + QStringLiteral("/discord-ipc-") + QString::number(i));
    }
    return paths;
}

QString displayText(const QString &text)
{
    QString result = text.simplified().left(128);
    if (!result.isEmpty() && result.back().isHighSurrogate())
        result.chop(1);
    return result;
}

QString publicArtwork(const QString &value)
{
    const QUrl url(value, QUrl::StrictMode);
    const QString host = url.host();
    if (!url.isValid() || url.scheme() != QLatin1String("https") || !url.userInfo().isEmpty()
        || url.port() != -1 || url.hasQuery() || url.hasFragment() || value.size() > 1024)
        return {};
    if (host == QLatin1String("i.ytimg.com") || host == QLatin1String("lh3.googleusercontent.com")
        || host == QLatin1String("yt3.googleusercontent.com") || host == QLatin1String("yt3.ggpht.com"))
        return url.toString(QUrl::FullyEncoded);
    return {};
}
} // namespace

DiscordPresence::DiscordPresence(QObject *parent)
    : QObject(parent)
{
    _socket.setReadBufferSize(kHeaderSize + kMaxPayload);
    _retry.setSingleShot(true);
    _retry.setInterval(kRetryMs);
    connect(&_retry, &QTimer::timeout, this, [this] {
        resetConnection();
        connectNext();
    });
    connect(&_socket, &QLocalSocket::connected, this, [this] {
        ucred peer{};
        socklen_t size = sizeof(peer);
        if (::getsockopt(_socket.socketDescriptor(), SOL_SOCKET, SO_PEERCRED, &peer, &size) != 0
            || peer.uid != ::geteuid()) {
            resetConnection();
            _retry.start();
            return;
        }
        const QJsonObject handshake{{QStringLiteral("v"), 1},
                                    {QStringLiteral("client_id"), QString::fromLatin1(kApplicationId)}};
        sendFrame(kHandshake, QJsonDocument(handshake).toJson(QJsonDocument::Compact));
    });
    connect(&_socket, &QLocalSocket::readyRead, this, &DiscordPresence::readFrames);
    connect(&_socket, &QLocalSocket::disconnected, this, [this] {
        _ready = false;
        _sentActivity = {};
        if (!_activity.isEmpty())
            _retry.start();
    });
}

void DiscordPresence::setEnabled(bool enabled)
{
    if (_enabled == enabled)
        return;

    _enabled = enabled;
    _activity = {};
    sendActivity();
    _socket.flush();
    _retry.stop();
    resetConnection();
    _nextPath = 0;
    _paths = enabled ? socketPaths() : QStringList{};
}

void DiscordPresence::publish(const QJsonObject &snapshot)
{
    if (!_enabled)
        return;

    const QJsonObject track = snapshot.value(QStringLiteral("track")).toObject();
    const QString title = displayText(track.value(QStringLiteral("title")).toString());
    const QString state = snapshot.value(QStringLiteral("state")).toString();
    const bool wantPlay = snapshot.value(QStringLiteral("wantPlay")).toBool();
    if (!wantPlay || state != QLatin1String("playing") || title.isEmpty()) {
        _activity = {};
        sendActivity();
        if (!_ready) {
            _retry.stop();
            resetConnection();
            _nextPath = 0;
        }
        return;
    }

    QJsonObject activity{{QStringLiteral("type"), 2}, {QStringLiteral("name"), QStringLiteral("YouTube Music")},
                         {QStringLiteral("details"), title}};
    QStringList byline;
    for (const QString &key : {QStringLiteral("artist"), QStringLiteral("album")}) {
        const QString text = track.value(key).toString().trimmed();
        if (!text.isEmpty())
            byline.append(text);
    }
    if (!byline.isEmpty())
        activity.insert(QStringLiteral("state"), displayText(byline.join(QStringLiteral(" · "))));

    const double generation = snapshot.value(QStringLiteral("generation")).toDouble();
    if (_activity.isEmpty() || _generation != generation) {
        _generation = generation;
        const double position = qBound(0.0, snapshot.value(QStringLiteral("positionSec")).toDouble(), 1e9);
        _startTimestamp = QDateTime::currentSecsSinceEpoch() - qRound64(position);
    }
    QJsonObject timestamps{{QStringLiteral("start"), _startTimestamp}};
    const double duration = qBound(0.0, snapshot.value(QStringLiteral("durationSec")).toDouble(), 1e9);
    if (duration >= 1)
        timestamps.insert(QStringLiteral("end"), _startTimestamp + qRound64(duration));
    activity.insert(QStringLiteral("timestamps"), timestamps);

    if (snapshot.value(QStringLiteral("providerMode")).toString() == QLatin1String("innertube")) {
        const QString url = actions::shareUrl(track.value(QStringLiteral("kind")).toString(),
                                              track.value(QStringLiteral("id")).toString());
        if (!url.isEmpty()) {
            const QJsonObject button{{QStringLiteral("label"), QStringLiteral("Open in YouTube Music")},
                                     {QStringLiteral("url"), url}};
            activity.insert(QStringLiteral("buttons"), QJsonArray{button});
        }
        const QString artwork = publicArtwork(track.value(QStringLiteral("artworkUrl")).toString());
        if (!artwork.isEmpty())
            activity.insert(QStringLiteral("assets"), QJsonObject{{QStringLiteral("large_image"), artwork}});
    }

    _activity = activity;
    if (_ready)
        sendActivity();
    else if (!_retry.isActive())
        connectNext();
}

void DiscordPresence::connectNext()
{
    if (_activity.isEmpty())
        return;

    _retry.start();
    while (_nextPath < _paths.size()) {
        _socket.connectToServer(_paths.at(_nextPath++));
        if (_socket.state() != QLocalSocket::UnconnectedState)
            return;
    }
    _nextPath = 0;
}

void DiscordPresence::resetConnection()
{
    const QSignalBlocker blocker(&_socket);
    _socket.abort();
    _ready = false;
    _sentActivity = {};
}

void DiscordPresence::readFrames()
{
    while (_socket.bytesAvailable() >= kHeaderSize) {
        const QByteArray header = _socket.peek(kHeaderSize);
        const auto opcode = qFromLittleEndian<quint32>(header.constData());
        const auto size = qFromLittleEndian<quint32>(header.constData() + 4);
        if (size > kMaxPayload || opcode == kClose) {
            resetConnection();
            if (!_activity.isEmpty())
                _retry.start();
            return;
        }
        if (_socket.bytesAvailable() < kHeaderSize + size)
            return;
        _socket.skip(kHeaderSize);
        const QByteArray payload = _socket.read(size);
        if (opcode == kPing) {
            sendFrame(kPong, payload);
        } else if (opcode == kFrame && !_ready) {
            const QJsonObject message = QJsonDocument::fromJson(payload).object();
            if (message.value(QStringLiteral("cmd")).toString() == QLatin1String("DISPATCH")
                && message.value(QStringLiteral("evt")).toString() == QLatin1String("READY")) {
                _ready = true;
                _retry.stop();
                _nextPath = 0;
                sendActivity();
            }
        }
    }
}

void DiscordPresence::sendFrame(quint32 opcode, const QByteArray &payload)
{
    if (_socket.bytesToWrite() > kMaxPayload) {
        resetConnection();
        if (!_activity.isEmpty())
            _retry.start();
        return;
    }
    QByteArray frame(kHeaderSize, Qt::Uninitialized);
    qToLittleEndian(opcode, frame.data());
    qToLittleEndian(quint32(payload.size()), frame.data() + 4);
    frame.append(payload);
    _socket.write(frame);
}

void DiscordPresence::sendActivity()
{
    if (!_ready || _sentActivity == _activity)
        return;
    const QJsonObject args{{QStringLiteral("pid"), QCoreApplication::applicationPid()},
                           {QStringLiteral("activity"), _activity.isEmpty()
                                ? QJsonValue(QJsonValue::Null) : QJsonValue(_activity)}};
    const QJsonObject message{{QStringLiteral("cmd"), QStringLiteral("SET_ACTIVITY")},
                              {QStringLiteral("nonce"), QString::number(++_nonce)},
                              {QStringLiteral("args"), args}};
    _sentActivity = _activity;
    sendFrame(kFrame, QJsonDocument(message).toJson(QJsonDocument::Compact));
}

} // namespace vb::ytmusic
