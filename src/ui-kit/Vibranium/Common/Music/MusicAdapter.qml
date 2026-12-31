pragma ComponentBehavior: Bound

import QtQuick

// The duck-typed adapter contract every shared music component binds
// to. Components declare `property var adapter` and call only the
// surface below, guarded by capability flags or function presence, so
// both the YT Music and MPD Player controllers can back them without
// either app knowing the other's types.
//
// Playback facts: currentTrack (null when idle), currentTitle,
// isPlaying, position, durationSec, shuffle,
// repeat ("off"|"all"|"one"), backendReady, canPlay, idleEmpty,
// seekable, bufferedEndSec, playbackBusy, wantPlay.
// Playback intents: togglePlay, nextTrack, previousTrack,
// seekTo(s), toggleShuffle, cycleRepeat, fmtTime(s), playerAdapter.
// Volume (optional): volumeControl capability gates the bar's volume
// lanes. Adapters with a level surface (MPD Player's mixer; YT Music's
// mirror of its live PipeWire stream node) expose volume01 (0..1),
// muted (optional), setVolume01(v), toggleMute and adjustVolume(delta).
// Queue: queueEntries [{entryId, track, queueIndex}], queueLength,
// queueLoading, queueHasMore, currentEntryId, loadQueue,
// loadMoreQueue, playQueueEntry(id), removeQueueEntry(id),
// moveQueueEntry(id, toGlobal, toLocal), clearQueue,
// queuePanelPref, queuePanelOpen, toggleQueuePanel,
// closeQueuePanel, noteQueueVisible(bool).
// Artwork: artworkFor(input, edge) -> {key, url} (pure cache read),
// ensureArtworkFor(input, edge) -> key (registers demand),
// releaseArtworkFor(key, edge), invalidateArtworkFor(key, edge), and
// the artworkReady(key, url) signal where the cache is not binding-
// observable. `input` is a normalized track, a raw local song, a
// browse/media item, an album entry {album, artist, uri}, or
// {artworkUrl}; each controller resolves the shapes it owns.
// Navigation and item actions (all optional, capability-gated where
// they mutate): openArtist(nameOrId), openArtistByName(name),
// openItem(item), openPage(item), openAlbum(...),
// openAlbumEntry(entry), activateItem(item, siblings),
// itemMenuRequested(item, siblings, anchor, x, y),
// hasItemAction(item, id), playAlbum(album), playSong(song),
// addToQueue(trackOrSong), toTrack(rawSong) -> normalized track.
// Capabilities (bools, default false): canLike, canDislike,
// canDownload, hasPlays, canEditPlaylist, accountWrites, volumeControl.
// YT Music sets the account capabilities from account state and
// volumeControl true (the slider mirrors the PipeWire stream node);
// MPD Player leaves the account capabilities false and sets
// volumeControl true.
// Lyrics: lyricsVisible, lyricsStatus ("idle"|"loading"|"ready"|
// "none"|"error"), lyricsReady, lyricsUnavailable, lyricsPaneState
// ("idle"|"pending"|"ready"|"none"|"error"), toggleLyrics.
//
// This type is the written contract and a ready-made set of defaults
// for probes and fake adapters; the real controllers are not subtypes
// and are assigned through the var-typed `adapter` properties.
QtObject {
  id: root

  // Playback facts.
  property var currentTrack: null
  property string currentTitle: ""
  property bool isPlaying: false
  property real position: 0
  property real durationSec: 0
  property bool shuffle: false
  property string repeat: "off"
  property bool backendReady: false
  property bool canPlay: false
  property bool idleEmpty: true
  property bool seekable: false
  property real bufferedEndSec: 0
  property bool playbackBusy: false
  property bool wantPlay: false
  property var playerAdapter: null
  property string currentEntryId: ""

  // Queue.
  property var queueEntries: []
  property int queueLength: -1
  property bool queueLoading: false
  property bool queueHasMore: false
  property bool queuePanelOpen: false
  property bool queuePanelPref: false

  // Capabilities.
  property bool canLike: false
  property bool canDislike: false
  property bool canDownload: false
  property bool hasPlays: false
  property bool canEditPlaylist: false
  property bool accountWrites: false
  property bool volumeControl: false
  // Optional volume surface, only read/called when volumeControl is true.
  property real volume01: 0
  property bool muted: false

  // Lyrics.
  property bool lyricsVisible: false
  property string lyricsStatus: "idle"
  property bool lyricsReady: false
  property bool lyricsUnavailable: false
  property string lyricsPaneState: "idle"

  signal artworkReady(string key, string url)

  function togglePlay() {}
  function nextTrack() {}
  function previousTrack() {}
  function seekTo(seconds) {}
  function setVolume01(value01) {}
  function toggleMute() {}
  function adjustVolume(delta) {}
  function toggleShuffle() {}
  function cycleRepeat() {}
  function fmtTime(seconds) { return "0:00" }

  function loadQueue() {}
  function loadMoreQueue() {}
  function playQueueEntry(entryId) {}
  function removeQueueEntry(entryId) {}
  function moveQueueEntry(entryId, toGlobal, toLocal) {}
  function clearQueue() {}
  function toggleQueuePanel() {}
  function closeQueuePanel() {}
  function noteQueueVisible(visible) {}

  function artworkFor(input, edge) { return { key: "", url: "" } }
  function ensureArtworkFor(input, edge) { return "" }
  function releaseArtworkFor(key, edge) {}
  function invalidateArtworkFor(key, edge) {}
}
