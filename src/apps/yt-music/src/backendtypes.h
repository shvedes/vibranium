#pragma once

// Typed in-process model for the YT Music browse command family.
// Provider output is converted once at the parser boundary; the service
// fills these values, the external JSON harness serializes them at its
// boundary, and the app bridge builds QJSValue from them directly.

#include "domain.h"

#include <vb/ipc/reply.h>

#include <QJsonObject>
#include <QJsonValue>
#include <QJSValue>
#include <QString>
#include <QStringList>
#include <QVariantMap>
#include <QVector>

#include <memory>
#include <optional>

class QJSEngine;

namespace vb::ytmusic {

struct BackendError {
    QString code;
    QString message;
};

struct BrowseCommandRequest {
    QString kind = QStringLiteral("home");
    QString browseId;
    QString query;
    QString continuation;
    QString params;
    QString sub;
    QString url;
    QString replaceKey;
    bool replaceKeyProvided = false;
    QString searchType;
};

BrowseCommandRequest browseCommandRequestFromJson(const QJsonObject &request);
BrowseCommandRequest browseCommandRequestFromVariant(const QVariantMap &request);

struct BrowseCredit {
    QString name;
    std::optional<QString> id;
};

struct BrowseMore {
    QString kind;
    QString id;
    std::optional<QString> params;
};

struct BrowseItem {
    Track track;
    std::optional<QString> likeStatus;
    std::optional<QString> notInterestedToken;
    std::optional<QString> notInterestedUndoToken;
    std::optional<bool> inLibrary;
    std::optional<QString> libraryAddToken;
    std::optional<QString> libraryRemoveToken;
    std::optional<QString> hideArtistToken;
    std::optional<QString> unhideArtistToken;
    std::optional<bool> artistHidden;
    std::optional<QString> hideArtistLabel;
    std::optional<QString> creditsId;
    std::optional<QString> radioId;
    std::optional<QString> shuffleId;
    std::optional<QString> shuffleParams;
    std::optional<QString> feedbackToken;
    std::optional<QString> seedVideoId;
    std::optional<QString> libraryTarget;
    std::optional<QString> tileColor;
    std::optional<double> plays;
    std::optional<QString> playsText;
    std::optional<QString> videoType;
    std::optional<QString> date;
    std::optional<int> rank;
    std::optional<QString> trend;
    std::optional<QString> setVideoId;
    std::optional<QString> description;
    std::optional<int> progress;
    std::optional<bool> topResult;
    std::optional<bool> playable;
    std::optional<QString> unavailableReason;
    std::optional<bool> downloaded;
    std::optional<bool> offline;
    std::optional<bool> liked;
    std::optional<bool> disliked;
    std::optional<QStringList> actions;
    std::optional<QString> shareUrl;
};

struct BrowseChip {
    QString title;
    QString params;
    bool selected = false;
    std::optional<QString> deselectParams;
};

struct BrowseCreditGroup {
    QString title;
    QStringList names;
};

struct BrowseInfo {
    std::optional<QString> type;
    std::optional<int> year;
    std::optional<int> trackCount;
    std::optional<double> views;
    std::optional<double> likes;
    std::optional<QString> likesText;
    std::optional<QString> durationText;
    std::optional<QString> owner;
    std::optional<QString> ownerId;
    std::optional<QString> artist;
    std::optional<QString> artistId;
    std::optional<QVector<BrowseCredit>> artists;
    std::optional<QString> artworkUrl;
    std::optional<QString> libraryTarget;
    std::optional<bool> inLibrary;
    std::optional<bool> editable;
    std::optional<QString> privacy;
    std::optional<QString> description;
    std::optional<QString> radioId;
    std::optional<QString> shuffleId;
    std::optional<QString> shuffleParams;
    std::optional<QString> author;
    std::optional<QString> authorId;
    std::optional<QString> channelId;
    std::optional<bool> subscribed;
    std::optional<double> monthlyListeners;
    std::optional<QString> monthlyListenersText;
    std::optional<QString> subscribersText;
    std::optional<QVector<BrowseChip>> chips;
    std::optional<QString> playlistId;
    std::optional<BrowseItem> track;
    std::optional<QVector<BrowseCreditGroup>> credits;
    std::optional<QString> podcastId;
    std::optional<QString> podcast;
    std::optional<QString> date;
    std::optional<int> progress;
    std::optional<bool> savedForLater;
    std::optional<QString> relatedBrowseId;
    std::optional<QString> lyricsBrowseId;
    std::shared_ptr<BrowseInfo> related;
    std::optional<QStringList> actions;
    std::optional<QString> shareUrl;

    bool isEmpty() const;
};

struct BrowseSection {
    QString title;
    QVector<BrowseItem> items;
    std::optional<BrowseMore> more;
};

struct BrowsePage {
    bool hasKind = true;
    QString kind;
    bool hasTitle = true;
    QString title;
    bool hasSections = true;
    QVector<BrowseSection> sections;
    std::optional<QString> continuation;
    bool hasInfo = false;
    BrowseInfo info;
    std::optional<QString> source;
    std::optional<bool> fresh;
    bool hasTopTrack = false;
    BrowseItem topTrack;

    bool isEmpty() const;
};

struct BrowseCommandReply {
    bool ok = true;
    bool pending = false;
    BackendError error;
    BrowsePage page;

    static BrowseCommandReply pendingReply()
    {
        BrowseCommandReply reply;
        reply.pending = true;
        return reply;
    }
    static BrowseCommandReply success(BrowsePage page)
    {
        BrowseCommandReply reply;
        reply.page = std::move(page);
        return reply;
    }
    static BrowseCommandReply failure(const QString &code, const QString &message)
    {
        BrowseCommandReply reply;
        reply.ok = false;
        reply.error.code = code.isEmpty() ? QStringLiteral("failed") : code;
        reply.error.message = message.isEmpty() ? QStringLiteral("The operation failed.")
                                                : message;
        return reply;
    }
};

BrowseItem browseItemFromTrack(const Track &track);
BrowseItem browseItemFromJsonObject(const QJsonObject &object);
QJsonObject browseItemToJsonObject(const BrowseItem &item);
QJSValue browseItemToJsValue(QJSEngine *engine, const BrowseItem &item);

BrowseInfo browseInfoFromJsonObject(const QJsonObject &object);
QJsonObject browseInfoToJsonObject(const BrowseInfo &info);
QJSValue browseInfoToJsValue(QJSEngine *engine, const BrowseInfo &info);

// Parser-boundary conversion: the InnerTube parser still speaks
// renderer-free QJsonObject page fragments, converted once here.
BrowsePage browsePageFromParsed(const QString &kind, const QString &title,
                                const QJsonArray &sections, const QString &continuation,
                                const QJsonObject &info);
BrowsePage browsePageFromJsonObject(const QJsonObject &object);
QJsonObject browsePageToJsonObject(const BrowsePage &page);
QJSValue browsePageToJsValue(QJSEngine *engine, const BrowsePage &page);

QJsonObject browseCommandReplyToJsonObject(const BrowseCommandReply &reply);
vb::ipc::Reply browseCommandReplyToReply(const BrowseCommandReply &reply);
QJSValue browseCommandReplyEnvelopeToJsValue(QJSEngine *engine, const QJsonValue &id,
                                             const BrowseCommandReply &reply);

} // namespace vb::ytmusic
