#include "service.h"

#include "service_internal.h"

#include "album_discs.h"
#include "innertube_write.h"
#include <QPointer>

// Account transitions, MusicBrainz disc layout, likes and network
// account mutations (Service::handle). Mutations are validated by the pure
// planner, gated on a probe-verified session, and invalidate the affected
// browse cache scopes on success.

namespace vb::ytmusic {

std::optional<vb::ipc::Reply> Service::handleAccountCommands(const CommandContext &c)
{
    const QJsonObject &request = c.request;
    const QString &cmd = c.cmd;
    auto ok = [](QJsonObject result = {}) { return detail::okReply(std::move(result)); };
    auto fail = [](const QString &code, const QString &message) {
        return detail::failReply(code, message);
    };

    if (cmd == QLatin1String("signIn")) {
        const QString cookie = request.value(QStringLiteral("cookie")).toString();
        QString errorCode;
        if (!_account.signIn(cookie, &errorCode)) {
            return fail(errorCode.isEmpty() ? QStringLiteral("invalid-cookie") : errorCode,
                        QStringLiteral("The cookie is not a valid session header (a SAPISID "
                                       "cookie is required)."));
        }
        if (_sessionProbeToken && _provider)
            _provider->cancel(_sessionProbeToken);
        _sessionProbeToken = 0;
        syncProviderSession(); // sessionChanged already synced; idempotent
        startSessionProbe();
        publishSoon();
        return ok({{QStringLiteral("state"), QStringLiteral("verifying")},
                   {QStringLiteral("persistence"),
                    _account.persistenceIsSessionOnly() ? QStringLiteral("session")
                                                        : QStringLiteral("secret-service")}});
    }
    if (cmd == QLatin1String("signOut")) {
        if (_sessionProbeToken && _provider)
            _provider->cancel(_sessionProbeToken);
        _sessionProbeToken = 0;
        _account.signOut(); // erases the secret, bumps the generation
        syncProviderSession();
        clearLikedState();
        // Whole-cache clear (+ epoch fence): cache keys are SHA-256
        // hashes with no namespace column, so a scoped delete is not
        // possible; clearing everything is the accepted simplification.
        ++_cacheEpoch;
        _store.clearCaches();
        failAllPendingSuperseded();
        publishSoon();
        return ok({{QStringLiteral("state"), _account.stateName()}});
    }

    return std::nullopt;
}

std::optional<vb::ipc::Reply> Service::handleAlbumDiscsCommand(const CommandContext &c)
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

