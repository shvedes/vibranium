#include "actions.h"

#include "innertube_player.h" // validVideoId
#include "innertube_write.h" // validPlaylistId

#include <QHash>
#include <QRegularExpression>
#include <QUrl>
#include <QUrlQuery>

namespace vb::ytmusic::actions {
namespace {

// Online: needs the network (radio from YouTube, a new download).
enum class Needs { Nothing, Playback, Downloads, Account, Online };

struct Action {
    const char *id;
    Needs needs;
    const char *command; // IPC command that performs it
};

// The catalog. Order is the recommended menu order. Adding an action:
// add it here, emit it from itemActions/pageActions where it applies,
// and document it in ARCHITECTURE.md "Actions".
constexpr Action kActions[] = {
    {"open", Needs::Nothing, "browse"},
    {"play", Needs::Playback, "playTracks | playCollection"},
    {"playNext", Needs::Playback, "queuePlayNext"},
    {"addToQueue", Needs::Playback, "queueAppend"},
    {"startRadio", Needs::Online, "browse{kind:radio, browseId: item.radioId | track id} + playTracks"},
    {"shuffle", Needs::Online, "browse{kind:radio, browseId: shuffleId, params: shuffleParams} + playTracks"},
    {"openArtist", Needs::Nothing, "browse{kind:artist}"},
    {"openAlbum", Needs::Nothing, "browse{kind:album}"},
    {"openPodcast", Needs::Nothing, "browse{kind:podcast, browseId: item.podcastId}"},
    {"openEpisode", Needs::Nothing, "browse{kind:episode, browseId: item.episodeId}"},
    {"viewCredits", Needs::Nothing, "browse{kind:credits, browseId: item.creditsId}"},
    {"like", Needs::Account, "like"},
    {"dislike", Needs::Account, "like"},
    {"songLibrary", Needs::Account, "songLibrarySave"},
    {"saveToLibrary", Needs::Account, "librarySave"},
    {"addToPlaylist", Needs::Account, "playlistEdit{add}"},
    {"removeFromPlaylist", Needs::Account, "playlistEdit{remove}"},
    {"editPlaylist", Needs::Account, "playlistEdit"},
    {"deletePlaylist", Needs::Account, "playlistDelete"},
    {"createPlaylist", Needs::Account, "playlistCreate"},
    {"subscribe", Needs::Account, "subscribe"},
    {"notInterested", Needs::Account, "recommendationFeedback{feedbackToken: item.notInterestedToken}"},
    {"hideArtist", Needs::Account,
     "recommendationFeedback{feedbackToken: artistHidden ? unhideArtistToken : hideArtistToken}"},
    {"saveEpisode", Needs::Account, "episodeSave{videoId, saved}"},
    {"addSuggestion", Needs::Account, "playlistEdit{playlistId: page info.playlistId, add:[id]}"},
    {"removeFromHistory", Needs::Account, "historyRemove"},
    {"download", Needs::Online, "download | downloadCollection"},
    {"removeDownload", Needs::Downloads, "downloadRemove"},
    {"copyLink", Needs::Nothing, "(frontend: clipboard of item.shareUrl)"},
    // Offline library (local_library.h).
    {"openLocalAlbum", Needs::Nothing, "localLibrary{view:album, target:item.localAlbumId}"},
    {"openLocalArtist", Needs::Nothing, "localLibrary{view:artist, target:item.localArtistId}"},
    {"deleteLocal", Needs::Nothing, "localDelete{trackId}"},
};

bool isCollectionId(const QString &kind, const QString &id)
{
    if (kind == QLatin1String("album"))
        return id.startsWith(QLatin1String("MPRE"));
    if (kind == QLatin1String("playlist"))
        return id.startsWith(QLatin1String("VL"));
    if (kind == QLatin1String("podcast"))
        return id.startsWith(QLatin1String("MPSP"));
    return false;
}

} // namespace

QJsonObject availability(const State &state)
{
    QJsonObject out;
    for (const Action &a : kActions) {
        bool available = true;
        QString reason;
        switch (a.needs) {
        case Needs::Nothing:
            break;
        case Needs::Playback:
            available = state.playback;
            reason = QStringLiteral("playback-unavailable");
            break;
        case Needs::Downloads:
            available = state.downloads;
            reason = QStringLiteral("downloads-unavailable");
            break;
        case Needs::Account:
            available = state.accountWrites && state.online;
            reason = state.online ? QStringLiteral("sign-in-required") : QStringLiteral("offline");
            break;
        case Needs::Online:
            available = state.online && state.playback;
            reason = state.online ? QStringLiteral("playback-unavailable") : QStringLiteral("offline");
            break;
        }
        QJsonObject entry{{QStringLiteral("available"), available}};
        if (!available)
            entry.insert(QStringLiteral("reason"), reason);
        // A provider without accounts never offers account entries, even
        // as "sign in to ..." hints.
        if (a.needs == Needs::Account && !state.signInAvailable)
            entry.insert(QStringLiteral("hidden"), true);
        out.insert(QLatin1String(a.id), entry);
    }
    return out;
}

QJsonArray itemActions(const QJsonObject &item, const Context &context, bool downloaded)
{
    const QString kind = item.value(QStringLiteral("kind")).toString();
    const QString id = item.value(QStringLiteral("id")).toString();
    const bool playable = item.value(QStringLiteral("playable")).toBool(true);
    QJsonArray out;
    const auto add = [&out](const char *action) { out.append(QLatin1String(action)); };

    const auto has = [&item](const char *field) { return !item.value(QLatin1String(field)).toString().isEmpty(); };
    const auto addFeedback = [&] {
        // Recommendation feedback: only where YouTube offered it (home,
        // explore, mood shelves); never on the user's own collections.
        if (has("notInterestedToken"))
            add("notInterested");
        if (has("hideArtistToken") || has("unhideArtistToken"))
            add("hideArtist");
    };

    if (kind == QLatin1String("track")) {
        const bool video = innertube::validVideoId(id);
        const bool episode = item.value(QStringLiteral("videoType")).toString() == QLatin1String("episode")
            || item.value(QStringLiteral("itemType")).toString() == QLatin1String("episode");
        if (context.pageKind == QLatin1String("playlistSuggestions") && video)
            add("addSuggestion");
        if (video && playable) {
            add("play");
            add("playNext");
            add("addToQueue");
            if (!episode)
                add("startRadio"); // a mix needs music to seed it
        }
        if (!item.value(QStringLiteral("artistId")).toString().isEmpty())
            add("openArtist");
        if (!item.value(QStringLiteral("albumId")).toString().isEmpty())
            add("openAlbum");
        if (has("podcastId") && context.pageKind != QLatin1String("podcast"))
            add("openPodcast");
        if (has("episodeId") && context.pageKind != QLatin1String("episode"))
            add("openEpisode");
        if (has("creditsId"))
            add("viewCredits");
        if (video) {
            add("like");
            add("dislike");
            if (!item.value(QStringLiteral("libraryAddToken")).toString().isEmpty()
                || !item.value(QStringLiteral("libraryRemoveToken")).toString().isEmpty())
                add("songLibrary");
            add("addToPlaylist");
            if (episode)
                add("saveEpisode");
        }
        addFeedback();
        if (context.pageKind == QLatin1String("playlist") && context.playlistEditable
            && !item.value(QStringLiteral("setVideoId")).toString().isEmpty())
            add("removeFromPlaylist");
        if (context.pageKind == QLatin1String("history")
            && !item.value(QStringLiteral("feedbackToken")).toString().isEmpty())
            add("removeFromHistory");
        if (video && playable)
            add(downloaded ? "removeDownload" : "download");
        if (video)
            add("copyLink");
    } else if (kind == QLatin1String("album") || kind == QLatin1String("playlist")) {
        add("open");
        if (isCollectionId(kind, id)) {
            add("play");
            add("download");
        }
        if (has("radioId"))
            add("startRadio");
        if (has("shuffleId"))
            add("shuffle");
        if (!item.value(QStringLiteral("artistId")).toString().isEmpty())
            add("openArtist");
        // Saving needs the playlist id a like targets: a playlist's own id,
        // or an album's audio playlist when the tile carries it.
        // Not on library pages: everything there is already saved, and
        // ownership of a listed playlist is unknown until it is opened.
        if (context.pageKind != QLatin1String("library")
            && (kind == QLatin1String("playlist")
                    ? (id.startsWith(QLatin1String("VL")) && id != QLatin1String("VLLM"))
                        || id.startsWith(QLatin1String("PL"))
                    : !item.value(QStringLiteral("libraryTarget")).toString().isEmpty()))
            add("saveToLibrary");
        // Library-page playlists are the user's own shelf: owned
        // (deletable), modulo the auto playlists (Liked Music,
        // New Episodes), which have no delete endpoint. Saved
        // catalog playlists carry VLOLAK ids and are NOT owned —
        // they leave the library via saveToLibrary instead. Other
        // surfaces cannot know ownership from the item alone.
        if (context.pageKind == QLatin1String("library")
            && kind == QLatin1String("playlist")
            && (id.startsWith(QLatin1String("VLPL")) || id.startsWith(QLatin1String("PL")))
            && id != QLatin1String("VLLM") && id != QLatin1String("VLRDPN"))
            add("deletePlaylist");
        addFeedback();
        add("copyLink");
    } else if (kind == QLatin1String("artist")) {
        add("open");
        if (has("radioId"))
            add("startRadio");
        if (has("shuffleId"))
            add("shuffle");
        addFeedback();
        add("copyLink");
    } else if (kind == QLatin1String("radio")) {
        // A mix tile (home "Mixed for you"): opening it is starting it.
        add("startRadio");
        addFeedback();
    } else if (kind == QLatin1String("podcast")) {
        add("open");
        add("play");
        add("download");
        if (context.pageKind != QLatin1String("library") && has("libraryTarget"))
            add("saveToLibrary");
        addFeedback();
        add("copyLink");
    } else if (kind == QLatin1String("page")) {
        add("open");
    }
    // Credits follow the item's own menu, whatever its kind: a mix tile
    // ("Song mixes", kind radio) offers "View song credits" for its seed
    // song. Without this the UI showed the entry (it keys on creditsId)
    // but the action gate refused it, so the click did nothing.
    if (has("creditsId") && !out.contains(QJsonValue(QStringLiteral("viewCredits"))))
        add("viewCredits");
    return out;
}

QJsonArray pageActions(const QString &kind, const QString &id, const QJsonObject &info)
{
    QJsonArray out;
    const auto add = [&out](const char *action) { out.append(QLatin1String(action)); };
    if (kind == QLatin1String("album") || kind == QLatin1String("playlist")) {
        add("play");
        if (!info.value(QStringLiteral("shuffleId")).toString().isEmpty())
            add("shuffle");
        if (!info.value(QStringLiteral("radioId")).toString().isEmpty())
            add("startRadio");
        add("download");
        if (!info.value(QStringLiteral("artistId")).toString().isEmpty())
            add("openArtist");
        const bool editable = info.value(QStringLiteral("editable")).toBool();
        if (!editable && !info.value(QStringLiteral("libraryTarget")).toString().isEmpty()
            && id != QLatin1String("VLLM"))
            add("saveToLibrary");
        if (editable) {
            add("editPlaylist");
            add("deletePlaylist");
        }
        add("copyLink");
    } else if (kind == QLatin1String("artist")) {
        if (!info.value(QStringLiteral("shuffleId")).toString().isEmpty())
            add("shuffle");
        if (!info.value(QStringLiteral("radioId")).toString().isEmpty())
            add("startRadio");
        if (!info.value(QStringLiteral("channelId")).toString().isEmpty())
            add("subscribe");
        add("copyLink");
    } else if (kind == QLatin1String("podcast")) {
        // Show header: play/download every episode, subscribe (= save the
        // show's playlist to the library), open the author's channel.
        add("play");
        add("download");
        if (!info.value(QStringLiteral("libraryTarget")).toString().isEmpty())
            add("saveToLibrary");
        if (!info.value(QStringLiteral("authorId")).toString().isEmpty())
            add("openArtist");
        add("copyLink");
    } else if (kind == QLatin1String("episode")) {
        // Episode header: the episode's own row actions.
        Context context;
        context.pageKind = kind;
        return itemActions(info.value(QStringLiteral("track")).toObject(), context, false);
    } else if (kind == QLatin1String("library")) {
        add("createPlaylist");
    } else if (kind == QLatin1String("track")) {
        // The song's own header: the same entries as its row.
        Context context;
        context.pageKind = kind;
        return itemActions(info.value(QStringLiteral("track")).toObject(), context, false);
    }
    return out;
}

bool hiddenBySongsOnly(const QJsonObject &item, const QString &pageKind)
{
    // Collections keep their real contents, and curated page
    // landings (Explore, Charts, Moods, New releases) render in
    // full: they are destinations the user opened deliberately,
    // and filtering there guts whole shelves (Explore's Trending
    // and New music videos are entirely video items). Home,
    // search and artist shelves stay filtered.
    if (pageKind == QLatin1String("album") || pageKind == QLatin1String("playlist")
        || pageKind == QLatin1String("library") || pageKind == QLatin1String("history")
        || pageKind == QLatin1String("page"))
        return false;
    if (item.value(QStringLiteral("kind")).toString() != QLatin1String("track"))
        return false;
    const QString type = item.value(QStringLiteral("videoType")).toString();
    return type == QLatin1String("officialVideo") || type == QLatin1String("userVideo")
        || item.value(QStringLiteral("itemType")).toString() == QLatin1String("video");
}

QString shareUrl(const QString &kind, const QString &id)
{
    if (id.isEmpty() || id.size() > 256)
        return {};
    const QString base = QStringLiteral("https://music.youtube.com/");
    if (kind == QLatin1String("track") && innertube::validVideoId(id))
        return base + QStringLiteral("watch?v=") + id;
    if (kind == QLatin1String("playlist") && id.startsWith(QLatin1String("VL")))
        return base + QStringLiteral("playlist?list=") + id.mid(2);
    if (kind == QLatin1String("album") && id.startsWith(QLatin1String("MPRE")))
        return base + QStringLiteral("browse/") + id;
    if (kind == QLatin1String("artist") && id.startsWith(QLatin1String("UC")))
        return base + QStringLiteral("channel/") + id;
    if (kind == QLatin1String("podcast") && id.startsWith(QLatin1String("MPSP")))
        return base + QStringLiteral("playlist?list=") + id.mid(4);
    if (kind == QLatin1String("episode") && id.startsWith(QLatin1String("MPED")) && innertube::validVideoId(id.mid(4)))
        return base + QStringLiteral("watch?v=") + id.mid(4);
    return {};
}

QJsonObject resolveUri(const QString &uri)
{
    if (uri.size() > 8192)
        return {};
    const QUrl url(uri.trimmed(), QUrl::StrictMode);
    if (!url.isValid() || url.authority().contains(QLatin1Char('@')))
        return {};

    QString path = url.path(QUrl::FullyEncoded);
    if (url.scheme() == QLatin1String("ytmusic")) {
        if (url.port() != -1)
            return {};
        if (!url.host().isEmpty())
            path.prepend(QLatin1Char('/') + url.host());
        else if (!path.isEmpty() && !path.startsWith(QLatin1Char('/')))
            path.prepend(QLatin1Char('/'));
    } else {
        const bool https = url.scheme() == QLatin1String("https");
        if ((!https && url.scheme() != QLatin1String("http"))
            || url.host() != QLatin1String("music.youtube.com")
            || url.port(https ? 443 : 80) != (https ? 443 : 80))
            return {};
    }

    const auto target = [](const QString &kind, const QString &id = QString{}) {
        return QJsonObject{{QStringLiteral("kind"), kind}, {QStringLiteral("id"), id}};
    };
    if (path.endsWith(QLatin1Char('/')))
        path.chop(1);
    if (path.isEmpty())
        return target(QStringLiteral("home"));
    if (path.startsWith(QLatin1String("/@")) || path.startsWith(QLatin1String("/%40"))) {
        const QString handle = QUrl::fromPercentEncoding(path.mid(1).toLatin1());
        static const QRegularExpression pattern(
            QStringLiteral("\\A@[\\p{L}\\p{M}\\p{N}_.\\-·]{1,30}\\z"));
        return pattern.match(handle).hasMatch()
            ? target(QStringLiteral("artistHandle"), handle) : QJsonObject{};
    }
    if (path == QLatin1String("/watch") || path == QLatin1String("/playlist")) {
        const bool watch = path == QLatin1String("/watch");
        const auto values = QUrlQuery(url).allQueryItemValues(
            watch ? QStringLiteral("v") : QStringLiteral("list"), QUrl::FullyDecoded);
        if (values.size() != 1)
            return {};
        const QString &id = values.first();
        if (watch && innertube::validVideoId(id))
            return target(QStringLiteral("track"), id);
        if (!watch && innertube::validPlaylistId(id))
            return target(QStringLiteral("playlist"), QStringLiteral("VL") + id);
        return {};
    }

    const QStringList segments = path.split(QLatin1Char('/'));
    if (segments.size() != 3 || !segments.first().isEmpty())
        return {};
    const QString &id = segments.at(2);
    const bool browse = segments.at(1) == QLatin1String("browse");
    if ((browse || segments.at(1) == QLatin1String("channel"))
        && innertube::validChannelId(id))
        return target(QStringLiteral("artist"), id);
    if (!browse)
        return {};
    if (id.startsWith(QLatin1String("MPED")) && innertube::validVideoId(id.mid(4)))
        return target(QStringLiteral("episode"), id);
    if (id.startsWith(QLatin1String("VL")) && innertube::validPlaylistId(id.mid(2)))
        return target(QStringLiteral("playlist"), id);
    if (!innertube::validPlaylistId(id))
        return {};
    if (id.startsWith(QLatin1String("MPRE")) && id.size() > 4)
        return target(QStringLiteral("album"), id);
    if (id.startsWith(QLatin1String("MPSP")) && id.size() > 4)
        return target(QStringLiteral("podcast"), id);
    return {};
}

QString commandFor(const QString &actionId)
{
    for (const Action &a : kActions) {
        if (actionId == QLatin1String(a.id))
            return QString::fromLatin1(a.command);
    }
    return {};
}

} // namespace vb::ytmusic::actions
