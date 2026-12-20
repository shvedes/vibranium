#include "backendtypes.h"

#include <QJSEngine>

#include <functional>

#include <functional>

namespace vb::ytmusic {
namespace {

template <typename T>
void putOptional(QJsonObject &object, const char *key, const std::optional<T> &value)
{
    if (value)
        object.insert(QLatin1String(key), QJsonValue::fromVariant(QVariant::fromValue(*value)));
}

void putOptionalString(QJsonObject &object, const char *key, const std::optional<QString> &value)
{
    if (value)
        object.insert(QLatin1String(key), *value);
}

void putOptionalDouble(QJsonObject &object, const char *key, const std::optional<double> &value)
{
    if (value)
        object.insert(QLatin1String(key), *value);
}

void putOptionalInt(QJsonObject &object, const char *key, const std::optional<int> &value)
{
    if (value)
        object.insert(QLatin1String(key), *value);
}

void putOptionalBool(QJsonObject &object, const char *key, const std::optional<bool> &value)
{
    if (value)
        object.insert(QLatin1String(key), *value);
}

void putOptionalActions(QJsonObject &object, const std::optional<QStringList> &actions)
{
    if (actions)
        object.insert(QStringLiteral("actions"), QJsonArray::fromStringList(*actions));
}

void readOptionalString(const QJsonObject &object, const char *key, std::optional<QString> &dst)
{
    if (object.contains(QLatin1String(key)))
        dst = object.value(QLatin1String(key)).toString();
}

void readOptionalInt(const QJsonObject &object, const char *key, std::optional<int> &dst)
{
    if (object.contains(QLatin1String(key)))
        dst = object.value(QLatin1String(key)).toInt();
}

void readOptionalDouble(const QJsonObject &object, const char *key, std::optional<double> &dst)
{
    if (object.contains(QLatin1String(key)))
        dst = object.value(QLatin1String(key)).toDouble();
}

void readOptionalBool(const QJsonObject &object, const char *key, std::optional<bool> &dst)
{
    if (object.contains(QLatin1String(key)))
        dst = object.value(QLatin1String(key)).toBool();
}

QStringList stringListFromJson(const QJsonValue &value)
{
    QStringList list;
    for (const QJsonValue &entry : value.toArray())
        list.append(entry.toString());
    return list;
}

QJsonArray jsonFromStringList(const QStringList &list)
{
    return QJsonArray::fromStringList(list);
}

template <typename T, typename F>
void setJsOptional(QJSValue &object, const char *key, const std::optional<T> &value, F make)
{
    if (value)
        object.setProperty(QLatin1String(key), make(*value));
}

void setJsString(QJSValue &object, const char *key, const std::optional<QString> &value)
{
    if (value)
        object.setProperty(QLatin1String(key), *value);
}

void setJsDouble(QJSValue &object, const char *key, const std::optional<double> &value)
{
    if (value)
        object.setProperty(QLatin1String(key), *value);
}

void setJsInt(QJSValue &object, const char *key, const std::optional<int> &value)
{
    if (value)
        object.setProperty(QLatin1String(key), *value);
}

void setJsBool(QJSValue &object, const char *key, const std::optional<bool> &value)
{
    if (value)
        object.setProperty(QLatin1String(key), *value);
}

void setJsActions(QJSEngine *engine, QJSValue &object, const std::optional<QStringList> &actions)
{
    if (!actions)
        return;
    QJSValue array = engine->newArray(static_cast<uint>(actions->size()));
    for (qsizetype i = 0; i < actions->size(); ++i)
        array.setProperty(static_cast<quint32>(i), actions->at(i));
    object.setProperty(QStringLiteral("actions"), array);
}

QJSValue creditVectorToJs(QJSEngine *engine, const QVector<BrowseCredit> &credits)
{
    QJSValue array = engine->newArray(static_cast<uint>(credits.size()));
    for (qsizetype i = 0; i < credits.size(); ++i) {
        QJSValue credit = engine->newObject();
        credit.setProperty(QStringLiteral("name"), credits.at(i).name);
        if (credits.at(i).id)
            credit.setProperty(QStringLiteral("id"), *credits.at(i).id);
        array.setProperty(static_cast<quint32>(i), credit);
    }
    return array;
}

QJSValue stringListToJs(QJSEngine *engine, const QStringList &list)
{
    QJSValue array = engine->newArray(static_cast<uint>(list.size()));
    for (qsizetype i = 0; i < list.size(); ++i)
        array.setProperty(static_cast<quint32>(i), list.at(i));
    return array;
}

QJSValue infoToJs(QJSEngine *engine, const BrowseInfo &info);

QJSValue itemToJs(QJSEngine *engine, const BrowseItem &item)
{
    QJSValue object = engine->newObject();
    const Track &track = item.track;
    object.setProperty(QStringLiteral("id"), track.id);
    object.setProperty(QStringLiteral("title"), track.title);
    object.setProperty(QStringLiteral("artist"), track.artist);
    object.setProperty(QStringLiteral("album"), track.album);
    object.setProperty(QStringLiteral("artistId"), track.artistId);
    object.setProperty(QStringLiteral("albumId"), track.albumId);
    object.setProperty(QStringLiteral("durationSec"), track.durationSec);
    object.setProperty(QStringLiteral("artworkUrl"), track.artworkUrl);
    object.setProperty(QStringLiteral("kind"), track.kind);
    if (track.explicitContent)
        object.setProperty(QStringLiteral("explicit"), true);
    if (!track.itemType.isEmpty())
        object.setProperty(QStringLiteral("itemType"), track.itemType);
    if (!track.podcastId.isEmpty())
        object.setProperty(QStringLiteral("podcastId"), track.podcastId);
    if (!track.podcast.isEmpty())
        object.setProperty(QStringLiteral("podcast"), track.podcast);
    if (!track.episodeId.isEmpty())
        object.setProperty(QStringLiteral("episodeId"), track.episodeId);
    if (!track.params.isEmpty())
        object.setProperty(QStringLiteral("params"), track.params);
    if (!track.artists.isEmpty()) {
        QJSValue array = engine->newArray(static_cast<uint>(track.artists.size()));
        for (qsizetype i = 0; i < track.artists.size(); ++i) {
            const QJsonObject credit = track.artists.at(i).toObject();
            QJSValue entry = engine->newObject();
            entry.setProperty(QStringLiteral("name"), credit.value(QStringLiteral("name")).toString());
            if (credit.contains(QStringLiteral("id")))
                entry.setProperty(QStringLiteral("id"), credit.value(QStringLiteral("id")).toString());
            array.setProperty(static_cast<quint32>(i), entry);
        }
        object.setProperty(QStringLiteral("artists"), array);
    }
    if (track.year > 0)
        object.setProperty(QStringLiteral("year"), track.year);
    if (track.trackNumber > 0)
        object.setProperty(QStringLiteral("trackNumber"), track.trackNumber);
    if (track.discNumber > 0)
        object.setProperty(QStringLiteral("discNumber"), track.discNumber);

    setJsString(object, "likeStatus", item.likeStatus);
    setJsString(object, "notInterestedToken", item.notInterestedToken);
    setJsString(object, "notInterestedUndoToken", item.notInterestedUndoToken);
    setJsBool(object, "inLibrary", item.inLibrary);
    setJsString(object, "libraryAddToken", item.libraryAddToken);
    setJsString(object, "libraryRemoveToken", item.libraryRemoveToken);
    setJsString(object, "hideArtistToken", item.hideArtistToken);
    setJsString(object, "unhideArtistToken", item.unhideArtistToken);
    setJsBool(object, "artistHidden", item.artistHidden);
    setJsString(object, "hideArtistLabel", item.hideArtistLabel);
    setJsString(object, "creditsId", item.creditsId);
    setJsString(object, "radioId", item.radioId);
    setJsString(object, "shuffleId", item.shuffleId);
    setJsString(object, "shuffleParams", item.shuffleParams);
    setJsString(object, "feedbackToken", item.feedbackToken);
    setJsString(object, "seedVideoId", item.seedVideoId);
    setJsString(object, "libraryTarget", item.libraryTarget);
    setJsString(object, "tileColor", item.tileColor);
    setJsDouble(object, "plays", item.plays);
    setJsString(object, "playsText", item.playsText);
    setJsString(object, "videoType", item.videoType);
    setJsString(object, "date", item.date);
    setJsInt(object, "rank", item.rank);
    setJsString(object, "trend", item.trend);
    setJsString(object, "setVideoId", item.setVideoId);
    setJsString(object, "description", item.description);
    setJsInt(object, "progress", item.progress);
    setJsBool(object, "topResult", item.topResult);
    setJsBool(object, "playable", item.playable);
    setJsString(object, "unavailableReason", item.unavailableReason);
    setJsBool(object, "downloaded", item.downloaded);
    setJsBool(object, "offline", item.offline);
    setJsBool(object, "liked", item.liked);
    setJsBool(object, "disliked", item.disliked);
    setJsActions(engine, object, item.actions);
    setJsString(object, "shareUrl", item.shareUrl);
    return object;
}

QJSValue infoToJs(QJSEngine *engine, const BrowseInfo &info)
{
    QJSValue object = engine->newObject();
    setJsString(object, "type", info.type);
    setJsInt(object, "year", info.year);
    setJsInt(object, "trackCount", info.trackCount);
    setJsDouble(object, "views", info.views);
    setJsDouble(object, "likes", info.likes);
    setJsString(object, "likesText", info.likesText);
    setJsString(object, "durationText", info.durationText);
    setJsString(object, "owner", info.owner);
    setJsString(object, "ownerId", info.ownerId);
    setJsString(object, "artist", info.artist);
    setJsString(object, "artistId", info.artistId);
    setJsOptional(object, "artists", info.artists,
                  [engine](const QVector<BrowseCredit> &credits) {
                      return creditVectorToJs(engine, credits);
                  });
    setJsString(object, "artworkUrl", info.artworkUrl);
    setJsString(object, "libraryTarget", info.libraryTarget);
    setJsBool(object, "inLibrary", info.inLibrary);
    setJsBool(object, "editable", info.editable);
    setJsString(object, "privacy", info.privacy);
    setJsString(object, "description", info.description);
    setJsString(object, "radioId", info.radioId);
    setJsString(object, "shuffleId", info.shuffleId);
    setJsString(object, "shuffleParams", info.shuffleParams);
    setJsString(object, "author", info.author);
    setJsString(object, "authorId", info.authorId);
    setJsString(object, "channelId", info.channelId);
    setJsBool(object, "subscribed", info.subscribed);
    setJsDouble(object, "monthlyListeners", info.monthlyListeners);
    setJsString(object, "monthlyListenersText", info.monthlyListenersText);
    setJsString(object, "subscribersText", info.subscribersText);
    if (info.chips) {
        QJSValue array = engine->newArray(static_cast<uint>(info.chips->size()));
        for (qsizetype i = 0; i < info.chips->size(); ++i) {
            const BrowseChip &chip = info.chips->at(i);
            QJSValue entry = engine->newObject();
            entry.setProperty(QStringLiteral("title"), chip.title);
            entry.setProperty(QStringLiteral("params"), chip.params);
            entry.setProperty(QStringLiteral("selected"), chip.selected);
            setJsString(entry, "deselectParams", chip.deselectParams);
            array.setProperty(static_cast<quint32>(i), entry);
        }
        object.setProperty(QStringLiteral("chips"), array);
    }
    setJsString(object, "playlistId", info.playlistId);
    if (info.track)
        object.setProperty(QStringLiteral("track"), itemToJs(engine, *info.track));
    if (info.credits) {
        QJSValue array = engine->newArray(static_cast<uint>(info.credits->size()));
        for (qsizetype i = 0; i < info.credits->size(); ++i) {
            QJSValue entry = engine->newObject();
            entry.setProperty(QStringLiteral("title"), info.credits->at(i).title);
            entry.setProperty(QStringLiteral("names"), stringListToJs(engine, info.credits->at(i).names));
            array.setProperty(static_cast<quint32>(i), entry);
        }
        object.setProperty(QStringLiteral("credits"), array);
    }
    setJsString(object, "podcastId", info.podcastId);
    setJsString(object, "podcast", info.podcast);
    setJsString(object, "date", info.date);
    setJsInt(object, "progress", info.progress);
    setJsBool(object, "savedForLater", info.savedForLater);
    setJsString(object, "relatedBrowseId", info.relatedBrowseId);
    setJsString(object, "lyricsBrowseId", info.lyricsBrowseId);
    if (info.related)
        object.setProperty(QStringLiteral("related"), infoToJs(engine, *info.related));
    setJsActions(engine, object, info.actions);
    setJsString(object, "shareUrl", info.shareUrl);
    return object;
}

} // namespace

BrowseCommandRequest browseCommandRequestFromJson(const QJsonObject &request)
{
    BrowseCommandRequest out;
    out.kind = request.value(QStringLiteral("kind")).toString(QStringLiteral("home"));
    out.browseId = request.value(QStringLiteral("browseId")).toString();
    out.query = request.value(QStringLiteral("query")).toString();
    out.continuation = request.value(QStringLiteral("continuation")).toString();
    out.params = request.value(QStringLiteral("params")).toString();
    out.sub = request.value(QStringLiteral("sub")).toString();
    out.url = request.value(QStringLiteral("url")).toString();
    const QJsonValue replace = request.value(QStringLiteral("replaceKey"));
    out.replaceKey = replace.toString();
    out.replaceKeyProvided = replace.isString();
    out.searchType = request.value(QStringLiteral("searchType")).toString();
    return out;
}

BrowseCommandRequest browseCommandRequestFromVariant(const QVariantMap &request)
{
    BrowseCommandRequest out;
    auto text = [&request](const char *key) {
        return request.value(QLatin1String(key)).toString();
    };
    out.kind = request.contains(QStringLiteral("kind"))
        ? text("kind") : QStringLiteral("home");
    out.browseId = text("browseId");
    out.query = text("query");
    out.continuation = text("continuation");
    out.params = text("params");
    out.sub = text("sub");
    out.url = text("url");
    const QVariant replace = request.value(QStringLiteral("replaceKey"));
    out.replaceKey = replace.toString();
    out.replaceKeyProvided = replace.isValid() && replace.typeId() == QMetaType::QString;
    out.searchType = text("searchType");
    return out;
}

BrowseItem browseItemFromTrack(const Track &track)
{
    BrowseItem item;
    item.track = track;
    return item;
}

BrowseItem browseItemFromJsonObject(const QJsonObject &object)
{
    BrowseItem item;
    item.track = Track::fromJson(object);
    readOptionalString(object, "likeStatus", item.likeStatus);
    readOptionalString(object, "notInterestedToken", item.notInterestedToken);
    readOptionalString(object, "notInterestedUndoToken", item.notInterestedUndoToken);
    readOptionalBool(object, "inLibrary", item.inLibrary);
    readOptionalString(object, "libraryAddToken", item.libraryAddToken);
    readOptionalString(object, "libraryRemoveToken", item.libraryRemoveToken);
    readOptionalString(object, "hideArtistToken", item.hideArtistToken);
    readOptionalString(object, "unhideArtistToken", item.unhideArtistToken);
    readOptionalBool(object, "artistHidden", item.artistHidden);
    readOptionalString(object, "hideArtistLabel", item.hideArtistLabel);
    readOptionalString(object, "creditsId", item.creditsId);
    readOptionalString(object, "radioId", item.radioId);
    readOptionalString(object, "shuffleId", item.shuffleId);
    readOptionalString(object, "shuffleParams", item.shuffleParams);
    readOptionalString(object, "feedbackToken", item.feedbackToken);
    readOptionalString(object, "seedVideoId", item.seedVideoId);
    readOptionalString(object, "libraryTarget", item.libraryTarget);
    readOptionalString(object, "tileColor", item.tileColor);
    readOptionalDouble(object, "plays", item.plays);
    readOptionalString(object, "playsText", item.playsText);
    readOptionalString(object, "videoType", item.videoType);
    readOptionalString(object, "date", item.date);
    readOptionalInt(object, "rank", item.rank);
    readOptionalString(object, "trend", item.trend);
    readOptionalString(object, "setVideoId", item.setVideoId);
    readOptionalString(object, "description", item.description);
    readOptionalInt(object, "progress", item.progress);
    readOptionalBool(object, "topResult", item.topResult);
    readOptionalBool(object, "playable", item.playable);
    readOptionalString(object, "unavailableReason", item.unavailableReason);
    readOptionalBool(object, "downloaded", item.downloaded);
    readOptionalBool(object, "offline", item.offline);
    readOptionalBool(object, "liked", item.liked);
    readOptionalBool(object, "disliked", item.disliked);
    if (object.contains(QStringLiteral("actions")))
        item.actions = stringListFromJson(object.value(QStringLiteral("actions")));
    readOptionalString(object, "shareUrl", item.shareUrl);
    return item;
}

QJsonObject browseItemToJsonObject(const BrowseItem &item)
{
    QJsonObject object = item.track.toJson();
    putOptionalString(object, "likeStatus", item.likeStatus);
    putOptionalString(object, "notInterestedToken", item.notInterestedToken);
    putOptionalString(object, "notInterestedUndoToken", item.notInterestedUndoToken);
    putOptionalBool(object, "inLibrary", item.inLibrary);
    putOptionalString(object, "libraryAddToken", item.libraryAddToken);
    putOptionalString(object, "libraryRemoveToken", item.libraryRemoveToken);
    putOptionalString(object, "hideArtistToken", item.hideArtistToken);
    putOptionalString(object, "unhideArtistToken", item.unhideArtistToken);
    putOptionalBool(object, "artistHidden", item.artistHidden);
    putOptionalString(object, "hideArtistLabel", item.hideArtistLabel);
    putOptionalString(object, "creditsId", item.creditsId);
    putOptionalString(object, "radioId", item.radioId);
    putOptionalString(object, "shuffleId", item.shuffleId);
    putOptionalString(object, "shuffleParams", item.shuffleParams);
    putOptionalString(object, "feedbackToken", item.feedbackToken);
    putOptionalString(object, "seedVideoId", item.seedVideoId);
    putOptionalString(object, "libraryTarget", item.libraryTarget);
    putOptionalString(object, "tileColor", item.tileColor);
    putOptionalDouble(object, "plays", item.plays);
    putOptionalString(object, "playsText", item.playsText);
    putOptionalString(object, "videoType", item.videoType);
    putOptionalString(object, "date", item.date);
    putOptionalInt(object, "rank", item.rank);
    putOptionalString(object, "trend", item.trend);
    putOptionalString(object, "setVideoId", item.setVideoId);
    putOptionalString(object, "description", item.description);
    putOptionalInt(object, "progress", item.progress);
    putOptionalBool(object, "topResult", item.topResult);
    putOptionalBool(object, "playable", item.playable);
    putOptionalString(object, "unavailableReason", item.unavailableReason);
    putOptionalBool(object, "downloaded", item.downloaded);
    putOptionalBool(object, "offline", item.offline);
    putOptionalBool(object, "liked", item.liked);
    putOptionalBool(object, "disliked", item.disliked);
    putOptionalActions(object, item.actions);
    putOptionalString(object, "shareUrl", item.shareUrl);
    return object;
}

QJSValue browseItemToJsValue(QJSEngine *engine, const BrowseItem &item)
{
    if (engine == nullptr)
        return QJSValue();
    return itemToJs(engine, item);
}

BrowseInfo browseInfoFromJsonObject(const QJsonObject &object)
{
    BrowseInfo info;
    readOptionalString(object, "type", info.type);
    readOptionalInt(object, "year", info.year);
    readOptionalInt(object, "trackCount", info.trackCount);
    readOptionalDouble(object, "views", info.views);
    readOptionalDouble(object, "likes", info.likes);
    readOptionalString(object, "likesText", info.likesText);
    readOptionalString(object, "durationText", info.durationText);
    readOptionalString(object, "owner", info.owner);
    readOptionalString(object, "ownerId", info.ownerId);
    readOptionalString(object, "artist", info.artist);
    readOptionalString(object, "artistId", info.artistId);
    if (object.contains(QStringLiteral("artists"))) {
        QVector<BrowseCredit> credits;
        for (const QJsonValue &value : object.value(QStringLiteral("artists")).toArray()) {
            const QJsonObject creditObject = value.toObject();
            BrowseCredit credit;
            credit.name = creditObject.value(QStringLiteral("name")).toString();
            if (creditObject.contains(QStringLiteral("id")))
                credit.id = creditObject.value(QStringLiteral("id")).toString();
            credits.append(credit);
        }
        info.artists = credits;
    }
    readOptionalString(object, "artworkUrl", info.artworkUrl);
    readOptionalString(object, "libraryTarget", info.libraryTarget);
    readOptionalBool(object, "inLibrary", info.inLibrary);
    readOptionalBool(object, "editable", info.editable);
    readOptionalString(object, "privacy", info.privacy);
    readOptionalString(object, "description", info.description);
    readOptionalString(object, "radioId", info.radioId);
    readOptionalString(object, "shuffleId", info.shuffleId);
    readOptionalString(object, "shuffleParams", info.shuffleParams);
    readOptionalString(object, "author", info.author);
    readOptionalString(object, "authorId", info.authorId);
    readOptionalString(object, "channelId", info.channelId);
    readOptionalBool(object, "subscribed", info.subscribed);
    readOptionalDouble(object, "monthlyListeners", info.monthlyListeners);
    readOptionalString(object, "monthlyListenersText", info.monthlyListenersText);
    readOptionalString(object, "subscribersText", info.subscribersText);
    if (object.contains(QStringLiteral("chips"))) {
        QVector<BrowseChip> chips;
        for (const QJsonValue &value : object.value(QStringLiteral("chips")).toArray()) {
            const QJsonObject chipObject = value.toObject();
            BrowseChip chip;
            chip.title = chipObject.value(QStringLiteral("title")).toString();
            chip.params = chipObject.value(QStringLiteral("params")).toString();
            chip.selected = chipObject.value(QStringLiteral("selected")).toBool();
            if (chipObject.contains(QStringLiteral("deselectParams")))
                chip.deselectParams = chipObject.value(QStringLiteral("deselectParams")).toString();
            chips.append(chip);
        }
        info.chips = chips;
    }
    readOptionalString(object, "playlistId", info.playlistId);
    if (object.contains(QStringLiteral("track")) && object.value(QStringLiteral("track")).isObject())
        info.track = browseItemFromJsonObject(object.value(QStringLiteral("track")).toObject());
    if (object.contains(QStringLiteral("credits"))) {
        QVector<BrowseCreditGroup> groups;
        for (const QJsonValue &value : object.value(QStringLiteral("credits")).toArray()) {
            const QJsonObject groupObject = value.toObject();
            BrowseCreditGroup group;
            group.title = groupObject.value(QStringLiteral("title")).toString();
            group.names = stringListFromJson(groupObject.value(QStringLiteral("names")));
            groups.append(group);
        }
        info.credits = groups;
    }
    readOptionalString(object, "podcastId", info.podcastId);
    readOptionalString(object, "podcast", info.podcast);
    readOptionalString(object, "date", info.date);
    readOptionalInt(object, "progress", info.progress);
    readOptionalBool(object, "savedForLater", info.savedForLater);
    readOptionalString(object, "relatedBrowseId", info.relatedBrowseId);
    readOptionalString(object, "lyricsBrowseId", info.lyricsBrowseId);
    if (object.contains(QStringLiteral("related")) && object.value(QStringLiteral("related")).isObject())
        info.related = std::make_shared<BrowseInfo>(browseInfoFromJsonObject(object.value(QStringLiteral("related")).toObject()));
    if (object.contains(QStringLiteral("actions")))
        info.actions = stringListFromJson(object.value(QStringLiteral("actions")));
    readOptionalString(object, "shareUrl", info.shareUrl);
    return info;
}

bool BrowseInfo::isEmpty() const
{
    return !type && !year && !trackCount && !views && !likes && !likesText && !durationText
        && !owner && !ownerId && !artist && !artistId && !artists && !artworkUrl
        && !libraryTarget && !inLibrary && !editable && !privacy && !description && !radioId
        && !shuffleId && !shuffleParams && !author && !authorId && !channelId && !subscribed
        && !monthlyListeners && !monthlyListenersText && !subscribersText && !chips
        && !playlistId && !track && !credits && !podcastId && !podcast && !date && !progress
        && !savedForLater && !relatedBrowseId && !lyricsBrowseId && !related && !actions
        && !shareUrl;
}

QJsonObject browseInfoToJsonObject(const BrowseInfo &info)
{
    QJsonObject object;
    putOptionalString(object, "type", info.type);
    putOptionalInt(object, "year", info.year);
    putOptionalInt(object, "trackCount", info.trackCount);
    putOptionalDouble(object, "views", info.views);
    putOptionalDouble(object, "likes", info.likes);
    putOptionalString(object, "likesText", info.likesText);
    putOptionalString(object, "durationText", info.durationText);
    putOptionalString(object, "owner", info.owner);
    putOptionalString(object, "ownerId", info.ownerId);
    putOptionalString(object, "artist", info.artist);
    putOptionalString(object, "artistId", info.artistId);
    if (info.artists) {
        QJsonArray array;
        for (const BrowseCredit &credit : *info.artists) {
            QJsonObject entry{{QStringLiteral("name"), credit.name}};
            if (credit.id)
                entry.insert(QStringLiteral("id"), *credit.id);
            array.append(entry);
        }
        object.insert(QStringLiteral("artists"), array);
    }
    putOptionalString(object, "artworkUrl", info.artworkUrl);
    putOptionalString(object, "libraryTarget", info.libraryTarget);
    putOptionalBool(object, "inLibrary", info.inLibrary);
    putOptionalBool(object, "editable", info.editable);
    putOptionalString(object, "privacy", info.privacy);
    putOptionalString(object, "description", info.description);
    putOptionalString(object, "radioId", info.radioId);
    putOptionalString(object, "shuffleId", info.shuffleId);
    putOptionalString(object, "shuffleParams", info.shuffleParams);
    putOptionalString(object, "author", info.author);
    putOptionalString(object, "authorId", info.authorId);
    putOptionalString(object, "channelId", info.channelId);
    putOptionalBool(object, "subscribed", info.subscribed);
    putOptionalDouble(object, "monthlyListeners", info.monthlyListeners);
    putOptionalString(object, "monthlyListenersText", info.monthlyListenersText);
    putOptionalString(object, "subscribersText", info.subscribersText);
    if (info.chips) {
        QJsonArray array;
        for (const BrowseChip &chip : *info.chips) {
            QJsonObject entry{{QStringLiteral("title"), chip.title},
                              {QStringLiteral("params"), chip.params},
                              {QStringLiteral("selected"), chip.selected}};
            if (chip.deselectParams)
                entry.insert(QStringLiteral("deselectParams"), *chip.deselectParams);
            array.append(entry);
        }
        object.insert(QStringLiteral("chips"), array);
    }
    putOptionalString(object, "playlistId", info.playlistId);
    if (info.track)
        object.insert(QStringLiteral("track"), browseItemToJsonObject(*info.track));
    if (info.credits) {
        QJsonArray array;
        for (const BrowseCreditGroup &group : *info.credits) {
            array.append(QJsonObject{{QStringLiteral("title"), group.title},
                                     {QStringLiteral("names"), jsonFromStringList(group.names)}});
        }
        object.insert(QStringLiteral("credits"), array);
    }
    putOptionalString(object, "podcastId", info.podcastId);
    putOptionalString(object, "podcast", info.podcast);
    putOptionalString(object, "date", info.date);
    putOptionalInt(object, "progress", info.progress);
    putOptionalBool(object, "savedForLater", info.savedForLater);
    putOptionalString(object, "relatedBrowseId", info.relatedBrowseId);
    putOptionalString(object, "lyricsBrowseId", info.lyricsBrowseId);
    if (info.related)
        object.insert(QStringLiteral("related"), browseInfoToJsonObject(*info.related));
    putOptionalActions(object, info.actions);
    putOptionalString(object, "shareUrl", info.shareUrl);
    return object;
}

QJSValue browseInfoToJsValue(QJSEngine *engine, const BrowseInfo &info)
{
    if (engine == nullptr)
        return QJSValue();
    return infoToJs(engine, info);
}

BrowsePage browsePageFromParsed(const QString &kind, const QString &title,
                                const QJsonArray &sections, const QString &continuation,
                                const QJsonObject &info)
{
    BrowsePage page;
    page.hasKind = true;
    page.kind = kind;
    page.hasTitle = true;
    page.title = title;
    page.hasSections = true;
    for (const QJsonValue &value : sections) {
        const QJsonObject sectionObject = value.toObject();
        BrowseSection section;
        section.title = sectionObject.value(QStringLiteral("title")).toString();
        for (const QJsonValue &itemValue : sectionObject.value(QStringLiteral("items")).toArray())
            section.items.append(browseItemFromJsonObject(itemValue.toObject()));
        if (sectionObject.contains(QStringLiteral("more"))
            && sectionObject.value(QStringLiteral("more")).isObject()) {
            const QJsonObject moreObject = sectionObject.value(QStringLiteral("more")).toObject();
            if (!moreObject.isEmpty()) {
                BrowseMore more;
                more.kind = moreObject.value(QStringLiteral("kind")).toString();
                more.id = moreObject.value(QStringLiteral("id")).toString();
                if (moreObject.contains(QStringLiteral("params")))
                    more.params = moreObject.value(QStringLiteral("params")).toString();
                section.more = more;
            }
        }
        page.sections.append(section);
    }
    if (!continuation.isEmpty())
        page.continuation = continuation;
    if (!info.isEmpty()) {
        page.hasInfo = true;
        page.info = browseInfoFromJsonObject(info);
    }
    return page;
}

BrowsePage browsePageFromJsonObject(const QJsonObject &object)
{
    BrowsePage page;
    page.hasKind = object.contains(QStringLiteral("kind"));
    page.kind = object.value(QStringLiteral("kind")).toString();
    page.hasTitle = object.contains(QStringLiteral("title"));
    page.title = object.value(QStringLiteral("title")).toString();
    page.hasSections = object.contains(QStringLiteral("sections"));
    for (const QJsonValue &value : object.value(QStringLiteral("sections")).toArray()) {
        const QJsonObject sectionObject = value.toObject();
        BrowseSection section;
        section.title = sectionObject.value(QStringLiteral("title")).toString();
        for (const QJsonValue &itemValue : sectionObject.value(QStringLiteral("items")).toArray())
            section.items.append(browseItemFromJsonObject(itemValue.toObject()));
        if (sectionObject.contains(QStringLiteral("more"))
            && sectionObject.value(QStringLiteral("more")).isObject()) {
            const QJsonObject moreObject = sectionObject.value(QStringLiteral("more")).toObject();
            if (!moreObject.isEmpty()) {
                BrowseMore more;
                more.kind = moreObject.value(QStringLiteral("kind")).toString();
                more.id = moreObject.value(QStringLiteral("id")).toString();
                if (moreObject.contains(QStringLiteral("params")))
                    more.params = moreObject.value(QStringLiteral("params")).toString();
                section.more = more;
            }
        }
        page.sections.append(section);
    }
    if (object.contains(QStringLiteral("continuation")))
        page.continuation = object.value(QStringLiteral("continuation")).toString();
    if (object.contains(QStringLiteral("info"))) {
        page.hasInfo = true;
        page.info = browseInfoFromJsonObject(object.value(QStringLiteral("info")).toObject());
    }
    if (object.contains(QStringLiteral("source")))
        page.source = object.value(QStringLiteral("source")).toString();
    if (object.contains(QStringLiteral("fresh")))
        page.fresh = object.value(QStringLiteral("fresh")).toBool();
    if (object.contains(QStringLiteral("track")) && object.value(QStringLiteral("track")).isObject()) {
        page.hasTopTrack = true;
        page.topTrack = browseItemFromJsonObject(object.value(QStringLiteral("track")).toObject());
    }
    return page;
}

bool BrowsePage::isEmpty() const
{
    return !hasKind && !hasTitle && !hasSections && sections.isEmpty() && !continuation
        && !hasInfo && info.isEmpty() && !source && !fresh && !hasTopTrack;
}

QJsonObject browsePageToJsonObject(const BrowsePage &page)
{
    QJsonObject object;
    if (page.hasKind)
        object.insert(QStringLiteral("kind"), page.kind);
    if (page.hasTitle)
        object.insert(QStringLiteral("title"), page.title);
    if (page.hasSections) {
        QJsonArray sections;
        for (const BrowseSection &section : page.sections) {
            QJsonArray items;
            for (const BrowseItem &item : section.items)
                items.append(browseItemToJsonObject(item));
            QJsonObject sectionObject{{QStringLiteral("title"), section.title},
                                      {QStringLiteral("items"), items}};
            if (section.more) {
                QJsonObject more{{QStringLiteral("kind"), section.more->kind},
                                 {QStringLiteral("id"), section.more->id}};
                if (section.more->params)
                    more.insert(QStringLiteral("params"), *section.more->params);
                if (!more.isEmpty())
                    sectionObject.insert(QStringLiteral("more"), more);
            }
            sections.append(sectionObject);
        }
        object.insert(QStringLiteral("sections"), sections);
    }
    if (page.continuation)
        object.insert(QStringLiteral("continuation"), *page.continuation);
    if (page.hasInfo || !page.info.isEmpty())
        object.insert(QStringLiteral("info"), browseInfoToJsonObject(page.info));
    if (page.source)
        object.insert(QStringLiteral("source"), *page.source);
    if (page.fresh)
        object.insert(QStringLiteral("fresh"), *page.fresh);
    if (page.hasTopTrack)
        object.insert(QStringLiteral("track"), browseItemToJsonObject(page.topTrack));
    return object;
}

QJSValue browsePageToJsValue(QJSEngine *engine, const BrowsePage &page)
{
    if (engine == nullptr)
        return QJSValue();
    QJSValue object = engine->newObject();
    if (page.hasKind)
        object.setProperty(QStringLiteral("kind"), page.kind);
    if (page.hasTitle)
        object.setProperty(QStringLiteral("title"), page.title);
    if (page.hasSections) {
        QJSValue sections = engine->newArray(static_cast<uint>(page.sections.size()));
        for (qsizetype i = 0; i < page.sections.size(); ++i) {
            const BrowseSection &section = page.sections.at(i);
            QJSValue sectionObject = engine->newObject();
            sectionObject.setProperty(QStringLiteral("title"), section.title);
            QJSValue items = engine->newArray(static_cast<uint>(section.items.size()));
            for (qsizetype j = 0; j < section.items.size(); ++j)
                items.setProperty(static_cast<quint32>(j), itemToJs(engine, section.items.at(j)));
            sectionObject.setProperty(QStringLiteral("items"), items);
            if (section.more && (!section.more->kind.isEmpty() || !section.more->id.isEmpty())) {
                QJSValue more = engine->newObject();
                more.setProperty(QStringLiteral("kind"), section.more->kind);
                more.setProperty(QStringLiteral("id"), section.more->id);
                setJsString(more, "params", section.more->params);
                sectionObject.setProperty(QStringLiteral("more"), more);
            }
            sections.setProperty(static_cast<quint32>(i), sectionObject);
        }
        object.setProperty(QStringLiteral("sections"), sections);
    }
    if (page.continuation)
        object.setProperty(QStringLiteral("continuation"), *page.continuation);
    if (page.hasInfo || !page.info.isEmpty())
        object.setProperty(QStringLiteral("info"), infoToJs(engine, page.info));
    if (page.source)
        object.setProperty(QStringLiteral("source"), *page.source);
    if (page.fresh)
        object.setProperty(QStringLiteral("fresh"), *page.fresh);
    if (page.hasTopTrack)
        object.setProperty(QStringLiteral("track"), itemToJs(engine, page.topTrack));
    return object;
}

QJsonObject browseCommandReplyToJsonObject(const BrowseCommandReply &reply)
{
    if (reply.ok)
        return QJsonObject{{QStringLiteral("ok"), true},
                           {QStringLiteral("result"), browsePageToJsonObject(reply.page)}};
    return QJsonObject{
        {QStringLiteral("ok"), false},
        {QStringLiteral("error"),
         QJsonObject{{QStringLiteral("code"), reply.error.code},
                     {QStringLiteral("message"), reply.error.message}}}};
}

vb::ipc::Reply browseCommandReplyToReply(const BrowseCommandReply &reply)
{
    if (reply.ok)
        return vb::ipc::Reply::ok(browsePageToJsonObject(reply.page));
    return vb::ipc::Reply::fail(reply.error.code, reply.error.message);
}

QJSValue browseCommandReplyEnvelopeToJsValue(QJSEngine *engine, const QJsonValue &id,
                                             const BrowseCommandReply &reply)
{
    if (engine == nullptr)
        return QJSValue();
    QJSValue envelope = engine->newObject();
    if (id.isString())
        envelope.setProperty(QStringLiteral("id"), id.toString());
    else
        envelope.setProperty(QStringLiteral("id"), id.toDouble());
    if (reply.ok) {
        envelope.setProperty(QStringLiteral("ok"), true);
        envelope.setProperty(QStringLiteral("result"), browsePageToJsValue(engine, reply.page));
    } else {
        envelope.setProperty(QStringLiteral("ok"), false);
        QJSValue error = engine->newObject();
        error.setProperty(QStringLiteral("code"), reply.error.code);
        error.setProperty(QStringLiteral("message"), reply.error.message);
        envelope.setProperty(QStringLiteral("error"), error);
    }
    return envelope;
}

} // namespace vb::ytmusic
