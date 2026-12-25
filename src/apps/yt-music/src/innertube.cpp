#include "innertube.h"

#include "innertube_client.h"

#include <QNetworkReply>
#include <QRegularExpression>
#include <QSet>
#include <QStringList>
#include <QUrl>

#include <algorithm>
#include <functional>
#include <cstring>
#include <vector>

namespace vb::ytmusic::innertube {
namespace {

constexpr int kMaxText = 256;

QString runsText(const QJsonValue &value)
{
    const QJsonObject object = value.toObject();
    QString text = object.value(QStringLiteral("simpleText")).toString().left(kMaxText);
    for (const QJsonValue &run : object.value(QStringLiteral("runs")).toArray()) {
        text += run.toObject().value(QStringLiteral("text")).toString().left(kMaxText - text.size());
        if (text.size() >= kMaxText)
            break;
    }
    return text;
}

QString endpointId(const QJsonObject &endpoint, const QString &kind, const QString &key)
{
    return endpoint.value(kind).toObject().value(key).toString().left(256);
}

QString browseIdOf(const QJsonObject &endpoint)
{
    return endpointId(endpoint, QStringLiteral("browseEndpoint"), QStringLiteral("browseId"));
}

QString watchIdOf(const QJsonObject &endpoint)
{
    return endpointId(endpoint, QStringLiteral("watchEndpoint"), QStringLiteral("videoId"));
}

QString browseParamsOf(const QJsonObject &endpoint)
{
    return endpointId(endpoint, QStringLiteral("browseEndpoint"), QStringLiteral("params")).left(1024);
}

QJsonObject columnPayload(const QJsonValue &column)
{
    const QJsonObject object = column.toObject();
    for (const auto name : {"musicResponsiveListItemFlexColumnRenderer",
                            "musicResponsiveListFlexColumnRenderer",
                            "musicResponsiveListItemFixedColumnRenderer"}) {
        const auto text = object.value(QLatin1String(name)).toObject().value(QStringLiteral("text"));
        if (text.isObject())
            return text.toObject();
    }
    return object;
}

QString artworkUrl(const QJsonObject &renderer)
{
    const QJsonObject wrapper = renderer.value(QStringLiteral("thumbnail")).toObject();
    const QJsonObject fallback = renderer.value(QStringLiteral("thumbnailRenderer")).toObject();
    const QJsonObject thumbnail = (wrapper.isEmpty() ? fallback : wrapper)
        .value(QStringLiteral("musicThumbnailRenderer")).toObject()
        .value(QStringLiteral("thumbnail")).toObject();
    QString best;
    int width = -1;
    for (const QJsonValue &value : thumbnail.value(QStringLiteral("thumbnails")).toArray()) {
        const auto item = value.toObject();
        const int candidateWidth = item.value(QStringLiteral("width")).toInt();
        const QString url = item.value(QStringLiteral("url")).toString();
        if (candidateWidth >= width && url.size() <= 2048) {
            const QUrl parsed(url, QUrl::StrictMode);
            if (parsed.isValid() && parsed.userInfo().isEmpty() && !parsed.host().isEmpty()
                && (parsed.scheme() == QLatin1String("http") || parsed.scheme() == QLatin1String("https"))) {
                best = url;
                width = candidateWidth;
            }
        }
    }
    return best;
}

bool isArtistId(const QString &id) { return id.startsWith(QLatin1String("UC")); }
bool isAlbumId(const QString &id) { return id.startsWith(QLatin1String("MPRE")); }
// Browseable playlists are always VL<playlistId>, editorial ones
// included (VLRDCLAK..., VLPL...; live-verified 2026-12-14 in home,
// songs and unfiltered search). A bare RD<...> id is a radio/mix seed:
// the web client plays it through the `next` endpoint and `browse`
// cannot open it, so it is deliberately NOT a playlist here (offering
// it would add an item that always fails to open). Radio seeds are
// opened with browse{kind:"radio"} instead (the `next` endpoint).
bool isPlaylistId(const QString &id)
{
    return id.startsWith(QLatin1String("VL"));
}

// Generic browse destinations that are pages rather than entities:
// FEmusic_* (explore, charts, new releases, moods & genres and their
// categories) and MPAD* (an artist's "see all" album/single lists). They
// open with `browse{kind:"page", browseId, params}`. Other prefixes
// (podcasts MPSP, user channels, etc.) stay unsupported destinations.
bool isPageId(const QString &id)
{
    return id.startsWith(QLatin1String("FEmusic_")) || id.startsWith(QLatin1String("MPAD"));
}

// Podcast destinations (live-verified 2026-12-14): a show is
// MPSP<playlistId> (MUSIC_PAGE_TYPE_PODCAST_SHOW_DETAIL_PAGE), an
// episode page MPED<videoId> (NON_MUSIC_AUDIO_TRACK_PAGE). Song credits
// are MPTC<videoId> (TRACK_CREDITS, a dialog rather than a page).
bool isPodcastId(const QString &id) { return id.startsWith(QLatin1String("MPSP")) && id.size() > 6; }
bool isEpisodeId(const QString &id) { return id.startsWith(QLatin1String("MPED")) && id.size() > 6; }
bool isCreditsId(const QString &id) { return id.startsWith(QLatin1String("MPTC")) && id.size() > 6; }

// One " • "-separated part of a subtitle column, with the browse ids
// its runs link to.
struct Segment {
    QString text;
    QStringList ids;
    // The segment's runs as (text, browse id or empty), for splitting a
    // multi-artist credit into individual artists (artistCredits).
    QList<QPair<QString, QString>> runs;
};

QList<Segment> segments(const QJsonObject &text)
{
    QList<Segment> out{Segment{}};
    for (const QJsonValue &value : text.value(QStringLiteral("runs")).toArray()) {
        const QJsonObject run = value.toObject();
        const QString part = run.value(QStringLiteral("text")).toString().left(kMaxText);
        if (part.trimmed() == QStringLiteral("•")) {
            out.append(Segment{});
            continue;
        }
        Segment &current = out.last();
        if (current.text.size() < kMaxText)
            current.text += part.left(kMaxText - current.text.size());
        const QString id = browseIdOf(run.value(QStringLiteral("navigationEndpoint")).toObject());
        if (!id.isEmpty())
            current.ids.append(id);
        if (current.runs.size() < 32)
            current.runs.append({part, id});
        if (out.size() > 16)
            break;
    }
    const QString simple = text.value(QStringLiteral("simpleText")).toString();
    if (!simple.isEmpty()) {
        const QStringList parts = simple.split(QStringLiteral(" • "));
        for (const QString &part : parts.mid(0, 16))
            out.append(Segment{part.left(kMaxText), {}, {}});
    }
    out.removeIf([](const Segment &s) { return s.text.trimmed().isEmpty() && s.ids.isEmpty(); });
    for (Segment &s : out)
        s.text = s.text.trimmed();
    return out;
}

// Descriptive subtitle parts that are not a creator name.
bool descriptive(const QString &text)
{
    static const QSet<QString> labels = {
        QStringLiteral("Song"), QStringLiteral("Video"), QStringLiteral("Album"),
        QStringLiteral("Single"), QStringLiteral("EP"), QStringLiteral("Playlist"),
        QStringLiteral("Artist"), QStringLiteral("Episode"), QStringLiteral("Podcast"),
        QStringLiteral("Profile"), QStringLiteral("Station"), QStringLiteral("Audiobook")};
    static const QRegularExpression counts(
        QStringLiteral("^[0-9][0-9.,]*\\s*[KMB]?\\s+(plays?|views?|songs?|tracks?|episodes?|"
                       "subscribers?|listeners?|monthly audience|likes?)$"),
        QRegularExpression::CaseInsensitiveOption);
    static const QRegularExpression year(QStringLiteral("^[12][0-9]{3}$"));
    // Upload/release dates in episode/podcast bylines ("May 18",
    // "Nov 19, 2025") are descriptive, never a creator name - without
    // this they were picked up as the artist of those rows.
    static const QRegularExpression dateLike(
        QStringLiteral("^(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\\.?\\s+\\d{1,2}(,\\s*\\d{4})?$"),
        QRegularExpression::CaseInsensitiveOption);
    // Relative upload ages on episode rows ("2h ago", "3 days ago").
    static const QRegularExpression ago(
        QStringLiteral("^[0-9]+\\s*(s|m|h|d|w|mo|y|sec(ond)?s?|min(ute)?s?|hours?|days?|weeks?|months?|years?)\\s+ago$"),
        QRegularExpression::CaseInsensitiveOption);
    return labels.contains(text) || counts.match(text).hasMatch() || year.match(text).hasMatch()
        || dateLike.match(text).hasMatch() || ago.match(text).hasMatch() || parseDuration(text) > 0
        || parseSpokenDuration(text) > 0;
}

// Guarantees every item with an artist line has credits (the UI renders
// only `artists`). Used where an item's artist came from somewhere other
// than its own byline: artist tiles (the item is the artist), album
// tiles on an artist page (inherited from the header), and any row whose
// byline had no splittable credit. One credit from what is known; never
// a guess at splitting.
void ensureCredits(Track &track)
{
    if (!track.artists.isEmpty() || track.artist.isEmpty())
        return;
    QJsonObject credit{{QStringLiteral("name"), track.artist.left(256)}};
    QString id = track.artistId;
    if (id.isEmpty() && track.kind == QLatin1String("artist"))
        id = track.id; // the item is the artist itself
    if (isArtistId(id) || isPodcastId(id))
        credit.insert(QStringLiteral("id"), id.left(64));
    track.artists.append(credit);
}

// One artist segment -> individual credits [{name, id?}] (Track::artists).
// An artist link defines one credit, including punctuation in its label.
// Some surfaces fold co-artists into one linked run ("Josh A &
// Iamjakehill"): a spaced ampersand in a comma-free linked label is a
// list, and the link id belongs to the first name. Names that carry a
// comma ("nothing, nowhere.", "Earth, Wind & Fire") stay one credit.
// Only unlinked bylines split on all separator tokens. Pure separators
// and links to other destinations produce no credits.
QJsonArray artistCredits(const Segment &s)
{
    QJsonArray out;
    static const QRegularExpression separator(
        QStringLiteral("^\\s*(,|&|x|and|feat\\.?|ft\\.?|with)?\\s*$"), QRegularExpression::CaseInsensitiveOption);
    static const QRegularExpression split(
        QStringLiteral("\\s*(?:[,&]|\\b(?:x|and|feat\\.?|ft\\.?|with)\\b)\\s*"),
        QRegularExpression::CaseInsensitiveOption);
    static const QRegularExpression ampSplit(QStringLiteral("\\s+&\\s+"));
    const auto appendName = [&out](const QString &raw, const QString &id) {
        const QString name = raw.trimmed();
        if (name.isEmpty() || descriptive(name) || separator.match(name).hasMatch()
            || out.size() >= 16)
            return;
        QJsonObject credit{{QStringLiteral("name"), name.left(256)}};
        if (isArtistId(id) || isPodcastId(id))
            credit.insert(QStringLiteral("id"), id.left(64));
        out.append(credit);
    };
    for (const auto &[text, id] : s.runs) {
        if (out.size() >= 16)
            break;
        const QString t = text.trimmed();
        if (t.isEmpty() || separator.match(t).hasMatch())
            continue; // just punctuation / a bare separator run
        if (!id.isEmpty() && !isArtistId(id))
            continue; // a link elsewhere (album), not an artist credit
        if (!id.isEmpty()) {
            if (!t.contains(QLatin1Char(',')) && ampSplit.match(t).hasMatch()) {
                const QStringList parts = t.split(ampSplit, Qt::SkipEmptyParts);
                for (qsizetype i = 0; i < parts.size(); ++i)
                    appendName(parts.at(i), i == 0 ? id : QString());
            } else {
                appendName(t, id);
            }
            continue;
        }
        for (const QString &part : t.split(split, Qt::SkipEmptyParts))
            appendName(part, QString());
    }
    if (out.isEmpty() && !s.text.isEmpty() && !descriptive(s.text)) {
        // A simpleText-only byline uses the same unlinked fallback.
        for (const QString &part : s.text.split(split, Qt::SkipEmptyParts))
            appendName(part, QString());
    }
    return out;
}

// Collects credits across ALL consecutive artist-bearing segments of
// one byline column, starting at the first UC-linked segment. Some
// surfaces spread co-artists over successive "•"-separated segments
// (or successive segments after the first linked one); taking only
// the first segment would drop every later artist's id. The range
// stops at the album boundary: a segment linked elsewhere (MPRE
// album) or a descriptive segment (year, plays) ends collection, so
// "Artist • Album • 2024" keeps exactly the artist credit(s).
// Plain (unlinked, non-descriptive) segments immediately inside the
// range are collected id-less via artistCredits. Deduped by
// (name, id), capped at 16, order preserved. The display text joins
// the collected segment texts with " • ", preserving the single-
// segment case byte-for-byte.
struct ArtistSelection {
    bool found = false;
    QString text;
    QString artistId;
    QJsonArray credits;
};

ArtistSelection collectArtists(const QList<Segment> &segs)
{
    ArtistSelection sel;
    int start = -1;
    for (qsizetype i = 0; i < segs.size(); ++i) {
        const auto uc = std::find_if(segs.at(i).ids.cbegin(), segs.at(i).ids.cend(), isArtistId);
        if (uc != segs.at(i).ids.cend()) {
            start = int(i);
            sel.artistId = *uc;
            break;
        }
    }
    if (start < 0)
        return sel;
    sel.found = true;
    QSet<QString> seen;
    QStringList texts;
    for (qsizetype i = start; i < segs.size() && sel.credits.size() < 16; ++i) {
        const Segment &s = segs.at(i);
        const bool hasUC = std::any_of(s.ids.cbegin(), s.ids.cend(), isArtistId);
        if (!hasUC && !s.ids.isEmpty())
            break; // linked elsewhere (album segment): boundary
        if (!hasUC && descriptive(s.text))
            break; // year / plays segment: boundary
        const QJsonArray credits = artistCredits(s);
        if (credits.isEmpty()) {
            if (!hasUC)
                break;
            continue;
        }
        texts.append(s.text);
        for (const QJsonValue &c : credits) {
            if (sel.credits.size() >= 16)
                break;
            const QString key = c.toObject().value(QStringLiteral("name")).toString()
                + QLatin1Char('|') + c.toObject().value(QStringLiteral("id")).toString();
            if (!seen.contains(key)) {
                seen.insert(key);
                sel.credits.append(c);
            }
        }
    }
    sel.text = texts.join(QStringLiteral(" \u2022 "));
    return sel;
}

bool hasExplicitBadge(const QJsonObject &row)
{
    for (const auto key : {"badges", "subtitleBadges"}) {
        for (const QJsonValue &badge : row.value(QLatin1String(key)).toArray()) {
            if (badge.toObject().value(QStringLiteral("musicInlineBadgeRenderer")).toObject()
                    .value(QStringLiteral("icon")).toObject()
                    .value(QStringLiteral("iconType")).toString()
                == QLatin1String("MUSIC_EXPLICIT_BADGE"))
                return true;
        }
    }
    return false;
}

struct Item {
    Track track;
    bool valid = false;
    bool playable = true;
    // Human reason when not playable (frontend tooltip); empty when
    // playable. Only the two evidenced causes are produced.
    QString unavailableReason;
    // Display facts beyond the domain Track (plays, year, type, rank,...).
    // Merged into the browse item JSON only; queue entries stay compact.
    QJsonObject extra;
};

// "44M plays" / "2.5B views" -> count (0 when not a play/view count).
qint64 playCount(const QString &text)
{
    static const QRegularExpression pattern(QStringLiteral("^([0-9][0-9.,]*\\s*[KMB]?)\\s+(plays?|views?)$"),
                                            QRegularExpression::CaseInsensitiveOption);
    const QRegularExpressionMatch m = pattern.match(text.trimmed());
    return m.hasMatch() ? parseAudienceCount(m.captured(1)) : 0;
}

// watchEndpointMusicConfig.musicVideoType -> stable domain name. ATV is
// the audio-only "song" upload; OMV an official music video; UGC a
// user upload. Unknown values pass through lowercased.
QString videoTypeName(const QString &raw)
{
    if (raw == QLatin1String("MUSIC_VIDEO_TYPE_ATV"))
        return QStringLiteral("song");
    if (raw == QLatin1String("MUSIC_VIDEO_TYPE_OMV"))
        return QStringLiteral("officialVideo");
    if (raw == QLatin1String("MUSIC_VIDEO_TYPE_UGC"))
        return QStringLiteral("userVideo");
    if (raw == QLatin1String("MUSIC_VIDEO_TYPE_PODCAST_EPISODE"))
        return QStringLiteral("episode");
    if (raw == QLatin1String("MUSIC_VIDEO_TYPE_PRIVATELY_OWNED_TRACK"))
        return QStringLiteral("upload");
    return raw.startsWith(QLatin1String("MUSIC_VIDEO_TYPE_")) ? raw.mid(17).toLower() : QString();
}

QString musicVideoTypeOf(const QJsonObject &endpoint, const QString &videoId)
{
    const QJsonObject watch = endpoint.value(QStringLiteral("watchEndpoint")).toObject();
    if (videoId.isEmpty() || watch.value(QStringLiteral("videoId")).toString() != videoId)
        return {};
    return watch.value(QStringLiteral("watchEndpointMusicSupportedConfigs")).toObject()
        .value(QStringLiteral("watchEndpointMusicConfig")).toObject()
        .value(QStringLiteral("musicVideoType")).toString();
}

// Solid tile fill color as "#RRGGBB" (alpha FF dropped) or
// "#AARRGGBB", from the shapes mood/nav tiles carry it in:
// solid.{backgroundColor,leftStripeColor} or top-level
// {backgroundColor,leftStripeColor} ARGB ints. Empty when absent.
QString tileColorOf(const QJsonObject &obj)
{
    const QJsonObject solid = obj.value(QStringLiteral("solid")).toObject();
    qint64 v = solid.value(QStringLiteral("backgroundColor")).toVariant().toLongLong();
    if (v == 0)
        v = solid.value(QStringLiteral("leftStripeColor")).toVariant().toLongLong();
    if (v == 0)
        v = obj.value(QStringLiteral("backgroundColor")).toVariant().toLongLong();
    if (v == 0)
        v = obj.value(QStringLiteral("leftStripeColor")).toVariant().toLongLong();
    if (v <= 0 || v > 0xFFFFFFFFLL)
        return {};
    const QString hex = QStringLiteral("%1").arg(v, 8, 16, QLatin1Char('0')).toUpper();
    return hex.startsWith(QStringLiteral("FF")) ? QStringLiteral("#") + hex.mid(2)
                                                 : QStringLiteral("#") + hex;
}

// Long free text (episode and podcast descriptions): runs joined up to
// `max` characters, unlike runsText's 256-character display cap.
QString longText(const QJsonValue &value, int max)
{
    const QJsonObject object = value.toObject();
    QString text = object.value(QStringLiteral("simpleText")).toString().left(max);
    for (const QJsonValue &run : object.value(QStringLiteral("runs")).toArray()) {
        text += run.toObject().value(QStringLiteral("text")).toString().left(max - text.size());
        if (text.size() >= max)
            break;
    }
    return text.trimmed();
}

QString iconOf(const QJsonObject &renderer, const char *key = "icon")
{
    return renderer.value(QLatin1String(key)).toObject().value(QStringLiteral("iconType")).toString();
}

// A feedbackEndpoint's token (bounded; the write planner re-validates).
QString feedbackTokenOf(const QJsonObject &endpoint)
{
    const QString token = endpoint.value(QStringLiteral("feedbackEndpoint")).toObject()
                              .value(QStringLiteral("feedbackToken")).toString();
    return token.size() <= 1024 ? token : QString();
}

// The "Undo" token of a feedback endpoint: the toast it opens carries a
// button whose command is the reverse feedback (live-observed on "Not
// interested": "Removed from Home" / Undo).
QString undoTokenOf(const QJsonObject &endpoint)
{
    for (const QJsonValue &action : endpoint.value(QStringLiteral("feedbackEndpoint")).toObject()
                                        .value(QStringLiteral("actions")).toArray()) {
        const QJsonObject command = action.toObject().value(QStringLiteral("openPopupAction")).toObject()
                                        .value(QStringLiteral("popup")).toObject()
                                        .value(QStringLiteral("notificationActionRenderer")).toObject()
                                        .value(QStringLiteral("actionButton")).toObject()
                                        .value(QStringLiteral("buttonRenderer")).toObject()
                                        .value(QStringLiteral("command")).toObject();
        if (const QString token = feedbackTokenOf(command); !token.isEmpty())
            return token;
    }
    return {};
}

// A watch target's playlist id (watchEndpoint or watchPlaylistEndpoint)
// and its params.
QPair<QString, QString> watchPlaylistOf(const QJsonObject &endpoint)
{
    for (const char *key : {"watchPlaylistEndpoint", "watchEndpoint"}) {
        const QJsonObject watch = endpoint.value(QLatin1String(key)).toObject();
        const QString id = watch.value(QStringLiteral("playlistId")).toString();
        if (!id.isEmpty() && id.size() <= 128)
            return {id, watch.value(QStringLiteral("params")).toString().left(64)};
    }
    return {};
}

// Mix and shuffle targets from a watch endpoint, by its params: "Start
// mix" is an RD… playlist with exactly the radio params; "Shuffle play"
// any playlist with the radio params plus shuffle flags ("wAEB8gEC…":
// albums/playlists send wAEB8gECKAE%3D, an artist's Shuffle button
// wAEB8gECGAE%3D on its RDAO… list, live-verified 2026-12-14), so the
// shuffle params travel with the id.
struct WatchTargets {
    QString radioId;
    QString shuffleId;
    QString shuffleParams;
};

void noteWatchTarget(const QJsonObject &endpoint, WatchTargets &targets)
{
    const auto [id, params] = watchPlaylistOf(endpoint);
    if (id.isEmpty())
        return;
    if (params.startsWith(QLatin1String("wAEB8gEC"))) {
        if (targets.shuffleId.isEmpty()) {
            targets.shuffleId = id;
            targets.shuffleParams = params;
        }
    } else if (id.startsWith(QLatin1String("RD")) && params == QLatin1String(kRadioParams)
               && targets.radioId.isEmpty()) {
        targets.radioId = id;
    }
}

// Everything an item's "⋮" menu says about what can be done with it
// (live-verified on home, search and podcast menus 2026-12-14). Menu
// entries are identified by icon, never by their (localized) text:
// likeStatus like button state (topLevelButtons)
// libraryAddToken/ song library toggle (LIBRARY_* icons), and
// libraryRemoveToken, whether the song is saved
// inLibrary
// notInterestedToken "Not interested" (NOT_INTERESTED), and the
// notInterestedUndoToken Undo token of its toast
// hideArtistToken "Hide artist|channel recommendations"
// unhideArtistToken (VISIBILITY_OFF / VISIBILITY toggle); its
// hideArtistLabel label says artist or channel;
// artistHidden true when the toggle currently says "Unhide"
// radioId "Start mix" playlist (MIX)
// shuffleId "Shuffle play" playlist (MUSIC_SHUFFLE)
// creditsId "View song credits" (PEOPLE_GROUP, MPTC…)
// podcastId "Go to podcast" (BROADCAST, MPSP…)
// feedbackToken any other feedback entry: on history pages
// the last one is "Remove from history"
// (ytmusicapi); kept on history pages only
void readMenu(const QJsonObject &row, Item &item)
{
    const QJsonObject menu = row.value(QStringLiteral("menu")).toObject()
                                 .value(QStringLiteral("menuRenderer")).toObject();
    if (menu.isEmpty())
        return;
    for (const QJsonValue &button : menu.value(QStringLiteral("topLevelButtons")).toArray()) {
        const QString status = button.toObject().value(QStringLiteral("likeButtonRenderer")).toObject()
                                   .value(QStringLiteral("likeStatus")).toString();
        if (status == QLatin1String("LIKE") || status == QLatin1String("DISLIKE")
            || status == QLatin1String("INDIFFERENT"))
            item.extra.insert(QStringLiteral("likeStatus"), status.toLower());
    }
    QString historyToken;
    WatchTargets watch;
    bool libraryToggleSeen = false;
    for (const QJsonValue &value : menu.value(QStringLiteral("items")).toArray()) {
        const QJsonObject entry = value.toObject();
        if (const QJsonObject service = entry.value(QStringLiteral("menuServiceItemRenderer")).toObject();
            !service.isEmpty()) {
            const QJsonObject endpoint = service.value(QStringLiteral("serviceEndpoint")).toObject();
            const QString token = feedbackTokenOf(endpoint);
            if (token.isEmpty())
                continue;
            if (iconOf(service) == QLatin1String("NOT_INTERESTED")) {
                item.extra.insert(QStringLiteral("notInterestedToken"), token);
                if (const QString undo = undoTokenOf(endpoint); !undo.isEmpty())
                    item.extra.insert(QStringLiteral("notInterestedUndoToken"), undo);
            } else {
                historyToken = token;
            }
            continue;
        }
        if (const QJsonObject toggle = entry.value(QStringLiteral("toggleMenuServiceItemRenderer")).toObject();
            !toggle.isEmpty()) {
            const QString icon = iconOf(toggle, "defaultIcon");
            const auto token = [&toggle](const char *endpoint) {
                return feedbackTokenOf(toggle.value(QLatin1String(endpoint)).toObject());
            };
            if (icon.startsWith(QLatin1String("LIBRARY_")) && !libraryToggleSeen) {
                // Song library toggle (ytmusicapi parse_song_menu_tokens):
                // one token per direction; when the default icon is
                // LIBRARY_SAVED the song is saved and the tokens swap.
                libraryToggleSeen = true;
                const bool saved = icon == QLatin1String("LIBRARY_SAVED");
                QString addToken = token("defaultServiceEndpoint");
                QString removeToken = token("toggledServiceEndpoint");
                if (saved)
                    std::swap(addToken, removeToken);
                if (!addToken.isEmpty() || !removeToken.isEmpty()) {
                    item.extra.insert(QStringLiteral("inLibrary"), saved);
                    if (!addToken.isEmpty())
                        item.extra.insert(QStringLiteral("libraryAddToken"), addToken);
                    if (!removeToken.isEmpty())
                        item.extra.insert(QStringLiteral("libraryRemoveToken"), removeToken);
                }
            } else if (icon == QLatin1String("VISIBILITY_OFF") || icon == QLatin1String("VISIBILITY")) {
                // Default side VISIBILITY_OFF = currently recommended
                // ("Hide …"); VISIBILITY = currently hidden ("Unhide …").
                const bool hidden = icon == QLatin1String("VISIBILITY");
                const QString hide = token(hidden ? "toggledServiceEndpoint" : "defaultServiceEndpoint");
                const QString unhide = token(hidden ? "defaultServiceEndpoint" : "toggledServiceEndpoint");
                const QString label = runsText(toggle.value(QLatin1String(hidden ? "toggledText" : "defaultText"))).trimmed();
                if (!hide.isEmpty())
                    item.extra.insert(QStringLiteral("hideArtistToken"), hide);
                if (!unhide.isEmpty())
                    item.extra.insert(QStringLiteral("unhideArtistToken"), unhide);
                if (!hide.isEmpty() || !unhide.isEmpty()) {
                    item.extra.insert(QStringLiteral("artistHidden"), hidden);
                    if (!label.isEmpty())
                        item.extra.insert(QStringLiteral("hideArtistLabel"), label);
                }
            }
            continue;
        }
        const QJsonObject nav = entry.value(QStringLiteral("menuNavigationItemRenderer")).toObject();
        if (nav.isEmpty())
            continue;
        const QString icon = iconOf(nav);
        const QJsonObject endpoint = nav.value(QStringLiteral("navigationEndpoint")).toObject();
        if (icon == QLatin1String("MIX") || icon == QLatin1String("MUSIC_SHUFFLE")) {
            noteWatchTarget(endpoint, watch);
        } else if (icon == QLatin1String("PEOPLE_GROUP")) {
            if (const QString id = browseIdOf(endpoint); isCreditsId(id))
                item.extra.insert(QStringLiteral("creditsId"), id);
        } else if (icon == QLatin1String("BROADCAST")) {
            if (const QString id = browseIdOf(endpoint); isPodcastId(id)) {
                item.extra.insert(QStringLiteral("podcastId"), id);
                item.track.podcastId = id;
            }
        }
    }
    if (!watch.radioId.isEmpty())
        item.extra.insert(QStringLiteral("radioId"), watch.radioId);
    if (!watch.shuffleId.isEmpty()) {
        item.extra.insert(QStringLiteral("shuffleId"), watch.shuffleId);
        item.extra.insert(QStringLiteral("shuffleParams"), watch.shuffleParams);
    }
    if (!historyToken.isEmpty())
        item.extra.insert(QStringLiteral("feedbackToken"), historyToken);
}

// A list row (musicResponsiveListItemRenderer) or a card tile
// (musicTwoRowItemRenderer) to a domain item. Field rules, from live
// observation (PROVIDER-RESEARCH.md):
// - identity: watchEndpoint.videoId on the row, its title runs or
// playlistItemData; otherwise a typed browse target (UC/MPRE/VL/RD,
// or a watchEndpoint playlistId with no videoId);
// - artist: the subtitle segment whose runs link to UC ids, in any
// column (joined text keeps collaborators); otherwise the first
// non-descriptive unlinked segment; never a play count, year, type
// label or duration. An artist item is its own artist, an album
// item its own album;
// - album: only a run that links to an MPRE id, in any column;
// - duration: the fixed column, else any duration-shaped segment.
Item parseRow(const QJsonObject &row, bool tile)
{
    Item item;
    Track &track = item.track;
    const QJsonArray flex = row.value(QStringLiteral("flexColumns")).toArray();
    const QJsonArray fixed = row.value(QStringLiteral("fixedColumns")).toArray();
    const QJsonObject title = tile ? row.value(QStringLiteral("title")).toObject()
                                   : columnPayload(flex.at(0));
    QList<QJsonObject> columns;
    if (tile) {
        columns.append(row.value(QStringLiteral("subtitle")).toObject());
    } else {
        for (qsizetype i = 1; i < flex.size() && i < 8; ++i)
            columns.append(columnPayload(flex.at(i)));
    }
    const QJsonObject primary = row.value(QStringLiteral("navigationEndpoint")).toObject();

    track.title = runsText(title).trimmed();
    if (track.title.isEmpty())
        return item;
    track.id = watchIdOf(primary);
    QString target = browseIdOf(primary);
    QString targetParams = browseParamsOf(primary);
    // Radio/mix seed: watchEndpoint carries playlistId RD... beside
    // the seed song's videoId (home "Song mixes" tiles). The mix is
    // the item; the song is only its seed.
    QString mixId;
    const auto mixOf = [&mixId](const QJsonObject &ep) {
        if (!mixId.isEmpty())
            return;
        const QString pid = endpointId(ep, QStringLiteral("watchEndpoint"),
                                       QStringLiteral("playlistId"));
        if (pid.startsWith(QStringLiteral("RD")))
            mixId = pid.left(256);
    };
    mixOf(primary);
    for (const QJsonValue &value : title.value(QStringLiteral("runs")).toArray()) {
        const auto ep = value.toObject().value(QStringLiteral("navigationEndpoint")).toObject();
        if (track.id.isEmpty())
            track.id = watchIdOf(ep);
        if (target.isEmpty()) {
            target = browseIdOf(ep);
            targetParams = browseParamsOf(ep);
        }
        mixOf(ep);
    }
    if (track.id.isEmpty())
        track.id = row.value(QStringLiteral("playlistItemData")).toObject()
                       .value(QStringLiteral("videoId")).toString().left(256);

    if (!mixId.isEmpty()) {
        if (!track.id.isEmpty() && track.id != mixId)
            item.extra.insert(QStringLiteral("seedVideoId"), track.id);
        track.kind = QStringLiteral("radio");
        track.id = mixId;
    } else if (track.id.isEmpty()) {
        if (isArtistId(target))
            track.kind = QStringLiteral("artist");
        else if (isAlbumId(target))
            track.kind = QStringLiteral("album");
        else if (isPlaylistId(target))
            track.kind = QStringLiteral("playlist");
        else if (isPodcastId(target)) {
            track.kind = QStringLiteral("podcast");
            // A show is saved to the library through its playlist
            // (librarySave targets MPSP's playlist id).
            item.extra.insert(QStringLiteral("libraryTarget"), target.mid(4).left(128));
        } else if (isPageId(target)) {
            track.kind = QStringLiteral("page");
            track.params = targetParams;
        } else if (!target.isEmpty())
            return item; // an unsupported destination (user profile,...): not an item
        else if (tile)
            return item; // a tile that goes nowhere is decoration
        // A list row with no identity stays listable but not playable.
        if (!target.isEmpty())
            track.id = target;
    }

    // Search surfaces do not put every subtitle in the first column
    // (a Top-result card, an album/playlist row), so linked-artist and
    // plain-artist segments are both sought across every column, in
    // column order; the first column's segment still wins when present.
    if (track.kind != QLatin1String("artist")) {
        for (const QJsonObject &column : columns) {
            const ArtistSelection sel = collectArtists(segments(column));
            if (sel.found) {
                track.artist = sel.text;
                track.artistId = sel.artistId;
                track.artists = sel.credits;
                break;
            }
        }
        if (track.artist.isEmpty()) {
            for (const QJsonObject &column : columns) {
                bool found = false;
                for (const Segment &s : segments(column)) {
                    if (s.ids.isEmpty() && !descriptive(s.text)) {
                        track.artist = s.text;
                        track.artists = artistCredits(s);
                        found = true;
                        break;
                    }
                }
                if (found)
                    break;
            }
        }
    }
    if (track.kind == QLatin1String("artist")) {
        if (track.artist.isEmpty())
            track.artist = track.title;
        if (track.artistId.isEmpty() && isArtistId(track.id))
            track.artistId = track.id;
    } else if (track.kind == QLatin1String("album")) {
        if (track.album.isEmpty())
            track.album = track.title;
        if (track.albumId.isEmpty() && isAlbumId(track.id))
            track.albumId = track.id;
    }
    if (track.kind == QLatin1String("track")) {
        for (const QJsonObject &column : columns) {
            for (const QJsonValue &value : column.value(QStringLiteral("runs")).toArray()) {
                const QJsonObject run = value.toObject();
                const QString id = browseIdOf(run.value(QStringLiteral("navigationEndpoint")).toObject());
                if (isAlbumId(id) && track.albumId.isEmpty()) {
                    track.albumId = id;
                    track.album = run.value(QStringLiteral("text")).toString().left(kMaxText).trimmed();
                }
            }
        }
        track.durationSec = parseDuration(runsText(columnPayload(fixed.at(0))));
        for (qsizetype c = 0; c < columns.size() && !track.durationSec; ++c) {
            for (const Segment &s : segments(columns.at(c))) {
                if ((track.durationSec = parseDuration(s.text)) > 0)
                    break;
            }
        }
    }
    // Podcast facts on episode rows (search "Episodes", library): the
    // title links the episode page, a subtitle run the show.
    for (const QJsonValue &value : title.value(QStringLiteral("runs")).toArray()) {
        const QString id = browseIdOf(value.toObject().value(QStringLiteral("navigationEndpoint")).toObject());
        if (isEpisodeId(id) && track.kind == QLatin1String("track")) {
            item.extra.insert(QStringLiteral("episodeId"), id);
            track.episodeId = id;
        }
    }
    for (const QJsonObject &column : columns) {
        for (const QJsonValue &value : column.value(QStringLiteral("runs")).toArray()) {
            const QJsonObject run = value.toObject();
            const QString id = browseIdOf(run.value(QStringLiteral("navigationEndpoint")).toObject());
            if (isPodcastId(id) && track.kind == QLatin1String("track") && !item.extra.contains(QStringLiteral("podcastId"))) {
                const QString name = run.value(QStringLiteral("text")).toString().left(kMaxText).trimmed();
                item.extra.insert(QStringLiteral("podcastId"), id);
                item.extra.insert(QStringLiteral("podcast"), name);
                track.podcastId = id;
                track.podcast = name;
                if (track.artist.isEmpty())
                    track.artist = name;
            }
        }
    }
    track.explicitContent = hasExplicitBadge(row);
    if (const QString tileColor = tileColorOf(row); !tileColor.isEmpty())
        item.extra.insert(QStringLiteral("tileColor"), tileColor);
    track.artworkUrl = artworkUrl(row);

    // Display facts the same response already carries (no extra request):
    // release type and year from the subtitle, play/view counts, the
    // music-video type, album track number and chart rank/trend.
    for (const QJsonObject &column : columns) {
        for (const Segment &s : segments(column)) {
            static const QSet<QString> types{QStringLiteral("Song"), QStringLiteral("Video"),
                                             QStringLiteral("Album"), QStringLiteral("Single"),
                                             QStringLiteral("EP"), QStringLiteral("Playlist"),
                                             QStringLiteral("Episode"), QStringLiteral("Podcast")};
            if (s.ids.isEmpty() && types.contains(s.text) && !item.extra.contains(QStringLiteral("itemType"))) {
                item.extra.insert(QStringLiteral("itemType"), s.text.toLower());
                track.itemType = s.text.toLower();
            }
            if (const qint64 plays = playCount(s.text); plays > 0 && !item.extra.contains(QStringLiteral("plays"))) {
                item.extra.insert(QStringLiteral("plays"), double(plays));
                item.extra.insert(QStringLiteral("playsText"), s.text);
            }
            static const QRegularExpression year(QStringLiteral("^[12][0-9]{3}$"));
            if (year.match(s.text).hasMatch() && !item.extra.contains(QStringLiteral("year")))
                item.extra.insert(QStringLiteral("year"), s.text.toInt());
        }
    }
    QString videoType = musicVideoTypeOf(primary, track.id);
    for (const QJsonValue &value : title.value(QStringLiteral("runs")).toArray()) {
        if (videoType.isEmpty())
            videoType = musicVideoTypeOf(value.toObject().value(QStringLiteral("navigationEndpoint")).toObject(),
                                         track.id);
    }
    if (videoType.isEmpty())
        videoType = musicVideoTypeOf(row.value(QStringLiteral("overlay")).toObject()
                                         .value(QStringLiteral("musicItemThumbnailOverlayRenderer")).toObject()
                                         .value(QStringLiteral("content")).toObject()
                                         .value(QStringLiteral("musicPlayButtonRenderer")).toObject()
                                         .value(QStringLiteral("playNavigationEndpoint")).toObject(), track.id);
    track.videoType = videoTypeName(videoType);
    if (track.videoType == QLatin1String("episode")) {
        // Episode rows (search, library) say "Aug 24, 2025 • <show>" and
        // carry no length; the date is the display fact.
        track.itemType = QStringLiteral("episode");
        item.extra.insert(QStringLiteral("itemType"), track.itemType);
        for (const QJsonObject &column : columns) {
            for (const Segment &seg : segments(column)) {
                if (seg.ids.isEmpty() && descriptive(seg.text) && playCount(seg.text) == 0
                    && !item.extra.contains(QStringLiteral("date")) && seg.text.trimmed() != QLatin1String("Episode"))
                    item.extra.insert(QStringLiteral("date"), seg.text.trimmed());
            }
        }
    }
    if (const int number = runsText(row.value(QStringLiteral("index"))).trimmed().toInt(); number > 0)
        item.extra.insert(QStringLiteral("trackNumber"), number);
    const QJsonObject rank = row.value(QStringLiteral("customIndexColumn")).toObject()
                                 .value(QStringLiteral("musicCustomIndexColumnRenderer")).toObject();
    if (const int position = runsText(rank.value(QStringLiteral("text"))).trimmed().toInt(); position > 0) {
        item.extra.insert(QStringLiteral("rank"), position);
        const QString icon = rank.value(QStringLiteral("icon")).toObject().value(QStringLiteral("iconType")).toString();
        item.extra.insert(QStringLiteral("trend"), icon == QLatin1String("ARROW_DROP_UP") ? QStringLiteral("up")
                                                   : icon == QLatin1String("ARROW_DROP_DOWN") ? QStringLiteral("down")
                                                                                             : QStringLiteral("same"));
    }

    // Account-action facts, including the menu actions, present in
    // anonymous and signed responses alike; writes use them as their
    // targets (readMenu). setVideoId is the playlist-entry id
    // (removal/reorder in browse/edit_playlist).
    readMenu(row, item);
    const QString setVideoId = row.value(QStringLiteral("playlistItemData")).toObject()
                                   .value(QStringLiteral("playlistSetVideoId")).toString();
    if (!setVideoId.isEmpty() && setVideoId.size() <= 64)
        item.extra.insert(QStringLiteral("setVideoId"), setVideoId);

    item.playable = !track.id.isEmpty()
        && row.value(QStringLiteral("musicItemRendererDisplayPolicy")).toString()
               != QLatin1String("MUSIC_ITEM_RENDERER_DISPLAY_POLICY_GREY_OUT");
    if (!item.playable)
        item.unavailableReason = track.id.isEmpty()
            ? QStringLiteral("No playable media for this entry")
            : QStringLiteral("Unavailable");
    item.valid = true;
    return item;
}

// A mood/genre/chart button (explore and moods pages): a page item. The
// destination lives in clickCommand, not navigationEndpoint.
Item parseNavigationButton(const QJsonObject &button)
{
    Item item;
    const QJsonObject command = button.value(QStringLiteral("clickCommand")).toObject();
    const QString id = browseIdOf(command);
    item.track.title = runsText(button.value(QStringLiteral("buttonText"))).trimmed();
    if (item.track.title.isEmpty() || !isPageId(id))
        return item;
    item.track.kind = QStringLiteral("page");
    item.track.id = id;
    item.track.params = browseParamsOf(command);
    item.playable = false;
    item.valid = true;
    if (const QString tileColor = tileColorOf(button); !tileColor.isEmpty())
        item.extra.insert(QStringLiteral("tileColor"), tileColor);
    return item;
}

// One entry of a watch queue (`next` radio/up-next panel). Unlike list
// rows, the subtitle is a single longBylineText run list
// "Artist • Album • Year" whose artist and album runs carry UC / MPRE
// browse links, and the duration is a separate lengthText.
Item parsePanelVideo(const QJsonObject &video)
{
    Item item;
    Track &track = item.track;
    track.id = video.value(QStringLiteral("videoId")).toString().left(64);
    track.title = runsText(video.value(QStringLiteral("title"))).trimmed();
    if (track.id.isEmpty() || track.title.isEmpty())
        return item;
    track.videoType = videoTypeName(musicVideoTypeOf(video.value(QStringLiteral("navigationEndpoint")).toObject(),
                                                    track.id));
    const QJsonObject byline = video.value(QStringLiteral("longBylineText")).toObject();
    {
        const ArtistSelection sel = collectArtists(segments(byline));
        if (sel.found) {
            track.artist = sel.text;
            track.artistId = sel.artistId;
            track.artists = sel.credits;
        }
    }
    if (track.artist.isEmpty()) {
        for (const Segment &s : segments(byline)) {
            if (s.ids.isEmpty() && !descriptive(s.text)) {
                track.artist = s.text;
                track.artists = artistCredits(s);
                break;
            }
        }
    }
    for (const QJsonValue &value : byline.value(QStringLiteral("runs")).toArray()) {
        const QJsonObject run = value.toObject();
        const QString id = browseIdOf(run.value(QStringLiteral("navigationEndpoint")).toObject());
        if (isAlbumId(id) && track.albumId.isEmpty()) {
            track.albumId = id;
            track.album = run.value(QStringLiteral("text")).toString().left(kMaxText).trimmed();
        }
    }
    track.durationSec = parseDuration(runsText(video.value(QStringLiteral("lengthText"))));
    track.artworkUrl = artworkUrl(video);
    if (track.artworkUrl.isEmpty()) {
        // Panel videos carry thumbnail.thumbnails directly (no
        // musicThumbnailRenderer wrap).
        QJsonObject wrapped{{QStringLiteral("thumbnail"),
                             QJsonObject{{QStringLiteral("musicThumbnailRenderer"),
                                          QJsonObject{{QStringLiteral("thumbnail"),
                                                       video.value(QStringLiteral("thumbnail"))}}}}}};
        track.artworkUrl = artworkUrl(wrapped);
    }
    track.explicitContent = hasExplicitBadge(video);
    item.valid = true;
    return item;
}

// A multi-row list item (musicMultiRowListItemRenderer): podcast
// episodes on show pages, the Podcasts home chip, library episode lists,
// and the song row of the credits dialog (live-verified 2026-12-14):
// onTap.watchEndpoint.videoId identity (PODCAST_EPISODE type)
// title runs → browse MPED… the episode page
// secondTitle runs → browse MPSP… the show (name + id)
// subtitle "11K views • 2h ago" plays and the upload date
// playbackProgress percent played, spoken length
// description runs the episode description
// Episodes stay kind "track" so play, queue, download and like work on
// them unchanged; itemType/videoType "episode" tells them apart.
Item parseMultiRow(const QJsonObject &row)
{
    Item item;
    Track &track = item.track;
    const QJsonObject title = row.value(QStringLiteral("title")).toObject();
    track.title = runsText(title).trimmed();
    if (track.title.isEmpty())
        return item;
    QJsonObject watch = row.value(QStringLiteral("onTap")).toObject();
    track.id = watchIdOf(watch);
    for (const QJsonValue &value : title.value(QStringLiteral("runs")).toArray()) {
        const QJsonObject ep = value.toObject().value(QStringLiteral("navigationEndpoint")).toObject();
        if (const QString id = browseIdOf(ep); isEpisodeId(id)) {
            item.extra.insert(QStringLiteral("episodeId"), id);
            track.episodeId = id;
        }
        if (track.id.isEmpty() && !watchIdOf(ep).isEmpty()) {
            track.id = watchIdOf(ep);
            watch = ep;
        }
    }
    if (track.id.isEmpty()) {
        watch = row.value(QStringLiteral("overlay")).toObject()
                    .value(QStringLiteral("musicItemThumbnailOverlayRenderer")).toObject()
                    .value(QStringLiteral("content")).toObject()
                    .value(QStringLiteral("musicPlayButtonRenderer")).toObject()
                    .value(QStringLiteral("playNavigationEndpoint")).toObject();
        track.id = watchIdOf(watch);
    }
    if (track.id.isEmpty() || track.id.size() > 64)
        return item; // nothing to play: decoration
    track.videoType = videoTypeName(musicVideoTypeOf(watch, track.id));
    if (track.videoType == QLatin1String("episode")) {
        track.itemType = QStringLiteral("episode");
        item.extra.insert(QStringLiteral("itemType"), track.itemType);
    }

    // The show, or (credits dialog) the linked artists.
    for (const QJsonValue &value : row.value(QStringLiteral("secondTitle")).toObject()
                                       .value(QStringLiteral("runs")).toArray()) {
        const QJsonObject run = value.toObject();
        const QString id = browseIdOf(run.value(QStringLiteral("navigationEndpoint")).toObject());
        if (isPodcastId(id)) {
            const QString name = run.value(QStringLiteral("text")).toString().left(kMaxText).trimmed();
            item.extra.insert(QStringLiteral("podcastId"), id);
            item.extra.insert(QStringLiteral("podcast"), name);
            track.podcastId = id;
            track.podcast = name;
            track.artist = name;
            break;
        }
    }
    const QJsonObject subtitle = row.value(QStringLiteral("subtitle")).toObject();
    if (track.artist.isEmpty()) {
        const ArtistSelection sel = collectArtists(segments(subtitle));
        if (sel.found) {
            track.artist = sel.text;
            track.artistId = sel.artistId;
            track.artists = sel.credits;
        }
    }
    for (const Segment &s : segments(subtitle)) {
        const QString text = s.text.trimmed();
        if (const qint64 plays = playCount(text); plays > 0) {
            item.extra.insert(QStringLiteral("plays"), double(plays));
            item.extra.insert(QStringLiteral("playsText"), text);
        } else if (s.ids.isEmpty() && !text.isEmpty() && descriptive(text)
                   && !item.extra.contains(QStringLiteral("date"))) {
            item.extra.insert(QStringLiteral("date"), text);
        }
    }

    const QJsonObject progress = row.value(QStringLiteral("playbackProgress")).toObject()
                                     .value(QStringLiteral("musicPlaybackProgressRenderer")).toObject();
    for (const Segment &s : segments(progress.value(QStringLiteral("durationText")).toObject())) {
        const QString text = s.text.trimmed();
        const double seconds = parseSpokenDuration(text) > 0 ? parseSpokenDuration(text) : parseDuration(text);
        if (seconds > 0) {
            track.durationSec = seconds;
            break;
        }
    }
    const int percent = progress.value(QStringLiteral("playbackProgressPercentage")).toInt();
    if (percent > 0 && percent <= 100)
        item.extra.insert(QStringLiteral("progress"), percent);
    if (const QString description = longText(row.value(QStringLiteral("description")), 2000); !description.isEmpty())
        item.extra.insert(QStringLiteral("description"), description);
    track.artworkUrl = artworkUrl(row);
    readMenu(row, item);
    item.valid = true;
    return item;
}

// Where a continuation token was found, which decides what it continues.
enum class Owner { Shelf, SectionList, Other };

Owner ownerOf(const QString &key)
{
    static const QSet<QString> shelves = {
        QStringLiteral("musicShelfRenderer"), QStringLiteral("musicPlaylistShelfRenderer"),
        QStringLiteral("musicShelfContinuation"), QStringLiteral("musicPlaylistShelfContinuation"),
        QStringLiteral("gridRenderer"), QStringLiteral("gridContinuation"),
        QStringLiteral("appendContinuationItemsAction"),
        // Radio/up-next queue (`next`): continues with more queue entries.
        QStringLiteral("playlistPanelRenderer"), QStringLiteral("playlistPanelContinuation")};
    if (shelves.contains(key))
        return Owner::Shelf;
    if (key == QLatin1String("sectionListRenderer") || key == QLatin1String("sectionListContinuation"))
        return Owner::SectionList;
    return Owner::Other;
}

struct Header {
    QString title;
    QString artist;
    QString artistId;
    QString artworkUrl;
    // Artist header facts (musicImmersiveHeaderRenderer / musicVisualHeaderRenderer).
    QString monthlyText; // display text, e.g. "71.4M monthly audience"
    QString monthlyLabel; // accessibility label, e.g. "71.4 million monthly audience"
    QString subscribersText;
    // Collection header facts (musicResponsiveHeaderRenderer).
    QString typeLabel; // "Album" | "Single" | "EP" | "Playlist"...
    int year = 0;
    int trackCount = 0;
    qint64 views = 0;
    qint64 likes = 0;
    QString likesText; // verbatim segment, e.g. "1.2K likes"
    QString durationText; // "1 hour, 1 minute"
    QString owner; // playlist owner display name
    QString ownerId; // UC... when the owner is a channel
    QJsonArray artists; // individual credits (artistCredits)
    // Account-action facts.
    bool editable = false; // owned playlist (musicEditablePlaylistDetailHeaderRenderer)
    QString privacy; // PRIVATE | UNLISTED | PUBLIC, editable playlists only
    QString description; // header description shelf runs, when present
    QString libraryTarget; // playlist id a library save/unsave targets
    int inLibrary = -1; // -1 unknown, 0/1 from the header save toggle
    QString channelId; // artist subscription target (differs from the browse id)
    int subscribed = -1; // -1 unknown, 0/1
    // Mix / shuffle targets ("Start mix", "Shuffle play", startRadioButton).
    WatchTargets watch;
    // Podcast facts: the show an episode page belongs to (strapline link),
    // the "Episodes for later" toggle, playback progress, spoken length.
    QString podcastId;
    QString podcast;
    int episodeSaved = -1; // -1 unknown, 0/1
    int progress = -1;
    double durationSec = 0;
    QString date; // episode header subtitle date ("May 18", "2h ago")
    bool found = false;
};

class Walker {
public:
    explicit Walker(QString kind) : _kind(std::move(kind)) {}

