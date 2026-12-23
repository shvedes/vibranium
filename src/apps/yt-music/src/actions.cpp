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
        // as "sign in to..." hints.
        if (a.needs == Needs::Account && !state.signInAvailable)
            entry.insert(QStringLiteral("hidden"), true);
        out.insert(QLatin1String(a.id), entry);
    }
    return out;
}

QStringList itemActions(const BrowseItem &item, const Context &context, bool downloaded)
{
    const QString kind = item.track.kind;
    const QString id = item.track.id;
    const bool playable = item.playable.value_or(true);
    QStringList out;
    const auto add = [&out](const char *action) { out.append(QString::fromLatin1(action)); };
    const auto nonEmpty = [](const std::optional<QString> &value) {
        return value.has_value() && !value->isEmpty();
    };
    const auto addFeedback = [&] {
        if (nonEmpty(item.notInterestedToken))
            add("notInterested");
        if (nonEmpty(item.hideArtistToken) || nonEmpty(item.unhideArtistToken))
            add("hideArtist");
    };

    // The order here is the order in the menu. An action is offered only when
    // the item has the id or token that it needs.
    if (kind == QLatin1String("track")) {
        const bool video = innertube::validVideoId(id);
        const bool episode = item.videoType.value_or(QString()) == QLatin1String("episode")
            || item.track.itemType == QLatin1String("episode");
        if (context.pageKind == QLatin1String("playlistSuggestions") && video)
            add("addSuggestion");
        if (video && playable) {
            add("play");
            add("playNext");
            add("addToQueue");
            if (!episode)
                add("startRadio");
        }
        if (!item.track.artistId.isEmpty())
            add("openArtist");
        if (!item.track.albumId.isEmpty())
            add("openAlbum");
        if (!item.track.podcastId.isEmpty() && context.pageKind != QLatin1String("podcast"))
            add("openPodcast");
        if (!item.track.episodeId.isEmpty() && context.pageKind != QLatin1String("episode"))
            add("openEpisode");
        if (nonEmpty(item.creditsId))
            add("viewCredits");
        if (video) {
            add("like");
            add("dislike");
            if (nonEmpty(item.libraryAddToken) || nonEmpty(item.libraryRemoveToken))
                add("songLibrary");
            add("addToPlaylist");
            if (episode)
                add("saveEpisode");
        }
        addFeedback();
        if (context.pageKind == QLatin1String("playlist") && context.playlistEditable
            && nonEmpty(item.setVideoId))
            add("removeFromPlaylist");
        if (context.pageKind == QLatin1String("history") && nonEmpty(item.feedbackToken))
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
        if (nonEmpty(item.radioId))
            add("startRadio");
        if (nonEmpty(item.shuffleId))
            add("shuffle");
        if (!item.track.artistId.isEmpty())
            add("openArtist");
        if (context.pageKind != QLatin1String("library")
            && (kind == QLatin1String("playlist")
                    // VLLM is the built-in list of liked songs, which cannot be saved.
                    ? (id.startsWith(QLatin1String("VL")) && id != QLatin1String("VLLM"))
                        || id.startsWith(QLatin1String("PL"))
                    : nonEmpty(item.libraryTarget)))
            add("saveToLibrary");
        if (context.pageKind == QLatin1String("library")
            && kind == QLatin1String("playlist")
            && (id.startsWith(QLatin1String("VLPL")) || id.startsWith(QLatin1String("PL")))
            && id != QLatin1String("VLLM") && id != QLatin1String("VLRDPN"))
            add("deletePlaylist");
        addFeedback();
        add("copyLink");
    } else if (kind == QLatin1String("artist")) {
        add("open");
        add("play");
        if (nonEmpty(item.radioId))
            add("startRadio");
        if (nonEmpty(item.shuffleId))
            add("shuffle");
        addFeedback();
        add("copyLink");
    } else if (kind == QLatin1String("radio")) {
        add("startRadio");
        addFeedback();
    } else if (kind == QLatin1String("podcast")) {
        add("open");
        add("play");
        add("download");
        if (context.pageKind != QLatin1String("library") && nonEmpty(item.libraryTarget))
            add("saveToLibrary");
        addFeedback();
        add("copyLink");
    } else if (kind == QLatin1String("page")) {
        add("open");
    }
    if (nonEmpty(item.creditsId) && !out.contains(QStringLiteral("viewCredits")))
        add("viewCredits");
    return out;
}

QJsonArray itemActions(const QJsonObject &item, const Context &context, bool downloaded)
{
    return QJsonArray::fromStringList(itemActions(browseItemFromJsonObject(item), context, downloaded));
}

QStringList pageActions(const QString &kind, const QString &id, const BrowseInfo &info)
{
    QStringList out;
    const auto add = [&out](const char *action) { out.append(QString::fromLatin1(action)); };
    const auto nonEmpty = [](const std::optional<QString> &value) {
        return value.has_value() && !value->isEmpty();
    };
    if (kind == QLatin1String("album") || kind == QLatin1String("playlist")) {
        add("play");
        if (nonEmpty(info.shuffleId))
            add("shuffle");
        if (nonEmpty(info.radioId))
            add("startRadio");
        add("download");
        if (nonEmpty(info.artistId))
            add("openArtist");
        const bool editable = info.editable.value_or(false);
        if (!editable && nonEmpty(info.libraryTarget) && id != QLatin1String("VLLM"))
            add("saveToLibrary");
        if (editable) {
            add("editPlaylist");
            add("deletePlaylist");
        }
        add("copyLink");
    } else if (kind == QLatin1String("artist")) {
        if (nonEmpty(info.shuffleId))
            add("shuffle");
        if (nonEmpty(info.radioId))
            add("startRadio");
        if (nonEmpty(info.channelId))
            add("subscribe");
        add("copyLink");
    } else if (kind == QLatin1String("podcast")) {
        add("play");
        add("download");
        if (nonEmpty(info.libraryTarget))
            add("saveToLibrary");
        if (nonEmpty(info.authorId))
            add("openArtist");
        add("copyLink");
    } else if (kind == QLatin1String("episode")) {
        Context context;
        context.pageKind = kind;
        if (info.track)
            return itemActions(*info.track, context, false);
    } else if (kind == QLatin1String("library")) {
        add("createPlaylist");
    } else if (kind == QLatin1String("track")) {
        Context context;
        context.pageKind = kind;
        if (info.track)
            return itemActions(*info.track, context, false);
    }
    return out;
}

QJsonArray pageActions(const QString &kind, const QString &id, const QJsonObject &info)
{
    return QJsonArray::fromStringList(pageActions(kind, id, browseInfoFromJsonObject(info)));
}

bool hiddenBySongsOnly(const BrowseItem &item, const QString &pageKind)
{
    if (pageKind == QLatin1String("album") || pageKind == QLatin1String("playlist")
        || pageKind == QLatin1String("library") || pageKind == QLatin1String("history")
        || pageKind == QLatin1String("page"))
        return false;
    if (item.track.kind != QLatin1String("track"))
        return false;
    const QString type = item.videoType.value_or(QString());
    return type == QLatin1String("officialVideo") || type == QLatin1String("userVideo")
        || item.track.itemType == QLatin1String("video");
}

bool hiddenBySongsOnly(const QJsonObject &item, const QString &pageKind)
{
    return hiddenBySongsOnly(browseItemFromJsonObject(item), pageKind);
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