    // albumDiscs{browseId, title, artist, trackCount} ->
    // ok{browseId, discs:[n,...], source}. YouTube Music has no disc
    // numbers (album_discs.h); the layout comes from MusicBrainz
    // releases that match exactly and agree. `discs` is empty when there
    // is no confident layout. Cached per album and track count: layouts
    // for 30 days, "no layout" for 7; transport failures are not cached
    // (a stale entry is served instead when there is one).
    if (cmd == QLatin1String("albumDiscs")) {
        const QString browseId = request.value(QStringLiteral("browseId")).toString();
        const QString title = request.value(QStringLiteral("title")).toString().trimmed();
        const QString artist = request.value(QStringLiteral("artist")).toString().trimmed();
        const int trackCount = request.value(QStringLiteral("trackCount")).toInt();
        if (!browseId.startsWith(QLatin1String("MPRE")) || browseId.size() > 64
            || title.isEmpty() || title.size() > 512 || artist.isEmpty() || artist.size() > 512
            || trackCount < 2 || trackCount > 500)
            return fail(QStringLiteral("invalid-argument"),
                        QStringLiteral("albumDiscs needs an album browseId, title, artist and trackCount (2-500)."));
        if (_pending.size() >= kMaxPendingIpcPerClient || pendingAtClientLimit(clientId))
            return fail(QStringLiteral("busy"), QStringLiteral("Too many pending requests."));
        const quint64 ticket = ++_nextTicket;
        _pending.insert(key, Pending{id, sender, clientId, QString(), ticket, {}, {}});
        refreshIdle();
        const QByteArray tuple = QJsonDocument(QJsonArray{
            QStringLiteral("album-discs-v2"), browseId, trackCount,
            discs::normalize(title), discs::normalize(artist)}).toJson(QJsonDocument::Compact);
        const QString cacheKey = QString::fromLatin1(
            QCryptographicHash::hash(tuple, QCryptographicHash::Sha256).toHex());
        // `transient`: the lookup failed (MusicBrainz busy, network), so
        // the empty layout means "unknown", not "single disc"; the
        // client may ask again later.
        const auto replyWith = [this, key, ticket, browseId](const QJsonArray &layout,
                                                             bool transient = false) {
            QJsonObject out{{QStringLiteral("browseId"), browseId},
                            {QStringLiteral("discs"), layout},
                            {QStringLiteral("source"), QStringLiteral("musicbrainz")}};
            if (transient)
                out.insert(QStringLiteral("transient"), true);
            settle(key, ticket, vb::ipc::Reply::ok(out));
        };
        _store.getBrowseCache(cacheKey,
            [this, key, ticket, title, artist, trackCount, cacheKey, replyWith](QByteArray json, bool fresh) {
                if (!pendingCurrent(key, ticket))
                    return;
                const QJsonArray cached = QJsonDocument::fromJson(json).object()
                                              .value(QStringLiteral("discs")).toArray();
                if (!json.isEmpty() && fresh) {
                    replyWith(cached);
                    return;
                }
                const bool haveStale = !json.isEmpty();
                // Self-reference is weak (no cycle); the request in flight
                // holds the strong one until its reply settles.
                auto attempt = std::make_shared<std::function<bool(int)>>();
                const std::weak_ptr<std::function<bool(int)>> weakAttempt = attempt;
                *attempt = [this, key, ticket, title, artist, trackCount, cacheKey,
                            replyWith, cached, haveStale, weakAttempt](int tries) -> bool {
                    const auto self = weakAttempt.lock();
                    if (!pendingCurrent(key, ticket))
                        return false; // the client left: no request, no slot used
                    const QUrl url = discs::releaseSearchUrl(_mbBase, title, artist);
                    QNetworkRequest req(url);
                    req.setRawHeader("User-Agent", "vibranium-yt-music/1.0");
                    req.setRawHeader("Accept", "application/json");
                    const quint64 token = _http.submit(HttpPriority::Speculative,
                        QStringLiteral("mb:") + url.toString(), req, QByteArray(), true,
                        [this, key, ticket, title, artist, trackCount, cacheKey, replyWith, cached,
                         haveStale, self, tries](const HttpResult &result) {
                            if (!pendingCurrent(key, ticket))
                                return;
                            if (!result.ok || result.httpStatus != 200) {
                                // MusicBrainz sheds load with 503: one
                                // more try through the gate, later.
                                if (self && tries < 1 && (result.httpStatus == 503 || result.httpStatus == 0)) {
                                    _mbNextMs = QDateTime::currentMSecsSinceEpoch() + 3000;
                                    _mbQueue.append([self, tries] { return (*self)(tries + 1); });
                                    pumpMusicBrainz();
                                    return;
                                }
                                if (haveStale)
                                    replyWith(cached);
                                else
                                    replyWith(QJsonArray{}, true);
                                return;
                            }
                            const QList<int> layout = discs::pickLayout(
                                QJsonDocument::fromJson(result.body).object(), title, artist, trackCount);
                            QJsonArray out;
                            for (int n : layout)
                                out.append(n);
                            _store.putBrowseCache(cacheKey,
                                QJsonDocument(QJsonObject{{QStringLiteral("discs"), out}})
                                    .toJson(QJsonDocument::Compact),
                                out.isEmpty() ? 7 * 86400 : 30 * 86400);
                            replyWith(out);
                        },
                        2 * 1024 * 1024);
                    if (!token) {
                        if (haveStale)
                            replyWith(cached);
                        else
                            replyWith(QJsonArray{}, true);
                    }
                    return true;
                };
                _mbQueue.append([attempt] { return (*attempt)(0); });
                pumpMusicBrainz();
            });
        return vb::ipc::Reply{};
    }