    struct Section {
        QString title;
        QJsonArray items;
        QJsonObject more; // "see all" destination {kind, id, params}, when offered
    };
    struct Token {
        QString value;
        Owner owner;
    };

    std::vector<Section> sections;
    std::vector<Token> tokens;
    std::vector<Item> items;
    std::vector<int> itemSections;
    Header header;
    bool tooLarge = false;
    // Home mood chips: [{title, params, selected, deselectParams?}].
    QJsonArray chips;
    // A description shelf outside the header (episode pages).
    QString descriptionShelf;

    void walk(const QJsonValue &value, int section, const QString &owner, int depth)
    {
        if (depth > kMaxRendererDepth || tooLarge)
            return;
        if (value.isArray()) {
            for (const QJsonValue &element : value.toArray())
                walk(element, section, owner, depth + 1);
            return;
        }
        if (!value.isObject())
            return;
        const QJsonObject object = value.toObject();
        for (const auto key : {"musicResponsiveListItemRenderer", "musicTwoRowItemRenderer",
                               "musicNavigationButtonRenderer", "playlistPanelVideoRenderer",
                               "musicMultiRowListItemRenderer"}) {
            const QJsonObject row = object.value(QLatin1String(key)).toObject();
            if (row.isEmpty())
                continue;
            Item item = std::strcmp(key, "musicNavigationButtonRenderer") == 0 ? parseNavigationButton(row)
                : std::strcmp(key, "playlistPanelVideoRenderer") == 0       ? parsePanelVideo(row)
                : std::strcmp(key, "musicMultiRowListItemRenderer") == 0    ? parseMultiRow(row)
                : parseRow(row, std::strcmp(key, "musicTwoRowItemRenderer") == 0);
            if (item.valid) {
                if (items.size() >= size_t(kMaxItemsPerPage)) {
                    tooLarge = true;
                    return;
                }
                items.push_back(std::move(item));
                itemSections.push_back(section < 0 ? defaultSection() : section);
            }
            return;
        }
        for (auto it = object.begin(); it != object.end(); ++it) {
            const QString key = it.key();
            if (key == QLatin1String("frameworkUpdates") || key == QLatin1String("responseContext")
                || key == QLatin1String("microformat") || key == QLatin1String("menu"))
                continue;
            if (isHeaderKey(key)) {
                readHeader(it.value().toObject());
                continue;
            }
            if (key == QLatin1String("chipCloudRenderer")) {
                readChips(it.value().toObject());
                continue;
            }
            if (key == QLatin1String("musicDescriptionShelfRenderer")) {
                if (descriptionShelf.isEmpty())
                    descriptionShelf = longText(it.value().toObject().value(QStringLiteral("description")), 8000);
                continue;
            }
            if (key == QLatin1String("continuations")) {
                for (const QJsonValue &c : it.value().toArray()) {
                    const QJsonObject o = c.toObject();
                    for (const auto shape : {"nextContinuationData", "nextRadioContinuationData"})
                        addToken(o.value(QLatin1String(shape)).toObject()
                                     .value(QStringLiteral("continuation")).toString(), owner);
                    // The playlist "Suggestions" shelf refreshes with a
                    // reload token instead of continuing.
                    if (_kind == QLatin1String("playlistSuggestions"))
                        addToken(o.value(QStringLiteral("reloadContinuationData")).toObject()
                                     .value(QStringLiteral("continuation")).toString(), owner);
                }
                continue;
            }
            if (key == QLatin1String("continuationItemRenderer")) {
                addToken(it.value().toObject().value(QStringLiteral("continuationEndpoint")).toObject()
                             .value(QStringLiteral("continuationCommand")).toObject()
                             .value(QStringLiteral("token")).toString(), owner);
                continue;
            }
            int childSection = section;
            if (isShelfKey(key)) {
                const QJsonObject shelf = it.value().toObject();
                sections.push_back({shelfTitle(shelf), {}, shelfMore(shelf)});
                childSection = int(sections.size()) - 1;
                if (key == QLatin1String("musicCardShelfRenderer"))
                    addTopResult(shelf, childSection);
            }
            const bool renderer = key.endsWith(QLatin1String("Renderer"))
                || key.endsWith(QLatin1String("Continuation"))
                || key.endsWith(QLatin1String("Action"));
            walk(it.value(), childSection, renderer ? key : owner, depth + 1);
        }
    }

private:
    QString _kind;
    int _default = -1;

