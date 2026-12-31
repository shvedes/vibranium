pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Core 1.0
import Vibranium.Host 1.0
import "../Vibranium/Common/Ui/NowPlaying.js" as NP
import "YtMusicPlayback.js" as Playback
import "YtMusicBrowse.js" as Browse
import "YtMusicPageLayout.js" as Layout

// The YT Music controller: the single owner between the resident
// backend and whatever window is currently showing it.
//
// - External facts (playback snapshot, browse replies, queue
// window, settings, diagnostics) are wholesale replacements
// from backend replies and `changed` events. One snapshot
// object replaces the last; nothing mutates nested fields.
// - The displayed position is anchored on each snapshot's
// positionSec and advanced by the shared PlaybackClock, the
// same rule the Now Playing island uses. This controller
// acquires the clock only while playing and attached.
// - Browse work is generation-fenced through RequestGate: a
// superseded search/detail/home reply can never land.
// - Artwork paths are kept warm in a bounded cache; visible
// rows own demand and release it as they leave the viewport.
//
// The backend transport belongs to the facade (YtMusicApp.backend):
// this controller never starts or stops the process. It reports
// client attach/detach as the window comes and goes, and asks for
// an explicit restart only from the Settings start action.
Item {
  id: root

  property YtMusicBackend backend: null
  property bool attached: false
  property string page: "home"
  onPageChanged: typeof app !== "undefined" && app ? app.noteSessionDirty() : undefined
  // Settings is a popup over the current page (the file manager's
  // pattern), never a page of its own: this flag is its one open
  // request, written by the rail gear, the in-page sign-in prompts
  // and the error banner through openSettings/closeSettings.
  // The page underneath — and its rail selection — stay untouched
  // while it is up.
  property bool settingsOpen: false
  // The rail tab the current navigation stack belongs to. Explicit
  // tab navigation (setPage to a tab root) moves it; excursions into
  // detail/generic pages inherit it, so the originating tab stays
  // selected while the user is anywhere inside that tab's stack -
  // an album opened from Home keeps Home lit until another tab is
  // chosen.
  property string _navTabKey: "home"
  readonly property string selectedTabKey: root._navTabKey
  property string notifyText: ""

  // --- snapshot facts -------------------------------------------------------
  property var snapshot: ({})

  readonly property string playbackState: String(root.snapshot.state ?? "idle")
  readonly property bool isPlaying: root.playbackState === "playing"
  readonly property bool isPaused: root.playbackState === "paused"
  readonly property var currentTrack: root.snapshot.track ?? null
  // Nothing loaded at all: no current track and an empty backend
  // queue. A restored paused queue still has a current entry (and
  // direct playUrl tracks have a currentTrack), so both stay live.
  readonly property bool idleEmpty: root.currentTrack === null
    && Number(root.snapshot.queueLength ?? 0) === 0
  readonly property string currentTitle: root.currentTrack ? String(root.currentTrack.title ?? "") : ""
  readonly property string currentArtist: root.currentTrack ? String(root.currentTrack.artist ?? "") : ""
  // Per-artist credits in display order ({} entries when absent):
  // [{name, id?}] — id only when UC-linked; separators not stored.
  readonly property var currentArtists: root.currentTrack !== null
    && root.currentTrack.artists !== null
    && root.currentTrack.artists !== undefined
    && typeof root.currentTrack.artists.length === "number"
    ? root.currentTrack.artists : []
  readonly property string currentArtworkUrl: root.currentTrack ? String(root.currentTrack.artworkUrl ?? "") : ""
  readonly property string currentEntryId: String(root.snapshot.entryId ?? "")
  // The snapshot's duration is 0 until the source settles; the
  // queue track's own duration is known from the start, so a zero
  // snapshot duration falls back to it (a real 0-length source has
  // neither, and still reads 0).
  readonly property real durationSec: Playback.snapshotDuration(root.snapshot)

  function _snapshotDuration(snapshot) {
    return Playback.snapshotDuration(snapshot)
  }
  // Volume and mute mirror the live PipeWire/WirePlumber stream node;
  // the app keeps no software level of its own.
  readonly property bool volumeControl: true
  readonly property real volume: Math.max(0, Math.min(1,
    Number(root.snapshot.volume ?? 1) || 0))
  readonly property real volume01: root.volume
  readonly property bool muted: root.snapshot.muted === true
  readonly property bool shuffle: root.snapshot.shuffle === true
  readonly property string repeat: String(root.snapshot.repeat ?? "off")
  readonly property bool seekable: root.snapshot.seekable === true
  readonly property string errorString: String(root.snapshot.error ?? "")
  readonly property string errorCode: String(root.snapshot.errorCode ?? "")
  readonly property bool errorRetryable: root.snapshot.errorRetryable === true
  readonly property string errorScope: String(root.snapshot.errorScope ?? "")
  // One wording for the scope label, shared by the playback bar and
  // the queue's current entry (both read this, neither re-derives it).
  readonly property string errorScopeLabel: Playback.labelForErrorScope(root.errorScope)
  readonly property string playbackErrorText: Playback.errorText(
    root.errorString, root.errorScopeLabel)
  readonly property bool canConfirmContent: root.errorCode === "content-confirmation-required"
  // Manual signed retry is offered only for an age-restricted error with
  // a verified session and the backend's signed-playback capability
  // (which itself requires the signedPlayback setting to be on).
  // Foreground playback normally retries automatically when that
  // capability is advertised, so this button is the fallback.
  readonly property bool canRetrySigned: root.errorCode === "age-restricted"
    && root.authenticated && root.capabilities.authenticatedPlayback === true
  // Transient playback phases, shown distinctly from playing/paused.
  // "resolving" covers the whole pre-roll wait: the snapshot stays in
  // resolving from the load until the source opens.
  readonly property bool isResolving: root.playbackState === "resolving"
  readonly property bool isBuffering: root.playbackState === "buffering"
  readonly property bool isSeekingState: root.playbackState === "seeking"
  readonly property bool playbackBusy: root.isResolving || root.isBuffering
    || root.isSeekingState
  readonly property bool wantPlay: root.snapshot.wantPlay === true
  readonly property string providerMode: String(root.snapshot.providerMode ?? "")
  readonly property bool authenticated: root.snapshot.authenticated === true
  // Account projection: the snapshot's account object plus
  // the verified flag at top level. Absent on an older backend,
  // which reads as signed out everywhere.
  readonly property var account: {
    const value = root.snapshot.account
    return value !== null && value !== undefined && typeof value === "object"
      ? value : ({})
  }
  readonly property string accountState: String(root.account.state ?? "signedOut")
  // Secret-free why (backend account.reason): "" normally,
  // "signed-out", "verification-unknown" (while verifying),
  // "verification-failed" / "verification-timeout" (terminal).
  readonly property string accountReason: String(root.account.reason ?? "")
  readonly property bool accountAuthenticated: root.authenticated
  // Why login-gated controls are inert, in one wording every surface
  // shows as its disabled tip. Empty while authenticated.
  readonly property string signInRequiredReason: Playback.signInRequiredReason(
    root.accountAuthenticated ? { authenticated: true } : root.account)
  readonly property string accountPersistence: String(root.account.persistence ?? "")
  // Display name when the backend publishes one (account.name);
  // empty on backends that only carry the verified state.
  readonly property string accountName: String(
    root.account.name ?? root.account.displayName ?? "")
  readonly property bool signInAvailable: root.capabilities.signInAvailable === true
  // Provider-wide capabilities, owned by the backend and replaced with
  // each snapshot. A backend that predates them publishes none: only an
  // explicit `playback: false` disables playback intents.
  readonly property var capabilities: root.snapshot.capabilities ?? ({})
  readonly property bool canPlay: root.capabilities.playback !== false
  // Liked state (library modification): the snapshot carries
  // `liked` only when verified and known for the current track.
  readonly property bool likedKnown: root.snapshot.liked !== undefined
  // Override-first (like trackLiked): an optimistic flip reads
  // back instantly, before the backend confirms.
  readonly property bool liked: {
    const id = String(root.currentTrack?.id ?? "")
    if (id !== "" && root._likedOverrides[id] !== undefined)
      return root._likedOverrides[id] === true
    return root.snapshot.liked === true
  }
  readonly property bool dislikedKnown: root.snapshot.disliked !== undefined
  readonly property bool disliked: {
    const id = String(root.currentTrack?.id ?? "")
    if (id !== "" && root._dislikedOverrides[id] !== undefined)
      return root._dislikedOverrides[id] === true
    return root.snapshot.disliked === true
  }
  readonly property bool libraryModifiable: root.capabilities.libraryModification === true
  readonly property bool accountWrites: root.capabilities.accountWrites === true
  // Shared music-kit capabilities (qs.common.music): the like /
  // dislike / plays lanes exist here (signed out they sit greyed
  // through accountWrites); playlist editing follows writability.
  readonly property bool canLike: true
  readonly property bool canDislike: true
  readonly property bool hasPlays: true
  readonly property bool canEditPlaylist: root.accountWrites
  readonly property string playbackUnavailableText: root.canPlay ? ""
    : Playback.playbackUnavailableText(root.capabilities)
  readonly property bool backendReady: root.backend !== null && root.backend.ready === true
  readonly property bool backendFailed: root.backend !== null && root.backend.failed === true
  readonly property string backendFailure: root.backend !== null ? String(root.backend.failure ?? "") : ""

  property int _tick: 0
  property bool _clockHeld: false

  // One clock: the snapshot anchors positionSec, the shared
  // PlaybackClock tick only re-reads the anchor. `root._tick` is
  // read so the binding re-evaluates per tick.
  // Optimistic seek target: an abrupt seek moves the elapsed
  // bar NOW, not when the buffer catches up — position reads the
  // target until a snapshot's positionSec confirms it (the
  // publish path clears it) or the seek fails.
  property real _seekTargetSec: -1

  readonly property real position: {
    const tick = root._tick
    void tick
    return Playback.position(root.snapshot, root._seekTargetSec, root.durationSec)
  }

  // Buffered-ahead extent from the snapshot's bufferedMs: the
  // absolute track position up to which media is already buffered.
  readonly property real bufferedSec:
    Math.max(0, root._num(root.snapshot.bufferedMs, 0)) / 1000
  // Furthest buffered end reached on the current track. The
  // ring only ever holds ~1.5s ahead, so the live extent would
  // collapse back to the playhead on every seek within the
  // already-buffered span; the latch keeps the high-water mark
  // (reset on track change or repeat wrap, in _onSnapshot).
  property real _bufferedEndMax: -1
  property string _bufferedEndTrackId: ""
  readonly property real bufferedEndSec: Playback.bufferedEndSec(
    root.position, root._num(root.snapshot.bufferedMs, 0),
    root._bufferedEndMax, root.durationSec)

  property Connections clock: Connections {
    target: PlaybackClock

    function onTick() {
      if (root.isPlaying) root._tick++
    }
  }

  function _syncClock() {
    const want = root.isPlaying && root.attached
    if (want && !root._clockHeld) {
      PlaybackClock.acquire()
      root._clockHeld = true
    } else if (!want && root._clockHeld) {
      PlaybackClock.release()
      root._clockHeld = false
    }
  }

  Component.onDestruction: {
    if (root._clockHeld) {
      PlaybackClock.release()
      root._clockHeld = false
    }
    RequestGate.invalidateScope("ytMusic", "home")
    RequestGate.invalidateScope("ytMusic", "search")
    RequestGate.invalidateScope("ytMusic", "detail")
    RequestGate.invalidateScope("ytMusic", "queue")
    RequestGate.invalidateScope("ytMusic", "library")
    RequestGate.invalidateScope("ytMusic", "trackListMetadata")
    root._downloadsSeq++
  }

  function fmtTime(seconds) {
    return NP.fmtTime(seconds)
  }

  function _num(value, fallback) {
    const n = Number(value)
    return isFinite(n) ? n : (Number(fallback) || 0)
  }

  // --- backend session ------------------------------------------------------

  property Connections backendEvents: Connections {
    target: root.backend

    function onReadyChanged() {
      root._acknowledgedPlay = null
      if (root.backend !== null && root.backend.ready) {
        if (root.attached) root.backend.clientAttached()
        root.requestSnapshot()
        root.requestLibraryPlaylists()
        // A reconnected backend is the settings authority again:
        // re-read so no surface keeps values from before the loss.
        root.loadSettings()
        root._reRequestWantedArtwork()
      }
    }

    function onArtworkReady(url, size, path) {
      root._onArtworkReady(url, size, path)
    }

    function onSnapshotChanged(snapshot) {
      root._onSnapshot(snapshot)
    }

    function onDownloadsChanged(payload) {
      root._onDownloadsChanged(payload)
    }

    function onEvent(payload) {
      if (payload.event === "settingsChanged")
        root.loadSettings()
      else if (payload.event === "localLibraryChanged") {
        root.localSummary = payload.summary ?? ({})
        if (root.page === "local") root.loadLocalLibrary()
      }
    }

    function onLyricsChanged(payload) {
      root._onLyricsChanged(payload)
    }

    function onLibraryChanged(payload) {
      root._onLibraryChanged(payload)
    }

    function onLibraryPlaylistsChanged(payload) {
      root._onLibraryPlaylists(payload)
    }

    function onArtistTrackCount(payload) {
      root._onArtistTrackCount(payload)
    }

  }

  function attach() {
    if (root.attached) return
    root.attached = true
    if (root.backend !== null) root.backend.clientAttached()
    root.requestSnapshot()
    root.requestLibraryPlaylists()
    root._syncClock()
  }


  // Force fetch (Ctrl+Shift+R): ask the backend to drop its browse
  // cache and refresh the sidebar playlists from the network. The
  // backend broadcasts libraryChanged{command:"forceFetch"} so the
  // open page reloads from cache-less reads.
  function forceFetch() {
    root._call("forceFetch", {}, function() {
      root.notify("Refreshed")
    })
  }


  function detach() {
    if (!root.attached) return
    root.attached = false
    root._syncClock()
    if (root.backend !== null) root.backend.clientDetached()
  }

  function requestSnapshot() {
    root._call("snapshot", {}, function(result) {
      const snap = result && result.snapshot !== undefined ? result.snapshot : result
      root._onSnapshot(snap && typeof snap === "object" ? snap : ({}))
    }, function() { })
  }

  function _trackIdOf(track) {
    return track !== null && track !== undefined && typeof track === "object"
      ? String(track.id ?? "") : ""
  }

  function _onSnapshot(snap) {
    const next = snap !== null && snap !== undefined && typeof snap === "object" ? snap : ({})
    const previousProvider = String(root.snapshot.providerMode ?? "")
    const previousTrackId = root._trackIdOf(root.snapshot.track)
    const previousAuthenticated = root.accountAuthenticated
    // If this snapshot changes the lyrics key identity (duration
    // settling under the same track), reseed under the incoming
    // key BEFORE the assignment: the pane recomputes its key and
    // reloads synchronously during that assignment, and a seed
    // after it would arrive one load too late (the first-open
    // "No lyrics found" bug).
    if (root.lyricsStatus === "ready" && root.currentLyrics !== null
        && next.track !== null && next.track !== undefined) {
      const nextDuration = root._keyDurationFor(next.track, next)
      const nextKey = root._lyricsKeyFor(next.track, nextDuration)
      const prevKey = root.currentTrack !== null
        ? root._lyricsKeyFor(root.currentTrack, root._lyricsKeyDuration()) : ""
      if (nextKey !== prevKey)
        root._seedLyricsCacheFor(next.track, nextDuration, "ready",
          root.currentLyrics)
    }
    // Publish the backend position and its arrival time together. Separate
    // writes let observers see a new position paired with the old timestamp
    // and follow a cue the playhead has not actually reached.
    // Buffered-end latch (see bufferedEndSec): grow the
    // high-water mark from this snapshot; a repeat wrap (near
    // the end -> near zero with no seek target) restarts it.
    {
      const rawId = root._trackIdOf(next.track)
      const rawDur = root._snapshotDuration(next)
      const rawEnd = root._num(next.positionSec, 0)
        + Math.max(0, root._num(next.bufferedMs, 0)) / 1000
      const candidate = rawDur > 0 ? Math.min(rawEnd, rawDur) : rawEnd
      const prevPos = root._num(root.snapshot.positionSec, 0)
      const wrapped = rawId !== "" && rawId === root._bufferedEndTrackId
        && root._seekTargetSec < 0 && rawDur > 0
        && prevPos > rawDur * 0.9 && candidate < rawDur * 0.1
      if (rawId !== "" && (rawId !== root._bufferedEndTrackId || wrapped)) {
        root._bufferedEndTrackId = rawId
        root._bufferedEndMax = candidate
      } else if (rawId !== "" && candidate > root._bufferedEndMax) {
        root._bufferedEndMax = candidate
      }
    }
    root.snapshot = Object.assign({}, next, { _receivedAtMs: Date.now() })
    if (root._acknowledgedPlay !== null
        && Number(next.queueRevision ?? -1) >= root._acknowledgedPlay.revision)
      root._acknowledgedPlay = null
    if (root._seekTargetSec >= 0
        && Math.abs(root._num(next.positionSec, 0)
          - root._seekTargetSec) < 1)
      root._seekTargetSec = -1
    // Account flips drive the library page: gaining verification
    // while it is open loads it; losing it retires the page state
    // (the page itself falls back to its sign-in prompt).
    if (!previousAuthenticated && root.accountAuthenticated) {
      // Sign-in settles here: re-read settings under the new session.
      root.loadSettings()
      root.requestLibraryPlaylists()
      if (root.page === "library") root.loadLibrary()
      else if (root.page === "liked") root.loadLiked()
      // An explore landing fetched while verification was still
      // pending came from the daemon's anonymous namespace (no
      // personalized shelves); drop it so the next open re-reads
      // signed-in, and refresh in place when it is on screen.
      RequestGate.invalidateScope("ytMusic", "explore")
      root.explorePage = null
      root.exploreLoading = false
      if (root.page === "explore") root.loadExplore()
    } else if (previousAuthenticated && !root.accountAuthenticated) {
      root.loadSettings()
      RequestGate.invalidateScope("ytMusic", "library")
      RequestGate.invalidateScope("ytMusic", "explore")
      root.explorePage = null
      root.exploreLoading = false
      if (root.page === "explore") root.loadExplore()
      root._clearForSignOut()
      // Warm page cache holds account-annotated pages: none of it
      // may survive into the signed-out (or next-account) session.
      root._cacheForgetAll()
    }
    // Current-track lyrics follow the track identity: a new track
    // clears the sheet and re-seeds from the backend's current-track
    // state (lyrics{} with no args); lyricsChanged events then keep
    // it live, fenced by trackId in _onLyricsChanged.
    const nextTrackId = root._trackIdOf(next.track)
    if (nextTrackId !== previousTrackId) {
      root._seekTargetSec = -1
      root.currentLyricsTrackId = nextTrackId
      root.currentLyrics = null
      root.lyricsStatus = nextTrackId !== "" ? "loading" : "idle"
      root._clearLikeError()
      if (nextTrackId !== "") root.refreshLyrics()
    }
    // A provider switch invalidates every page drawn from the old one.
    if (previousProvider !== "" && String(next.providerMode ?? "") !== previousProvider) {
      RequestGate.invalidateScope("ytMusic", "trackListMetadata")
      root._trackMetadataGate = null
      root._trackMetadataQueue = []
      root._trackMetadataPending.clear()
      root._trackMetadataResults = ({})
      root.trackListMetadata = ({})
      // Pages cached from the old provider must not be served warm.
      root._cacheForgetAll()
      root.loadHome()
    }
    const art = next.track ? String(next.track.artworkUrl ?? "") : ""
    if (art !== root._barArtUrl) {
      if (root._barArtUrl !== "")
        root.releaseArtworkDemand(root._barArtUrl, 128)
      root._barArtUrl = art
      if (art !== "") root.ensureArtwork(art, 128)
    }
    if (root.queueVisible && !root.queueLoading
        && Number(next.queueRevision ?? -1) !== root._queueRevisionLoaded)
      root.loadQueue()
    root._syncClock()
  }

  // App notifications: transient overlay toasts (window-hosted,
  // never moving page content), newest last, capped at three.
  // notifyText keeps its Settings-page persistent line; every
  // notify also surfaces as a toast.
  property var notifications: []
  property int _notificationSeq: 0

  function notifyApp(text, icon, actionLabel, action) {
    const entry = { id: ++root._notificationSeq,
      text: String(text ?? ""), icon: String(icon ?? "info"),
      actionLabel: String(actionLabel ?? ""),
      action: typeof action === "function" ? action : null }
    if (entry.text === "") return
    root.notifications = root.notifications.concat([entry]).slice(-3)
    root._notificationTimer.restart()
  }

  function dismissNotification(id) {
    root.notifications = root.notifications.filter(
      entry => entry.id !== Number(id))
    if (root.notifications.length > 0)
      root._notificationTimer.restart()
    else
      root._notificationTimer.stop()
  }

  // Auto-dismiss is a real delay: each queued toast is held for
  // three seconds in the banner slider, oldest first.
  property Timer _notificationTimer: Timer {
    interval: 3000
    repeat: false
    onTriggered: {
      if (root.notifications.length > 0)
        root.dismissNotification(root.notifications[0].id)
    }
  }

  function notify(message, icon) {
    root.notifyText = String(message ?? "")
    root.notifyApp(root.notifyText, icon)
  }

  function _fail(error) {
    const message = error && error.message ? String(error.message) : "YT Music request failed"
    root.notify(message)
  }

  function _call(command, args, onOk, onFail) {
    if (root.backend === null) {
      if (typeof onFail === "function")
        onFail({ code: "unavailable", message: "YT Music backend is not available" })
      return 0
    }
    return root.backend.call(command, args, onOk,
      typeof onFail === "function" ? onFail : function(error) { root._fail(error) })
  }

  function _settleDone(onDone, result, error) {
    if (typeof onDone === "function") {
      onDone(result, error)
      return
    }
    if (error !== null && error !== undefined) root._fail(error)
  }

  // --- transport and options ------------------------------------------------

  function play() { if (root._playbackAllowed()) root._call("play", {}, function() { }, null) }
  function pausePlayback() { root._call("pause", {}, function() { }, null) }
  function togglePlay() {
    if (root.isPlaying || root._playbackAllowed()) root._call("togglePlay", {}, function() { }, null)
  }
  function stopPlayback() { root._call("stop", {}, function() { }, null) }
  function nextTrack() { if (root._playbackAllowed()) root._call("next", {}, function() { }, null) }
  function previousTrack() { if (root._playbackAllowed()) root._call("previous", {}, function() { }, null) }

  property real _seekPendingValue: -1
  property bool _seekInFlight: false

  function seekTo(seconds) {
    const level = Math.max(0, Number(seconds) || 0)
    const state = Playback.pendingValue(
      root._seekInFlight, root._seekPendingValue, level)
    // The elapsed bar follows the target instantly, even while
    // the seek itself is still in flight behind an earlier one.
    root._seekTargetSec = level
    root._seekInFlight = state.inFlight
    root._seekPendingValue = state.pending
    if (!state.send) return
    root._call("seek", { positionSec: level },
      function() {
        root._seekInFlight = false
        if (root._seekPendingValue >= 0 && root._seekPendingValue !== level)
          root.seekTo(root._seekPendingValue)
      },
      function(error) {
        root._seekInFlight = false
        root._seekPendingValue = -1
        root._seekTargetSec = -1
        root._fail(error)
      })
  }

  property real _volumePendingValue: -1
  property bool _volumeInFlight: false

  function toggleMute() {
    root.setMuted(!root.muted)
  }

  function setMuted(muted) {
    const next = muted === true
    if (next === root.muted)
      return
    root._call("setMuted", { muted: next }, function() { }, null)
  }

  // Shared-kit volume intent: YT levels are already normalized 0..1.
  function setVolume01(value01) {
    root.setVolume(Playback.clamp01(value01))
  }

  function setVolume(value) {
    const level = Playback.clamp01(value)
    const state = Playback.pendingValue(
      root._volumeInFlight, root._volumePendingValue, level)
    root._volumeInFlight = state.inFlight
    root._volumePendingValue = state.pending
    if (!state.send) return
    root._call("setVolume", { volume: level },
      function() {
        root._volumeInFlight = false
        if (root._volumePendingValue >= 0 && root._volumePendingValue !== level)
          root.setVolume(root._volumePendingValue)
      },
      function(error) {
        root._volumeInFlight = false
        root._volumePendingValue = -1
        root._fail(error)
      })
  }

  function adjustVolume(delta) {
    root.setVolume01(root.volume + (Number(delta) || 0) / 100)
  }

  function setShuffle(enabled) {
    root._call("setShuffle", { enabled: enabled === true }, function() { }, null)
  }

  function toggleShuffle() {
    root.setShuffle(!root.shuffle)
  }

  function setRepeat(mode) {
    root._call("setRepeat", { mode: Playback.normalizeRepeat(mode) },
      function() { }, null)
  }

  function cycleRepeat() {
    root.setRepeat(Playback.cycleRepeat(root.repeat))
  }

  // Error recovery intents. The surfaces gate these on the snapshot
  // facts (errorRetryable / canConfirmContent); the backend answers
  // code "not-applicable" outside them, which _fail surfaces.
  function retryPlayback() {
    root._call("retryPlayback", {}, function() { }, null)
  }

  function confirmContent() {
    root._call("confirmContent", {}, function() { }, null)
  }

  function confirmSignedPlayback() {
    root._call("confirmSignedPlayback", {}, function() { }, null)
  }

  // --- track payloads and playback intents -----------------------------------

  function _artistsPayload(track) {
    return Playback.artistsPayload(track)
  }

  function _trackPayload(track) {
    return Playback.trackPayload(track)
  }

  function _isTrack(item) {
    return Playback.isTrack(item)
  }

  function _sameItem(a, b) {
    return Playback.sameItem(a, b)
  }

  function _queueable(item) {
    return Playback.queueable(item)
  }

  // A download needs a playable provider id, the same identity rule
  // as queueing: rows without one are display-only.
  function canDownload(item) {
    return root._queueable(item)
  }

  // Every playback-starting intent passes this gate: an unsupported
  // capability is explained, never sent as a doomed request.
  function _playbackAllowed() {
    if (root.canPlay) return true
    root.notify(root.playbackUnavailableText)
    return false
  }

  function playTracks(tracks, startIndex, origin) {
    if (!tracks || tracks.length === 0) return
    const local = tracks.every(track => track.local === true)
    if (!local && !root._playbackAllowed()) return
    const payload = []
    for (let i = 0; i < tracks.length; i++)
      payload.push(tracks[i].local === true ? tracks[i] : root._trackPayload(tracks[i]))
    const start = Math.max(0, Math.min(Math.round(Number(startIndex) || 0),
      payload.length - 1))
    const args = { tracks: payload, startIndex: start }
    if (origin !== undefined) {
      if (root.collectionLoading || root.playActionUsed(origin.kind, origin.id)) return
      root.collectionLoading = true
      args.playOrigin = origin
    }
    root._call("playTracks", args,
      function(result) {
        if (origin !== undefined)
          root._acceptPlayAction(origin.kind, origin.id, result)
        // Continue-listening resume: seek once the play intent lands.
        const resume = Number(payload[start]?.resumePositionSec ?? 0)
        if (resume > 2) root.seekTo(resume)
      }, origin === undefined ? null : root._failPlayAction)
  }

  // Play `item` as part of the list it was shown in: the backend
  // queue becomes the list's tracks, starting at the item.
  function playItemFrom(list, item) {
    const source = Array.isArray(list) && list.length > 0 ? list : [item]
    const tracks = []
    var start = 0
    var found = false
    for (let i = 0; i < source.length; i++) {
      if (!root._queueable(source[i])) continue
      if (!found && root._sameItem(source[i], item)) {
        start = tracks.length
        found = true
      }
      tracks.push(source[i])
    }
    if (!root._queueable(item)) return
    if (tracks.length === 0) root.playTracks([item], 0)
    else root.playTracks(tracks, start)
  }

  // Search results are not a listening context: activating a result
  // plays that track alone, then appends its radio continuation
  // (seeded by the item's menu radioId when present, else the track
  // id) so the queue continues with related/artist tracks instead
  // of the neighbouring results. The radio browse shares the
  // "radio" gate with Start radio, so a newer radio intent
  // supersedes these appends.
  function playSearchTrack(item) {
    if (!root._queueable(item)) return
    root.playTracks([item], 0)
    if (item.local === true) return
    const seed = String(item.radioId ?? "") !== ""
      ? String(item.radioId) : String(item.id ?? "")
    if (seed === "") return
    const token = root._gate("radio")
    root._call("browse", root._browseArgs("radio", seed, "", ""),
      function(result) {
        if (!root._gateOk(token)) return
        const seen = {}
        seen[String(item.id ?? "")] = true
        let added = 0
        const tracks = root._flattenKind(root._sections(result), "track")
        for (let i = 0; i < tracks.length && added < 25; i++) {
          const track = tracks[i]
          const id = String(track.id ?? "")
          if (id === "" || seen[id] || !root._queueable(track)) continue
          seen[id] = true
          root._call("queueAppend", { track: root._trackPayload(track) },
            function() { }, null)
          added++
        }
        if (added > 0 && root.queueVisible) root.loadQueue()
      }, function(error) {
        // Silent: the selected track is already playing; a failed
        // continuation must not error over a successful play.
      })
  }

  function playUrl(url, title, artist) {
    const target = String(url ?? "").trim()
    if (target === "") {
      root.notify("A URL is required for fixture playback")
      return
    }
    root._call("playUrl", {
      url: target,
      title: String(title ?? ""),
      artist: String(artist ?? "")
    }, function() { }, null)
  }

  function activateItem(item, siblings) {
    if (item === null || item === undefined) return
    root._recordActiveSearch()
    if (root._isTrack(item)) {
      // Search activations play the selected track (plus its radio
      // continuation); everywhere else the shown list is the context.
      if (root.page === "search") root.playSearchTrack(item)
      else root.playItemFrom(siblings, item)
    }
    else if (item.kind === "folder" && root.page === "local")
      root.showLocalLibrary("folder", { path: String(item.id ?? "") })
    else if (item.local === true && (item.kind === "album" || item.kind === "artist"))
      root.openLocalCollection(item.kind, item)
    else root.openItem(item)
  }

  readonly property bool offline: root.snapshot.network === "offline"
  signal itemMenuRequested(var item, var siblings, Item anchor, real x, real y)

  function _actionsInclude(holder, id) {
    return Playback.actionsInclude(holder, id)
  }

  function _snapshotActionAvailable(id) {
    return Playback.snapshotActionAvailable(root.snapshot, id)
  }

  function hasAction(holder, id) {
    return root._actionsInclude(holder, id)
      && root._snapshotActionAvailable(id)
  }

  function hasItemAction(item, id) { return root.hasAction(item, id) }
  function hasPageAction(info, id) { return root.hasAction(info, id) }

  // Add a whole mix/radio queue behind the current queue (the card
  // menu's Add to queue for mixes, which playCollection cannot
  // enumerate): fetch the radio tracks, append each queueable one.
  function queueRadioTracks(item) {
    if (item === null || item === undefined) return
    const token = root._gate("radio")
    root._call("browse",
      root._browseArgs("radio", String(item.id ?? ""), "", ""),
      function(result) {
        if (!root._gateOk(token)) return
        const tracks = root._flattenKind(root._sections(result), "track")
        let added = 0
        for (let i = 0; i < tracks.length; i++) {
          if (root._queueable(tracks[i])) {
            root._call("queueAppend",
              { track: root._trackPayload(tracks[i]) }, function() { }, null)
            added++
          }
        }
        if (added > 0) {
          root.notify("Added to queue")
          if (root.queueVisible) root.loadQueue()
        } else {
          root.notify("This mix could not be loaded.")
        }
      }, function(error) {
        if (root._gateOk(token)) root._fail(error)
      })
  }



  // Start radio for a menu item of any kind: tracks and mixes
  // ride their own ids as seeds; playlists derive RDAMPL+id;
  // albums and artists resolve their header radioId through one
  // browse (the detail info the parser already computes).
  function startRadioForItem(item) {
    if (item === null || item === undefined) return
    if (!root._playbackAllowed()) return
    const direct = String(item.radioId ?? "")
    if (direct !== "") {
      root.startRadio({ kind: "radio", id: direct })
      return
    }
    const kind = String(item.kind ?? "")
    if (kind === "playlist") {
      const bare = String(item.id ?? "").replace(/^VL/, "")
      if (bare.startsWith("PL")) {
        root.startRadio({ kind: "radio", id: "RDAMPL" + bare })
        return
      }
    }
    if (kind === "album" || kind === "artist") {
      root._call("browse", root._browseArgs(kind, String(item.id ?? ""), "", ""),
        function(result) {
          const rid = String(result?.info?.radioId ?? "")
          if (rid !== "")
            root.startRadio({ kind: "radio", id: rid })
          else
            root.notify("Radio is unavailable for this " + kind)
        }, function(error) { root._fail(error) })
      return
    }
    root.startRadio(item)
  }

  // Radio/mix seed (home "Song mixes" tiles carry kind "radio"
  // with the RD... playlist id): fetch the mix queue via the
  // radio browse and play it from the top.
  function startShuffled(info) {
    if (info === null || info === undefined) return
    const sid = String(info.shuffleId ?? "")
    if (sid === "") return
    root.startRadio({ kind: "radio", id: sid },
      String(info.shuffleParams ?? ""))
  }

  function startRadio(item, params) {
    if (item === null || item === undefined) return
    if (!root._playbackAllowed()) return
    const token = root._gate("radio")
    const args = root._browseArgs("radio", String(item.id ?? ""), "", "")
    if (params !== null && params !== undefined && String(params) !== "")
      args.params = String(params)
    root._call("browse", args,
      function(result) {
        if (!root._gateOk(token)) return
        const tracks = root._flattenKind(root._sections(result), "track")
        if (tracks.length === 0) {
          root.notify("This mix could not be loaded.")
          return
        }
        root.playTracks(tracks, 0)
      }, function(error) {
        if (root._gateOk(token)) root._fail(error)
      })
  }

  // --- browse: home / search / detail ---------------------------------------
  //
  // Every browse reply is {kind, title, sections, continuation,
  // source}. Replies land through a RequestGate token claimed at
  // send time; a superseded request's late reply is dropped.

  function _gate(key) {
    return { id: RequestGate.begin("ytMusic", key), scope: "ytMusic", key: key }
  }

  function _gateOk(token) {
    return token !== null && token !== undefined && token.id > 0
      && RequestGate.current(token)
  }

  function _browseArgs(kind, id, query, continuation, searchType, sub) {
    return Browse.browseArgs(kind, id, query, continuation, searchType, sub,
      root._normalizeSearchType)
  }

  // The one search-type list: chips, recents sections and the
  // normalizer all derive from it, so a new type lands everywhere.
  readonly property var searchTypeList: Browse.SEARCH_TYPES

  function _normalizeSearchType(value) {
    return Browse.normalizeSearchType(value, root.searchTypeList)
  }

  function searchTypeLabel(type) {
    return Browse.searchTypeLabel(type, root.searchTypeList)
  }

  function _sections(result) {
    return Browse.sections(result)
  }

  function _flatten(sections) {
    return Browse.flatten(sections)
  }

  function _flattenKind(sections, kind) {
    return Browse.flattenKind(sections, kind)
  }

  function _itemKey(item) {
    return Browse.itemKey(item)
  }

  function _dedupeAppend(existing, incoming) {
    return Browse.dedupeAppend(existing, incoming)
  }

  // Bounded model residency (windowing): appends trim the oldest
  // items once past these caps. Continuation tokens live outside the
  // retained items (searchContinuation / detail.continuation /
  // _queueOffset), so pagination keeps advancing through the full
  // result set; trimmed items are re-accessible by re-searching,
  // re-opening the detail, or reloading the queue window.
  readonly property int searchResidentLimit: 500
  readonly property int detailResidentLimit: 2000
  readonly property int queueResidentLimit: 1000

  function _trimFront(items, limit) {
    return Browse.trimFront(items, limit)
  }

  function _trimSections(sections, limit) {
    return Browse.trimSections(sections, limit)
  }

  function _genericKey(item) {
    return "page|" + String(item !== null && item !== undefined
        ? (item.kind ?? "page") : "page") + "|"
      + String(item !== null && item !== undefined ? (item.id ?? "") : "") + "|"
      + String(item !== null && item !== undefined ? (item.params ?? "") : "")
  }
  // --- library / history ------------------------------------------------

  // --- browse, search and page state ------------------------------------------
  //
  // Three single-writer sibling QtObjects own the browse/home/search/
  // detail/explore/generic page state. Aliases keep every existing
  // surface binding on the controller root; thin wrappers keep the
  // controller's public action API intact. All state writes land in
  // the owning sibling; shared IPC, RequestGate scopes, notifications,
  // settings, downloads, playback and session restore stay here.
  property YtMusicSearch searchState: YtMusicSearch {
    id: searchState
    controller: root
  }
  // YtMusicSearch.qml aliases
  property alias recentSearches: searchState.recentSearches
  property alias recentSections: searchState.recentSections
  property alias searchQuery: searchState.searchQuery
  property alias searchType: searchState.searchType
  property alias searchItems: searchState.searchItems
  property alias searchSections: searchState.searchSections
  property alias searchContinuation: searchState.searchContinuation
  property alias searchLoading: searchState.searchLoading
  property alias searchAppending: searchState.searchAppending
  property alias searchDone: searchState.searchDone
  property alias _searchToken: searchState._searchToken
  property alias _activeSearch: searchState._activeSearch
  property alias _activeSearchType: searchState._activeSearchType
  property alias suggestQueries: searchState.suggestQueries
  property alias suggestHistory: searchState.suggestHistory
  property alias suggestItems: searchState.suggestItems
  property alias _suggestForQuery: searchState._suggestForQuery
  function _recentEntry(value) { return root.searchState._recentEntry(value) }
  function _recordRecentSearch(query, type) { return root.searchState._recordRecentSearch(query, type) }
  function removeRecentSearch(entry) { return root.searchState.removeRecentSearch(entry) }
  function clearRecentSearches(type) { return root.searchState.clearRecentSearches(type) }
  function recentSectionsFor(type) { return root.searchState.recentSectionsFor(type) }
  function submitRecentSearch(entry) { return root.searchState.submitRecentSearch(entry) }
  function editSearchQuery(text) { return root.searchState.editSearchQuery(text) }
  function _looksLikeMusicUri(query) { return root.searchState._looksLikeMusicUri(query) }
  function submitSearch() { return root.searchState.submitSearch() }
  function _recordActiveSearch() { return root.searchState._recordActiveSearch() }
  function setSearchType(type) { return root.searchState.setSearchType(type) }
  function runSearch(commitRecent) { return root.searchState.runSearch(commitRecent) }
  function loadMoreSearch() { return root.searchState.loadMoreSearch() }
  function openUri(uri) { return root.searchState.openUri(uri) }
  function requestSuggest(query) { return root.searchState.requestSuggest(query) }
  function suggestionRemove(feedbackToken) { return root.searchState.suggestionRemove(feedbackToken) }
  function submitSuggestion(query) { return root.searchState.submitSuggestion(query) }
  property YtMusicBrowsePages browseState: YtMusicBrowsePages {
    id: browseState
    controller: root
  }
  // YtMusicBrowsePages.qml aliases
  property alias detailItem: browseState.detailItem
  property alias detail: browseState.detail
  property alias detailLoading: browseState.detailLoading
  property alias detailAppending: browseState.detailAppending
  property alias _browsePageCache: browseState._browsePageCache
  property alias _browseRepliesSinceTrim: browseState._browseRepliesSinceTrim
  property alias homeSections: browseState.homeSections
  property alias homeTitle: browseState.homeTitle
  property alias homeLoading: browseState.homeLoading
  property alias homeLoaded: browseState.homeLoaded
  property alias homeContinuation: browseState.homeContinuation
  property alias homeAppending: browseState.homeAppending
  property alias homePageFailed: browseState.homePageFailed
  property alias homeSectionModel: browseState.homeSectionModel
  property alias _homeSectionsRendered: browseState._homeSectionsRendered
  property alias homeInfo: browseState.homeInfo
  property alias homeMoodParams: browseState.homeMoodParams
  property alias _detailReturnPage: browseState._detailReturnPage
  property alias _detailStack: browseState._detailStack
  property alias contextArtistId: browseState.contextArtistId
  property alias _albumDiscLayouts: browseState._albumDiscLayouts
  property alias _albumDiscRequests: browseState._albumDiscRequests
  property alias _currentAlbumDiscs: browseState._currentAlbumDiscs
  property alias detailDiscLayout: browseState.detailDiscLayout
  property alias detailIsNewEpisodes: browseState.detailIsNewEpisodes
  property alias detailView: browseState.detailView
  property alias detailTracks: browseState.detailTracks
  property alias detailSections: browseState.detailSections
  property alias detailTitle: browseState.detailTitle
  property alias detailContinuation: browseState.detailContinuation
  property alias podcastItem: browseState.podcastItem
  property alias podcastReply: browseState.podcastReply
  property alias podcastLoading: browseState.podcastLoading
  property alias podcastAppending: browseState.podcastAppending
  property alias podcastContinuation: browseState.podcastContinuation
  property alias podcastInfo: browseState.podcastInfo
  property alias podcastEpisodes: browseState.podcastEpisodes
  property alias episodeItem: browseState.episodeItem
  property alias episodeReply: browseState.episodeReply
  property alias episodeLoading: browseState.episodeLoading
  property alias episodeInfo: browseState.episodeInfo
  property alias episodeTrack: browseState.episodeTrack
  property alias collectionLoading: browseState.collectionLoading
  property alias _acknowledgedPlay: browseState._acknowledgedPlay
  function _browseReplyReceived() { return root.browseState._browseReplyReceived() }
  function _detailKey(item) { return root.browseState._detailKey(item) }
  function _cachePage(key, page) { return root.browseState._cachePage(key, page) }
  function _cacheForgetAll() { return root.browseState._cacheForgetAll() }
  function _syncHomeSectionModel() { return root.browseState._syncHomeSectionModel() }
  function tapHomeChip(chip) { return root.browseState.tapHomeChip(chip) }
  function _clearHomeSectionsForSwitch() { return root.browseState._clearHomeSectionsForSwitch() }
  function loadHome() { return root.browseState.loadHome() }
  function loadMoreHome() { return root.browseState.loadMoreHome() }
  function _requestAlbumDiscs() { return root.browseState._requestAlbumDiscs() }
  function _pushDetailStack(item) { return root.browseState._pushDetailStack(item) }
  function openArtistByName(name) { return root.browseState.openArtistByName(name) }
  function openItem(item) { return root.browseState.openItem(item) }
  function loadDetail(item) { return root.browseState.loadDetail(item) }
  function loadMoreDetail() { return root.browseState.loadMoreDetail() }
  function closeDetail() { return root.browseState.closeDetail() }
  function closePodcast() { return root.browseState.closePodcast() }
  function closeEpisode() { return root.browseState.closeEpisode() }
  function loadPodcast(item) { return root.browseState.loadPodcast(item) }
  function loadMorePodcast() { return root.browseState.loadMorePodcast() }
  function loadEpisode(item) { return root.browseState.loadEpisode(item) }
  function playActionUsed(kind, id) { return root.browseState.playActionUsed(kind, id) }
  function _acceptPlayAction(kind, id, result) { return root.browseState._acceptPlayAction(kind, id, result) }
  function _failPlayAction(error) { return root.browseState._failPlayAction(error) }
  function playPageCollection(kind, id) { return root.browseState.playPageCollection(kind, id) }
  function playDetail() { return root.browseState.playDetail() }
  property YtMusicExplorePages exploreState: YtMusicExplorePages {
    id: exploreState
    controller: root
  }
  // YtMusicExplorePages.qml aliases
  property alias explorePage: exploreState.explorePage
  property alias exploreLoading: exploreState.exploreLoading
  property alias trackListMetadata: exploreState.trackListMetadata
  property alias _trackMetadataQueue: exploreState._trackMetadataQueue
  property alias _trackMetadataPending: exploreState._trackMetadataPending
  property alias _trackMetadataResults: exploreState._trackMetadataResults
  property alias _trackMetadataGate: exploreState._trackMetadataGate
  property alias exploreSections: exploreState.exploreSections
  property alias exploreLoaded: exploreState.exploreLoaded
  property alias exploreLinksCanonical: exploreState.exploreLinksCanonical
  property alias genericPageItem: exploreState.genericPageItem
  property alias genericPage: exploreState.genericPage
  property alias genericPageLoading: exploreState.genericPageLoading
  property alias genericAppending: exploreState.genericAppending
  property alias _pageStack: exploreState._pageStack
  property alias _pageReturnPage: exploreState._pageReturnPage
  property alias genericPageFromExplore: exploreState.genericPageFromExplore
  property alias genericPageIsNewEpisodes: exploreState.genericPageIsNewEpisodes
  property alias genericPageView: exploreState.genericPageView
  property alias genericPageSections: exploreState.genericPageSections
  property alias genericPageTracks: exploreState.genericPageTracks
  property alias genericPageTitle: exploreState.genericPageTitle
  property alias genericPageContinuation: exploreState.genericPageContinuation
  function loadExplore() { return root.exploreState.loadExplore() }
  function _queueTrackListMetadata(sections) { return root.exploreState._queueTrackListMetadata(sections) }
  function _pumpTrackListMetadata() { return root.exploreState._pumpTrackListMetadata() }
  function _finishTrackListMetadata(token, id, track) { return root.exploreState._finishTrackListMetadata(token, id, track) }
  function _pageArgs(item, continuation) { return root.exploreState._pageArgs(item, continuation) }
  function openPage(item) { return root.exploreState.openPage(item) }
  function closePage() { return root.exploreState.closePage() }
  function _loadGenericPage(item, continuation) { return root.exploreState._loadGenericPage(item, continuation) }
  function loadMoreGenericPage() { return root.exploreState.loadMoreGenericPage() }
  // Pure layout/sort projections live in YtMusicPageLayout.js.
  readonly property int detailsNumW: Layout.DETAILS_NUM_W
  readonly property int detailsThumbW: Layout.DETAILS_THUMB_W
  readonly property int detailsAlbumW: Layout.DETAILS_ALBUM_W
  readonly property int detailsDurationW: Layout.DETAILS_DURATION_W
  readonly property int detailsButtonsW: Layout.DETAILS_BUTTONS_W
  readonly property int detailsStreamsW: Layout.DETAILS_STREAMS_W
  readonly property int detailsYearW: Layout.DETAILS_YEAR_W
  readonly property int cardGap: Layout.CARD_GAP
  readonly property int cardMinW: Layout.CARD_MIN_W
  function cardColumnsForWidth(w) { return Layout.cardColumnsForWidth(w) }
  function cardWidthForWidth(w) { return Layout.cardWidthForWidth(w) }
  function trackColumns(tracks, rowWidth) { return Layout.trackColumns(tracks, rowWidth) }
  function detailsTitleWidth(rowWidth, columns, extraW) {
    return Layout.detailsTitleWidth(rowWidth, columns, extraW)
  }
  function sortTrackItems(items, column, descending) {
    return Layout.sortTrackItems(items, column, descending)
  }
  function trackOrder(source, col, descending) {
    return Layout.trackOrder(source, col, descending)
  }
  function _withDiscs(detail, layout) { return Layout.withDiscs(detail, layout) }

  // --- Queue --------------------------------------------------------------
  //
  // YtMusicQueue owns the queue window state and queue actions.
  // Aliases keep every existing surface binding on the controller
  // root; thin wrappers keep its public action API intact.
  property YtMusicQueue queueState: YtMusicQueue {
    id: queueState
    controller: root
  }
  property alias queueEntries: queueState.queueEntries
  property alias queueLength: queueState.queueLength
  property alias _queueOffset: queueState._queueOffset
  property alias queueLoading: queueState.queueLoading
  property alias queueVisible: queueState.queueVisible
  property alias _queueRevisionLoaded: queueState._queueRevisionLoaded
  property alias queueHasMore: queueState.queueHasMore
  property alias queuePanelOpen: queueState.queuePanelOpen
  property alias queuePanelPref: queueState.queuePanelPref
  property alias queuePanelWidthSetting: queueState.queuePanelWidthSetting

  function noteQueueVisible(on) { return root.queueState.noteQueueVisible(on) }
  function toggleQueuePanel() { return root.queueState.toggleQueuePanel() }
  function closeQueuePanel() { return root.queueState.closeQueuePanel() }
  function loadQueue() { return root.queueState.loadQueue() }
  function loadMoreQueue() { return root.queueState.loadMoreQueue() }
  function _trimQueue(entries) { return root.queueState._trimQueue(entries) }
  function _loadQueueWindow(offset, replace) { return root.queueState._loadQueueWindow(offset, replace) }
  function playQueueEntry(entryId) { return root.queueState.playQueueEntry(entryId) }
  function addToQueue(track) { return root.queueState.addToQueue(track) }
  function playNext(track) { return root.queueState.playNext(track) }
  function playCollectionItem(item, append) { return root.queueState.playCollectionItem(item, append) }
  function removeQueueEntry(entryId) { return root.queueState.removeQueueEntry(entryId) }
  function moveQueueEntry(entryId, toIndex, localToIndex) { return root.queueState.moveQueueEntry(entryId, toIndex, localToIndex) }
  function clearQueue() { return root.queueState.clearQueue() }

  property YtMusicDownloads downloadsState: YtMusicDownloads {
    id: downloadsState
    controller: root
  }

  // --- downloads --------------------------------------------------------------
  //
  // YtMusicDownloads owns the download state machine, job lists,
  // collection progress and completion toasts. The aliases below
  // keep every surface's existing controller bindings; the thin
  // wrappers keep the controller's public action API intact.
  property alias downloadCounts: downloadsState.downloadCounts
  property alias _downloadActiveIds: downloadsState._downloadActiveIds
  property alias _downloadedLive: downloadsState._downloadedLive
  property alias downloadBatch: downloadsState.downloadBatch
  property alias downloadCollections: downloadsState.downloadCollections
  property alias downloadChanges: downloadsState.downloadChanges
  property alias activeDownloads: downloadsState.activeDownloads
  property alias queuedDownloads: downloadsState.queuedDownloads
  property alias failedDownloads: downloadsState.failedDownloads
  property alias doneDownloads: downloadsState.doneDownloads
  property alias doneDownloadsTotal: downloadsState.doneDownloadsTotal
  property alias downloadsLoading: downloadsState.downloadsLoading
  property alias downloadsVisible: downloadsState.downloadsVisible
  property alias _downloadsSeq: downloadsState._downloadsSeq
  property alias _downloadRevision: downloadsState._downloadRevision
  property alias _singleDoneWait: downloadsState._singleDoneWait
  property alias _batchWait: downloadsState._batchWait

  function isTrackDownloaded(track) { return root.downloadsState.isTrackDownloaded(track) }
  function downloadActive(trackId) { return root.downloadsState.downloadActive(trackId) }
  function collectionDownload(browseId) { return root.downloadsState.collectionDownload(browseId) }
  function downloadTracks(tracks, onDone) { root.downloadsState.downloadTracks(tracks, onDone) }
  function downloadCollection(kind, browseId, onDone) {
    root.downloadsState.downloadCollection(kind, browseId, onDone)
  }
  function cancelDownload(trackId, onDone) { root.downloadsState.cancelDownload(trackId, onDone) }
  function removeDownload(trackId, deleteFile, onDone) {
    root.downloadsState.removeDownload(trackId, deleteFile, onDone)
  }
  function retryDownload(trackId) { root.downloadsState.retryDownload(trackId) }
  function clearFinishedDownloads() { root.downloadsState.clearFinishedDownloads() }
  function loadDownloads() { root.downloadsState.loadDownloads() }
  function loadMoreDownloads() { root.downloadsState.loadMoreDownloads() }
  function _applyCollections(collections) { root.downloadsState._applyCollections(collections) }
  function _loadDownloadsWindow(offset, append) {
    root.downloadsState._loadDownloadsWindow(offset, append)
  }
  function _onDownloadsChanged(event) { root.downloadsState._onDownloadsChanged(event) }

  // --- local library -----------------------------------------------------------
  //
  // YtMusicLocalLibrary owns local-library navigation and rescan.
  // Aliases keep every existing surface binding on the controller
  // root; thin wrappers keep its public action API intact.
  property YtMusicLocalLibrary localState: YtMusicLocalLibrary {
    id: localState
    controller: root
  }
  property alias localQuery: localState.localQuery
  property alias localPage: localState.localPage
  property alias localSummary: localState.localSummary
  property alias localLoading: localState.localLoading
  property alias _localHistory: localState._localHistory
  property alias localCanGoBack: localState.localCanGoBack
  property alias localInfo: localState.localInfo

  function showLocalLibrary(view, args) { return root.localState.showLocalLibrary(view, args) }
  function _openLocalView(query) { return root.localState._openLocalView(query) }
  function openLocalCollection(view, item) { return root.localState.openLocalCollection(view, item) }
  function backLocalLibrary() { return root.localState.backLocalLibrary() }
  function loadLocalLibrary(offset) { return root.localState.loadLocalLibrary(offset) }
  function rescanLocalLibrary() { return root.localState.rescanLocalLibrary() }
  function deleteLocalTrack(trackId) { return root.localState.deleteLocalTrack(trackId) }
  // --- Lyrics --------------------------------------------------------------
  //
  // YtMusicLyrics owns current-track lyrics state, adapter and on-demand reads.
  // Aliases keep every existing surface binding on the controller
  // root; thin wrappers keep its public action API intact.
  property YtMusicLyrics lyricsState: YtMusicLyrics {
    id: lyricsState
    controller: root
  }
  property alias currentLyricsTrackId: lyricsState.currentLyricsTrackId
  property alias lyricsStatus: lyricsState.lyricsStatus
  property alias currentLyrics: lyricsState.currentLyrics
  property alias lyricsVisible: lyricsState.lyricsVisible
  property alias lyricsReady: lyricsState.lyricsReady
  property alias lyricsLines: lyricsState.lyricsLines
  property alias lyricsSynced: lyricsState.lyricsSynced
  property alias lyricsText: lyricsState.lyricsText
  property alias playerAdapter: lyricsState.playerAdapter
  property alias lyricsPaneState: lyricsState.lyricsPaneState
  property alias lyricsUnavailable: lyricsState.lyricsUnavailable

  function _renderableLyricsLines(lyrics) { return root.lyricsState._renderableLyricsLines(lyrics) }
  function _keyDurationFor(track, snap) { return root.lyricsState._keyDurationFor(track, snap) }
  function _lyricsKeyDuration() { return root.lyricsState._lyricsKeyDuration() }
  function _lyricsKeyFor(track, duration) { return root.lyricsState._lyricsKeyFor(track, duration) }
  function _seedLyricsCacheFor(track, duration, status, lyrics) { return root.lyricsState._seedLyricsCacheFor(track, duration, status, lyrics) }
  function _seedLyricsCache(status, lyrics) { return root.lyricsState._seedLyricsCache(status, lyrics) }
  function _applyLyrics(trackId, status, lyrics) { return root.lyricsState._applyLyrics(trackId, status, lyrics) }
  function _onLyricsChanged(payload) { return root.lyricsState._onLyricsChanged(payload) }
  function refreshLyrics() { return root.lyricsState.refreshLyrics() }
  function setLyricsVisible(visible) { return root.lyricsState.setLyricsVisible(visible) }
  function toggleLyrics() { return root.lyricsState.toggleLyrics() }
  function fetchLyrics(title, artist, album, durationSec, onDone) { return root.lyricsState.fetchLyrics(title, artist, album, durationSec, onDone) }
  function saveLyrics(force, onDone) { return root.lyricsState.saveLyrics(force, onDone) }
  // --- Artwork --------------------------------------------------------------
  //
  // YtMusicArtwork owns the bounded artwork demand cache and expanded overlay.
  // Aliases keep every existing surface binding on the controller
  // root; thin wrappers keep its public action API intact.
  property YtMusicArtwork artworkState: YtMusicArtwork {
    id: artworkState
    controller: root
  }
  property alias artworkExpanded: artworkState.artworkExpanded
  property alias artworkExpandedUrl: artworkState.artworkExpandedUrl
  property alias _expandedArtUrl: artworkState._expandedArtUrl
  property alias _artworkPaths: artworkState._artworkPaths
  property alias _artworkTiers: artworkState._artworkTiers
  property alias _artworkIncoming: artworkState._artworkIncoming
  property alias _artworkFlushQueued: artworkState._artworkFlushQueued
  property alias _artworkPending: artworkState._artworkPending
  property alias _barArtUrl: artworkState._barArtUrl
  property alias _artworkOrder: artworkState._artworkOrder
  property alias _artworkWanted: artworkState._artworkWanted
  property alias _artworkFailed: artworkState._artworkFailed
  property alias _artworkInvalidated: artworkState._artworkInvalidated
  property alias artworkCacheLimit: artworkState.artworkCacheLimit

  function _setExpandedArtwork(url) { return root.artworkState._setExpandedArtwork(url) }
  function openArtwork() { return root.artworkState.openArtwork() }
  function openArtworkUrl(url) { return root.artworkState.openArtworkUrl(url) }
  function closeArtwork() { return root.artworkState.closeArtwork() }
  function _artKey(url, size) { return root.artworkState._artKey(url, size) }
  function _artUrlOfKey(key) { return root.artworkState._artUrlOfKey(key) }
  function _artTouch(key) { return root.artworkState._artTouch(key) }
  function artworkSourceForUrl(url, size) { return root.artworkState.artworkSourceForUrl(url, size) }
  function _publishArtworkPaths(paths) { return root.artworkState._publishArtworkPaths(paths) }
  function artworkSourceForTrack(track, size) { return root.artworkState.artworkSourceForTrack(track, size) }
  function _artUrlOfInput(input) { return root.artworkState._artUrlOfInput(input) }
  function artworkFor(input, edge) { return root.artworkState.artworkFor(input, edge) }
  function ensureArtworkFor(input, edge) { return root.artworkState.ensureArtworkFor(input, edge) }
  function _artParseKey(key, edge) { return root.artworkState._artParseKey(key, edge) }
  function releaseArtworkFor(key, edge) { return root.artworkState.releaseArtworkFor(key, edge) }
  function invalidateArtworkFor(key, edge) { return root.artworkState.invalidateArtworkFor(key, edge) }
  function ensureArtwork(url, size) { return root.artworkState.ensureArtwork(url, size) }
  function _fetchArtwork(key, url, size) { return root.artworkState._fetchArtwork(key, url, size) }
  function _failArtwork(key) { return root.artworkState._failArtwork(key) }
  function _armArtworkRetry() { return root.artworkState._armArtworkRetry() }
  function _artworkRetryDue() { return root.artworkState._artworkRetryDue() }
  function _storeArtwork(key, path) { return root.artworkState._storeArtwork(key, path) }
  function _flushArtwork() { return root.artworkState._flushArtwork() }
  function releaseArtworkDemand(url, size) { return root.artworkState.releaseArtworkDemand(url, size) }
  function invalidateArtwork(url, size) { return root.artworkState.invalidateArtwork(url, size) }
  function _reRequestWantedArtwork() { return root.artworkState._reRequestWantedArtwork() }
  function _onArtworkReady(url, size, path) { return root.artworkState._onArtworkReady(url, size, path) }
  function _resetArtworkCache() {
    root.artworkState._resetForCacheClear()
  }


  // --- library, account writes and broadcast reconciliation ------------------
  //
  // Four single-writer sibling QtObjects own the remaining library,
  // history, account-write and reconciliation state:
  //   YtMusicLibrary.qml         — library/history segments, liked page,
  //                                sidebar playlists, played episodes,
  //                                hidden overlay and backend broadcasts
  //   YtMusicAccountWrites.qml   — like/dislike overrides, library and
  //                                subscription saves, playlist create/edit,
  //                                recommendation feedback and credits
  //   YtMusicPlaylistWrites.qml  — owned-playlist row edits, history
  //                                removal, deletion and suggestions
  // Pure projections live in YtMusicLibrary.js (node-vm unit suite
  // yt-music-library). Aliases keep every surface binding on the
  // controller root; thin wrappers keep its public action API intact.
  property YtMusicLibrary libraryState: YtMusicLibrary {
    id: libraryState
    controller: root
  }
  property YtMusicAccountWrites accountWritesState: YtMusicAccountWrites {
    id: accountWritesState
    controller: root
  }
  property YtMusicPlaylistWrites playlistWritesState: YtMusicPlaylistWrites {
    id: playlistWritesState
    controller: root
  }
  // YtMusicLibrary.qml aliases
  property alias playedEpisodes: libraryState.playedEpisodes
  property alias _libSegs: libraryState._libSegs
  property alias _libSegStale: libraryState._libSegStale
  property alias libraryAuthRequired: libraryState.libraryAuthRequired
  property alias _librarySegments: libraryState._librarySegments
  property alias libraryLoading: libraryState.libraryLoading
  property alias libraryNeedsSignIn: libraryState.libraryNeedsSignIn
  property alias libraryEmpty: libraryState.libraryEmpty
  property alias likedPage: libraryState.likedPage
  property alias likedLoading: libraryState.likedLoading
  property alias _likedLoaded: libraryState._likedLoaded
  property alias likedTracks: libraryState.likedTracks
  property alias _hiddenState: libraryState._hiddenState
  property alias _hiddenApplied: libraryState._hiddenApplied
  property alias _hasHiddenItems: libraryState._hasHiddenItems
  property alias _optimisticPlaylistIds: libraryState._optimisticPlaylistIds
  property alias sidebarPlaylists: libraryState.sidebarPlaylists
  // YtMusicAccountWrites.qml aliases
  property alias likeErrorText: accountWritesState.likeErrorText
  property alias likedBusy: accountWritesState.likedBusy
  property alias librarySaveBusy: accountWritesState.librarySaveBusy
  property alias _likedOverrides: accountWritesState._likedOverrides
  property alias _dislikedOverrides: accountWritesState._dislikedOverrides
  property alias subscribeBusy: accountWritesState.subscribeBusy
  property alias _artistTrackCounts: accountWritesState._artistTrackCounts
  property alias creditsReply: accountWritesState.creditsReply
  property alias creditsOpen: accountWritesState.creditsOpen
  // YtMusicPlaylistWrites.qml aliases
  property alias pendingPlaylistDelete: playlistWritesState.pendingPlaylistDelete
  property alias suggestionsItems: playlistWritesState.suggestionsItems
  property alias suggestionsContinuation: playlistWritesState.suggestionsContinuation
  property alias suggestionsPlaylistId: playlistWritesState.suggestionsPlaylistId
  property alias suggestionsForId: playlistWritesState.suggestionsForId
  property alias suggestionsLoading: playlistWritesState.suggestionsLoading
  function isEpisodeEntry(item) { return root.libraryState.isEpisodeEntry(item) }
  function episodePlayedKey(item) { return root.libraryState.episodePlayedKey(item) }
  function isEpisodePlayed(item) { return root.libraryState.isEpisodePlayed(item) }
  function isNewEpisodesSource(item) { return root.libraryState.isNewEpisodesSource(item) }
  function _withoutPlayedEpisodes(sections) { return root.libraryState._withoutPlayedEpisodes(sections) }
  function _withoutPlayedEpisodesPage(page) { return root.libraryState._withoutPlayedEpisodesPage(page) }
  function setEpisodePlayed(item, played) { return root.libraryState.setEpisodePlayed(item, played) }
  function _markLibSegStale(seg) { return root.libraryState._markLibSegStale(seg) }
  function _clearLibSegStale(seg) { return root.libraryState._clearLibSegStale(seg) }
  function _setLibSeg(seg, patch) { return root.libraryState._setLibSeg(seg, patch) }
  function librarySegPage(seg) { return root.libraryState.librarySegPage(seg) }
  function librarySegSections(seg) { return root.libraryState.librarySegSections(seg) }
  function librarySegContinuation(seg) { return root.libraryState.librarySegContinuation(seg) }
  function librarySegLoading(seg) { return root.libraryState.librarySegLoading(seg) }
  function librarySegAppending(seg) { return root.libraryState.librarySegAppending(seg) }
  function librarySegTitle(seg) { return root.libraryState.librarySegTitle(seg) }
  function loadLiked() { return root.libraryState.loadLiked() }
  function playLiked() { return root.libraryState.playLiked() }
  function _libraryArgs(segment, continuation) { return root.libraryState._libraryArgs(segment, continuation) }
  function loadLibraryAll() { return root.libraryState.loadLibraryAll() }
  function loadLibrary() { return root.libraryState.loadLibrary() }
  function _loadLibrarySegment(segment, continuation) { return root.libraryState._loadLibrarySegment(segment, continuation) }
  function loadMoreLibrarySegment(segment) { return root.libraryState.loadMoreLibrarySegment(segment) }
  function openLikedTab() { return root.libraryState.openLikedTab() }
  function signIn(cookie, onDone) { return root.libraryState.signIn(cookie, onDone) }
  function signOut(onDone) { return root.libraryState.signOut(onDone) }
  function hiddenKeyFor(item) { return root.libraryState.hiddenKeyFor(item) }
  function isItemHidden(item) { return root.libraryState.isItemHidden(item) }
  function _hideKey(key) { return root.libraryState._hideKey(key) }
  function _unhideKey(key) { return root.libraryState._unhideKey(key) }
  function visibleItems(items) { return root.libraryState.visibleItems(items) }
  function allItemsHidden(items) { return root.libraryState.allItemsHidden(items) }
  function _markApplied(command, scopes) { return root.libraryState._markApplied(command, scopes) }
  function _clearApplied(mark) { return root.libraryState._clearApplied(mark) }
  function _consumeApplied(command, scopes) { return root.libraryState._consumeApplied(command, scopes) }
  function _playlistScopes(playlistId) { return root.libraryState._playlistScopes(playlistId) }
  function requestLibraryPlaylists() { return root.libraryState.requestLibraryPlaylists() }
  function playlistInLibrary(id) { return root.libraryState.playlistInLibrary(id) }
  function _onLibraryPlaylists(payload) { return root.libraryState._onLibraryPlaylists(payload) }
  function _onForceFetch() { return root.libraryState._onForceFetch() }
  function _onLibraryChanged(payload) { return root.libraryState._onLibraryChanged(payload) }
  function hideItemLocally(item) { return root.libraryState.hideItemLocally(item) }
  function unhideItemLocally(item) { return root.libraryState.unhideItemLocally(item) }
  function hideArtistLocally(artistId, artistName) { return root.libraryState.hideArtistLocally(artistId, artistName) }
  function unhideArtistLocally(artistId, artistName) { return root.libraryState.unhideArtistLocally(artistId, artistName) }
  function trackLiked(item) { return root.accountWritesState.trackLiked(item) }
  function _recordLiked(trackId, liked) { return root.accountWritesState._recordLiked(trackId, liked) }
  function trackDisliked(item) { return root.accountWritesState.trackDisliked(item) }
  function _recordDisliked(trackId, disliked) { return root.accountWritesState._recordDisliked(trackId, disliked) }
  function _restoreLikeOverrides(trackId, prevLiked, prevDisliked) { return root.accountWritesState._restoreLikeOverrides(trackId, prevLiked, prevDisliked) }
  function setLiked(trackId, liked, onDone) { return root.accountWritesState.setLiked(trackId, liked, onDone) }
  function setDisliked(trackId, disliked, onDone) { return root.accountWritesState.setDisliked(trackId, disliked, onDone) }
  function librarySaveForItem(item, saved, onDone) { return root.accountWritesState.librarySaveForItem(item, saved, onDone) }
  function songLibrarySave(track, save, onDone) { return root.accountWritesState.songLibrarySave(track, save, onDone) }
  function librarySave(playlistId, saved, onDone) { return root.accountWritesState.librarySave(playlistId, saved, onDone) }
  function artistTrackCount(browseId) { return root.accountWritesState.artistTrackCount(browseId) }
  function _onArtistTrackCount(payload) { return root.accountWritesState._onArtistTrackCount(payload) }
  function _clearLikeError() { return root.accountWritesState._clearLikeError() }
  function _clearForSignOut() { return root.libraryState._clearForSignOut() }
  function subscribe(channelId, subscribed, browseId, onDone) { return root.accountWritesState.subscribe(channelId, subscribed, browseId, onDone) }
  function createPlaylist(title, onDone) { return root.accountWritesState.createPlaylist(title, onDone) }
  function editPlaylist(playlistId, fields, onDone) { return root.accountWritesState.editPlaylist(playlistId, fields, onDone) }
  function _feedback(token, onDone) { return root.accountWritesState._feedback(token, onDone) }
  function notInterested(item) { return root.accountWritesState.notInterested(item) }
  function hideArtist(item) { return root.accountWritesState.hideArtist(item) }
  function viewCredits(item) { return root.accountWritesState.viewCredits(item) }
  function closeCredits() { return root.accountWritesState.closeCredits() }
  function saveEpisode(videoId, saved, onDone) { return root.accountWritesState.saveEpisode(videoId, saved, onDone) }
  function _barePlaylistId(id) { return root.accountWritesState._barePlaylistId(id) }
  function _writeErrorText(prefix, error) { return root.accountWritesState._writeErrorText(prefix, error) }
  function _settleWriteBusy(onOk, onFail) { return root.accountWritesState._settleWriteBusy(onOk, onFail) }
  function clearSuggestions() { return root.playlistWritesState.clearSuggestions() }
  function loadSuggestions(item) { return root.playlistWritesState.loadSuggestions(item) }
  function refreshSuggestions() { return root.playlistWritesState.refreshSuggestions() }
  function _loadSuggestionsBatch(browseId, continuation) { return root.playlistWritesState._loadSuggestionsBatch(browseId, continuation) }
  function addSuggestion(track) { return root.playlistWritesState.addSuggestion(track) }
  function _publishDetail(detail) { return root.playlistWritesState._publishDetail(detail) }
  function _forgetDetailCache(item) { return root.playlistWritesState._forgetDetailCache(item) }
  function _removeDetailTrack(item) { return root.playlistWritesState._removeDetailTrack(item) }
  function _addedSetIdFor(result, videoId) { return root.playlistWritesState._addedSetIdFor(result, videoId) }
  function _findTrackById(trackId) { return root.playlistWritesState._findTrackById(trackId) }
  function _appendToOpenPlaylist(playlistId, trackItem, addedSetId) { return root.playlistWritesState._appendToOpenPlaylist(playlistId, trackItem, addedSetId) }
  function _reorderDetailTrack(setVideoId, beforeSetVideoId) { return root.playlistWritesState._reorderDetailTrack(setVideoId, beforeSetVideoId) }
  function _removeHistoryTrack(item) { return root.playlistWritesState._removeHistoryTrack(item) }
  function removeTrackFromPlaylist(playlistId, item, onDone) { return root.playlistWritesState.removeTrackFromPlaylist(playlistId, item, onDone) }
  function movePlaylistTrack(playlistId, moved, before, onDone) { return root.playlistWritesState.movePlaylistTrack(playlistId, moved, before, onDone) }
  function detailInfoForMove() { return root.playlistWritesState.detailInfoForMove() }
  function requestDeletePlaylist(item) { return root.playlistWritesState.requestDeletePlaylist(item) }
  function dismissDeletePlaylist() { return root.playlistWritesState.dismissDeletePlaylist() }
  function deletePlaylist(playlistId, onDone) { return root.playlistWritesState.deletePlaylist(playlistId, onDone) }
  function _leaveDeletedPlaylist(playlistId) { return root.playlistWritesState._leaveDeletedPlaylist(playlistId) }
  function removeTrackFromHistory(item, onDone) { return root.playlistWritesState.removeTrackFromHistory(item, onDone) }
  function addTrackToPlaylist(playlistId, trackId, onDone) { return root.playlistWritesState.addTrackToPlaylist(playlistId, trackId, onDone) }

  // --- navigation -------------------------------------------------------------

  function setPage(next) {
    const page = String(next ?? "home")
    // Settings is a popup, not a page: the old navigation spelling
    // opens it over whatever page is current and changes nothing.
    if (page === "settings") {
      root.openSettings()
      return
    }
    // The Liked tab is always in the rail but inert signed out (its
    // row shows why); refuse entering it here too, so no entry path
    // — rail, walk, or programmatic — lands on a dead page. A session
    // expiring while already on it keeps the page's sign-in prompt.
    if (page === "liked" && !root.accountAuthenticated) return
    // Any page change closes the lyrics overlay: it belongs to the
    // page it was opened over, and this is the one choke point
    // every navigation path (rail, walk, detail open) funnels
    // through. Direct assignment — no re-entrant setPage, and the
    // toggle's refreshLyrics side effect does not run on close.
    const changedPage = page !== root.page
    if (changedPage) root.lyricsVisible = false
    // Tab ownership (see _navTabKey): entering a tab root claims
    // that tab; detail/generic pages leave the claim untouched,
    // so stacks opened from a tab keep it selected.
    if (page === "home" || page === "search" || page === "library"
        || page === "explore" || page === "downloads" || page === "liked" || page === "local")
      root._navTabKey = page
    root.page = page
    root.queueVisible = root.queuePanelOpen
    root.downloadsVisible = page === "downloads"
    // Artwork is deliberately NOT pruned on page change: the demand
    // cache is a bounded LRU (_storeArtwork, 128 tiers), and dropping
    // every tier except the current track made each reopened page
    // re-stream its tiles in one by one. Warm page opens now reuse
    // the tiers already decoded; clearCache remains the explicit
    // release. (changedPage still gates the lyrics close above.)
    if (page === "home" && !root.homeLoaded && !root.homeLoading)
      root.loadHome()
    // Queue loads from QueuePanel.onCompleted; firing loadQueue here
    // too produced a duplicate queueWindow per entry (RequestGate
    // superseded the first, wasting one IPC round trip each time).
  }

  // The settings popup's open/close requests, from the rail gear,
  // the in-page sign-in prompts, the error banner and the popup's
  // own close paths (after its reveal-out finishes). The current
  // page is never touched either way.
  function openSettings() {
    root.settingsOpen = true
  }

  function closeSettings() {
    root.settingsOpen = false
  }

  // --- session snapshot (application-runtime checkpoint) ----------------------
  //
  // Plain navigation data only: the current page and tab claim, the
  // committed search, the detail/generic back stacks as plain
  // {kind, id, title, params} entries, and the local-library query
  // and its history. Live browse items are never captured (their
  // pages reload through the normal loaders on restore), and no
  // playback fact is read, so sessionKey changes on navigation and
  // search commits only - never per frame. The owner strips the search
  // query before checkpointing to session.json, so it survives hide/show
  // in the owner process but never a cold launch.
  readonly property string sessionKey: JSON.stringify({
    page: root.page,
    navTabKey: root._navTabKey,
    searchQuery: root._activeSearch,
    searchType: root._activeSearchType,
    detailItem: root._sessionEntry(root.detailItem),
    podcastItem: root._sessionEntry(root.podcastItem),
    episodeItem: root._sessionEntry(root.episodeItem),
    genericPageItem: root._sessionEntry(root.genericPageItem),
    detailReturnPage: root._detailReturnPage,
    detailStack: root._sessionEntries(root._detailStack),
    pageReturnPage: root._pageReturnPage,
    pageStack: root._sessionEntries(root._pageStack),
    localQuery: root._sessionLocalQuery(root.localQuery),
    localHistory: root._sessionLocalQueries(root._localHistory)
  })

  // One stack/current entry as plain data, or null without an id.
  // Length-duck-typed lists (see _actionsInclude): entries arrive
  // as QML var values from more than one context.
  function _sessionEntry(item) {
    if (item === null || item === undefined || typeof item !== "object")
      return null
    let id = String(item.id ?? "")
    if (id === "")
      id = String(item.podcastId ?? item.episodeId ?? "")
    if (id === "") return null
    const entry = { kind: String(item.kind ?? ""), id: id,
      title: String(item.title ?? "") }
    const podcastId = String(item.podcastId ?? "")
    if (podcastId !== "") entry.podcastId = podcastId
    const episodeId = String(item.episodeId ?? "")
    if (episodeId !== "") entry.episodeId = episodeId
    const params = String(item.params ?? "")
    if (params !== "") entry.params = params
    return entry
  }

  function _sessionEntries(items) {
    const out = []
    if (items === null || items === undefined
        || typeof items.length !== "number") return out
    for (let i = 0; i < items.length; i++) {
      const entry = root._sessionEntry(items[i])
      if (entry !== null) out.push(entry)
    }
    return out
  }

  // A local-library query as plain scalars only (view plus the
  // target/path/query spellings the local page passes through).
  function _sessionLocalQuery(query) {
    const view = query !== null && query !== undefined
      && typeof query === "object" ? String(query.view ?? "") : ""
    const out = { view: view !== "" ? view : "home" }
    if (query === null || query === undefined || typeof query !== "object")
      return out
    const keys = Object.keys(query)
    for (let i = 0; i < keys.length; i++) {
      if (keys[i] === "view") continue
      const value = query[keys[i]]
      const type = typeof value
      if (type === "string" || type === "number" || type === "boolean")
        out[keys[i]] = value
    }
    return out
  }

  function _sessionLocalQueries(list) {
    const out = []
    if (list === null || list === undefined
        || typeof list.length !== "number") return out
    for (let i = 0; i < list.length; i++)
      out.push(root._sessionLocalQuery(list[i]))
    return out
  }

  // Read-only: builds fresh plain objects, writes nothing.
  function sessionSnapshot() {
    const state = {
      version: 1,
      page: root.page,
      navTabKey: root._navTabKey,
      search: { query: root._activeSearch, type: root._activeSearchType },
      detailReturnPage: root._detailReturnPage,
      detailStack: root._sessionEntries(root._detailStack),
      pageReturnPage: root._pageReturnPage,
      pageStack: root._sessionEntries(root._pageStack),
      localQuery: root._sessionLocalQuery(root.localQuery),
      localHistory: root._sessionLocalQueries(root._localHistory)
    }
    const detail = root._sessionEntry(root.detailItem)
    if (detail !== null) state.detailItem = detail
    const podcast = root._sessionEntry(root.podcastItem)
    if (podcast !== null) state.podcastItem = podcast
    const episode = root._sessionEntry(root.episodeItem)
    if (episode !== null) state.episodeItem = episode
    const generic = root._sessionEntry(root.genericPageItem)
    if (generic !== null) state.genericPageItem = generic
    return state
  }

  function _restorePage(value) {
    const page = String(value ?? "")
    const known = ["home", "search", "library", "explore", "downloads",
      "liked", "local", "detail", "podcast", "episode", "page"]
    return known.indexOf(page) >= 0 ? page : "home"
  }

  // A restored detail-stack entry: only detail/podcast/episode
  // kinds are ever pushed (see _pushDetailStack), so track, radio
  // and generic entries are dropped rather than risking playback
  // through a loader that expects a browse page.
  function _restoreDetailEntry(value) {
    const entry = root._sessionEntry(value)
    if (entry === null) return null
    if (entry.kind === "track" || entry.kind === "radio"
        || entry.kind === "page") return null
    if (entry.kind === "") entry.kind = "playlist"
    return entry
  }

  function _restoreDetailEntries(list) {
    const out = []
    if (list === null || list === undefined
        || typeof list.length !== "number") return out
    for (let i = 0; i < list.length; i++) {
      const entry = root._restoreDetailEntry(list[i])
      if (entry !== null) out.push(entry)
    }
    return out
  }

  // A restored generic-page entry, normalized the way openPage
  // normalizes its target (track pages ride the page machinery).
  function _restorePageEntry(value) {
    const entry = root._sessionEntry(value)
    if (entry === null) return null
    entry.kind = entry.kind === "track" ? "track" : "page"
    return entry
  }

  function _restorePageEntries(list) {
    const out = []
    if (list === null || list === undefined
        || typeof list.length !== "number") return out
    for (let i = 0; i < list.length; i++) {
      const entry = root._restorePageEntry(list[i])
      if (entry !== null) out.push(entry)
    }
    return out
  }

  // Assigns the restored stacks and current items directly, then
  // loads the visible page through the loaders navigation already
  // uses. Restored entries never pass through openItem (it plays
  // track-kind items) and the search re-run commits no recent.
  function restoreSession(state) {
    if (state === null || state === undefined || typeof state !== "object")
      return false
    let detailItem = root._restoreDetailEntry(state.detailItem)
    if (detailItem !== null && (detailItem.kind === "podcast"
        || detailItem.kind === "episode")) detailItem = null
    let podcastItem = root._sessionEntry(state.podcastItem)
    if (podcastItem !== null && podcastItem.kind !== ""
        && podcastItem.kind !== "podcast") podcastItem = null
    if (podcastItem !== null) podcastItem.kind = "podcast"
    let episodeItem = root._sessionEntry(state.episodeItem)
    if (episodeItem !== null && episodeItem.kind !== ""
        && episodeItem.kind !== "episode") episodeItem = null
    if (episodeItem !== null) episodeItem.kind = "episode"
    const genericPageItem = root._restorePageEntry(state.genericPageItem)
    const detailReturnPage = root._restorePage(state.detailReturnPage)
    const pageReturnPage = root._restorePage(state.pageReturnPage)
    let page = root._restorePage(state.page)
    if (page === "detail" && detailItem === null)
      page = detailReturnPage
    if (page === "podcast" && podcastItem === null)
      page = detailReturnPage
    if (page === "episode" && episodeItem === null)
      page = detailReturnPage
    if (page === "page" && genericPageItem === null)
      page = pageReturnPage
    if ((page === "detail" && detailItem === null)
        || (page === "podcast" && podcastItem === null)
        || (page === "episode" && episodeItem === null)
        || (page === "page" && genericPageItem === null))
      page = "home"
    const tabs = ["home", "search", "library", "explore", "downloads",
      "liked", "local"]
    let navTabKey = String(state.navTabKey ?? "")
    if (tabs.indexOf(navTabKey) < 0) {
      if (tabs.indexOf(page) >= 0) navTabKey = page
      else if (tabs.indexOf(detailReturnPage) >= 0)
        navTabKey = detailReturnPage
      else if (tabs.indexOf(pageReturnPage) >= 0)
        navTabKey = pageReturnPage
      else navTabKey = "home"
    }
    const search = state.search !== null && state.search !== undefined
      && typeof state.search === "object" ? state.search : ({})
    root._detailStack = root._restoreDetailEntries(state.detailStack)
    root._detailReturnPage = detailReturnPage
    root._pageStack = root._restorePageEntries(state.pageStack)
    root._pageReturnPage = pageReturnPage
    root.detailItem = detailItem
    root.podcastItem = podcastItem
    root.episodeItem = episodeItem
    root.genericPageItem = genericPageItem
    root._localHistory = root._sessionLocalQueries(state.localHistory)
    root.localQuery = root._sessionLocalQuery(state.localQuery)
    root._navTabKey = navTabKey
    root.searchQuery = String(search.query ?? state.searchQuery ?? "")
    root.searchType = root._normalizeSearchType(
      search.type ?? state.searchType ?? "")
    root.runSearch(false)
    if (page === "detail") root.loadDetail(detailItem)
    else if (page === "podcast") root.loadPodcast(podcastItem)
    else if (page === "episode") root.loadEpisode(episodeItem)
    else if (page === "page") root._loadGenericPage(genericPageItem, "")
    else if (page === "local") root.loadLocalLibrary()
    root.setPage(page)
    // setPage claims the tab for tab-root pages; restore the captured
    // claim afterwards so stack excursions keep their tab selected.
    root._navTabKey = navTabKey
    return true
  }

  // --- Settings --------------------------------------------------------------
  //
  // YtMusicSettings owns settings, diagnostics and cache maintenance.
  // Aliases keep every existing surface binding on the controller
  // root; thin wrappers keep its public action API intact.
  property YtMusicSettings settingsState: YtMusicSettings {
    id: settingsState
    controller: root
  }
  property alias settings: settingsState.settings
  property alias settingsText: settingsState.settingsText
  property alias downloadDirSetting: settingsState.downloadDirSetting
  property alias downloadQualitySetting: settingsState.downloadQualitySetting
  property alias downloadLyricsSetting: settingsState.downloadLyricsSetting
  property alias lyricsAutoSetting: settingsState.lyricsAutoSetting
  property alias sidebarLockedSetting: settingsState.sidebarLockedSetting
  property alias downloadConcurrencySetting: settingsState.downloadConcurrencySetting
  property alias qualityPolicySetting: settingsState.qualityPolicySetting
  property alias songsOnlySetting: settingsState.songsOnlySetting
  property alias lyricsSidecarSetting: settingsState.lyricsSidecarSetting
  property alias trackCacheMiBSetting: settingsState.trackCacheMiBSetting
  property alias trayEnabledSetting: settingsState.trayEnabledSetting
  property alias trayHintShownSetting: settingsState.trayHintShownSetting
  property alias discordPresenceSetting: settingsState.discordPresenceSetting
  property alias providerModeSetting: settingsState.providerModeSetting
  property alias _settingBusy: settingsState._settingBusy
  property alias _settingErrors: settingsState._settingErrors
  property alias diagnosticsText: settingsState.diagnosticsText
  property alias diagnosticsLoading: settingsState.diagnosticsLoading
  property alias diagnosticsData: settingsState.diagnosticsData
  property alias artworkDiskBytes: settingsState.artworkDiskBytes
  property alias trackCacheBytes: settingsState.trackCacheBytes
  property alias cacheClearBusy: settingsState.cacheClearBusy
  property alias backendStateText: settingsState.backendStateText
  property alias backendVersionText: settingsState.backendVersionText
  property alias settingsErrorText: settingsState.settingsErrorText

  function settingBusy(key) { return root.settingsState.settingBusy(key) }
  function settingError(key) { return root.settingsState.settingError(key) }
  function loadSettings() { return root.settingsState.loadSettings() }
  function setSetting(key, value, onDone) { return root.settingsState.setSetting(key, value, onDone) }
  function setCrossfade(sec) { return root.settingsState.setCrossfade(sec) }
  function loadDiagnostics() { return root.settingsState.loadDiagnostics() }
  function clearCache(onDone) { return root.settingsState.clearCache(onDone) }
  function _resetBrowseCache() {
    root._cacheForgetAll()
  }


  function startBackend() {
    if (root.backend === null) return
    root.backend.ensureStarted()
    if (root.attached) root.backend.clientAttached()
    root.requestSnapshot()
  }

  // Explicit quit from Settings. The process stops and the
  // snapshot stops claiming facts it no longer owns; the next
  // start/attach re-attaches and re-snapshots.
  function quitBackend() {
    if (root.backend === null) return
    root.backend.shutdownBackend()
    root._acknowledgedPlay = null
    root.snapshot = ({})
    root._syncClock()
    root.notify("YT Music backend stopped")
  }
}