    return std::nullopt;
}

std::optional<vb::ipc::Reply> Service::handleSetLikedCommand(const CommandContext &c)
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

    // setLiked{trackId, liked} -> ok{trackId, liked}. Gated on a
    // probe-verified session before any request; the provider sends
    // exactly one signed like/like|like/removelike request. On
    // success the known map and the liked cache scopes update, so
    // the snapshot and the next browse reflect the change.
    if (cmd == QLatin1String("setLiked")) {
        const QString trackId = request.value(QStringLiteral("trackId")).toString();
        const QJsonValue likedValue = request.value(QStringLiteral("liked"));
        if (trackId.isEmpty() || trackId.size() > 512
            || trackId.contains(QLatin1Char('/')) || trackId.contains(QLatin1Char('?'))
            || !likedValue.isBool())
            return fail(QStringLiteral("invalid-argument"),
                        QStringLiteral("setLiked needs a trackId and liked (bool)."));
        if (!accountVerified())
            return fail(QStringLiteral("authentication-required"),
                        QStringLiteral("Sign in to like songs."));
        if (_pending.size() >= kMaxPendingIpcPerClient || pendingAtClientLimit(clientId))
            return fail(QStringLiteral("busy"), QStringLiteral("Too many pending requests."));
        const bool liked = likedValue.toBool();
        const quint64 ticket = ++_nextTicket;
        _pending.insert(key, Pending{id, sender, clientId, QString(), ticket, {}, {}});
        refreshIdle();
        const QString account = accountNamespace();
        const QPointer<Provider> provider(_provider);
        const quint64 token = provider->setLiked(trackId, liked,
            [this, key, ticket, trackId, liked, account](const ProviderError &error) {
                if (!pendingCurrent(key, ticket))
                    return;
                if (!error.isEmpty()) {
                    failPending(key, error.code, error.message);
                    return;
                }
                noteRating(trackId, liked ? QStringLiteral("like") : QStringLiteral("indifferent"));
                ++_cacheEpoch;
                invalidateAccountScopes({QStringLiteral("library:liked")}, account);
                broadcastEvent({{QStringLiteral("event"), QStringLiteral("libraryChanged")},
                                {QStringLiteral("command"), QStringLiteral("setLiked")},
                                {QStringLiteral("scopes"),
                                 QJsonArray{QStringLiteral("library:liked")}}});
                publishSoon();
                settle(key, ticket, vb::ipc::Reply::ok(
                    {{QStringLiteral("trackId"), trackId}, {QStringLiteral("liked"), liked}}));
            });
        if (token)
            setPendingCancel(key, ticket, [provider, token] {
                if (provider)
                    provider->cancel(token);
            });
        return vb::ipc::Reply{};
    }

    return std::nullopt;
}