    int defaultSection()
    {
        if (_default < 0) {
            sections.push_back({QString(), {}, {}});
            _default = int(sections.size()) - 1;
        }
        return _default;
    }

    // The unfiltered-search "Top result" card is itself the best match
    // (an artist, album, playlist or song: its title links it, onTap
    // opens it); its contents are only that entity's top songs. Without
    // this the exact match was lost: YouTube leaves it out of the
    // Artists/Albums shelves below because the card already shows it
    // (live "lil tecca", 2026-12-14). Emitted first in the card's own
    // section, marked topResult.
    void addTopResult(const QJsonObject &card, int section)
    {
        QJsonObject row = card;
        if (!row.contains(QStringLiteral("navigationEndpoint")))
            row.insert(QStringLiteral("navigationEndpoint"), card.value(QStringLiteral("onTap")));
        Item item = parseRow(row, true);
        if (!item.valid || item.track.id.isEmpty() || items.size() >= size_t(kMaxItemsPerPage))
            return;
        item.extra.insert(QStringLiteral("topResult"), true);
        items.push_back(std::move(item));
        itemSections.push_back(section);
    }

    void addToken(const QString &token, const QString &owner)
    {
        if (!token.isEmpty() && token.size() <= kMaxTokenLength && tokens.size() < 64)
            tokens.push_back({token, ownerOf(owner)});
    }

