#include "innertube_write.h"

#include "innertube_client.h" // kSavedEpisodes*
#include "innertube_player.h" // validVideoId

#include <QJsonArray>
#include <QRegularExpression>
#include <QSet>

namespace vb::ytmusic::innertube {
namespace {

constexpr int kMaxTitle = 150; // the web client's playlist title limit
constexpr int kMaxDescription = 5000;
constexpr int kMaxBatch = 500; // per write; the web client sends far fewer
constexpr int kMaxEditActions = 500;

MutationPlan invalid(const QString &command, const QString &why)
{
    MutationPlan p;
    p.command = command;
    p.error = why;
    return p;
}

bool cleanText(const QString &s, int max)
{
    if (s.size() > max)
        return false;
    for (const QChar c : s) {
        if (c.unicode() < 0x20 && c != QLatin1Char('\n') && c != QLatin1Char('\t'))
            return false;
    }
    return true;
}

bool validSetVideoId(const QString &id)
{
    static const QRegularExpression pattern(QStringLiteral("^[A-Za-z0-9_-]{1,64}$"));
    return pattern.match(id).hasMatch();
}

// "private" | "unlisted" | "public" (any case) → the wire enum.
QString privacyEnum(const QString &value)
{
    const QString v = value.toUpper();
    if (v == QLatin1String("PRIVATE") || v == QLatin1String("UNLISTED") || v == QLatin1String("PUBLIC"))
        return v;
    return {};
}

// Accepts a bare id or one with the browse prefix "VL"; returns the bare id.
QString barePlaylistId(const QString &raw)
{
    const QString id = raw.startsWith(QLatin1String("VL")) && validPlaylistId(raw.mid(2)) ? raw.mid(2) : raw;
    return validPlaylistId(id) ? id : QString();
}

} // namespace

bool validChannelId(const QString &id)
{
    static const QRegularExpression pattern(QStringLiteral("\\AUC[A-Za-z0-9_-]{22}\\z"));
    return pattern.match(id).hasMatch();
}

bool validPlaylistId(const QString &id)
{
    // PL…, OLAK5uy_…, RDCLAK…, LM (liked music), SE (episodes), etc.
    static const QRegularExpression pattern(QStringLiteral("^[A-Za-z0-9_-]{2,128}$"));
    return pattern.match(id).hasMatch() && !id.startsWith(QLatin1String("VL"));
}

bool validFeedbackToken(const QString &token)
{
    static const QRegularExpression pattern(QStringLiteral("^[A-Za-z0-9_=%-]{8,1024}$"));
    return pattern.match(token).hasMatch();
}

bool isWriteCommand(const QString &c)
{
    static const QSet<QString> commands{QStringLiteral("like"),           QStringLiteral("librarySave"),
                                        QStringLiteral("playlistCreate"), QStringLiteral("playlistEdit"),
                                        QStringLiteral("playlistDelete"), QStringLiteral("subscribe"),
                                        QStringLiteral("historyRemove"),  QStringLiteral("songLibrarySave"),
                                        QStringLiteral("recommendationFeedback"), QStringLiteral("episodeSave"),
                                        QStringLiteral("suggestionRemove")};
    return commands.contains(c);
}

MutationPlan planMutation(const QString &command, const QJsonObject &args)
{
    MutationPlan p;
    p.command = command;

    if (command == QLatin1String("like")) {
        // Song rating. Setting a status is idempotent.
        const QString videoId = args.value(QStringLiteral("videoId")).toString();
        const QString status = args.value(QStringLiteral("status")).toString();
        if (!validVideoId(videoId))
            return invalid(command, QStringLiteral("Invalid video id."));
        if (status == QLatin1String("like"))
            p.endpoint = QStringLiteral("like/like");
        else if (status == QLatin1String("dislike"))
            p.endpoint = QStringLiteral("like/dislike");
        else if (status == QLatin1String("none"))
            p.endpoint = QStringLiteral("like/removelike");
        else
            return invalid(command, QStringLiteral("status must be like, dislike or none."));
        p.body = {{QStringLiteral("target"), QJsonObject{{QStringLiteral("videoId"), videoId}}}};
        p.idempotent = true;
        p.invalidates = {QStringLiteral("library:liked")};
    } else if (command == QLatin1String("librarySave")) {
        // Save/unsave an album (its OLAK5uy_ audio playlist, `info.libraryTarget`)
        // or someone else's playlist to the library: the like endpoints with
        // a playlist target.
        const QString id = barePlaylistId(args.value(QStringLiteral("playlistId")).toString());
        if (id.isEmpty() || !args.value(QStringLiteral("saved")).isBool())
            return invalid(command, QStringLiteral("librarySave needs a playlistId and saved (bool)."));
        p.endpoint = args.value(QStringLiteral("saved")).toBool() ? QStringLiteral("like/like")
                                                                   : QStringLiteral("like/removelike");
        p.body = {{QStringLiteral("target"), QJsonObject{{QStringLiteral("playlistId"), id}}}};
        p.idempotent = true;
        p.invalidates = {QStringLiteral("library:playlists"), QStringLiteral("library:albums"),
                         QStringLiteral("library:podcasts")};
    } else if (command == QLatin1String("playlistCreate")) {
        // Never retried: a resend would create a second playlist.
        const QString title = args.value(QStringLiteral("title")).toString().trimmed();
        const QString description = args.value(QStringLiteral("description")).toString();
        const QString privacy = privacyEnum(args.value(QStringLiteral("privacy")).toString(QStringLiteral("private")));
        if (title.isEmpty() || !cleanText(title, kMaxTitle) || title.contains(QLatin1Char('\n')))
            return invalid(command, QStringLiteral("Invalid playlist title."));
        if (!cleanText(description, kMaxDescription) || privacy.isEmpty())
            return invalid(command, QStringLiteral("Invalid playlist description or privacy."));
        p.body = {{QStringLiteral("title"), title},
                  {QStringLiteral("description"), description},
                  {QStringLiteral("privacyStatus"), privacy}};
        const QJsonArray videos = args.value(QStringLiteral("videoIds")).toArray();
        if (videos.size() > kMaxBatch)
            return invalid(command, QStringLiteral("Too many videos."));
        QJsonArray ids;
        for (const QJsonValue &v : videos) {
            if (!validVideoId(v.toString()))
                return invalid(command, QStringLiteral("Invalid video id."));
            ids.append(v.toString());
        }
        if (!ids.isEmpty())
            p.body.insert(QStringLiteral("videoIds"), ids);
        if (args.contains(QStringLiteral("sourcePlaylistId"))) {
            const QString source = barePlaylistId(args.value(QStringLiteral("sourcePlaylistId")).toString());
            if (source.isEmpty())
                return invalid(command, QStringLiteral("Invalid source playlist id."));
            p.body.insert(QStringLiteral("sourcePlaylistId"), source);
        }
        p.endpoint = QStringLiteral("playlist/create");
        p.invalidates = {QStringLiteral("library:playlists")};
    } else if (command == QLatin1String("playlistEdit")) {
        const QString id = barePlaylistId(args.value(QStringLiteral("playlistId")).toString());
        if (id.isEmpty() || id == QLatin1String("LM"))
            return invalid(command, QStringLiteral("Invalid playlist id (liked songs are edited with like)."));
        QJsonArray actions;
        bool hasMove = false;
        for (const QJsonValue &v : args.value(QStringLiteral("add")).toArray()) {
            if (!validVideoId(v.toString()))
                return invalid(command, QStringLiteral("Invalid video id."));
            // DEDUPE_OPTION_SKIP keeps an add idempotent: a song already in
            // the playlist is not added twice.
            actions.append(QJsonObject{{QStringLiteral("action"), QStringLiteral("ACTION_ADD_VIDEO")},
                                       {QStringLiteral("addedVideoId"), v.toString()},
                                       {QStringLiteral("dedupeOption"), QStringLiteral("DEDUPE_OPTION_SKIP")}});
        }
        if (args.contains(QStringLiteral("addPlaylist"))) {
            const QString source = barePlaylistId(args.value(QStringLiteral("addPlaylist")).toString());
            if (source.isEmpty())
                return invalid(command, QStringLiteral("Invalid playlist to add."));
            actions.append(QJsonObject{{QStringLiteral("action"), QStringLiteral("ACTION_ADD_PLAYLIST")},
                                       {QStringLiteral("addedFullListId"), source},
                                       {QStringLiteral("dedupeOption"), QStringLiteral("DEDUPE_OPTION_SKIP")}});
        }
        for (const QJsonValue &v : args.value(QStringLiteral("remove")).toArray()) {
            // Removal needs both ids: setVideoId names the entry
            // (`setVideoId` on playlist browse items), videoId the song.
            const QJsonObject entry = v.toObject();
            const QString videoId = entry.value(QStringLiteral("videoId")).toString();
            const QString setVideoId = entry.value(QStringLiteral("setVideoId")).toString();
            if (!validVideoId(videoId) || !validSetVideoId(setVideoId))
                return invalid(command, QStringLiteral("Removal needs videoId and setVideoId."));
            actions.append(QJsonObject{{QStringLiteral("action"), QStringLiteral("ACTION_REMOVE_VIDEO")},
                                       {QStringLiteral("removedVideoId"), videoId},
                                       {QStringLiteral("setVideoId"), setVideoId}});
        }
        if (args.contains(QStringLiteral("move"))) {
            // {setVideoId, beforeSetVideoId?}: move an entry before another
            // (or to the end when beforeSetVideoId is absent).
            const QJsonObject move = args.value(QStringLiteral("move")).toObject();
            const QString moved = move.value(QStringLiteral("setVideoId")).toString();
            const QString before = move.value(QStringLiteral("beforeSetVideoId")).toString();
            if (!validSetVideoId(moved) || (!before.isEmpty() && !validSetVideoId(before)))
                return invalid(command, QStringLiteral("Invalid move."));
            QJsonObject action{{QStringLiteral("action"), QStringLiteral("ACTION_MOVE_VIDEO_BEFORE")},
                               {QStringLiteral("setVideoId"), moved}};
            if (!before.isEmpty())
                action.insert(QStringLiteral("movedSetVideoIdSuccessor"), before);
            actions.append(action);
            hasMove = true;
        }
        if (args.contains(QStringLiteral("title"))) {
            const QString title = args.value(QStringLiteral("title")).toString().trimmed();
            if (title.isEmpty() || !cleanText(title, kMaxTitle) || title.contains(QLatin1Char('\n')))
                return invalid(command, QStringLiteral("Invalid playlist title."));
            actions.append(QJsonObject{{QStringLiteral("action"), QStringLiteral("ACTION_SET_PLAYLIST_NAME")},
                                       {QStringLiteral("playlistName"), title}});
        }
        if (args.contains(QStringLiteral("description"))) {
            const QString description = args.value(QStringLiteral("description")).toString();
            if (!cleanText(description, kMaxDescription))
                return invalid(command, QStringLiteral("Invalid playlist description."));
            actions.append(QJsonObject{{QStringLiteral("action"), QStringLiteral("ACTION_SET_PLAYLIST_DESCRIPTION")},
                                       {QStringLiteral("playlistDescription"), description}});
        }
        if (args.contains(QStringLiteral("privacy"))) {
            const QString privacy = privacyEnum(args.value(QStringLiteral("privacy")).toString());
            if (privacy.isEmpty())
                return invalid(command, QStringLiteral("privacy must be private, unlisted or public."));
            actions.append(QJsonObject{{QStringLiteral("action"), QStringLiteral("ACTION_SET_PLAYLIST_PRIVACY")},
                                       {QStringLiteral("playlistPrivacy"), privacy}});
        }
        if (args.contains(QStringLiteral("thumbnailBlobId"))) {
            // The encrypted blob id from the resumable thumbnail
            // upload (provider step before mutate); pure shape check
            // here, the upload itself lives in the provider.
            const QString blobId = args.value(QStringLiteral("thumbnailBlobId")).toString();
            if (blobId.isEmpty() || blobId.size() > 1024 || blobId.contains(QLatin1Char(' ')))
                return invalid(command, QStringLiteral("Invalid playlist thumbnail."));
            actions.append(QJsonObject{
                {QStringLiteral("action"), QStringLiteral("ACTION_SET_CUSTOM_THUMBNAIL")},
                {QStringLiteral("addedCustomThumbnail"), QJsonObject{
                    {QStringLiteral("imageKey"), QJsonObject{
                        {QStringLiteral("type"), QStringLiteral("PLAYLIST_IMAGE_TYPE_CUSTOM_THUMBNAIL")},
                        {QStringLiteral("name"), QStringLiteral("studio_square_thumbnail")}}},
                    {QStringLiteral("playlistScottyEncryptedBlobId"), blobId}}}});
        }
        if (actions.isEmpty() || actions.size() > kMaxEditActions)
            return invalid(command, QStringLiteral("playlistEdit needs between 1 and 500 changes."));
        p.endpoint = QStringLiteral("browse/edit_playlist");
        p.body = {{QStringLiteral("playlistId"), id}, {QStringLiteral("actions"), actions}};
        p.idempotent = !hasMove;
        p.invalidates = {QStringLiteral("playlist:VL") + id, QStringLiteral("library:playlists")};
    } else if (command == QLatin1String("playlistDelete")) {
        const QString id = barePlaylistId(args.value(QStringLiteral("playlistId")).toString());
        if (id.isEmpty() || id == QLatin1String("LM"))
            return invalid(command, QStringLiteral("Invalid playlist id."));
        p.endpoint = QStringLiteral("playlist/delete");
        p.body = {{QStringLiteral("playlistId"), id}};
        p.invalidates = {QStringLiteral("playlist:VL") + id, QStringLiteral("library:playlists")};
    } else if (command == QLatin1String("subscribe")) {
        // channelId is the artist's `info.channelId`, not its browse id.
        const QString channel = args.value(QStringLiteral("channelId")).toString();
        if (!validChannelId(channel) || !args.value(QStringLiteral("subscribed")).isBool())
            return invalid(command, QStringLiteral("subscribe needs channelId and subscribed (bool)."));
        p.endpoint = args.value(QStringLiteral("subscribed")).toBool() ? QStringLiteral("subscription/subscribe")
                                                                        : QStringLiteral("subscription/unsubscribe");
        p.body = {{QStringLiteral("channelIds"), QJsonArray{channel}}};
        p.idempotent = true;
        p.invalidates = {QStringLiteral("library:artists"), QStringLiteral("library:subscriptions")};
        const QString artist = args.value(QStringLiteral("browseId")).toString();
        if (validChannelId(artist))
            p.invalidates.append(QStringLiteral("artist:") + artist);
    } else if (command == QLatin1String("songLibrarySave")) {
        // Add/remove one song to/from the library: the feedback endpoint
        // with the item's libraryAddToken or libraryRemoveToken (the
        // frontend picks by item.inLibrary).
        const QString token = args.value(QStringLiteral("feedbackToken")).toString();
        if (!validFeedbackToken(token))
            return invalid(command, QStringLiteral("songLibrarySave needs the item's library feedbackToken."));
        p.endpoint = QStringLiteral("feedback");
        p.body = {{QStringLiteral("feedbackTokens"), QJsonArray{token}}};
        p.idempotent = true;
        p.invalidates = {QStringLiteral("library:songs")};
    } else if (command == QLatin1String("recommendationFeedback")) {
        // "Not interested", "Hide artist/channel recommendations" and their
        // Undo/Unhide: the feedback endpoint with the item's
        // notInterestedToken / notInterestedUndoToken / hideArtistToken /
        // unhideArtistToken. Home is re-fetched so the item is gone.
        const QString token = args.value(QStringLiteral("feedbackToken")).toString();
        if (!validFeedbackToken(token))
            return invalid(command, QStringLiteral("recommendationFeedback needs one of the item's feedback tokens."));
        p.endpoint = QStringLiteral("feedback");
        p.body = {{QStringLiteral("feedbackTokens"), QJsonArray{token}}};
        p.idempotent = true;
        p.invalidates = {QStringLiteral("home")};
    } else if (command == QLatin1String("suggestionRemove")) {
        // Remove a past search from the suggestions (suggest history
        // entries' feedbackToken; ytmusicapi remove_search_suggestions).
        const QString token = args.value(QStringLiteral("feedbackToken")).toString();
        if (!validFeedbackToken(token))
            return invalid(command, QStringLiteral("suggestionRemove needs the suggestion's feedbackToken."));
        p.endpoint = QStringLiteral("feedback");
        p.body = {{QStringLiteral("feedbackTokens"), QJsonArray{token}}};
        p.idempotent = true;
    } else if (command == QLatin1String("episodeSave")) {
        // "Episodes for later" (playlist SE): the episode header toggle's
        // own playlistEditEndpoint, add by video id / remove by video id
        // (no setVideoId needed). Setting a state is idempotent.
        const QString videoId = args.value(QStringLiteral("videoId")).toString();
        if (!validVideoId(videoId) || !args.value(QStringLiteral("saved")).isBool())
            return invalid(command, QStringLiteral("episodeSave needs videoId and saved (bool)."));
        const bool saved = args.value(QStringLiteral("saved")).toBool();
        const QJsonObject action = saved
            ? QJsonObject{{QStringLiteral("action"), QStringLiteral("ACTION_ADD_VIDEO")},
                          {QStringLiteral("addedVideoId"), videoId},
                          {QStringLiteral("dedupeOption"), QStringLiteral("DEDUPE_OPTION_SKIP")}}
            : QJsonObject{{QStringLiteral("action"), QStringLiteral("ACTION_REMOVE_VIDEO_BY_VIDEO_ID")},
                          {QStringLiteral("removedVideoId"), videoId}};
        p.endpoint = QStringLiteral("browse/edit_playlist");
        p.body = {{QStringLiteral("playlistId"), QLatin1String(kSavedEpisodesPlaylist)},
                  {QStringLiteral("actions"), QJsonArray{action}},
                  {QStringLiteral("params"), QLatin1String(kSavedEpisodesEditParams)}};
        p.idempotent = true;
        p.invalidates = {QStringLiteral("playlist:VLSE"), QStringLiteral("library:episodes")};
    } else if (command == QLatin1String("historyRemove")) {
        const QJsonArray tokens = args.value(QStringLiteral("feedbackTokens")).toArray();
        if (tokens.isEmpty() || tokens.size() > kMaxBatch)
            return invalid(command, QStringLiteral("historyRemove needs 1 to 500 feedbackTokens."));
        QJsonArray clean;
        for (const QJsonValue &v : tokens) {
            if (!validFeedbackToken(v.toString()))
                return invalid(command, QStringLiteral("Invalid feedback token."));
            clean.append(v.toString());
        }
        p.endpoint = QStringLiteral("feedback");
        p.body = {{QStringLiteral("feedbackTokens"), clean}};
        p.idempotent = true;
        p.invalidates = {QStringLiteral("history")};
    } else {
        return invalid(command, QStringLiteral("Unknown account write."));
    }
    p.ok = true;
    return p;
}

MutationResult parseMutationResult(const MutationPlan &plan, const QJsonObject &root)
{
    MutationResult r;
    // A signed-out or expired session answers writes with an error
    // object or a sign-in prompt instead of an HTTP error.
    if (root.contains(QStringLiteral("error"))) {
        r.error = QStringLiteral("rejected");
        return r;
    }
    if (plan.endpoint == QLatin1String("playlist/create")) {
        const QString id = root.value(QStringLiteral("playlistId")).toString();
        if (!validPlaylistId(id)) {
            r.error = QStringLiteral("no playlist id in the reply");
            return r;
        }
        r.result = {{QStringLiteral("playlistId"), id}, {QStringLiteral("browseId"), QStringLiteral("VL") + id}};
    } else if (plan.endpoint == QLatin1String("browse/edit_playlist")) {
        if (root.value(QStringLiteral("status")).toString() != QLatin1String("STATUS_SUCCEEDED")) {
            r.error = QStringLiteral("edit not confirmed");
            return r;
        }
        QJsonArray added;
        for (const QJsonValue &v : root.value(QStringLiteral("playlistEditResults")).toArray()) {
            const QJsonObject data = v.toObject().value(QStringLiteral("playlistEditVideoAddedResultData")).toObject();
            const QString videoId = data.value(QStringLiteral("videoId")).toString();
            const QString setVideoId = data.value(QStringLiteral("setVideoId")).toString();
            if (validVideoId(videoId) && validSetVideoId(setVideoId))
                added.append(QJsonObject{{QStringLiteral("videoId"), videoId},
                                         {QStringLiteral("setVideoId"), setVideoId}});
        }
        r.result = {{QStringLiteral("added"), added}};
    } else if (plan.endpoint == QLatin1String("feedback")) {
        // feedbackResponses[].isProcessed per token.
        int processed = 0;
        const QJsonArray responses = root.value(QStringLiteral("feedbackResponses")).toArray();
        for (const QJsonValue &v : responses)
            processed += v.toObject().value(QStringLiteral("isProcessed")).toBool() ? 1 : 0;
        if (!responses.isEmpty() && processed == 0) {
            r.error = QStringLiteral("feedback not processed");
            return r;
        }
        r.result = {{QStringLiteral("processed"), processed}};
    }
    r.ok = true;
    return r;
}

} // namespace vb::ytmusic::innertube
