#pragma once

// Account writes (HANDOFF.md WP-19): likes, library saves, playlist
// create/edit/delete, artist subscriptions and history removal.
//
// Pure and network-free. `planMutation` turns an IPC command and its
// arguments into exactly one InnerTube request (endpoint + body without
// the `context`, which the provider adds), after validating every id
// and field. `parseMutationResult` checks the server's answer and pulls
// out what the caller needs (a created playlist id, added entry ids).
//
// These requests go out signed (WP-12 `signingHeaders`) on the
// WEB_REMIX metadata client, the same way the official web client
// writes. They require a probe-verified session; the provider refuses
// them otherwise. Wire shapes are cross-checked with ytmusicapi
// (mixins/library.py, mixins/playlists.py); if YouTube changes them,
// this file and its unit tests are the only places to update.
//
// Command → endpoint:
//   like            {videoId, status: like|dislike|none}     like/like | like/dislike | like/removelike
//   librarySave     {playlistId, saved}                      like/like | like/removelike  (target playlistId)
//   playlistCreate  {title, description?, privacy?, videoIds?, sourcePlaylistId?}   playlist/create
//   playlistEdit    {playlistId, add?, addPlaylist?, remove?, move?, title?, description?, privacy?}
//                                                            browse/edit_playlist
//   playlistDelete  {playlistId}                             playlist/delete
//   subscribe       {channelId, subscribed}                  subscription/subscribe | subscription/unsubscribe
//   historyRemove   {feedbackTokens: [...]}                  feedback
//   songLibrarySave {feedbackToken} (item.libraryAddToken | libraryRemoveToken)   feedback
//   recommendationFeedback {feedbackToken} (item.notInterestedToken |
//                   notInterestedUndoToken | hideArtistToken | unhideArtistToken)  feedback
//   suggestionRemove {feedbackToken} (suggest history entry)  feedback
//   episodeSave     {videoId, saved}                         browse/edit_playlist (playlist SE)

#include <QJsonObject>
#include <QString>
#include <QStringList>

namespace vb::ytmusic::innertube {

// Cache scopes a successful write invalidates. The service maps them to
// browse cache keys: "library:liked", "library:playlists",
// "library:albums", "library:artists", "library:podcasts",
// "library:episodes", "history", "home", "playlist:<VLid>", "artist:<UCid>".
struct MutationPlan {
    bool ok = false;
    QString error; // validation message when !ok (no ids echoed)
    QString command; // the IPC command it came from
    QString endpoint; // e.g. "like/like"
    QJsonObject body; // request fields, without `context`
    // Safe to send twice with the same effect. Only idempotent writes may
    // be retried by the HTTP layer (on 429/5xx); creating a playlist or
    // reordering never is.
    bool idempotent = false;
    QStringList invalidates;
};

bool isWriteCommand(const QString &command);
MutationPlan planMutation(const QString &command, const QJsonObject &args);

struct MutationResult {
    bool ok = false;
    QString error; // short reason when the server did not confirm
    QJsonObject result; // e.g. {playlistId} for create, {added:[{videoId,setVideoId}]} for edit
};
MutationResult parseMutationResult(const MutationPlan &plan, const QJsonObject &root);

// Id validators shared with tests.
bool validChannelId(const QString &id);
bool validPlaylistId(const QString &id); // a bare playlist id (no "VL"), e.g. PL…, OLAK5uy_…, LM
bool validFeedbackToken(const QString &token);

} // namespace vb::ytmusic::innertube