    // Home mood chips ("Podcasts", "Relax", "Energize",...): each chip
    // re-browses FEmusic_home with its own params; a selected chip's
    // onDeselectedCommand leads back. Chips that open anything else
    // (podcast sort popups, section reloads) are not home filters.
    void readChips(const QJsonObject &cloud)
    {
        for (const QJsonValue &value : cloud.value(QStringLiteral("chips")).toArray()) {
            const QJsonObject chip = value.toObject().value(QStringLiteral("chipCloudChipRenderer")).toObject();
            const QJsonObject browse = chip.value(QStringLiteral("navigationEndpoint")).toObject()
                                           .value(QStringLiteral("browseEndpoint")).toObject();
            const QString title = runsText(chip.value(QStringLiteral("text"))).trimmed();
            const QString params = browse.value(QStringLiteral("params")).toString();
            if (title.isEmpty() || browse.value(QStringLiteral("browseId")).toString() != QLatin1String(kHomeBrowseId)
                || params.isEmpty() || params.size() > 1024 || chips.size() >= 32)
                continue;
            QJsonObject out{{QStringLiteral("title"), title},
                            {QStringLiteral("params"), params},
                            {QStringLiteral("selected"), chip.value(QStringLiteral("isSelected")).toBool()}};
            const QJsonObject back = chip.value(QStringLiteral("onDeselectedCommand")).toObject()
                                         .value(QStringLiteral("browseEndpoint")).toObject();
            const QString backParams = back.value(QStringLiteral("params")).toString();
            if (back.value(QStringLiteral("browseId")).toString() == QLatin1String(kHomeBrowseId)
                && !backParams.isEmpty() && backParams.size() <= 1024)
                out.insert(QStringLiteral("deselectParams"), backParams);
            chips.append(out);
        }
    }

