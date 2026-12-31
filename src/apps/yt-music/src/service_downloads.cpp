#include "service.h"

#include "service_internal.h"

#include <QDir>

// Download, offline-library and local lyrics-state command group of
// Service::handle. Downloads own their manager; removals trigger the
// debounced local-library rescan so the offline view converges.

namespace vb::ytmusic {

std::optional<vb::ipc::Reply> Service::handleDownloadCommands(const CommandContext &c)
{
    const QJsonObject &request = c.request;
    const QString &cmd = c.cmd;
    auto ok = [](QJsonObject result = {}) { return detail::okReply(std::move(result)); };
    auto fail = [](const QString &code, const QString &message) {
        return detail::failReply(code, message);
    };

    if (cmd == QLatin1String("download")) {
        const auto items = request.value(QStringLiteral("tracks")).toArray();
        if (items.isEmpty() || items.size() > kMaxQueueEntries)
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid track count."));
        QList<Track> tracks;
        tracks.reserve(items.size());
        for (const QJsonValue &v : items) {
            Track track = Track::fromJson(v.toObject());
            if (track.isValid())
                _downloadTracks.insert(track.id, track);
            tracks.append(std::move(track));
        }
        const DownloadManager::EnqueueResult result = _downloads.enqueue(tracks);
        return ok({{QStringLiteral("queued"), result.queued},
                   {QStringLiteral("skipped"), result.skipped}});
    }
    if (cmd == QLatin1String("downloads")) {
        const int offset = detail::jsonIndex(request.value(QStringLiteral("offset")));
        const int limit = detail::jsonIndex(request.value(QStringLiteral("limit")), 100);
        return ok(_downloads.state(offset, limit));
    }
    if (cmd == QLatin1String("downloadCancel")) {
        _downloads.cancel(request.value(QStringLiteral("trackId")).toString());
        return ok();
    }
    if (cmd == QLatin1String("downloadRemove")) {
        const QString trackId = request.value(QStringLiteral("trackId")).toString();
        if (trackId.isEmpty())
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid download track id."));
        if (!_downloads.remove(trackId, request.value(QStringLiteral("deleteFile")).toBool()))
            return fail(QStringLiteral("not-found"), QStringLiteral("No such download."));
        _downloadTracks.remove(trackId);
        _localRescanTimer.start();
        return ok();
    }
    // --- offline library + downloads management ---------------
    if (cmd == QLatin1String("localLibrary")) {
        const QString view = request.value(QStringLiteral("view")).toString(QStringLiteral("tracks"));
        // `target` (not `id`: that is every request's envelope id).
        const QString lid = request.value(QStringLiteral("target")).toString();
        const QString path = request.value(QStringLiteral("path")).toString();
        const QString query = request.value(QStringLiteral("query")).toString();
        if (view.size() > 16 || lid.size() > 128 || path.size() > 1024 || query.size() > 256)
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid local library arguments."));
        QJsonObject page = _local->page(view, lid, path, query, detail::jsonIndex(request.value(QStringLiteral("offset"))),
                                        detail::jsonIndex(request.value(QStringLiteral("limit")), 200));
        if (page.contains(QStringLiteral("error")))
            return fail(QStringLiteral("invalid-argument"), page.value(QStringLiteral("error")).toString());
        return ok(page);
    }
    if (cmd == QLatin1String("localRescan")) {
        _local->rescan(downloadJoin());
        return ok(_local->summary());
    }
    if (cmd == QLatin1String("localDelete")) {
        const QString lid = request.value(QStringLiteral("trackId")).toString();
        // App downloads are removed through the download manager (index +
        // file + sidecars); other files directly by the library.
        const bool removed = lid.startsWith(QLatin1String("local:"))
            ? _local->deleteLocal(lid)
            : _downloads.remove(lid, true);
        if (!removed)
            return fail(QStringLiteral("not-found"), QStringLiteral("No such local track."));
        _localRescanTimer.start();
        return ok();
    }
    if (cmd == QLatin1String("downloadRetry")) {
        return ok({{QStringLiteral("queued"),
                    _downloads.retryFailed(request.value(QStringLiteral("trackId")).toString().left(128))}});
    }
    if (cmd == QLatin1String("downloadsClear")) {
        const QString what = request.value(QStringLiteral("what")).toString(QStringLiteral("done"));
        if (what != QLatin1String("done") && what != QLatin1String("all"))
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("what must be done or all."));
        return ok({{QStringLiteral("cleared"), _downloads.clearFinished(what == QLatin1String("all"))}});
    }
    if (cmd == QLatin1String("libraryPlaylists")) {
        // Immediate: the warm list (see refreshLibraryPlaylists).
        QJsonObject state = libraryPlaylistsJson();
        state.remove(QStringLiteral("event"));
        return ok(state);
    }
    if (cmd == QLatin1String("lyricsSave")) {
        QString errorCode;
        const auto path = _lyrics.saveCurrent(request.value(QStringLiteral("force")).toBool(), &errorCode);
        if (!path) {
            QString message = QStringLiteral("The lyrics could not be saved.");
            if (errorCode == QLatin1String("not-ready"))
                message = QStringLiteral("Lyrics are not ready to save.");
            else if (errorCode == QLatin1String("exists"))
                message = QStringLiteral("A different lyrics sidecar already exists.");
            else if (errorCode == QLatin1String("no-path"))
                message = QStringLiteral("No lyrics save path is available.");
            else if (errorCode == QLatin1String("io-error"))
                message = QStringLiteral("The lyrics file could not be written.");
            return fail(errorCode.isEmpty() ? QStringLiteral("io-error") : errorCode, message);
        }
        return ok({{QStringLiteral("path"), *path}});
    }
    if (cmd == QLatin1String("lyrics")
        && request.value(QStringLiteral("title")).toString().trimmed().isEmpty())
        return ok(_lyrics.currentState()); // immediate: not a pending request

    return std::nullopt;
}

} // namespace vb::ytmusic
