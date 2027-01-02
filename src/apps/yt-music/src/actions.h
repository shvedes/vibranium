#pragma once

// Action model: what the UI may offer, and when (docs/design/yt-music.md).
//
// The frontend never decides on its own whether "Like" or "Delete
// playlist" makes sense; a button that exists but fails is worse than no
// button. The backend publishes two facts and the UI combines them:
//
// 1. WHAT an object supports (structural, session-independent), as an
// `actions` array on every browse item and on page `info`:
// item.actions = ["play","playNext","addToQueue","like",...]
// Computed from the item's own fields (kind, ids, tokens) and the
// page it is on (an owned playlist adds removeFromPlaylist).
//
// 2. WHETHER each action can run right now (global, dynamic), as
// `snapshot.actions = {id: {available, reason?}}`, republished on
// every snapshot (sign-in/out, provider or playback availability
// changes).
//
// UI rule: show an entry iff item.actions contains id
// AND snapshot.actions[id].available.
// Signing out flips the global map immediately; no page has to be
// re-browsed for account entries to disappear. Toggle labels come from
// the item's state fields: likeStatus, inLibrary, downloaded, subscribed.
//
// Every action id maps to exactly one IPC command (see kActionCommands in
// actions.cpp and ARCHITECTURE.md "Actions").

#include "backendtypes.h"

#include <QJsonArray>
#include <QJsonObject>
#include <QString>

namespace vb::ytmusic::actions {

// Dynamic inputs of availability. All are secret-free booleans.
struct State {
    bool playback = false; // capabilities.playback
    bool downloads = false; // a download directory is configured
    bool accountWrites = false; // capabilities.accountWrites (verified session)
    bool signInAvailable = false; // the provider supports signing in
    bool online = true; // network reachable (QNetworkInformation; unknown counts as online)
};

// The page an item is listed on.
struct Context {
    QString pageKind; // home | search | album | playlist | artist | page | radio | library | history |
                      // podcast | episode | credits | playlistSuggestions
    bool playlistEditable = false; // page info.editable (owned playlist)
};

// snapshot.actions: every known action id → {available, reason?}.
// reason: "sign-in-required" | "playback-unavailable" | "downloads-unavailable".
QJsonObject availability(const State &state);

// Structural actions of one browse item (adds nothing session-dependent).
QStringList itemActions(const BrowseItem &item, const Context &context, bool downloaded);
QJsonArray itemActions(const QJsonObject &item, const Context &context, bool downloaded);

// Structural actions of a page's header (album/playlist/artist), from its
// kind, id and `info`.
QStringList pageActions(const QString &kind, const QString &id, const BrowseInfo &info);
QJsonArray pageActions(const QString &kind, const QString &id, const QJsonObject &info);

// "Songs only" setting: whether an item is hidden on a page of
// this kind. Videos (item videoType officialVideo / userVideo, or an
// itemType of "video") are hidden everywhere except album pages (some
// labels publish an album's tracks as official videos, and hiding them
// would empty the album) and the user's own collections (playlist,
// library, history), which are the user's choice and record.
bool hiddenBySongsOnly(const BrowseItem &item, const QString &pageKind);
bool hiddenBySongsOnly(const QJsonObject &item, const QString &pageKind);

// Canonical music.youtube.com link for an item or page, or empty.
QString shareUrl(const QString &kind, const QString &id);

// Convert a shared link or ytmusic: URI to a browse target for the frontend.
QJsonObject resolveUri(const QString &uri);

// The IPC command an action id is carried out with (for docs and tests).
QString commandFor(const QString &actionId);

} // namespace vb::ytmusic::actions
