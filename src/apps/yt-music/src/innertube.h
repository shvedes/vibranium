#pragma once

// Pure InnerTube (YouTube Music web client) response parsing: a JSON
// object in, a typed domain page out. No network, no Qt event loop,
// no provider state, so every rule here is unit-tested against the
// synthetic fixtures in../fixtures. Renderer structures never leave
// this module; see PROVIDER-RESEARCH.md for the live-observed
// shapes these rules encode.

#include "domain.h"

#include <QJsonArray>
#include <QJsonObject>
#include <QString>

namespace vb::ytmusic::innertube {

inline constexpr int kMaxItemsPerPage = 1000;
inline constexpr int kMaxRendererDepth = 40;
inline constexpr int kMaxTokenLength = 2048;

struct Page {
    // False when the object is not an InnerTube page at all (no
    // contents/continuation structure): an incompatible response,
    // distinct from a recognized page with zero items.
    bool recognized = false;
    bool tooLarge = false;
    QString title; // header title; empty when the page has no header
    // [{title, items:[domain item]}], non-empty sections in document order.
    QJsonArray sections;
    // Raw provider token continuing *this page's own* item context
    // (see continuationPolicy in innertube.cpp); empty at the end.
    QString continuation;
    // Entity facts from the page header, when present (artist pages):
    // {description, monthlyListeners (number), monthlyListenersText,
    // subscribersText}. Empty object when the page has none.
    QJsonObject info;
};

// Search suggestions (`music/get_search_suggestions`): completion query
// strings plus rich entity rows (domain items), both in provider order.
struct Suggestions {
    QStringList queries;
    QJsonArray items;
    // Signed-in only: the user's past searches among `queries`
    // (historySuggestionRenderer), [{query, feedbackToken}]; the token
    // removes the entry (suggestionRemove).
    QJsonArray history;
};
Suggestions parseSuggestions(const QJsonObject &root);

// Track page, step 1 (`next` with a videoId): the song itself and the ids
// of its watch tabs. `track` is a browse item (with year, videoType,
// likeStatus extras when present); relatedId is the "Related" tab browse
// id (MPTRt…: similar songs, recommended playlists, similar artists, more
// from the artist, about), lyricsId the "Lyrics" tab (MPLYt…, YouTube's
// own plain lyrics). Empty ids mean the tab is absent for this song.
struct WatchNext {
    bool found = false;
    QJsonObject track;
    QString relatedId;
    QString lyricsId;
    std::optional<Track> songCounterpart;
};
WatchNext parseWatchNext(const QJsonObject &root, const QString &videoId);

// "71.4 million monthly audience" / "1.2M monthly listeners" -> count;
// 0 when the text carries no recognizable count.
qint64 parseAudienceCount(const QString &text);

// kind: home|search|artist|album|playlist|page|radio|library|history|
// podcast|episode|credits|playlistSuggestions. browseId is the requested
// collection id; album and artist pages use it to fill fields their
// rows leave to the page header.
Page parsePage(const QString &kind, const QString &browseId, const QJsonObject &root);

// Unfiltered ("all") search response: parsePage("search", {}, root)
// under a name that says the typed shelves (Top results, Songs,
// Artists, Albums, Playlists) are preserved exactly as supplied, with
// first-class track|album|artist|playlist items. The songs/all
// distinction itself is request-side (the provider omits the songs
// filter `params` for "all"); this parser needs no type argument.
Page parseSearchPage(const QJsonObject &root);

// Classifies a failed metadata exchange (HttpScheduler error string,
// HTTP status, QNetworkReply::NetworkError) into the typed taxonomy.
// Only categories the transport can actually evidence are produced:
// an unexplained 4xx is never reported as a region or subscription
// restriction. All results are request-scoped.
ProviderError classifyTransport(const QString &error, int httpStatus, int networkError);

// A recognized-but-unusable response body (not JSON, not a page).
ProviderError incompatibleResponse();

// "m:ss" / "h:mm:ss" -> seconds; 0 when the text is not a duration.
double parseDuration(const QString &text);

// Spoken episode lengths ("1 hr 7 min", "51 min", "45 sec", "2 hours")
// -> seconds; 0 when the text is not one.
double parseSpokenDuration(const QString &text);

// Playlist suggestions, step 1: the token that continues an (owned)
// playlist page's secondary section list. Its first continuation is the
// "Suggestions" shelf (ytmusicapi get_playlist suggestions_limit), the
// next one related playlists. Empty when the page has none (liked
// songs, someone else's playlist without suggestions).
QString playlistSectionContinuation(const QJsonObject &root);

} // namespace vb::ytmusic::innertube