    static bool isShelfKey(const QString &key)
    {
        // musicCardShelfRenderer is the unfiltered-search "Top result"
        // shelf: without it those items would land in an unnamed
        // section (which the provider then misnames "Songs").
        return key == QLatin1String("musicShelfRenderer")
            || key == QLatin1String("musicPlaylistShelfRenderer")
            || key == QLatin1String("musicCarouselShelfRenderer")
            || key == QLatin1String("musicCardShelfRenderer")
            || key == QLatin1String("gridRenderer")
            || key == QLatin1String("playlistPanelRenderer");
    }

    // A shelf's "see all" destination: the carousel header's
    // moreContentButton, or a list shelf's bottomEndpoint (e.g. an
    // artist's "Top songs" -> the full songs playlist). Only browseable
    // targets are exposed: VL playlists and FEmusic_/MPAD pages (with
    // their opaque params).
    static QJsonObject shelfMore(const QJsonObject &shelf)
    {
        QJsonObject endpoint = shelf.value(QStringLiteral("bottomEndpoint")).toObject();
        if (endpoint.isEmpty()) {
            const QJsonObject header = shelf.value(QStringLiteral("header")).toObject();
            for (auto it = header.begin(); it != header.end() && endpoint.isEmpty(); ++it)
                endpoint = it.value().toObject().value(QStringLiteral("moreContentButton")).toObject()
                               .value(QStringLiteral("buttonRenderer")).toObject()
                               .value(QStringLiteral("navigationEndpoint")).toObject();
        }
        const QString id = browseIdOf(endpoint);
        if (isPlaylistId(id))
            return {{QStringLiteral("kind"), QStringLiteral("playlist")}, {QStringLiteral("id"), id}};
        if (isPageId(id) || (isArtistId(id) && !browseParamsOf(endpoint).isEmpty()))
            return {{QStringLiteral("kind"), QStringLiteral("page")}, {QStringLiteral("id"), id},
                    {QStringLiteral("params"), browseParamsOf(endpoint)}};
        return {};
    }

    // Library save toggle and its target, and the artist subscription
    // state, from the header's buttons (bounded recursive scan).
    void readAccountFacts(const QJsonObject &renderer)
    {
        std::function<void(const QJsonValue &, int)> scan = [&](const QJsonValue &v, int depth) {
            if (depth > 12)
                return;
            if (v.isArray()) {
                for (const QJsonValue &x : v.toArray())
                    scan(x, depth + 1);
                return;
            }
            const QJsonObject o = v.toObject();
            if (o.isEmpty())
                return;
            const QJsonObject toggle = o.value(QStringLiteral("toggleButtonRenderer")).toObject();
            if (!toggle.isEmpty()) {
                const QString icon = toggle.value(QStringLiteral("defaultIcon")).toObject()
                                         .value(QStringLiteral("iconType")).toString();
                if (icon.contains(QLatin1String("BOOKMARK")) || icon.contains(QLatin1String("LIBRARY")))
                    header.inLibrary = toggle.value(QStringLiteral("isToggled")).toBool() ? 1 : 0;
                // "Episodes for later": a playlistEditEndpoint on SE on
                // either side of the toggle (episode page header).
                for (const char *side : {"defaultServiceEndpoint", "toggledServiceEndpoint"}) {
                    if (toggle.value(QLatin1String(side)).toObject().value(QStringLiteral("playlistEditEndpoint")).toObject()
                            .value(QStringLiteral("playlistId")).toString() == QLatin1String(kSavedEpisodesPlaylist))
                        header.episodeSaved = toggle.value(QStringLiteral("isToggled")).toBool() ? 1 : 0;
                }
            }
            for (const char *key : {"navigationEndpoint", "playNavigationEndpoint", "command"})
                noteWatchTarget(o.value(QLatin1String(key)).toObject(), header.watch);
            const QJsonObject like = o.value(QStringLiteral("likeEndpoint")).toObject();
            const QString likeTarget = like.value(QStringLiteral("target")).toObject()
                                           .value(QStringLiteral("playlistId")).toString();
            if (!likeTarget.isEmpty() && header.libraryTarget.isEmpty() && likeTarget.size() <= 128)
                header.libraryTarget = likeTarget;
            for (const char *watch : {"watchPlaylistEndpoint", "watchEndpoint"}) {
                const QString pid = o.value(QLatin1String(watch)).toObject()
                                        .value(QStringLiteral("playlistId")).toString();
                // Album audio playlists: the Play button's OLAK id.
                if (pid.startsWith(QLatin1String("OLAK")) && header.libraryTarget.isEmpty() && pid.size() <= 128)
                    header.libraryTarget = pid;
            }
            const QJsonObject sub = o.value(QStringLiteral("subscribeButtonRenderer")).toObject();
            if (!sub.isEmpty()) {
                const QString channel = sub.value(QStringLiteral("channelId")).toString();
                if (isArtistId(channel) && channel.size() <= 64)
                    header.channelId = channel;
                if (sub.contains(QStringLiteral("subscribed")))
                    header.subscribed = sub.value(QStringLiteral("subscribed")).toBool() ? 1 : 0;
            }
            for (auto it = o.begin(); it != o.end(); ++it) {
                if (it.key() != QLatin1String("toggleButtonRenderer") && it.key() != QLatin1String("subscribeButtonRenderer"))
                    scan(it.value(), depth + 1);
            }
        };
        for (const char *key : {"buttons", "subscriptionButton", "startRadioButton", "playButton"})
            scan(renderer.value(QLatin1String(key)), 0);
    }

    static bool isHeaderKey(const QString &key)
    {
        return key == QLatin1String("musicImmersiveHeaderRenderer")
            || key == QLatin1String("musicVisualHeaderRenderer")
            || key == QLatin1String("musicResponsiveHeaderRenderer")
            || key == QLatin1String("musicDetailHeaderRenderer")
            || key == QLatin1String("musicHeaderRenderer")
            || key == QLatin1String("musicEditablePlaylistDetailHeaderRenderer");
    }

    static QString shelfTitle(const QJsonObject &shelf)
    {
        QString title = runsText(shelf.value(QStringLiteral("title")));
        const QJsonObject header = shelf.value(QStringLiteral("header")).toObject();
        if (title.isEmpty())
            title = runsText(header.value(QStringLiteral("title")));
        if (title.isEmpty()) {
            // musicCarouselShelfRenderer / musicCardShelfRenderer carry
            // the title one renderer dee, under the shelf header.
            for (auto it = header.begin(); it != header.end() && title.isEmpty(); ++it)
                title = runsText(it.value().toObject().value(QStringLiteral("title")));
        }
        if (title.isEmpty()) {
            // Some carousel headers carry only a strapline instead of
            // a title (ytmusicapi parsers/browsing.py falls back the
            // same way); it is the section's real heading text.
            for (auto it = header.begin(); it != header.end() && title.isEmpty(); ++it)
                title = runsText(it.value().toObject().value(QStringLiteral("strapline")));
        }
        return title.trimmed();
    }