std::optional<vb::ipc::Reply> Service::handleWriteCommands(const CommandContext &c)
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

    // like, librarySave, playlistCreate, playlistEdit, playlistDelete,
    // subscribe, historyRemove. Validated into one request by the pure
    // planner (innertube_write.cpp), gated on a probe-verified session,
    // and replied to only after YouTube confirms. On success the pages
    // the write changed are dropped from the browse cache and
    // `libraryChanged{command, scopes}` is broadcast so open views can
    // re-browse. Writes are never superseded or deduplicated by the
    // service: each one is an explicit user action.
    if (innertube::isWriteCommand(cmd)) {
        // Playlist edits may carry a local artwork file: upload it
        // first (provider step), then re-plan around the blob id it
        // returns — the planner stays pure and never touches a file.
        const bool thumbEdit = cmd == QLatin1String("playlistEdit")
            && request.contains(QStringLiteral("thumbnailPath"));
        if (thumbEdit && (!request.value(QStringLiteral("thumbnailPath")).isString()
                          || request.value(QStringLiteral("thumbnailPath")).toString().isEmpty()))
            return fail(QStringLiteral("invalid-argument"),
                        QStringLiteral("thumbnailPath must be a non-empty file path."));
        innertube::MutationPlan plan;
        if (!thumbEdit) {
            plan = innertube::planMutation(cmd, request);
            if (!plan.ok)
                return fail(QStringLiteral("invalid-argument"), plan.error);
        }
        if (!accountVerified())
            return fail(QStringLiteral("authentication-required"),
                        QStringLiteral("Sign in to change your YouTube Music library."));
        if (_pending.size() >= kMaxPendingIpcPerClient || pendingAtClientLimit(clientId))
            return fail(QStringLiteral("busy"), QStringLiteral("Too many pending requests."));
        const quint64 ticket = ++_nextTicket;
        _pending.insert(key, Pending{id, sender, clientId, QString(), ticket, {}, {}});
        refreshIdle();
        const QString account = accountNamespace();
        const auto fireMutate = [this, key, ticket, account](const innertube::MutationPlan &p) {
        _provider->mutate(p, [this, key, ticket, p, account](const MutateReply &reply) {
            if (reply.ok && p.invalidates.contains(QStringLiteral("library:playlists")))
                QTimer::singleShot(0, this, [this] { refreshLibraryPlaylists(); });
            if (reply.ok && p.command == QLatin1String("like")) {
                // Rating state for the snapshot and later pages. Disliking
                // the song that is playing skips it, as the web client does.
                const QString videoId = p.body.value(QStringLiteral("target")).toObject()
                                            .value(QStringLiteral("videoId")).toString();
                const QString status = p.endpoint == QLatin1String("like/like") ? QStringLiteral("like")
                    : p.endpoint == QLatin1String("like/dislike")              ? QStringLiteral("dislike")
                                                                                : QStringLiteral("indifferent");
                noteRating(videoId, status);
                const Track *current = _playback.currentTrack();
                if (status == QLatin1String("dislike") && current && current->id == videoId)
                    _playback.next();
                publishSoon();
            }
            if (reply.ok) {
                // Fence: reads already in flight still reply, but their
                // (possibly pre-write) pages are no longer cached.
                ++_cacheEpoch;
                invalidateAccountScopes(p.invalidates, account);
                broadcastEvent({{QStringLiteral("event"), QStringLiteral("libraryChanged")},
                                {QStringLiteral("command"), p.command},
                                {QStringLiteral("scopes"), QJsonArray::fromStringList(p.invalidates)}});
            }
            if (!pendingCurrent(key, ticket))
                return;
            if (!reply.ok) {
                failPending(key, reply.error.code, reply.error.message);
                return;
            }
            settle(key, ticket, vb::ipc::Reply::ok(reply.result));
        });
        };
        if (thumbEdit) {
            const QString thumbPath = request.value(QStringLiteral("thumbnailPath")).toString();
            _provider->uploadPlaylistThumbnail(thumbPath,
                [this, key, ticket, request, fireMutate](const QString &blobId, const ProviderError &error) {
                    if (!pendingCurrent(key, ticket))
                        return;
                    if (!error.isEmpty()) {
                        failPending(key, error.code, error.message);
                        return;
                    }
                    QJsonObject args = request;
                    args.remove(QStringLiteral("thumbnailPath"));
                    args.insert(QStringLiteral("thumbnailBlobId"), blobId);
                    const innertube::MutationPlan planned =
                        innertube::planMutation(QStringLiteral("playlistEdit"), args);
                    if (!planned.ok) {
                        failPending(key, QStringLiteral("invalid-argument"), planned.error);
                        return;
                    }
                    fireMutate(planned);
                });
            return vb::ipc::Reply{};
        }
        fireMutate(plan);
        return vb::ipc::Reply{};
    }

    return std::nullopt;
}

} // namespace vb::ytmusic
