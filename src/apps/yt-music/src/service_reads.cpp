#include "service.h"

#include "service_internal.h"

#include "actions.h"
#include <QPointer>

// Asynchronous read commands of Service::handle: on-demand lyrics,
// search suggestions, collection enumeration/resolution and artwork.
// All of them register a ticketed Pending entry before starting work;
// late replies are dropped by pendingCurrent.

namespace vb::ytmusic {

std::optional<vb::ipc::Reply> Service::handleAsyncReadCommands(const CommandContext &c)
{
    const QJsonObject &request = c.request;
    const QString &cmd = c.cmd;
    const QJsonValue &id = c.id;
    const QString &key = c.key;
    const QString &clientId = c.clientId;
    const ReplySender &sender = c.sender;
    auto fail = [](const QString &code, const QString &message) {
        return detail::failReply(code, message);
    };

    if (cmd == QLatin1String("artwork")
        || cmd == QLatin1String("playCollection") || cmd == QLatin1String("downloadCollection")
        || cmd == QLatin1String("suggest")
        || cmd == QLatin1String("lyrics")) {
        const QString kind = request.value(QStringLiteral("kind")).toString(QStringLiteral("home"));
        const QString bid = request.value(QStringLiteral("browseId")).toString();
        const QString query = request.value(QStringLiteral("query")).toString();
        const QString continuation = request.value(QStringLiteral("continuation")).toString();
        const QString params = request.value(QStringLiteral("params")).toString();
        const QString sub = request.value(QStringLiteral("sub")).toString();
        const QString url = request.value(QStringLiteral("url")).toString();
        const int edge = detail::jsonIndex(request.value(QStringLiteral("size")), 256);
        QString replaceKey;
        if (cmd == QLatin1String("browse")) {
            const QString fallback = QStringLiteral("browse:") + kind + QLatin1Char(':')
                + (kind == QLatin1String("search") ? query
                   : kind == QLatin1String("library") ? sub : bid);
            replaceKey = request.value(QStringLiteral("replaceKey")).toString(fallback);
        } else if (cmd == QLatin1String("lyrics")) {
            replaceKey = request.value(QStringLiteral("replaceKey")).toString(QStringLiteral("lyrics"));
        } else if (cmd == QLatin1String("suggest")) {
            // Suggestions fire per keystroke: by default each one
            // supersedes the previous one from the same client.
            replaceKey = request.value(QStringLiteral("replaceKey")).toString(QStringLiteral("suggest"));
        }
        const bool detail = kind == QLatin1String("album") || kind == QLatin1String("artist")
            || kind == QLatin1String("playlist") || kind == QLatin1String("podcast");
        const bool playCollection = cmd == QLatin1String("playCollection");
        const bool radio = kind == QLatin1String("radio");
        const bool needsId = detail || radio || kind == QLatin1String("page")
            || kind == QLatin1String("track") || kind == QLatin1String("trackMetadata")
            || kind == QLatin1String("episode") || kind == QLatin1String("credits")
            || kind == QLatin1String("playlistSuggestions");
        // Suggestions exist only for the signed-in user's own playlists.
        const bool libraryOrHistory = cmd == QLatin1String("browse")
            && (kind == QLatin1String("library") || kind == QLatin1String("history")
                || kind == QLatin1String("playlistSuggestions"));
        const bool librarySubValid = sub == QLatin1String("liked")
            || sub == QLatin1String("playlists") || sub == QLatin1String("albums")
            || sub == QLatin1String("artists") || sub == QLatin1String("songs")
            || sub == QLatin1String("subscriptions") || sub == QLatin1String("podcasts")
            || sub == QLatin1String("channels") || sub == QLatin1String("episodes")
            || sub == QLatin1String("newEpisodes");
        if (bid.size() > 512 || query.size() > 512 || continuation.size() > 16384
            || params.size() > 1024 || replaceKey.size() > 1024 || url.size() > 8192 || kind.size() > 32
            || sub.size() > 32
            || (needsId && bid.isEmpty())
            || (kind == QLatin1String("library") && cmd == QLatin1String("browse") && !librarySubValid)
            || (playCollection && !detail && !radio)
            || (cmd == QLatin1String("downloadCollection") && !detail)
            )
            return fail(QStringLiteral("invalid-argument"), QStringLiteral("Invalid read arguments."));
        // Account pages are gated before any cache lookup or network
        // request: without a probe-verified session they are a typed
        // authentication-required error (request scope, not retryable;
        // the IPC envelope carries code/message only).
        if (libraryOrHistory && !accountVerified())
            return fail(QStringLiteral("authentication-required"),
                        QStringLiteral("Sign in to view your library and history."));
        if (!replaceKey.isEmpty()) {
            replaceKey = detail::clientReplaceKey(clientId, replaceKey);
            const QString prior = _byReplaceKey.value(replaceKey);
            if (!prior.isEmpty())
                failPending(prior, QStringLiteral("superseded"),
                            QStringLiteral("Superseded by a newer browse request."));
        }
        // Artwork is exempt from the general request cap: a large grid plus
        // the queue asks for hundreds of images at once, and a refused
        // artwork request is final for the UI. The artwork cache
        // bounds it itself (in-flight limits + a 2048-entry waiting list).
        if (cmd == QLatin1String("artwork") ? _pending.size() >= 4096
                                            : (_pending.size() >= kMaxPendingIpcPerClient || pendingAtClientLimit(clientId)))
            return fail(QStringLiteral("busy"), QStringLiteral("Too many pending requests."));
        const quint64 ticket = ++_nextTicket;
        _pending.insert(key, Pending{id, sender, clientId, replaceKey, ticket, {}, {}});
        if (!replaceKey.isEmpty())
            _byReplaceKey.insert(replaceKey, key);
        refreshIdle();
        if (cmd == QLatin1String("lyrics")) {
            // On demand for any track: {title, artist, album, durationSec}.
            // A no-title read returned the current state synchronously
            // above, so reaching here means a real query is present.
            const LyricsQuery lyricsQuery{
                request.value(QStringLiteral("title")).toString().left(256),
                request.value(QStringLiteral("artist")).toString().left(256),
                request.value(QStringLiteral("album")).toString().left(256),
                request.value(QStringLiteral("durationSec")).toDouble()};
            _lyrics.fetchOnDemand(lyricsQuery, [this, key, ticket](const QJsonObject &result, bool ok) {
                if (!pendingCurrent(key, ticket))
                    return;
                if (!ok) {
                    failPending(key, QStringLiteral("lyrics-unavailable"),
                                QStringLiteral("The lyrics service could not be reached."));
                    return;
                }
                settle(key, ticket, vb::ipc::Reply::ok({{QStringLiteral("lyrics"), result}}));
            });
            return vb::ipc::Reply{};
        }
        if (cmd == QLatin1String("suggest")) {
            const QPointer<Provider> provider(_provider);
            const quint64 token = provider->suggest(query, [this, key, ticket](SuggestReply reply) {
                if (!pendingCurrent(key, ticket))
                    return;
                if (!reply.ok) {
                    failPending(key, reply.error.code, reply.error.message);
                    return;
                }
                if (_songsOnly) {
                    QJsonArray items;
                    for (const QJsonValue &item : reply.result.value(QStringLiteral("items")).toArray()) {
                        if (!actions::hiddenBySongsOnly(item.toObject(), QStringLiteral("search")))
                            items.append(item);
                    }
                    reply.result.insert(QStringLiteral("items"), items);
                }
                settle(key, ticket, vb::ipc::Reply::ok(reply.result));
            });
            if (token)
                setPendingCancel(key, ticket, [provider, token] {
                    if (provider)
                        provider->cancel(token);
                });
            return vb::ipc::Reply{};
        }
        if (cmd == QLatin1String("playCollection") || cmd == QLatin1String("downloadCollection")) {
            _collectionPending = key;
            _collectionTimer.start();
            auto walk = std::make_shared<CollectionWalk>();
            walk->first.kind = kind;
            walk->first.id = bid;
            walk->maxTracks = kMaxQueueEntries;
            if (cmd == QLatin1String("playCollection")) {
                // mode:"append" queues the collection behind what is
                // already queued without disturbing playback (the
                // card menu's Add to queue); the default replaces
                // the queue and plays from its first track.
                const bool append = request.value(QStringLiteral("mode")) == QLatin1String("append");
                walk->done = [this, key, ticket, append, kind, bid](const QList<Track> &tracks, const QString &error) {
                    if (!error.isEmpty()) {
                        failPending(key, QStringLiteral("collection-incomplete"), error);
                        return;
                    }
                    if (append) {
                        int added = 0;
                        for (const Track &track : tracks) {
                            if (_playback.appendTrack(track))
                                ++added;
                        }
                        if (added == 0) {
                            failPending(key, QStringLiteral("collection-incomplete"),
                                        QStringLiteral("There are no queueable tracks in this collection."));
                            return;
                        }
                        settle(key, ticket, vb::ipc::Reply::ok(
                            {{QStringLiteral("count"), added}, {QStringLiteral("appended"), true}}));
                        return;
                    }
                    if (tracks.isEmpty() || !_playback.playTracks(tracks, 0, {kind, bid})) {
                        failPending(key, QStringLiteral("collection-incomplete"),
                                    QStringLiteral("There are no queueable tracks in this collection."));
                        return;
                    }
                    settle(key, ticket, vb::ipc::Reply::ok(
                        {{QStringLiteral("count"), tracks.size()},
                         {QStringLiteral("queueRevision"), double(_playback.queue().revision())}}));
                };
            } else {
                // Live per-collection progress: "preparing" while the
                // song list is gathered, then counts per collection id.
                _downloads.beginCollection(bid);
                walk->done = [this, key, ticket, bid](const QList<Track> &tracks, const QString &error) {
                    if (!error.isEmpty()) {
                        _downloads.endCollection(bid);
                        failPending(key, QStringLiteral("collection-incomplete"), error);
                        return;
                    }
                    for (const Track &track : tracks)
                        _downloadTracks.insert(track.id, track);
                    const DownloadManager::EnqueueResult result = _downloads.enqueue(tracks);
                    // After enqueueing: the collection never reads as idle in between.
                    _downloads.setCollectionTracks(bid, tracks);
                    settle(key, ticket, vb::ipc::Reply::ok({{QStringLiteral("queued"), result.queued},
                                                            {QStringLiteral("skipped"), result.skipped}}));
                };
            }
            enumerateCollection(key, ticket, std::move(walk));
            return vb::ipc::Reply{};
        }
        if (cmd == QLatin1String("artwork")) {
            const quint64 token = _artwork.fetch(url, edge, [this, key, ticket, url, edge](const QString &path) {
                settle(key, ticket, vb::ipc::Reply::ok({{QStringLiteral("path"), path},
                    {QStringLiteral("url"), url}, {QStringLiteral("size"), edge}}));
            });
            if (token)
                setPendingCancel(key, ticket, [this, token] { _artwork.cancel(token); });
            return vb::ipc::Reply{};
        }

        return vb::ipc::Reply{};
    }

    return std::nullopt;
}

} // namespace vb::ytmusic