    void readHeader(const QJsonObject &renderer)
    {
        if (header.found || renderer.isEmpty())
            return;
        // The editable playlist header (signed in, owned playlist) wraps
        // the real one and carries the privacy setting.
        if (renderer.contains(QStringLiteral("editHeader"))) {
            header.editable = true;
            const QString privacy = renderer.value(QStringLiteral("editHeader")).toObject()
                                        .value(QStringLiteral("musicPlaylistEditHeaderRenderer")).toObject()
                                        .value(QStringLiteral("privacy")).toString();
            if (privacy == QLatin1String("PRIVATE") || privacy == QLatin1String("UNLISTED")
                || privacy == QLatin1String("PUBLIC"))
                header.privacy = privacy;
        }
        const QJsonObject inner = renderer.value(QStringLiteral("header")).toObject();
        for (auto it = inner.begin(); it != inner.end(); ++it) {
            if (isHeaderKey(it.key())) {
                readHeader(it.value().toObject());
                return;
            }
        }
        header.found = true;
        readAccountFacts(renderer);
        header.title = runsText(renderer.value(QStringLiteral("title"))).trimmed();
        // Description shelf under the subtitle (owned playlists carry
        // the editable text there): runs joined verbatim.
        // Podcast headers use musicDescriptionShelfRenderer.
        const QJsonObject descriptionShelf = renderer.value(QStringLiteral("description")).toObject();
        for (const char *shelfKey : {"descriptionShelfRenderer", "musicDescriptionShelfRenderer"}) {
            if (header.description.isEmpty())
                header.description = longText(descriptionShelf.value(QLatin1String(shelfKey)).toObject()
                                                  .value(QStringLiteral("description")), 5000);
        }
        // Episode pages: the strapline links the show.
        for (const QJsonValue &value : renderer.value(QStringLiteral("straplineTextOne")).toObject()
                                           .value(QStringLiteral("runs")).toArray()) {
            const QJsonObject run = value.toObject();
            const QString id = browseIdOf(run.value(QStringLiteral("navigationEndpoint")).toObject());
            if (isPodcastId(id) && header.podcastId.isEmpty()) {
                header.podcastId = id;
                header.podcast = run.value(QStringLiteral("text")).toString().left(kMaxText).trimmed();
            }
        }
        const QJsonObject progress = renderer.value(QStringLiteral("progress")).toObject()
                                         .value(QStringLiteral("musicPlaybackProgressRenderer")).toObject();
        if (!progress.isEmpty()) {
            header.progress = qBound(0, progress.value(QStringLiteral("playbackProgressPercentage")).toInt(), 100);
            for (const Segment &s : segments(progress.value(QStringLiteral("durationText")).toObject())) {
                if (const double seconds = parseSpokenDuration(s.text); seconds > 0) {
                    header.durationSec = seconds;
                    break;
                }
            }
        }
        header.artworkUrl = artworkUrl(renderer);
        // "Album • 2001" / "Playlist • 2026"
        static const QRegularExpression yearPattern(QStringLiteral("^[12][0-9]{3}$"));
        for (const Segment &s : segments(renderer.value(QStringLiteral("subtitle")).toObject())) {
            if (yearPattern.match(s.text).hasMatch())
                header.year = s.text.toInt();
            else if (const qint64 views = playCount(s.text); views > 0)
                header.views = views;
            else if (header.typeLabel.isEmpty() && s.ids.isEmpty() && descriptive(s.text)
                     && !s.text.contains(QLatin1String("ago")) && !s.text.contains(QLatin1Char(' ')))
                header.typeLabel = s.text;
            else if (header.date.isEmpty() && s.ids.isEmpty() && descriptive(s.text))
                header.date = s.text.trimmed();
        }
        // "14 songs • 1 hour, 1 minute" / "485 views • 55 tracks • 3 hours, 3 minutes"
        static const QRegularExpression countPattern(QStringLiteral("^([0-9][0-9,]*)\\s+(songs?|tracks?|episodes?)$"),
                                                     QRegularExpression::CaseInsensitiveOption);
        static const QRegularExpression likesPattern(
            QStringLiteral("^([0-9][0-9.,]*\\s*[KMB]?)\\s+likes?$"),
            QRegularExpression::CaseInsensitiveOption);
        for (const Segment &s : segments(renderer.value(QStringLiteral("secondSubtitle")).toObject())) {
            if (const auto m = countPattern.match(s.text); m.hasMatch())
                header.trackCount = m.captured(1).remove(QLatin1Char(',')).toInt();
            else if (const qint64 views = playCount(s.text); views > 0)
                header.views = views;
            else if (const auto lm = likesPattern.match(s.text); lm.hasMatch()) {
                header.likes = parseAudienceCount(lm.captured(1));
                header.likesText = s.text.trimmed();
            } else if (s.text.contains(QLatin1String("hour")) || s.text.contains(QLatin1String("minute"))
                     || s.text.contains(QLatin1String("second")))
                header.durationText = s.text;
        }
        const QJsonObject avatars = renderer.value(QStringLiteral("facepile")).toObject()
                                        .value(QStringLiteral("avatarStackViewModel")).toObject();
        header.owner = avatars.value(QStringLiteral("text")).toObject()
                           .value(QStringLiteral("content")).toString().left(kMaxText).trimmed();
        const QString ownerId = avatars.value(QStringLiteral("rendererContext")).toObject()
                                    .value(QStringLiteral("commandContext")).toObject()
                                    .value(QStringLiteral("onTap")).toObject()
                                    .value(QStringLiteral("innertubeCommand")).toObject()
                                    .value(QStringLiteral("browseEndpoint")).toObject()
                                    .value(QStringLiteral("browseId")).toString();
        if (isArtistId(ownerId))
            header.ownerId = ownerId.left(256);
        const QJsonObject monthly = renderer.value(QStringLiteral("monthlyListenerCount")).toObject();
        header.monthlyText = runsText(monthly).trimmed();
        header.monthlyLabel = monthly.value(QStringLiteral("accessibility")).toObject()
                                  .value(QStringLiteral("accessibilityData")).toObject()
                                  .value(QStringLiteral("label")).toString().left(kMaxText);
        header.subscribersText = runsText(renderer.value(QStringLiteral("subscriptionButton")).toObject()
                                              .value(QStringLiteral("subscribeButtonRenderer")).toObject()
                                              .value(QStringLiteral("subscriberCountText"))).trimmed();
        for (const auto key : {"straplineTextOne", "subtitle"}) {
            for (const Segment &s : segments(renderer.value(QLatin1String(key)).toObject())) {
                const auto artist = std::find_if(s.ids.cbegin(), s.ids.cend(), isArtistId);
                if (artist != s.ids.cend()) {
                    header.artist = s.text;
                    header.artistId = *artist;
                    header.artists = artistCredits(s);
                    return;
                }
            }
        }
        // The synthetic fixture header and older album headers name the
        // artist in an unlinked subtitle.
        for (const Segment &s : segments(renderer.value(QStringLiteral("subtitle")).toObject())) {
            if (!descriptive(s.text)) {
                header.artist = s.text;
                return;
            }
        }
    }
};

// Which token continues this page's own items:
// home - the section list (more shelves);
// search - the results shelf (more results of the filter);
// an unfiltered search has no single results shelf,
// so its section-list token (the fallback below)
// continues it into more shelves;
// album/playlist - the member shelf only. A playlist page's section
// list continues into "Related playlists", which
// are not members (live-observed), so it is never
// used: that would mix foreign items into the
// collection and end its enumeration early;
// artist - none (the page is complete; "see all" lists
// need their own browse params).
// Tokens found outside any recognized container (minimal or legacy
// shapes) are a fallback for every kind but home/artist preferences.
QString continuationPolicy(const QString &kind, const std::vector<Walker::Token> &tokens)
{
    if (kind == QLatin1String("artist"))
        return {};
    // home and generic pages (explore, moods, categories) continue with
    // more shelves; everything else continues its own item shelf.
    const bool shelves = kind == QLatin1String("home") || kind == QLatin1String("page");
    const Owner preferred = shelves ? Owner::SectionList : Owner::Shelf;
    for (const auto &token : tokens) {
        if (token.owner == preferred)
            return token.value;
    }
    // Collections and the radio queue never fall back to a foreign token:
    // a playlist's section list leads to related playlists, and a watch
    // page carries tokens for unrelated tabs.
    if (kind == QLatin1String("episode") || kind == QLatin1String("credits"))
        return {};
    const bool collection = kind == QLatin1String("album") || kind == QLatin1String("playlist")
        || kind == QLatin1String("radio") || kind == QLatin1String("podcast")
        || kind == QLatin1String("playlistSuggestions");
    for (const auto &token : tokens) {
        if (token.owner == Owner::Other || (!collection && token.owner != preferred))
            return token.value;
    }
    return {};
}

} // namespace

ProviderError classifyTransport(const QString &error, int httpStatus, int networkError)
{
    const auto make = [](const char *code, const char *message, bool retryable) {
        return ProviderError::make(QString::fromLatin1(code), QString::fromLatin1(message),
                                   QStringLiteral("request"), retryable);
    };
    if (error == QLatin1String("timeout"))
        return make("timeout", "YouTube Music did not answer in time.", true);
    if (error == QLatin1String("too-large"))
        return make("response-too-large", "The YouTube Music response exceeded its size limit.", false);
    if (error == QLatin1String("queue-full"))
        return make("busy", "Too many network requests are already pending.", true);
    if (error == QLatin1String("invalid-url"))
        return make("provider-integration-unsupported", "The configured provider address is invalid.", false);
    if (httpStatus == 429)
        return make("rate-limited", "YouTube Music is limiting requests; try again later.", true);
    if (httpStatus >= 500)
        return make("provider-unavailable", "YouTube Music is temporarily unavailable.", true);
    if (httpStatus == 401 || httpStatus == 403)
        return make("provider-access-denied", "YouTube Music refused this anonymous request.", false);
    if (httpStatus == 404 || httpStatus == 410)
        return make("content-unavailable", "This YouTube Music page is not available.", false);
    if (httpStatus >= 400)
        return make("provider-request-rejected",
                    "YouTube Music rejected the request; the client interface may have changed.", false);
    if (httpStatus >= 300)
        return make("provider-response-incompatible", "YouTube Music answered with an unexpected redirect.", false);
    switch (QNetworkReply::NetworkError(networkError)) {
    case QNetworkReply::HostNotFoundError:
        return make("dns-failure", "The YouTube Music host name could not be resolved.", true);
    case QNetworkReply::SslHandshakeFailedError:
        return make("tls-failure", "A secure connection to YouTube Music could not be verified.", false);
    case QNetworkReply::TimeoutError:
        return make("timeout", "YouTube Music did not answer in time.", true);
    default:
        break;
    }
    return make("network-unavailable", "YouTube Music could not be reached.", true);
}

ProviderError incompatibleResponse()
{
    return ProviderError::make(QStringLiteral("provider-response-incompatible"),
                               QStringLiteral("YouTube Music returned a response this version cannot read."),
                               QStringLiteral("request"), false);
}

double parseDuration(const QString &text)
{
    const QStringList parts = text.trimmed().split(QLatin1Char(':'));
    if (parts.size() < 2 || parts.size() > 3)
        return 0;
    int seconds = 0;
    for (qsizetype i = 0; i < parts.size(); ++i) {
        bool ok = false;
        const int value = parts.at(i).toInt(&ok);
        if (!ok || value < 0 || value > 999 || (i > 0 && (value > 59 || parts.at(i).size() != 2)))
            return 0;
        seconds = seconds * 60 + value;
    }
    return seconds > 0 && seconds <= 7 * 86400 ? seconds : 0;
}

double parseSpokenDuration(const QString &text)
{
    // "1 hr 7 min", "51 min", "2 hours", "45 sec" (each unit at most once,
    // in order). "34 min left" is a remainder, not a length: no match.
    static const QRegularExpression pattern(
        QStringLiteral("^(?:(\\d{1,3})\\s*(?:h|hr|hrs|hours?))?\\s*(?:(\\d{1,4})\\s*(?:min|mins|minutes?))?"
                       "\\s*(?:(\\d{1,5})\\s*(?:s|sec|secs|seconds?))?$"),
        QRegularExpression::CaseInsensitiveOption);
    const QString trimmed = text.trimmed();
    if (trimmed.isEmpty())
        return 0;
    const QRegularExpressionMatch m = pattern.match(trimmed);
    if (!m.hasMatch())
        return 0;
    const double seconds = m.captured(1).toInt() * 3600.0 + m.captured(2).toInt() * 60.0 + m.captured(3).toInt();
    return seconds > 0 && seconds <= 7 * 86400 ? seconds : 0;
}

QString playlistSectionContinuation(const QJsonObject &root)
{
    // Current shape: twoColumnBrowseResultsRenderer.secondaryContents;
    // older single-column pages keep it under the first tab.
    const QJsonObject contents = root.value(QStringLiteral("contents")).toObject();
    QJsonObject list = contents.value(QStringLiteral("twoColumnBrowseResultsRenderer")).toObject()
                           .value(QStringLiteral("secondaryContents")).toObject()
                           .value(QStringLiteral("sectionListRenderer")).toObject();
    if (list.isEmpty())
        list = contents.value(QStringLiteral("singleColumnBrowseResultsRenderer")).toObject()
                   .value(QStringLiteral("tabs")).toArray().at(0).toObject()
                   .value(QStringLiteral("tabRenderer")).toObject()
                   .value(QStringLiteral("content")).toObject()
                   .value(QStringLiteral("sectionListRenderer")).toObject();
    for (const QJsonValue &c : list.value(QStringLiteral("continuations")).toArray()) {
        const QString token = c.toObject().value(QStringLiteral("nextContinuationData")).toObject()
                                  .value(QStringLiteral("continuation")).toString();
        if (!token.isEmpty() && token.size() <= kMaxTokenLength)
            return token;
    }
    // 2025+ shape: a trailing continuationItemRenderer in the list.
    const QJsonArray items = list.value(QStringLiteral("contents")).toArray();
    if (!items.isEmpty()) {
        const QString token = items.last().toObject().value(QStringLiteral("continuationItemRenderer")).toObject()
                                  .value(QStringLiteral("continuationEndpoint")).toObject()
                                  .value(QStringLiteral("continuationCommand")).toObject()
                                  .value(QStringLiteral("token")).toString();
        if (!token.isEmpty() && token.size() <= kMaxTokenLength)
            return token;
    }
    return {};
}

namespace {

// Song credits (browse MPTC…, live-verified 2026-12-14): not a page but
// a dialog action, onResponseReceivedActions[].openPopupAction.popup.
// dismissableDialogRenderer {title, sections[].dismissableDialog-
// ContentSectionRenderer {title, subtitle runs (names, separators)},
// metadata: the song as a musicMultiRowListItemRenderer}.
// Result: title, info {track, credits:[{title, names:[string]}]}.
Page parseCredits(const QJsonObject &root)
{
    Page page;
    QJsonObject dialog;
    for (const QJsonValue &action : root.value(QStringLiteral("onResponseReceivedActions")).toArray()) {
        dialog = action.toObject().value(QStringLiteral("openPopupAction")).toObject()
                     .value(QStringLiteral("popup")).toObject()
                     .value(QStringLiteral("dismissableDialogRenderer")).toObject();
        if (!dialog.isEmpty())
            break;
    }
    if (dialog.isEmpty())
        return page;
    page.recognized = true;
    page.title = runsText(dialog.value(QStringLiteral("title"))).trimmed();
    if (page.title.isEmpty())
        page.title = dialog.value(QStringLiteral("title")).toString().left(kMaxText).trimmed();
    QJsonArray credits;
    for (const QJsonValue &value : dialog.value(QStringLiteral("sections")).toArray()) {
        const QJsonObject section = value.toObject().value(QStringLiteral("dismissableDialogContentSectionRenderer")).toObject();
        const QString title = runsText(section.value(QStringLiteral("title"))).trimmed();
        QJsonArray names;
        for (const QJsonValue &run : section.value(QStringLiteral("subtitle")).toObject()
                                         .value(QStringLiteral("runs")).toArray()) {
            const QString name = run.toObject().value(QStringLiteral("text")).toString().left(kMaxText).trimmed();
            // Runs alternate names and separators (", " / " • " / "\n").
            if (!name.isEmpty() && name != QLatin1String(",") && name != QStringLiteral("•") && names.size() < 64)
                names.append(name);
        }
        if (!title.isEmpty() && !names.isEmpty() && credits.size() < 32)
            credits.append(QJsonObject{{QStringLiteral("title"), title}, {QStringLiteral("names"), names}});
    }
    QJsonObject info{{QStringLiteral("credits"), credits}};
    const Item song = parseMultiRow(dialog.value(QStringLiteral("metadata")).toObject()
                                        .value(QStringLiteral("musicMultiRowListItemRenderer")).toObject());
    if (song.valid) {
        Track track = song.track;
        ensureCredits(track);
        QJsonObject json = track.toJson();
        for (auto it = song.extra.constBegin(); it != song.extra.constEnd(); ++it) {
            if (it.key() != QLatin1String("description")) // "Lyrics not available" here
                json.insert(it.key(), it.value());
        }
        info.insert(QStringLiteral("track"), json);
    }
    page.info = info;
    return page;
}

} // namespace

Page parsePage(const QString &kind, const QString &browseId, const QJsonObject &root)
{
    if (kind == QLatin1String("credits"))
        return parseCredits(root);
    Page page;
    page.recognized = root.contains(QStringLiteral("contents"))
        || root.contains(QStringLiteral("continuationContents"))
        || root.contains(QStringLiteral("onResponseReceivedActions"));
    // Auto-generated episode lists ("New episodes" VLRDPN, "Episodes for
    // later" VLSE) with nothing in them answer with no page structure at
    // all, only responseContext/microformat (live VLRDPN with no
    // subscribed shows, 2026-12-14): an empty list, not an unreadable
    // response. Scoped to these two library surfaces so a broken
    // response elsewhere is still reported.
    if (!page.recognized && kind == QLatin1String("library")
        && (browseId == QLatin1String("newEpisodes") || browseId == QLatin1String("episodes"))
        && root.contains(QStringLiteral("responseContext"))) {
        page.recognized = true;
        return page;
    }
    if (!page.recognized)
        return page;

    Walker walker(kind);
    walker.walk(root, -1, QString(), 0);
    if (walker.tooLarge) {
        page.tooLarge = true;
        return page;
    }
    const Header &header = walker.header;
    page.title = header.title;

    const bool album = kind == QLatin1String("album");
    const bool artistPage = kind == QLatin1String("artist");
    const bool podcast = kind == QLatin1String("podcast");
    const bool suggestions = kind == QLatin1String("playlistSuggestions");
    for (size_t i = 0; i < walker.items.size(); ++i) {
        Item &item = walker.items[i];
        Track &track = item.track;
        // Suggestions are songs to add; a related-playlists carousel
        // (someone else's playlist) is not a suggestion.
        if (suggestions && track.kind != QLatin1String("track"))
            continue;
        // Show pages: episode rows name neither the show nor its artwork
        // fallback; the header owns both.
        if (podcast && track.kind == QLatin1String("track")) {
            if (!item.extra.contains(QStringLiteral("podcastId")) && isPodcastId(browseId)) {
                item.extra.insert(QStringLiteral("podcastId"), browseId.left(256));
                item.extra.insert(QStringLiteral("podcast"), header.title);
            }
            if (track.artist.isEmpty())
                track.artist = header.title;
            if (track.artworkUrl.isEmpty())
                track.artworkUrl = header.artworkUrl;
        }
        // Album rows carry neither artist, album nor artwork: the page
        // header owns them. Artist-page album tiles name only a year.
        if (album && track.kind == QLatin1String("track")) {
            if (track.artist.isEmpty()) {
                track.artist = header.artist;
                track.artistId = header.artistId;
                track.artists = header.artists;
            }
            if (track.album.isEmpty()) {
                track.album = header.title;
                if (isAlbumId(browseId))
                    track.albumId = browseId.left(256);
            }
            if (track.artworkUrl.isEmpty())
                track.artworkUrl = header.artworkUrl;
        } else if (artistPage && track.artist.isEmpty() && track.kind != QLatin1String("artist")
                   && track.kind != QLatin1String("playlist")) {
            track.artist = header.title;
            if (isArtistId(browseId))
                track.artistId = browseId.left(256);
        }
        ensureCredits(track);
        QJsonObject json = track.toJson();
        for (auto it = item.extra.constBegin(); it != item.extra.constEnd(); ++it) {
            // History-removal tokens only mean something on history pages;
            // elsewhere a feedback item is "Not interested" and is dropped.
            if (it.key() == QLatin1String("feedbackToken") && kind != QLatin1String("history"))
                continue;
            json.insert(it.key(), it.value());
        }
        if (!item.playable && track.kind == QLatin1String("track")) {
            json.insert(QStringLiteral("playable"), false);
            if (!item.unavailableReason.isEmpty())
                json.insert(QStringLiteral("unavailableReason"), item.unavailableReason);
        }
        walker.sections[size_t(walker.itemSections[i])].items.append(json);
    }
    for (const auto &section : walker.sections) {
        if (section.items.isEmpty())
            continue;
        QString title = section.title;
        // Search shelves arrive untitled in live responses (typed
        // shelves carry no header title runs); derive the heading
        // from the section's homogeneous item kinds so the UI can
        // label its sections. Mixed sections stay untitled.
        if (title.isEmpty() && (kind == QLatin1String("search")
                                || kind == QLatin1String("page"))) {
            QString derivedKind;
            bool allVideo = true;
            bool mixed = false;
            for (const QJsonValue &itemRef : section.items) {
                const QJsonObject item = itemRef.toObject();
                const QString k = item.value(QStringLiteral("kind"))
                                      .toString(QStringLiteral("track"));
                if (k != QLatin1String("track")) {
                    if (!derivedKind.isEmpty() && derivedKind != k) { mixed = true; break; }
                    derivedKind = k;
                } else {
                    if (item.value(QStringLiteral("itemType")).toString()
                        != QLatin1String("video"))
                        allVideo = false;
                    if (!derivedKind.isEmpty() && derivedKind != QLatin1String("track")) { mixed = true; break; }
                    derivedKind = QStringLiteral("track");
                }
            }
            if (!mixed) {
                // A grid of mood/category tiles names its section
                // after the destination list itself.
                bool allMoods = derivedKind == QLatin1String("page")
                    && !section.items.isEmpty();
                for (const QJsonValue &itemRef : section.items) {
                    const QJsonObject item = itemRef.toObject();
                    if (item.value(QStringLiteral("id")).toString()
                        != QLatin1String("FEmusic_moods_and_genres_category")) {
                        allMoods = false;
                        break;
                    }
                }
                if (allMoods)
                    title = QStringLiteral("Moods & genres");
                else if (derivedKind == QLatin1String("artist"))
                    title = QStringLiteral("Artists");
                else if (derivedKind == QLatin1String("album"))
                    title = QStringLiteral("Albums");
                else if (derivedKind == QLatin1String("playlist"))
                    title = QStringLiteral("Playlists");
                else if (derivedKind == QLatin1String("track"))
                    title = allVideo ? QStringLiteral("Videos") : QStringLiteral("Songs");
            }
        }
        if (title.isEmpty() && suggestions)
            title = QStringLiteral("Suggestions");
        QJsonObject out{{QStringLiteral("title"), title}, {QStringLiteral("items"), section.items}};
        if (!section.more.isEmpty())
            out.insert(QStringLiteral("more"), section.more);
        page.sections.append(out);
    }
    page.continuation = continuationPolicy(kind, walker.tokens);
    if (kind == QLatin1String("album") || kind == QLatin1String("playlist")) {
        // Collection facts, all from the one browse response.
        QJsonObject info;
        const auto put = [&info](const char *key, const QJsonValue &value, bool present) {
            if (present)
                info.insert(QLatin1String(key), value);
        };
        put("type", header.typeLabel.toLower(), !header.typeLabel.isEmpty());
        put("year", header.year, header.year > 0);
        put("trackCount", header.trackCount, header.trackCount > 0);
        put("views", double(header.views), header.views > 0);
        put("likes", double(header.likes), header.likes > 0);
        put("likesText", header.likesText, !header.likesText.isEmpty());
        put("durationText", header.durationText, !header.durationText.isEmpty());
        put("owner", header.owner, !header.owner.isEmpty());
        put("ownerId", header.ownerId, !header.ownerId.isEmpty());
        put("artist", header.artist, !header.artist.isEmpty());
        put("artistId", header.artistId, !header.artistId.isEmpty());
        put("artists", header.artists, header.artists.size() > 0);
        put("artworkUrl", header.artworkUrl, !header.artworkUrl.isEmpty());
        // Account-action facts: what a library save targets and
        // whether the signed-in user may edit this playlist.
        QString libraryTarget = header.libraryTarget;
        if (libraryTarget.isEmpty() && kind == QLatin1String("playlist") && browseId.startsWith(QLatin1String("VL")))
            libraryTarget = browseId.mid(2);
        put("libraryTarget", libraryTarget, !libraryTarget.isEmpty());
        put("inLibrary", header.inLibrary == 1, header.inLibrary >= 0);
        put("editable", true, header.editable);
        put("privacy", header.privacy.toLower(), !header.privacy.isEmpty());
        put("description", header.description, !header.description.isEmpty());
        // "Start mix" / "Shuffle play" targets. Without a header button the
        // web client's own composition applies: RDAMPL + the playlist id
        // (an album's audio playlist), and the plain id with shuffle params.
        QString radioId = header.watch.radioId;
        QString shuffleId = header.watch.shuffleId;
        QString shuffleParams = header.watch.shuffleParams;
        const QString listId = kind == QLatin1String("playlist") && browseId.startsWith(QLatin1String("VL"))
            ? browseId.mid(2)
            : header.libraryTarget.startsWith(QLatin1String("OLAK")) ? header.libraryTarget
                                                                    : QString();
        if (radioId.isEmpty() && !listId.isEmpty() && listId != QLatin1String("LM") && !listId.startsWith(QLatin1String("RD")))
            radioId = QStringLiteral("RDAMPL") + listId;
        if (shuffleId.isEmpty() && !listId.isEmpty()) {
            shuffleId = listId;
            shuffleParams = QLatin1String(kShuffleParams);
        }
        put("radioId", radioId.left(256), !radioId.isEmpty());
        put("shuffleId", shuffleId.left(256), !shuffleId.isEmpty());
        put("shuffleParams", shuffleParams, !shuffleId.isEmpty());
        page.info = info;
    } else if (podcast) {
        // Show facts. The show is saved through its playlist id (the like
        // endpoint's target when signed in, else MPSP's suffix).
        QJsonObject info{{QStringLiteral("author"), header.artist},
                         {QStringLiteral("description"), header.description},
                         {QStringLiteral("artworkUrl"), header.artworkUrl}};
        if (!header.artistId.isEmpty())
            info.insert(QStringLiteral("authorId"), header.artistId);
        const QString target = !header.libraryTarget.isEmpty() ? header.libraryTarget
            : isPodcastId(browseId) ? browseId.mid(4).left(128) : QString();
        if (!target.isEmpty())
            info.insert(QStringLiteral("libraryTarget"), target);
        if (header.inLibrary >= 0)
            info.insert(QStringLiteral("inLibrary"), header.inLibrary == 1);
        page.info = info;
    } else if (kind == QLatin1String("episode")) {
        // Episode page: the episode as a playable track plus its show,
        // full description, date, progress and "Episodes for later" state.
        const QString videoId = browseId.startsWith(QLatin1String("MPED")) ? browseId.mid(4).left(64) : QString();
        if (!header.found || videoId.isEmpty() || header.title.isEmpty()) {
            page.recognized = false;
            return page;
        }
        Track track;
        track.id = videoId;
        track.title = header.title;
        track.artist = !header.podcast.isEmpty() ? header.podcast : header.artist;
        track.artworkUrl = header.artworkUrl;
        track.durationSec = header.durationSec;
        track.itemType = QStringLiteral("episode");
        ensureCredits(track);
        QJsonObject json = track.toJson();
        json.insert(QStringLiteral("videoType"), QStringLiteral("episode"));
        json.insert(QStringLiteral("episodeId"), browseId.left(256));
        if (!header.podcastId.isEmpty()) {
            json.insert(QStringLiteral("podcastId"), header.podcastId);
            json.insert(QStringLiteral("podcast"), header.podcast);
        }
        QJsonObject info{{QStringLiteral("track"), json}};
        const QString description = !walker.descriptionShelf.isEmpty() ? walker.descriptionShelf : header.description;
        if (!description.isEmpty())
            info.insert(QStringLiteral("description"), description);
        if (!header.podcastId.isEmpty()) {
            info.insert(QStringLiteral("podcastId"), header.podcastId);
            info.insert(QStringLiteral("podcast"), header.podcast);
        }
        if (!header.date.isEmpty())
            info.insert(QStringLiteral("date"), header.date);
        if (header.views > 0)
            info.insert(QStringLiteral("views"), double(header.views));
        if (header.progress >= 0)
            info.insert(QStringLiteral("progress"), header.progress);
        if (header.episodeSaved >= 0)
            info.insert(QStringLiteral("savedForLater"), header.episodeSaved == 1);
        info.insert(QStringLiteral("artworkUrl"), header.artworkUrl);
        page.info = info;
    } else if (!header.monthlyText.isEmpty() || !header.subscribersText.isEmpty()) {
        qint64 listeners = parseAudienceCount(header.monthlyLabel);
        if (listeners == 0)
            listeners = parseAudienceCount(header.monthlyText);
        page.info = {{QStringLiteral("monthlyListeners"), double(listeners)},
                     {QStringLiteral("monthlyListenersText"), header.monthlyText},
                     {QStringLiteral("subscribersText"), header.subscribersText}};
    }
    // Subscription target and state: the channel id a subscribe
    // write must use; it differs from the artist page's browse id.
    if (kind == QLatin1String("artist") && !header.channelId.isEmpty()) {
        page.info.insert(QStringLiteral("channelId"), header.channelId);
        if (header.subscribed >= 0)
            page.info.insert(QStringLiteral("subscribed"), header.subscribed == 1);
    }
    // Artist artworkUrl: the immersive header's largest thumbnail
    // (artworkUrl picks the widest variant), published like the
    // album/playlist branch above so the frontend banner can rely
    // on it. No distinct banner/backdrop field is evidenced.
    if (kind == QLatin1String("artist") && !header.artworkUrl.isEmpty())
        page.info.insert(QStringLiteral("artworkUrl"), header.artworkUrl);
    // Artist "Mix" (startRadioButton, RDEM…) and "Shuffle" targets.
    if (artistPage && !header.watch.radioId.isEmpty())
        page.info.insert(QStringLiteral("radioId"), header.watch.radioId.left(256));
    if (artistPage && !header.watch.shuffleId.isEmpty()) {
        page.info.insert(QStringLiteral("shuffleId"), header.watch.shuffleId.left(256));
        page.info.insert(QStringLiteral("shuffleParams"), header.watch.shuffleParams);
    }
    // Home mood chips (first page only; continuations carry none).
    if (kind == QLatin1String("home") && !walker.chips.isEmpty())
        page.info.insert(QStringLiteral("chips"), walker.chips);
    if (suggestions && isPlaylistId(browseId))
        page.info.insert(QStringLiteral("playlistId"), browseId.mid(2).left(128));
    return page;
}

WatchNext parseWatchNext(const QJsonObject &root, const QString &videoId)
{
    WatchNext out;
    const QJsonArray tabs = root.value(QStringLiteral("contents")).toObject()
                                .value(QStringLiteral("singleColumnMusicWatchNextResultsRenderer")).toObject()
                                .value(QStringLiteral("tabbedRenderer")).toObject()
                                .value(QStringLiteral("watchNextTabbedResultsRenderer")).toObject()
                                .value(QStringLiteral("tabs")).toArray();
    for (const QJsonValue &tab : tabs) {
        // Tabs are identified by their browse id prefix, never by the
        // (localized) title.
        const QString id = tab.toObject().value(QStringLiteral("tabRenderer")).toObject()
                               .value(QStringLiteral("endpoint")).toObject()
                               .value(QStringLiteral("browseEndpoint")).toObject()
                               .value(QStringLiteral("browseId")).toString();
        if (id.size() > 128)
            continue;
        if (id.startsWith(QLatin1String("MPTR")))
            out.relatedId = id;
        else if (id.startsWith(QLatin1String("MPLY")))
            out.lyricsId = id;
    }
    const auto readCurrent = [&](const QJsonObject &video) {
        if (video.isEmpty() || video.value(QStringLiteral("videoId")).toString() != videoId)
            return false;
        const Item item = parsePanelVideo(video);
        if (!item.valid)
            return false;
        QJsonObject json = item.track.toJson();
        static const QRegularExpression year(QStringLiteral("^[12][0-9]{3}$"));
        for (const Segment &s : segments(video.value(QStringLiteral("longBylineText")).toObject())) {
            if (year.match(s.text).hasMatch())
                json.insert(QStringLiteral("year"), s.text.toInt());
        }
        const QJsonObject menu = video.value(QStringLiteral("menu")).toObject()
                                     .value(QStringLiteral("menuRenderer")).toObject();
        for (const QJsonValue &button : menu.value(QStringLiteral("topLevelButtons")).toArray()) {
            const QString status = button.toObject().value(QStringLiteral("likeButtonRenderer")).toObject()
                                       .value(QStringLiteral("likeStatus")).toString();
            if (status == QLatin1String("LIKE") || status == QLatin1String("DISLIKE")
                || status == QLatin1String("INDIFFERENT"))
                json.insert(QStringLiteral("likeStatus"), status.toLower());
        }
        out.track = json;
        out.found = true;
        return true;
    };

    // Keep the requested row as the page identity. The variants in
    // its wrapper are a separate provider-supplied playback relation.
    std::function<void(const QJsonValue &, int)> walk = [&](const QJsonValue &v, int depth) {
        if (out.found || depth > 24)
            return;
        if (v.isArray()) {
            for (const QJsonValue &x : v.toArray())
                walk(x, depth + 1);
            return;
        }
        const QJsonObject o = v.toObject();
        const QLatin1String panelVideo("playlistPanelVideoRenderer");
        const QJsonObject wrapper = o.value(QStringLiteral("playlistPanelVideoWrapperRenderer")).toObject();
        if (!wrapper.isEmpty()) {
            QList<QJsonObject> versions{
                wrapper.value(QStringLiteral("primaryRenderer")).toObject().value(panelVideo).toObject()};
            for (const QJsonValue &entry : wrapper.value(QStringLiteral("counterpart")).toArray()) {
                versions.append(entry.toObject().value(QStringLiteral("counterpartRenderer")).toObject()
                                    .value(panelVideo).toObject());
            }
            if (std::any_of(versions.cbegin(), versions.cend(), readCurrent)) {
                for (const QJsonObject &version : versions) {
                    if (version.value(QStringLiteral("videoId")).toString() == videoId
                        || version.contains(QStringLiteral("unplayableText")))
                        continue;
                    const Item partner = parsePanelVideo(version);
                    if (partner.valid && partner.track.videoType == QLatin1String("song")) {
                        out.songCounterpart = partner.track;
                        break;
                    }
                }
            }
            return;
        }
        if (readCurrent(o.value(panelVideo).toObject()))
            return;
        for (auto it = o.begin(); it != o.end(); ++it)
            walk(it.value(), depth + 1);
    };
    walk(root.value(QStringLiteral("contents")), 0);
    return out;
}

qint64 parseAudienceCount(const QString &text)
{
    // Leading number with an optional scale: either a full word from the
    // accessibility label ("71.4 million") or a display suffix ("71.4M").
    // Grouping separators are stripped first ("1,234,567 monthly...").
    static const QRegularExpression pattern(
        QStringLiteral("^\\s*([0-9]+(?:\\.[0-9]+)?)\\s*(thousand|million|billion|[KMB])?\\b"),
        QRegularExpression::CaseInsensitiveOption);
    QString normalized = text;
    normalized.remove(QLatin1Char(','));
    const QRegularExpressionMatch m = pattern.match(normalized);
    if (!m.hasMatch())
        return 0;
    double value = m.captured(1).toDouble();
    const QString scale = m.captured(2).toLower();
    if (scale == QLatin1String("k") || scale == QLatin1String("thousand"))
        value *= 1e3;
    else if (scale == QLatin1String("m") || scale == QLatin1String("million"))
        value *= 1e6;
    else if (scale == QLatin1String("b") || scale == QLatin1String("billion"))
        value *= 1e9;
    return value > 0 && value < 1e13 ? qint64(std::llround(value)) : 0;
}

Suggestions parseSuggestions(const QJsonObject &root)
{
    Suggestions out;
    std::vector<QJsonObject> rows;
    // searchSuggestionsSectionRenderer.contents[] holds either
    // searchSuggestionRenderer (a completion; its searchEndpoint.query is
    // the exact query to run) or a rich entity musicResponsiveListItemRenderer.
    std::function<void(const QJsonValue &, int)> walk = [&](const QJsonValue &v, int depth) {
        if (depth > kMaxRendererDepth || out.queries.size() >= 32 || rows.size() >= 32)
            return;
        if (v.isArray()) {
            for (const QJsonValue &e : v.toArray())
                walk(e, depth + 1);
            return;
        }
        const QJsonObject o = v.toObject();
        if (const QJsonObject h = o.value(QStringLiteral("historySuggestionRenderer")).toObject(); !h.isEmpty()) {
            QString query = h.value(QStringLiteral("navigationEndpoint")).toObject()
                                .value(QStringLiteral("searchEndpoint")).toObject()
                                .value(QStringLiteral("query")).toString().left(kMaxText).trimmed();
            if (query.isEmpty())
                query = runsText(h.value(QStringLiteral("suggestion"))).trimmed();
            if (query.isEmpty())
                return;
            out.queries.append(query);
            const QString token = feedbackTokenOf(h.value(QStringLiteral("serviceEndpoint")).toObject());
            if (!token.isEmpty())
                out.history.append(QJsonObject{{QStringLiteral("query"), query}, {QStringLiteral("feedbackToken"), token}});
            return;
        }
        if (const QJsonObject s = o.value(QStringLiteral("searchSuggestionRenderer")).toObject(); !s.isEmpty()) {
            QString query = s.value(QStringLiteral("navigationEndpoint")).toObject()
                                .value(QStringLiteral("searchEndpoint")).toObject()
                                .value(QStringLiteral("query")).toString().left(kMaxText);
            if (query.isEmpty())
                query = runsText(s.value(QStringLiteral("suggestion")));
            if (!query.trimmed().isEmpty())
                out.queries.append(query.trimmed());
            return;
        }
        if (const QJsonObject r = o.value(QStringLiteral("musicResponsiveListItemRenderer")).toObject(); !r.isEmpty()) {
            rows.push_back(r);
            return;
        }
        for (auto it = o.begin(); it != o.end(); ++it)
            walk(it.value(), depth + 1);
    };
    walk(root.value(QStringLiteral("contents")), 0);
    for (const QJsonObject &r : rows) {
        const Item item = parseRow(r, false);
        if (item.valid)
        {
            Track credited = item.track;
            ensureCredits(credited);
            out.items.append(credited.toJson());
        }
    }
    return out;
}

Page parseSearchPage(const QJsonObject &root)
{
    return parsePage(QStringLiteral("search"), {}, root);
}

} // namespace vb::ytmusic::innertube
