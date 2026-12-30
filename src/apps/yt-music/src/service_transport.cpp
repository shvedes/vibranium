#include "service.h"

#include "service_internal.h"

#include <QUrl>

// Transport and playback-retry command group of Service::handle.
// Transport verbs are synchronous on the playback coordinator; retries are
// gated on the current playback error and the account/provider capability.
// Every verb cancels any collection walk in flight (see Service::handle).

namespace vb::ytmusic {

std::optional<vb::ipc::Reply> Service::handleTransportCommands(const CommandContext &c)
{
    const QJsonObject &request = c.request;
    const QString &cmd = c.cmd;
    auto ok = [](QJsonObject result = {}) { return detail::okReply(std::move(result)); };
    auto fail = [](const QString &code, const QString &message) {
        return detail::failReply(code, message);
    };

    if (cmd == QLatin1String("play")) { _playback.play(); return ok(); }
    if (cmd == QLatin1String("pause")) { _playback.pause(); return ok(); }
    if (cmd == QLatin1String("togglePlay")) { _playback.togglePlay(); return ok(); }
    if (cmd == QLatin1String("stop")) { _playback.stop(); return ok(); }
    if (cmd == QLatin1String("next")) { _playback.next(); return ok(); }
    if (cmd == QLatin1String("previous")) { _playback.previous(); return ok(); }
    if (cmd == QLatin1String("seek")) {
        const double pos = request.value(QStringLiteral("positionSec")).toDouble(-1);
        if (!std::isfinite(pos) || pos < 0)
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid seek position."));
        if (!_playback.seek(pos))
            return fail(QStringLiteral("not-seekable"),
                        QStringLiteral("The current source is not seekable."));
        return ok();
    }
    if (cmd == QLatin1String("setVolume")) {
        const QJsonValue raw = request.contains(QStringLiteral("volume"))
            ? request.value(QStringLiteral("volume"))
            : request.value(QStringLiteral("value"));
        if (!raw.isDouble())
            return fail(QStringLiteral("invalid-argument"),
                        QStringLiteral("Volume must be between 0 and 1."));
        const double level = raw.toDouble();
        if (!std::isfinite(level) || level < 0.0 || level > 1.0)
            return fail(QStringLiteral("invalid-argument"),
                        QStringLiteral("Volume must be between 0 and 1."));
        if (!_playback.setVolume(level))
            return fail(QStringLiteral("unavailable"),
                        QStringLiteral("The PipeWire stream is not available."));
        return ok();
    }
    if (cmd == QLatin1String("setMuted")) {
        const QJsonValue raw = request.value(QStringLiteral("muted"));
        if (!raw.isBool())
            return fail(QStringLiteral("invalid-argument"),
                        QStringLiteral("Muted must be true or false."));
        if (!_playback.setMuted(raw.toBool()))
            return fail(QStringLiteral("unavailable"),
                        QStringLiteral("The PipeWire stream is not available."));
        return ok();
    }
    if (cmd == QLatin1String("setShuffle")) {
        _playback.setShuffle(request.value(QStringLiteral("enabled")).toBool());
        return ok();
    }
    if (cmd == QLatin1String("setRepeat")) {
        _playback.setRepeat(repeatFromString(
            request.value(QStringLiteral("mode")).toString()));
        return ok();
    }
    if (cmd == QLatin1String("playQueueEntry")) {
        const quint64 entry = detail::jsonU64(request.value(QStringLiteral("entryId")));
        if (!_playback.queue().byEntry(entry))
            return fail(QStringLiteral("not-found"), QStringLiteral("No such queue entry."));
        _playback.playEntry(entry);
        return ok();
    }
    if (cmd == QLatin1String("playTracks")) {
        const auto items = request.value(QStringLiteral("tracks")).toArray();
        if (items.isEmpty() || items.size() > kMaxQueueEntries)
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid track count."));
        QList<Track> tracks;
        tracks.reserve(items.size());
        for (const QJsonValue &v : items)
            tracks.append(Track::fromJson(v.toObject()));
        const QJsonObject source = request.value(QStringLiteral("playOrigin")).toObject();
        const PlaybackOrigin origin{source.value(QStringLiteral("kind")).toString(),
                                    source.value(QStringLiteral("id")).toString()};
        if (request.contains(QStringLiteral("playOrigin"))
            && (origin.id.isEmpty() || origin.id.size() > 512 || origin.kind.isEmpty() || origin.kind.size() > 32))
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid playback origin."));
        if (!_playback.playTracks(tracks, detail::jsonIndex(request.value(QStringLiteral("startIndex"))), origin))
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Tracks exceed queue limits."));
        return origin.id.isEmpty() ? ok()
            : ok({{QStringLiteral("queueRevision"), double(_playback.queue().revision())}});
    }
    if (cmd == QLatin1String("queueAppend") || cmd == QLatin1String("queuePlayNext")) {
        const Track t = Track::fromJson(request.value(QStringLiteral("track")).toObject());
        const quint64 eid = cmd == QLatin1String("queueAppend")
            ? _playback.appendTrack(t) : _playback.playNextTrack(t);
        if (!eid)
            return fail(QStringLiteral("queue-rejected"), QStringLiteral("Queue full or invalid track."));
        return ok({{QStringLiteral("entryId"), double(eid)}});
    }
    if (cmd == QLatin1String("queueRemove")) {
        const quint64 entry = detail::jsonU64(request.value(QStringLiteral("entryId")));
        if (!_playback.removeEntry(entry))
            return fail(QStringLiteral("not-found"), QStringLiteral("No such queue entry."));
        return ok();
    }
    if (cmd == QLatin1String("queueMove")) {
        const quint64 entry = detail::jsonU64(request.value(QStringLiteral("entryId")));
        const int to = detail::jsonIndex(request.value(QStringLiteral("toIndex")), -1);
        const auto expected = request.value(QStringLiteral("revision"));
        if (!expected.isUndefined() && detail::jsonU64(expected) != _playback.queue().revision())
            return fail(QStringLiteral("stale-queue"), QStringLiteral("The queue changed before the move."));
        if (to < 0)
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid queue position."));
        const int from = _playback.queue().indexOfEntry(entry);
        if (from < 0)
            return fail(QStringLiteral("not-found"), QStringLiteral("No such queue entry."));
        if (from != to)
            _playback.moveEntry(entry, to);
        return ok();
    }
    if (cmd == QLatin1String("queueClear")) {
        _playback.clearQueue();
        return ok();
    }
    if (cmd == QLatin1String("queueWindow")) {
        const int offset = detail::jsonIndex(request.value(QStringLiteral("offset")));
        const int limit = qBound(1, detail::jsonIndex(request.value(QStringLiteral("limit")), 50), 200);
        const Queue &q = _playback.queue();
        QJsonArray arr;
        const int from = qBound(0, offset, q.length());
        const int to = qMin(q.length(), from + limit);
        for (int i = from; i < to; ++i) {
            const QueueEntry &e = q.entries()[i];
            arr.append(QJsonObject{
                {QStringLiteral("entryId"), double(e.entryId)},
                {QStringLiteral("track"), e.track.toJson()}});
        }
        return ok({{QStringLiteral("entries"), arr},
                   {QStringLiteral("revision"), double(q.revision())},
                   {QStringLiteral("length"), q.length()},
                   {QStringLiteral("offset"), from},
                   {QStringLiteral("currentEntryId"), double(q.currentEntryId())}});
    }
    if (cmd == QLatin1String("playUrl")) {
        const QString url = request.value(QStringLiteral("url")).toString();
        const QUrl parsed(url, QUrl::StrictMode);
        const QString scheme = parsed.scheme();
        const bool remote = (scheme == QLatin1String("http") || scheme == QLatin1String("https"))
            && !parsed.host().isEmpty() && parsed.userInfo().isEmpty();
        if (url.size() > 8192 || !parsed.isValid()
            || !(remote || (parsed.isLocalFile() && detail::localFixtureAllowed(parsed))))
            return fail(QStringLiteral("forbidden-source"),
                        QStringLiteral("Use an http(s) URL or a file in the fixture media directory."));
        Track track;
        track.id = QString::fromLatin1(
            QCryptographicHash::hash(url.toUtf8(), QCryptographicHash::Sha256).toHex());
        track.title = request.value(QStringLiteral("title")).toString(QStringLiteral("Local fixture"));
        if (track.title.isEmpty())
            track.title = QStringLiteral("Local fixture");
        track.artist = request.value(QStringLiteral("artist")).toString();
        track.durationSec = request.value(QStringLiteral("durationSec")).toDouble();
        if (!queueTrackFits(track))
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid track metadata."));
        SourceDesc src;
        src.url = url;
        src.trustedLocal = scheme == QLatin1String("file");
        src.seekable = true;
        src.durationSec = track.durationSec;
        _playback.playSource(src, track);
       
        return ok();
    }

    return std::nullopt;
}

std::optional<vb::ipc::Reply> Service::handleRetryCommands(const CommandContext &c)
{
    const QString &cmd = c.cmd;
    auto ok = [](QJsonObject result = {}) { return detail::okReply(std::move(result)); };
    auto fail = [](const QString &code, const QString &message) {
        return detail::failReply(code, message);
    };

    if (cmd == QLatin1String("confirmContent")) {
        if (_playback.errorCode() == QLatin1String("content-confirmation-required")
            && _playback.retryCurrent(true))
            return ok();
        return fail(QStringLiteral("not-applicable"),
                    QStringLiteral("Content confirmation is not applicable to the current playback state."));
    }
    if (cmd == QLatin1String("confirmSignedPlayback")) {
        if (_playback.errorCode() == QLatin1String("age-restricted")
            && accountVerified()
            && _provider && _provider->capabilities().authenticatedPlayback
            && _playback.retryCurrentSigned())
            return ok();
        return fail(QStringLiteral("not-applicable"),
                    QStringLiteral("Signed playback is not applicable to the current playback state."));
    }
    if (cmd == QLatin1String("retryPlayback")) {
        if (_playback.errorRetryable() && _playback.retryCurrent(false))
            return ok();
        return fail(QStringLiteral("not-applicable"),
                    QStringLiteral("Retry is not applicable to the current playback state."));
    }

    return std::nullopt;
}

} // namespace vb::ytmusic
