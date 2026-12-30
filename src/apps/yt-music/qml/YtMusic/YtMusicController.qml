pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Core 1.0
import Vibranium.Host 1.0
import "../Vibranium/Common/Ui/NowPlaying.js" as NP
import "../Vibranium/Common/Core/collections/BoundedCache.js" as BoundedCache
import "YtMusicPlayback.js" as Playback
import "YtMusicBrowse.js" as Browse
import "YtMusicPageLayout.js" as Layout
import "YtMusicHidden.js" as Hidden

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
      if (payload === null || payload === undefined) return
      const browseId = String(payload.browseId ?? "")
      const count = Number(payload.count ?? -1) || 0
      if (browseId === "" || count < 0) return
      const next = Object.assign({}, root._artistTrackCounts)
      next[browseId] = count
      root._artistTrackCounts = next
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

  // warm playlist list (sidebar/add-to-playlist cascade):
  // replaced wholesale by every libraryPlaylists publication.
  property var sidebarPlaylists: []

  function requestLibraryPlaylists() {
    root._call("libraryPlaylists", {}, function(result) {
      root._onLibraryPlaylists(result ?? ({}))
    }, function() { })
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

  // Membership fact for playlist surfaces: home/library shelf
  // items carry no inLibrary field, so "already in your library"
  // derives from the warm own-playlists list (the loaded library
  // segment as fallback). Owned and saved playlists alike.
  function playlistInLibrary(id) {
    const pid = String(id ?? "")
    if (pid === "") return false
    const warm = Array.isArray(root.sidebarPlaylists)
      ? root.sidebarPlaylists : []
    for (let i = 0; i < warm.length; i++) {
      if (String(warm[i]?.id ?? "") === pid) return true
    }
    const sections = root.librarySegSections("playlists")
    for (let s = 0; s < sections.length; s++) {
      const items = sections[s].items ?? []
      for (let i = 0; i < items.length; i++) {
        if (String(items[i]?.id ?? "") === pid) return true
      }
    }
    return false
  }

  // Ids inserted optimistically by createPlaylist. Any
  // publication that predates the create (cache read, stale warm
  // state, or a network fetch that raced server propagation)
  // must not wipe them; an id leaves the set only when a
  // publication actually contains it (or it is deleted/hidden).
  property var _optimisticPlaylistIds: []

  function _onLibraryPlaylists(payload) {
    const p = payload !== null && payload !== undefined
      && typeof payload === "object" ? payload : ({})
    const items = Array.isArray(p.items) ? p.items : []
    const published = items.filter(function(it) {
      return String(it?.kind ?? "") === "playlist"
        && String(it?.id ?? "").startsWith("VL")
        && !root.isItemHidden(it)
    })
    const known = {}
    for (let i = 0; i < published.length; i++)
      known[String(published[i].id ?? "")] = true
    const merged = published.slice()
    for (let i = 0; i < root.sidebarPlaylists.length; i++) {
      const it = root.sidebarPlaylists[i]
      const id = String(it?.id ?? "")
      if (id !== "" && known[id] !== true
          && root._optimisticPlaylistIds.indexOf(id) >= 0
          && !root.isItemHidden(it))
        merged.push(it)
    }
    root._optimisticPlaylistIds = root._optimisticPlaylistIds.filter(
      function(oid) { return known[String(oid ?? "")] !== true })
    root.sidebarPlaylists = merged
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
      root._libSegs = ({})
      root.libraryAuthRequired = false
      root.likedPage = null
      root.likedLoading = false
      root._likedLoaded = false
      root._hiddenState = Hidden.emptyState()
      root._hiddenApplied = []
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
      root.likeErrorText = ""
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

  // Add one track to a playlist the user owns (the track menu's
  // Add to playlist cascade): playlistEdit add action, confirmed
  // state only like the other writes.
  function addTrackToPlaylist(playlistId, trackId, onDone) {
    const pid = String(playlistId ?? "")
    const tid = String(trackId ?? "")
    if (pid === "" || tid === "" || root.librarySaveBusy) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument", message: "No playlist or track" })
      return
    }
    root.librarySaveBusy = true
    root.likeErrorText = ""
    const mark = root._markApplied("playlistEdit", root._playlistScopes(pid))
    root._call("playlistEdit", { playlistId: pid, add: [tid] },
      function(result) {
        root.librarySaveBusy = false
        root.likeErrorText = ""
        const track = root._findTrackById(tid)
        if (track !== null)
          root._appendToOpenPlaylist(pid, track, root._addedSetIdFor(result, tid))
        root.notify("Added to playlist")
        if (typeof onDone === "function") onDone(result ?? ({}), null)
      }, function(error) {
        root._clearApplied(mark)
        root.librarySaveBusy = false
        const message = error !== null && error !== undefined
          && error.message ? String(error.message) : ""
        root.likeErrorText = message !== ""
          ? "Couldn't add to playlist: " + message : "Couldn't add to playlist"
        if (typeof onDone === "function") onDone(null, error)
      })
  }

  // --- in-place account updates: hidden overlay + applied marks -------------
  //
  // Account writes apply locally and mark themselves applied: the
  // matching libraryChanged broadcast is then consumed without
  // reloading the open view (the backend cache is already
  // invalidated, and views are marked stale so the next normal
  // visit re-browses). Removals never replace section arrays:
  // delegates bind height/opacity to isItemHidden(item) over
  // these key sets, so only the target collapses and every other
  // delegate keeps its instance, model and scroll position.
  // Keys: "set:<setVideoId>" for playlist entries (identity is
  // the entry, not the song), "hist:<feedbackToken>" for history
  // rows (scoped to history items by the token itself), else
  // "<kind>:<id>". Artist hides live in their own id/name sets.
  // The single replacement value for the hidden overlay; applied-write
  // marks live separately so bookkeeping never re-evaluates row bindings.
  property var _hiddenState: Hidden.emptyState()
  property var _hiddenApplied: []
  // Maintained alongside the sets so per-delegate isItemHidden
  // bindings on huge resident lists answer in one check.
  readonly property bool _hasHiddenItems: Hidden.hasHidden(root._hiddenState)

  function hiddenKeyFor(item) {
    return Hidden.hiddenKeyFor(item)
  }

  function isItemHidden(item) {
    return Hidden.isItemHidden(root._hiddenState, item)
  }

  function _hideKey(key) {
    const next = Hidden.hideKey(root._hiddenState, key)
    root._hiddenState = next.state
    return next.changed
  }

  function _unhideKey(key) {
    const next = Hidden.unhideKey(root._hiddenState, key)
    root._hiddenState = next.state
    return next.changed
  }

  function visibleItems(items) {
    return Hidden.visibleItems(root._hiddenState, items)
  }

  function allItemsHidden(items) {
    return Hidden.allItemsHidden(root._hiddenState, items)
  }

  function _markApplied(command, scopes) {
    const next = Hidden.markApplied(root._hiddenApplied, command, scopes)
    root._hiddenApplied = next.marks
    return next.mark
  }

  function _clearApplied(mark) {
    root._hiddenApplied = Hidden.clearApplied(root._hiddenApplied, mark)
  }

  function _consumeApplied(command, scopes) {
    const next = Hidden.consumeApplied(root._hiddenApplied, command, scopes)
    root._hiddenApplied = next.marks
    return next.consumed
  }

  function _playlistScopes(playlistId) {
    return Hidden.playlistScopes(root._barePlaylistId(playlistId))
  }

  // --- owned-playlist row edits + history removal ------------------------------
  //
  // Confirmed-state writes like the other account writes: the local
  // row change lands only from the ok reply (remove/history), or
  // optimistically on drop with a revert on error (move). The
  // libraryChanged broadcast that follows re-browses the open views
  // in its scopes, so the server's own page is the final word; the
  // local edits also land in the detail page cache, so a warm
  // revalidation cannot resurrect a removed/moved row meanwhile.

  function _barePlaylistId(id) {
    const s = String(id ?? "")
    return s.startsWith("VL") ? s.slice(2) : s
  }

  function _writeErrorText(prefix, error) {
    const message = error !== null && error !== undefined
      && error.message ? String(error.message) : ""
    return message !== "" ? prefix + ": " + message : prefix
  }

  function _settleWriteBusy(onOk, onFail) {
    return {
      ok: function(result) {
        root.librarySaveBusy = false
        root.likeErrorText = ""
        onOk(result ?? ({}))
      },
      fail: function(error) {
        root.librarySaveBusy = false
        onFail(error)
      }
    }
  }

  function _publishDetail(detail) {
    root.detail = detail
    if (root.detailItem !== null && root.detailItem !== undefined)
      root._cachePage(root._detailKey(root.detailItem), detail)
  }

  function _forgetDetailCache(item) {
    const key = root._detailKey(item)
    BoundedCache.remove(root._browsePageCache, key)
  }

  // Hide the playlist entry named by setVideoId in place (the
  // section arrays keep their items and delegates; the row's own
  // delegate collapses) and decrement a known trackCount. The
  // detail object is republished only for the count, so section
  // objects keep their identity. Returns true when newly hidden.
  function _removeDetailTrack(item) {
    if (item === null || item === undefined) return false
    if (!root._hideKey(root.hiddenKeyFor(item))) return false
    if (root.detail !== null && root.detail !== undefined
        && root.detail.info !== null && root.detail.info !== undefined
        && typeof root.detail.info === "object"
        && Number(root.detail.info.trackCount ?? 0) > 0) {
      const info = Object.assign({}, root.detail.info,
        { trackCount: Number(root.detail.info.trackCount) - 1 })
      root._publishDetail(Object.assign({}, root.detail, { info: info }))
    }
    return true
  }

  function _addedSetIdFor(result, videoId) {
    const added = result !== null && result !== undefined
      && typeof result === "object" ? result.added : null
    if (added === null || added === undefined
        || typeof added.length !== "number") return ""
    const vid = String(videoId ?? "")
    for (let i = 0; i < added.length; i++) {
      if (vid === "" || String(added[i]?.videoId ?? "") === vid)
        return String(added[i]?.setVideoId ?? "")
    }
    return ""
  }

  function _findTrackById(trackId) {
    const tid = String(trackId ?? "")
    if (tid === "") return null
    const lists = [root.detailTracks, root.suggestionsItems,
      root.searchItems, root._flatten(root.homeSections)]
    for (let l = 0; l < lists.length; l++) {
      const list = lists[l] ?? []
      for (let i = 0; i < list.length; i++) {
        if (String(list[i]?.id ?? "") === tid) return list[i]
      }
    }
    return null
  }

  // Append a just-added track to the open playlist page: only the
  // section receiving it gets a new items array, the entry carries
  // the setVideoId the edit reply returned, and a known
  // trackCount increments. Not-open playlists update nothing.
  function _appendToOpenPlaylist(playlistId, trackItem, addedSetId) {
    if (root.page !== "detail" || root.detailItem === null
        || root.detailItem === undefined
        || String(root.detailItem.kind ?? "") !== "playlist"
        || root._barePlaylistId(root.detailItem.id)
          !== root._barePlaylistId(playlistId)
        || root.detail === null || root.detail === undefined
        || trackItem === null || trackItem === undefined) return false
    const sections = root.detail.sections ?? []
    const item = Object.assign({}, trackItem, { kind: "track" })
    if (String(addedSetId ?? "") !== "") {
      item.setVideoId = String(addedSetId)
      // Mirror the server annotation for a row of an owned
      // playlist: without it the menu's structural remove check
      // cannot see this locally appended row until a reload.
      const acts = Array.isArray(trackItem.actions)
        ? trackItem.actions.slice() : []
      if (acts.indexOf("removeFromPlaylist") < 0)
        acts.push("removeFromPlaylist")
      item.actions = acts
    }
    let nextSections
    if (sections.length === 0) {
      // Empty playlist: no shelf exists yet — the appended track
      // becomes the first section (the shape a one-track playlist
      // parses to), which also lifts the page's empty state.
      nextSections = [{ title: "", items: [item] }]
    } else {
      let idx = -1
      for (let s = 0; s < sections.length; s++) {
        const items = sections[s].items ?? []
        for (let i = 0; i < items.length; i++) {
          if (String(items[i]?.setVideoId ?? "") !== ""
              && String(items[i].setVideoId) === String(addedSetId ?? "")) {
            if (String(addedSetId ?? "") !== "") return false
          }
        }
        if (idx < 0 && items.some(function(it) {
          return String(it?.kind ?? "track") === "track"
        })) idx = s
      }
      if (idx < 0) idx = 0
      // Replace only the receiving section, in a NEW sections
      // array: mutating the published array in place leaves the
      // page's section Repeater holding the old section object,
      // so the appended row never renders. Section delegates
      // keep identity by index; only this section's track model
      // changes.
      nextSections = sections.slice()
      nextSections[idx] = Object.assign({}, sections[idx],
        { items: (sections[idx].items ?? []).concat([item]) })
    }
    const next = Object.assign({}, root.detail, { sections: nextSections })
    if (root.detail.info !== null && root.detail.info !== undefined
        && typeof root.detail.info === "object"
        && Number(root.detail.info.trackCount ?? 0) > 0) {
      next.info = Object.assign({}, root.detail.info,
        { trackCount: Number(root.detail.info.trackCount) + 1 })
    }
    root._publishDetail(next)
    return true
  }

  // Reorder the open detail page: take the setVideoId entry out and
  // reinsert it before beforeSetVideoId (or at the end when empty).
  function _reorderDetailTrack(setVideoId, beforeSetVideoId) {
    if (root.detail === null || root.detail === undefined) return false
    const movedId = String(setVideoId ?? "")
    const beforeId = String(beforeSetVideoId ?? "")
    if (movedId === "") return false
    const sections = root.detail.sections ?? []
    for (let s = 0; s < sections.length; s++) {
      const items = (sections[s].items ?? []).slice()
      let from = -1
      for (let i = 0; i < items.length; i++) {
        if (String(items[i]?.setVideoId ?? "") === movedId) { from = i; break }
      }
      if (from < 0) continue
      const moved = items.splice(from, 1)[0]
      let to = items.length
      if (beforeId !== "") {
        for (let i = 0; i < items.length; i++) {
          if (String(items[i]?.setVideoId ?? "") === beforeId) { to = i; break }
        }
      }
      items.splice(to, 0, moved)
      const nextSections = sections.slice()
      nextSections[s] = Object.assign({}, sections[s], { items: items })
      root._publishDetail(Object.assign({}, root.detail,
        { sections: nextSections }))
      return true
    }
    return false
  }

  // Hide one history row by its feedback token (scoped to
  // history items: the key only matches items carrying that
  // token), leaving the segment's sections and delegates intact.
  function _removeHistoryTrack(item) {
    if (item === null || item === undefined) return false
    const token = String(item.feedbackToken ?? "")
    if (token !== "") return root._hideKey("hist:" + token)
    return root._hideKey(root.hiddenKeyFor(item))
  }

  // Remove one owned-playlist row: playlistEdit remove needs both
  // the video id and the entry's setVideoId. The row leaves the
  // open detail page on the confirmed reply.
  function removeTrackFromPlaylist(playlistId, item, onDone) {
    const pid = String(playlistId ?? "")
    const vid = item !== null && item !== undefined && typeof item === "object"
      ? String(item.id ?? "") : ""
    const setId = item !== null && item !== undefined && typeof item === "object"
      ? String(item.setVideoId ?? "") : ""
    if (pid === "" || vid === "" || setId === "" || root.librarySaveBusy
        || !root._snapshotActionAvailable("removeFromPlaylist")
        || (item !== null && item !== undefined && typeof item === "object"
            && item.actions !== null && item.actions !== undefined
            && typeof item.actions.length === "number"
            && !root.hasItemAction(item, "removeFromPlaylist"))) {
      root._settleDone(onDone, null, { code: "invalid-argument",
        message: "This track cannot be removed from the playlist" })
      return
    }
    root.librarySaveBusy = true
    root.likeErrorText = ""
    const mark = root._markApplied("playlistEdit", root._playlistScopes(pid))
    const settle = root._settleWriteBusy(
      function(result) {
        root._removeDetailTrack(item)
        root.notify("Removed from playlist")
        if (typeof onDone === "function") onDone(result, null)
      }, function(error) {
        root._clearApplied(mark)
        root.likeErrorText = root._writeErrorText(
          "Couldn't remove from playlist", error)
        if (typeof onDone === "function") onDone(null, error)
      })
    root._call("playlistEdit", { playlistId: pid,
      remove: [{ videoId: vid, setVideoId: setId }] },
      settle.ok, settle.fail)
  }

  // Reorder one owned-playlist row on drop: playlistEdit move with
  // {setVideoId, beforeSetVideoId?} (omitted for the end). The local
  // order applies immediately; a refused move restores the page the
  // user dropped from and notices. moved/before may be track items
  // or bare setVideoId strings (before null/"" means the end).
  function movePlaylistTrack(playlistId, moved, before, onDone) {
    const pid = String(playlistId ?? "")
    const movedSetId = moved !== null && moved !== undefined
        && typeof moved === "object" ? String(moved.setVideoId ?? "")
      : String(moved ?? "")
    const beforeSetId = before === null || before === undefined || before === ""
      ? "" : (typeof before === "object" ? String(before.setVideoId ?? "")
        : String(before))
    if (pid === "" || movedSetId === "" || root.librarySaveBusy
        || (beforeSetId !== "" && beforeSetId === movedSetId)
        || !root._snapshotActionAvailable("editPlaylist")
        || root.detailInfoForMove() !== true) {
      root._settleDone(onDone, null, { code: "invalid-argument",
        message: "This track cannot be moved" })
      return
    }
    const previous = root.detail
    const onThisPage = root.page === "detail"
      && root.detailItem !== null && root.detailItem !== undefined
      && root._barePlaylistId(root.detailItem.id) === root._barePlaylistId(pid)
    const applied = onThisPage
      && root._reorderDetailTrack(movedSetId, beforeSetId)
    root.librarySaveBusy = true
    root.likeErrorText = ""
    const move = { setVideoId: movedSetId }
    if (beforeSetId !== "" && beforeSetId !== movedSetId)
      move.beforeSetVideoId = beforeSetId
    const mark = root._markApplied("playlistEdit", root._playlistScopes(pid))
    const settle = root._settleWriteBusy(
      function(result) {
        if (typeof onDone === "function") onDone(result, null)
      }, function(error) {
        root._clearApplied(mark)
        if (applied && previous !== null && previous !== undefined
            && root.page === "detail" && root.detailItem !== null
            && root._barePlaylistId(root.detailItem.id) === root._barePlaylistId(pid))
          root._publishDetail(previous)
        const text = root._writeErrorText("Couldn't move track", error)
        root.likeErrorText = text
        root.notify(text)
        if (typeof onDone === "function") onDone(null, error)
      })
    root._call("playlistEdit", { playlistId: pid, move: move },
      settle.ok, settle.fail)
  }

  // True unless the open detail page is a playlist that is not
  // editable (then a move is never offered). No detail page open
  // (a direct call) does not block on this structural fact.
  function detailInfoForMove() {
    if (root.page !== "detail" || root.detailItem === null
        || root.detailItem === undefined
        || String(root.detailItem.kind ?? "") !== "playlist") return true
    const info = root.detail !== null && root.detail.info !== null
        && root.detail.info !== undefined && typeof root.detail.info === "object"
      ? root.detail.info : ({})
    return info.editable === true
  }

  // Pending context-menu playlist deletion: the modal confirm
  // dialog (DeletePlaylistDialog) binds to this {id, title};
  // null when closed. Requesting gates exactly like the menu
  // entry (canDeletePlaylist in BrowseItemMenu): owned playlist
  // shape (auto playlists excluded) + the deletePlaylist action
  // structurally offered and snapshot-available.
  property var pendingPlaylistDelete: null

  function requestDeletePlaylist(item) {
    if (item === null || item === undefined || root.librarySaveBusy) return
    const id = String(item.id ?? "")
    if (String(item.kind ?? "") !== "playlist"
        || id === "VLLM" || id === "VLRDPN"
        || !(id.startsWith("VLPL") || id.startsWith("PL"))
        || !root._snapshotActionAvailable("deletePlaylist")
        || !root.hasItemAction(item, "deletePlaylist")) return
    root.pendingPlaylistDelete = { id: id,
      title: String(item.title ?? "") }
  }

  function dismissDeletePlaylist() {
    root.pendingPlaylistDelete = null
  }

  // Delete an owned playlist: playlistDelete. On success the open
  // page for it is left (the detail stack pops/returns) and its
  // cache entry forgotten; the libraryChanged scopes refresh the
  // sidebar/library lists.
  function deletePlaylist(playlistId, onDone) {
    const pid = String(playlistId ?? "")
    if (pid === "" || pid === "LM" || root._barePlaylistId(pid) === "LM"
        || root.librarySaveBusy
        || !root._snapshotActionAvailable("deletePlaylist")) {
      root._settleDone(onDone, null, { code: "invalid-argument",
        message: "This playlist cannot be deleted" })
      return
    }
    root.librarySaveBusy = true
    root.likeErrorText = ""
    const mark = root._markApplied("playlistDelete",
      root._playlistScopes(pid))
    const settle = root._settleWriteBusy(
      function(result) {
        root._leaveDeletedPlaylist(pid)
        root.notify("Playlist deleted")
        if (typeof onDone === "function") onDone(result, null)
      }, function(error) {
        root._clearApplied(mark)
        root.likeErrorText = root._writeErrorText(
          "Couldn't delete playlist", error)
        if (typeof onDone === "function") onDone(null, error)
      })
    root._call("playlistDelete", { playlistId: pid }, settle.ok, settle.fail)
  }

  function _leaveDeletedPlaylist(playlistId) {
    const pid = String(playlistId ?? "")
    // Hide in place first: the Library segment (and any warm
    // list) keeps showing its cached page until the next visit
    // re-browses, and a broadcast landing after that page is
    // already open must not leave the deleted entry visible.
    root._hideKey("playlist:" + pid)
    root._hideKey("playlist:VL" + root._barePlaylistId(pid))
    root._optimisticPlaylistIds = root._optimisticPlaylistIds.filter(
      function(oid) {
        return String(oid ?? "") !== pid
          && String(oid ?? "") !== "VL" + root._barePlaylistId(pid)
      })
    if (root.detailItem !== null && root.detailItem !== undefined
        && root._barePlaylistId(root.detailItem.id) === root._barePlaylistId(pid))
      root._forgetDetailCache(root.detailItem)
    if (root.page === "detail" && root.detailItem !== null
        && root.detailItem !== undefined
        && root._barePlaylistId(root.detailItem.id) === root._barePlaylistId(pid))
      root.closeDetail()
  }

  // Remove one history row: historyRemove replays the item's own
  // feedbackToken. The row leaves the history segment on success.
  function removeTrackFromHistory(item, onDone) {
    const token = item !== null && item !== undefined
        && typeof item === "object" ? String(item.feedbackToken ?? "") : ""
    if (token === "" || root.librarySaveBusy
        || !root._snapshotActionAvailable("removeFromHistory")
        || (item !== null && item.actions !== null && item.actions !== undefined
            && typeof item.actions.length === "number"
            && !root.hasItemAction(item, "removeFromHistory"))) {
      root._settleDone(onDone, null, { code: "invalid-argument",
        message: "This track cannot be removed from history" })
      return
    }
    root.librarySaveBusy = true
    root.likeErrorText = ""
    const mark = root._markApplied("historyRemove", ["history"])
    const settle = root._settleWriteBusy(
      function(result) {
        root._removeHistoryTrack(item)
        root.notify("Removed from history")
        if (typeof onDone === "function") onDone(result, null)
      }, function(error) {
        root._clearApplied(mark)
        root.likeErrorText = root._writeErrorText(
          "Couldn't remove from history", error)
        if (typeof onDone === "function") onDone(null, error)
      })
    root._call("historyRemove", { feedbackTokens: [token] },
      settle.ok, settle.fail)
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
  //
  // Account pages over the same browse machinery, gated on the
  // verified session: loadLibrary issues NO request while signed
  // out. Replies land through the "library" RequestGate scope, so
  // segment switches supersede cleanly and never collide with the
  // detail scope. An authentication-required reply (signed out
  // mid-load) drops to the sign-in prompt state.

  // Locally played podcast episodes ("Mark as played", frontend-owned,
  // persisted via the playedEpisodes setting): newest first, deduped,
  // capped. Used only to hide them from the New Episodes segment; other
  // pages keep the episode so it can be marked unplayed.
  readonly property var playedEpisodes: {
    const raw = root.settings.playedEpisodes
    if (!Array.isArray(raw)) return []
    const out = []
    const seen = ({})
    for (let i = 0; i < raw.length; i++) {
      const id = String(raw[i] ?? "").trim()
      if (id === "" || id.length > 64 || seen["k:" + id] === true) continue
      seen["k:" + id] = true
      out.push(id)
      if (out.length >= 500) break
    }
    return out
  }

  function isEpisodeEntry(item) {
    if (item === null || item === undefined || typeof item !== "object"
        || String(item.kind ?? "") !== "track") return false
    return String(item.itemType ?? "") === "episode"
      || String(item.videoType ?? "") === "episode"
      || String(item.episodeId ?? "") !== ""
  }

  function episodePlayedKey(item) {
    if (!root.isEpisodeEntry(item)) return ""
    const id = String(item.id ?? "").trim()
    if (id !== "" && id.length <= 64) return id
    const episodeId = String(item.episodeId ?? "").trim()
    return episodeId !== "" && episodeId.length <= 64 ? episodeId : ""
  }

  function isEpisodePlayed(item) {
    const key = root.episodePlayedKey(item)
    if (key === "") return false
    const list = root.playedEpisodes
    for (let i = 0; i < list.length; i++) {
      if (String(list[i]) === key) return true
    }
    return false
  }

  // The auto-generated New Episodes playlist (VLRDPN) and its
  // library sub-page are the only pages that hide played episodes.
  function isNewEpisodesSource(item) {
    if (item === null || item === undefined || typeof item !== "object")
      return false
    const kind = String(item.kind ?? "")
    const raw = String(item.id ?? "")
    if (raw === "newEpisodes") return kind !== "track"
    if (kind !== "playlist" && kind !== "page") return false
    const bare = root._barePlaylistId(raw)
    return bare === "RDPN" || bare === "newEpisodes"
  }

  // Sections without locally played episodes. Returns the caller's
  // array unchanged when nothing is filtered so row delegates and
  // sibling lists keep their identity.
  function _withoutPlayedEpisodes(sections) {
    if (!Array.isArray(sections)) return []
    let filteredAny = false
    for (let s = 0; s < sections.length && !filteredAny; s++) {
      const items = sections[s].items ?? []
      for (let i = 0; i < items.length; i++) {
        if (root.isEpisodePlayed(items[i])) {
          filteredAny = true
          break
        }
      }
    }
    if (!filteredAny) return sections
    const out = []
    for (let s = 0; s < sections.length; s++) {
      const section = sections[s]
      const items = Array.isArray(section.items) ? section.items : []
      const kept = []
      for (let i = 0; i < items.length; i++) {
        if (!root.isEpisodePlayed(items[i])) kept.push(items[i])
      }
      if (kept.length === items.length)
        out.push(section)
      else if (kept.length > 0)
        out.push(Object.assign({}, section, { items: kept }))
    }
    return out
  }

  // Page form of the filter: drops the played episodes and keeps a
  // known header track count in step.
  function _withoutPlayedEpisodesPage(page) {
    if (page === null || page === undefined || !Array.isArray(page.sections))
      return page
    const filtered = root._withoutPlayedEpisodes(page.sections)
    if (filtered === page.sections) return page
    let removed = 0
    for (let s = 0; s < page.sections.length; s++) {
      const items = page.sections[s].items ?? []
      for (let i = 0; i < items.length; i++) {
        if (root.isEpisodePlayed(items[i])) removed++
      }
    }
    const out = Object.assign({}, page, { sections: filtered })
    const info = page.info
    if (removed > 0 && info !== null && info !== undefined
        && typeof info === "object" && Number(info.trackCount ?? 0) > 0) {
      out.info = Object.assign({}, info, {
        trackCount: Math.max(0, Number(info.trackCount) - removed)
      })
    }
    return out
  }

  function setEpisodePlayed(item, played) {
    const key = root.episodePlayedKey(item)
    if (key === "") return
    const want = played === true
    if (want === root.isEpisodePlayed(item)) return
    const list = root.playedEpisodes
    const next = []
    if (want) {
      next.push(key)
      for (let i = 0; i < list.length && next.length < 500; i++) {
        if (String(list[i]) !== key) next.push(list[i])
      }
    } else {
      for (let i = 0; i < list.length; i++) {
        if (String(list[i]) !== key) next.push(list[i])
      }
    }
    root.setSetting("playedEpisodes", next, function(result, error) {
      void result
      if (error !== null && error !== undefined) {
        root._fail(error)
        return
      }
      if (!want) {
        root.notify("Marked as unplayed", "check")
        return
      }
      root.notifyApp("Marked as played", "check", "Undo", function() {
        root.setEpisodePlayed(item, false)
      })
    })
  }

  // Per-segment state: every segment loads independently (own
  // RequestGate) into _libSegs[seg] = {page, loading}; the map is
  // replaced wholesale on every write so bindings re-evaluate.
  // The library page renders all segments as one dynamic page.
  property var _libSegs: ({})
  // Segments whose on-screen page was updated in place by an
  // applied write (or invalidated by an external one): the next
  // initial load re-browses them instead of serving the page.
  property var _libSegStale: ({})
  property bool libraryAuthRequired: false

  function _markLibSegStale(seg) {
    const s = String(seg ?? "")
    if (s === "" || root._libSegStale[s] === true) return
    const next = Object.assign({}, root._libSegStale)
    next[s] = true
    root._libSegStale = next
  }

  function _clearLibSegStale(seg) {
    const s = String(seg ?? "")
    if (root._libSegStale[s] !== true) return
    const next = Object.assign({}, root._libSegStale)
    delete next[s]
    root._libSegStale = next
  }
  readonly property var _librarySegments: ["playlists", "albums", "artists",
    "podcasts", "channels", "episodes", "newEpisodes", "history"]
  readonly property bool libraryLoading: {
    const segs = root._libSegs
    for (let i = 0; i < root._librarySegments.length; i++) {
      const e = segs[root._librarySegments[i]]
      if (e !== undefined && e.loading === true) return true
    }
    return false
  }
  readonly property bool libraryNeedsSignIn: !root.accountAuthenticated
    || root.libraryAuthRequired
  readonly property bool libraryEmpty: {
    if (root.libraryLoading) return false
    let anyLoaded = false
    for (let i = 0; i < root._librarySegments.length; i++) {
      const e = root._libSegs[root._librarySegments[i]]
      if (e === undefined || e.page === null || e.page === undefined)
        return false
      anyLoaded = true
      if (Array.isArray(e.page.sections) && e.page.sections.length > 0)
        return false
    }
    return anyLoaded
  }

  function _setLibSeg(seg, patch) {
    const next = Object.assign({}, root._libSegs)
    next[seg] = Object.assign({}, next[seg] ?? {}, patch)
    root._libSegs = next
  }
  function librarySegPage(seg) {
    const e = root._libSegs[String(seg ?? "")]
    return e !== undefined && e.page ? e.page : null
  }
  function librarySegSections(seg) {
    const p = root.librarySegPage(seg)
    if (p === null || !Array.isArray(p.sections)) return []
    const sections = p.sections
    if (String(seg ?? "") !== "newEpisodes") return sections
    // Locally played episodes leave New Episodes only.
    return root._withoutPlayedEpisodes(sections)
  }
  function librarySegContinuation(seg) {
    const p = root.librarySegPage(seg)
    return p !== null ? String(p.continuation ?? "") : ""
  }
  function librarySegLoading(seg) {
    const e = root._libSegs[String(seg ?? "")]
    return e !== undefined && e.loading === true
  }
  function librarySegAppending(seg) {
    const e = root._libSegs[String(seg ?? "")]
    return e !== undefined && e.appending === true
  }
  function librarySegTitle(seg) {
    switch (String(seg ?? "")) {
    case "playlists": return "Playlists"
    case "albums": return "Albums"
    case "artists": return "Artists"
    case "podcasts": return "Podcasts"
    case "channels": return "Channels"
    case "episodes": return "Episodes"
    case "newEpisodes": return "New episodes"
    case "history": return "History"
    default: return ""
    }
  }

  // Liked songs live on their own page/state (rail Liked tab);
  // Library segments are collections + history only.
  property var likedPage: null
  property bool likedLoading: false
  property bool _likedLoaded: false
  // Override-unliked tracks leave the list at once (the reset on
  // broadcast is deferred while this page's reload is pending —
  // see _onLibraryChanged), so the page responds instantly even
  // if the refetch races server propagation.
  readonly property var likedTracks: root._flattenKind(
    root.likedPage !== null && Array.isArray(root.likedPage.sections)
      ? root.likedPage.sections : [], "track").filter(function(t) {
        return root._likedOverrides[String(t?.id ?? "")] !== false
      })

  function loadLiked() {
    if (!root.accountAuthenticated) {
      root.likedPage = null
      root.likedLoading = false
      root._likedLoaded = false
      return
    }
    if (root.likedLoading || root._likedLoaded) return
    const token = root._gate("library")
    root.likedLoading = true
    root._call("browse", root._libraryArgs("liked", ""), function(result) {
      if (!root._gateOk(token)) return
      root.likedLoading = false
      if (!root.accountAuthenticated) {
        root.likedPage = null
        root._likedLoaded = false
        return
      }
      root.likedPage = result !== null && result !== undefined
        && typeof result === "object" ? result : ({})
      root._likedLoaded = true
      // Fresh page landed: backend truth replaces the deferred
      // override reset (see _onLibraryChanged).
      root._likedOverrides = ({})
      root._dislikedOverrides = ({})
    }, function(error) {
      if (!root._gateOk(token)) return
      root.likedLoading = false
      root._likedLoaded = false
      if (error !== null && error !== undefined
          && String(error.code ?? "") === "authentication-required") return
      root._fail(error)
    })
  }

  function playLiked() {
    const tracks = []
    for (let i = 0; i < root.likedTracks.length; i++) {
      if (root._queueable(root.likedTracks[i])) tracks.push(root.likedTracks[i])
    }
    if (tracks.length === 0) return
    root.playTracks(tracks, 0, { kind: "library", id: "liked" })
  }

  function _libraryArgs(segment, continuation) {
    // The Artists segment shows subscribed artists (the web Library
    // surface), not the track-corpus artists the backend's "artists"
    // sub names.
    const sub = segment === "artists" ? "subscriptions" : segment
    return segment === "history"
      ? root._browseArgs("history", "", "", continuation)
      : root._browseArgs("library", "", "", continuation, null, sub)
  }

  function loadLibraryAll() {
    if (!root.accountAuthenticated) {
      root._libSegs = ({})
      root.libraryAuthRequired = false
      return
    }
    for (let i = 0; i < root._librarySegments.length; i++)
      root._loadLibrarySegment(root._librarySegments[i], "")
  }

  // Compat: page activation / auth-flip callers used to load the
  // one active segment; the dynamic page loads them all.
  function loadLibrary() { root.loadLibraryAll() }

  function _loadLibrarySegment(segment, continuation) {
    const seg = String(segment ?? "")
    if (!root.accountAuthenticated) return
    const entry = root._libSegs[seg]
    const cont = String(continuation ?? "")
    if (cont === "") {
      if (entry !== undefined && entry.loading === true) return
      if (entry !== undefined && entry.page
          && root._libSegStale[seg] !== true) return
      // Stale page (applied/external write): re-browse now, keeping
      // the old page on screen until the reply lands (no skeleton).
      root._clearLibSegStale(seg)
    } else if (entry === undefined || !entry.page || entry.loading === true
        || entry.appending === true) {
      return
    }
    const token = root._gate("lib-" + seg)
    // Initial loads raise `loading` (the segment skeleton); appends
    // raise `appending` instead, so paging never skeleton-swaps a
    // segment that is already on screen.
    root._setLibSeg(seg, cont === "" ? { loading: true } : { appending: true })
    root.libraryAuthRequired = false
    root._call("browse", root._libraryArgs(seg, cont), function(result) {
      if (!root._gateOk(token)) return
      if (!root.accountAuthenticated) {
        root._setLibSeg(seg, { page: null, loading: false, appending: false })
        return
      }
      const reply = Object.assign({}, result ?? ({}))
      if (!Array.isArray(reply.sections)) reply.sections = []
      reply.sections = root._trimSections(reply.sections, root.detailResidentLimit)
      // Playlists segment only: a reload that raced creation
      // propagation can land without a just-created playlist —
      // keep the optimistic entries until a reply contains them.
      if (cont === "" && seg === "playlists"
          && root._optimisticPlaylistIds.length > 0) {
        const present = {}
        for (let s = 0; s < reply.sections.length; s++) {
          const its = reply.sections[s].items ?? []
          for (let i = 0; i < its.length; i++)
            present[String(its[i]?.id ?? "")] = true
        }
        const stillOptimistic = []
        let secs = null
        for (let i = 0; i < root._optimisticPlaylistIds.length; i++) {
          const oid = String(root._optimisticPlaylistIds[i] ?? "")
          if (present[oid] === true) continue
          stillOptimistic.push(oid)
          const warm = root.sidebarPlaylists.find(function(it) {
            return String(it?.id ?? "") === oid
          })
          if (warm !== undefined && reply.sections.length > 0) {
            if (secs === null) secs = reply.sections.slice()
            const first = secs[0]
            secs[0] = Object.assign({}, first,
              { items: (first.items ?? []).concat([warm]) })
          }
        }
        if (secs !== null) reply.sections = secs
        root._optimisticPlaylistIds = stillOptimistic
      }
      if (cont !== "") {
        const existing = root.librarySegPage(seg)
        if (existing !== null) {
          const merged = Object.assign({}, existing)
          merged.sections = root._trimSections(
            (existing.sections ?? []).concat(reply.sections),
            root.detailResidentLimit)
          merged.continuation = String(reply.continuation ?? "")
          root._setLibSeg(seg, { page: merged, loading: false, appending: false })
          return
        }
      }
      root._setLibSeg(seg, { page: reply, loading: false, appending: false })
    }, function(error) {
      if (!root._gateOk(token)) return
      root._setLibSeg(seg, { loading: false, appending: false })
      if (cont === "") root._markLibSegStale(seg)
      if (error !== null && error !== undefined
          && String(error.code ?? "") === "authentication-required") {
        root._setLibSeg(seg, { page: null, appending: false })
        root.libraryAuthRequired = true
        return
      }
      root._fail(error)
    })
  }

  function loadMoreLibrarySegment(segment) {
    const seg = String(segment ?? "")
    if (root.librarySegLoading(seg) || root.librarySegAppending(seg)
        || root.librarySegPage(seg) === null
        || root.librarySegContinuation(seg) === "" || !root.accountAuthenticated)
      return
    root._loadLibrarySegment(seg, root.librarySegContinuation(seg))
  }

  // Rail Liked tab activation: dedicated liked-songs page, one
  // deduped browse (page creation joins the same in-flight load).
  function openLikedTab() {
    root.setPage("liked")
    root.loadLiked()
  }

  // (Liked Play All lives on the dedicated Liked page: playLiked.)

  // --- account actions --------------------------------------------------
  //
  // The cookie rides the signIn call only: this function keeps no
  // reference to it in any property, settings, diagnostics, or log,
  // and neither callback captures it. Success is signalled by the
  // snapshot republishing (verifying -> signedIn), not by the
  // immediate reply, which only acknowledges acceptance.

  function signIn(cookie, onDone) {
    root._call("signIn", { cookie: String(cookie ?? "") }, function(result) {
      root.loadSettings()
      root._settleDone(onDone, result ?? ({}), null)
    }, function(error) { root._settleDone(onDone, null, error) })
  }

  function signOut(onDone) {
    root._call("signOut", {}, function(result) {
      root.loadSettings()
      root._settleDone(onDone, result ?? ({}), null)
    }, function(error) { root._settleDone(onDone, null, error) })
  }

  // Like/unlike the current track in the signed-in library.
  // Optimistic: the override flips now (no spinner), the ok
  // reply confirms it, and a refusal (or a dropped connection
  // settling the call as failed) restores the prior override
  // state and surfaces through likeErrorText (the banner above
  // the player panel).
  function setLiked(trackId, liked, onDone) {
    const tid = String(trackId ?? "")
    if (tid === "" || root.likedBusy) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument", message: "No track to like" })
      return
    }
    const prevLiked = root._likedOverrides[tid]
    const prevDisliked = root._dislikedOverrides[tid]
    root.likedBusy = true
    root.likeErrorText = ""
    root._recordLiked(tid, liked === true)
    root._recordDisliked(tid, false)
    root._call("setLiked", { trackId: tid, liked: liked === true }, function(result) {
      root.likedBusy = false
      root.likeErrorText = ""
      if (typeof onDone === "function") onDone(result ?? ({}), null)
    }, function(error) {
      root.likedBusy = false
      root._restoreLikeOverrides(tid, prevLiked, prevDisliked)
      const message = error !== null && error !== undefined
        && error.message ? String(error.message) : ""
      root.likeErrorText = message !== ""
        ? "Couldn't save like: " + message : "Couldn't save like"
      if (typeof onDone === "function") onDone(null, error)
    })
  }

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

  // --- backend lifecycle -----------------------------------------------------


  // The last refused like toggle, same single above-bar surface as
  // settingsErrorText (the window banner takes whichever is set,
  // settings first). Cleared on the next attempt/success and on
  // track change; never also routed through notifyText.
  property string likeErrorText: ""
  property bool likedBusy: false
  property bool librarySaveBusy: false
  // Confirmed like toggles from this session, keyed by track id.
  // Browse annotations (item.liked) are the base state; an override
  // wins until the next libraryChanged reload refreshes from the
  // backend. Replaced wholesale on change so bindings re-evaluate.
  property var _likedOverrides: ({})

  function trackLiked(item) {
    if (item === null || item === undefined) return false
    const id = String(item.id ?? "")
    if (id !== "" && root._likedOverrides[id] !== undefined)
      return root._likedOverrides[id] === true
    return item.liked === true
  }

  function _recordLiked(trackId, liked) {
    const next = Object.assign({}, root._likedOverrides)
    next[String(trackId ?? "")] = liked === true
    root._likedOverrides = next
  }

  property var _dislikedOverrides: ({})

  function trackDisliked(item) {
    if (item === null || item === undefined) return false
    const id = String(item.id ?? "")
    if (id !== "" && root._dislikedOverrides[id] !== undefined)
      return root._dislikedOverrides[id] === true
    return item.disliked === true
  }

  function _recordDisliked(trackId, disliked) {
    const next = Object.assign({}, root._dislikedOverrides)
    next[String(trackId ?? "")] = disliked === true
    root._dislikedOverrides = next
  }

  // Undo one optimistic flip: restore the exact prior override
  // state (absent key included) for both axes.
  function _restoreLikeOverrides(trackId, prevLiked, prevDisliked) {
    const tid = String(trackId ?? "")
    const likedNext = Object.assign({}, root._likedOverrides)
    if (prevLiked === undefined) delete likedNext[tid]
    else likedNext[tid] = prevLiked === true
    root._likedOverrides = likedNext
    const dislikedNext = Object.assign({}, root._dislikedOverrides)
    if (prevDisliked === undefined) delete dislikedNext[tid]
    else dislikedNext[tid] = prevDisliked === true
    root._dislikedOverrides = dislikedNext
  }

  // Dislike (or clear a dislike) the current/identified track:
  // like{status:"dislike"|"none"}; a confirmed dislike also clears
  // the like locally (the snapshot republishes both states).
  function setDisliked(trackId, disliked, onDone) {
    const tid = String(trackId ?? "")
    if (tid === "" || root.likedBusy) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument", message: "No track to dislike" })
      return
    }
    const prevLiked = root._likedOverrides[tid]
    const prevDisliked = root._dislikedOverrides[tid]
    root.likedBusy = true
    root.likeErrorText = ""
    root._recordDisliked(tid, disliked === true)
    root._recordLiked(tid, false)
    root._call("like",
      { videoId: tid, status: disliked === true ? "dislike" : "none" },
      function(result) {
        root.likedBusy = false
        root.likeErrorText = ""
        if (typeof onDone === "function") onDone(result ?? ({}), null)
      }, function(error) {
        root.likedBusy = false
        root._restoreLikeOverrides(tid, prevLiked, prevDisliked)
        const message = error !== null && error !== undefined
          && error.message ? String(error.message) : ""
        root.likeErrorText = message !== ""
          ? "Couldn't save dislike: " + message : "Couldn't save dislike"
        if (typeof onDone === "function") onDone(null, error)
      })
  }

  // Account library write for the open playlist/album header:
  // librarySave{playlistId, saved} (album: info.libraryTarget).
  // Confirmed-state only: callers flip local state from onDone.
  // Save/un-save a browse item (card menu): the target rides on
  // the item when the surface carries it (playlists, header-known
  // albums); plain album cards carry only their MPRE id, so the
  // audio-playlist target resolves through one detail browse
  // first (no navigation — the reply's info is all we read).
  function librarySaveForItem(item, saved, onDone) {
    if (item === null || item === undefined) {
      root._settleDone(onDone, null,
        { code: "invalid-argument", message: "No item" })
      return
    }
    const target = String(item.libraryTarget ?? "")
    if (target !== "") {
      root.librarySave(target, saved, onDone)
      return
    }
    const kind = String(item.kind ?? "")
    if (kind === "playlist") {
      const pid = String(item.id ?? "").replace(/^VL/, "")
      if (pid !== "" && pid !== "LM") {
        root.librarySave(pid, saved, onDone)
        return
      }
    }
    if (kind === "album") {
      root._call("browse", root._browseArgs("album", String(item.id ?? ""), "", ""),
        function(result) {
          const t = String(result?.info?.libraryTarget ?? "")
          if (t === "") {
            root._settleDone(onDone, null, { code: "provider-unavailable",
              message: "Could not resolve this album's library target" })
            return
          }
          root.librarySave(t, saved, onDone)
        }, function(error) { root._settleDone(onDone, null, error) })
      return
    }
    root._settleDone(onDone, null,
      { code: "invalid-argument", message: "No library target" })
  }

  // Song library save/removal through the row's own feedback
  // tokens (the parser's libraryAdd/RemoveToken extras).
  function songLibrarySave(track, save, onDone) {
    if (track === null || track === undefined || root.librarySaveBusy) {
      root._settleDone(onDone, null,
        { code: "invalid-argument", message: "No song to save" })
      return
    }
    const token = String(save === true
      ? (track.libraryAddToken ?? "") : (track.libraryRemoveToken ?? ""))
    if (token === "") {
      root._settleDone(onDone, null,
        { code: "invalid-argument", message: "No library token for this song" })
      return
    }
    root.librarySaveBusy = true
    root.likeErrorText = ""
    root._call("songLibrarySave", { feedbackToken: token }, function(result) {
      root.librarySaveBusy = false
      root.likeErrorText = ""
      if (typeof onDone === "function") onDone(result ?? ({}), null)
    }, function(error) {
      root.librarySaveBusy = false
      const message = error !== null && error !== undefined
        && error.message ? String(error.message) : ""
      root.likeErrorText = message !== ""
        ? "Couldn't update library: " + message : "Couldn't update library"
      if (typeof onDone === "function") onDone(null, error)
    })
  }

  function librarySave(playlistId, saved, onDone) {
    const pid = String(playlistId ?? "")
    if (pid === "" || root.librarySaveBusy) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument", message: "No library target" })
      return
    }
    root.librarySaveBusy = true
    root.likeErrorText = ""
    root._call("librarySave", { playlistId: pid, saved: saved === true },
      function(result) {
        root.librarySaveBusy = false
        root.likeErrorText = ""
        if (typeof onDone === "function") onDone(result ?? ({}), null)
      }, function(error) {
        root.librarySaveBusy = false
        const message = error !== null && error !== undefined
          && error.message ? String(error.message) : ""
        root.likeErrorText = message !== ""
          ? "Couldn't update library: " + message : "Couldn't update library"
        if (typeof onDone === "function") onDone(null, error)
      })
  }

  property bool subscribeBusy: false
  // Total songs per artist browse id, counted by the backend walk
  // and broadcast as artistTrackCount; -1 = unknown yet.
  property var _artistTrackCounts: ({})
  function artistTrackCount(browseId) {
    const v = root._artistTrackCounts[String(browseId ?? "")]
    return v === undefined ? -1 : Number(v)
  }

  // Artist subscribe/unsubscribe: subscribe{channelId,
  // subscribed, browseId?}. Confirmed-state only, like librarySave.
  function subscribe(channelId, subscribed, browseId, onDone) {
    const cid = String(channelId ?? "")
    if (cid === "" || root.subscribeBusy) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument", message: "No channel to subscribe to" })
      return
    }
    root.subscribeBusy = true
    root.likeErrorText = ""
    const args = { channelId: cid, subscribed: subscribed === true }
    if (String(browseId ?? "") !== "")
      args.browseId = String(browseId)
    root._call("subscribe", args, function(result) {
      root.subscribeBusy = false
      root.likeErrorText = ""
      if (typeof onDone === "function") onDone(result ?? ({}), null)
    }, function(error) {
      root.subscribeBusy = false
      const message = error !== null && error !== undefined
        && error.message ? String(error.message) : ""
      root.likeErrorText = message !== ""
        ? "Couldn't update subscription: " + message
        : "Couldn't update subscription"
      if (typeof onDone === "function") onDone(null, error)
    })
  }

  // Create a playlist (playlistCreate) for the Library
  // empty-state card; reloads the playlists segment on success.
  function createPlaylist(title, onDone) {
    const t = String(title ?? "").trim()
    if (t === "" || root.librarySaveBusy
        || !root._snapshotActionAvailable("createPlaylist")) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument", message: "No playlist title" })
      return
    }
    root.librarySaveBusy = true
    root.likeErrorText = ""
    root._call("playlistCreate", { title: t, privacy: "private" },
      function(result) {
        root.librarySaveBusy = false
        root.likeErrorText = ""
        // Optimistic inserts: the daemon's refresh/reload can
        // race server-side propagation and publish lists without
        // the new playlist (it then sticks until the next
        // refresh/restart). The create reply carries the new id;
        // publications merge it until one actually contains it.
        const newId = String(result?.browseId ?? "")
        if (newId !== "") {
          if (!root.sidebarPlaylists.some(function(it) {
                return String(it?.id ?? "") === newId
              })) {
            root.sidebarPlaylists = root.sidebarPlaylists.concat(
              [{ kind: "playlist", id: newId, title: t }])
          }
          if (root._optimisticPlaylistIds.indexOf(newId) < 0)
            root._optimisticPlaylistIds =
              root._optimisticPlaylistIds.concat([newId])
          const segEntry = root._libSegs["playlists"]
          if (segEntry !== undefined && segEntry.page !== null
              && segEntry.page !== undefined
              && Array.isArray(segEntry.page.sections)
              && segEntry.page.sections.length > 0) {
            const secs = segEntry.page.sections.slice()
            const firstItems = secs[0].items ?? []
            if (!firstItems.some(function(it) {
                  return String(it?.id ?? "") === newId
                })) {
              secs[0] = Object.assign({}, secs[0],
                { items: firstItems.concat(
                    [{ kind: "playlist", id: newId, title: t }]) })
              root._setLibSeg("playlists",
                { page: Object.assign({}, segEntry.page,
                    { sections: secs }) })
            }
          }
        }
        root.requestLibraryPlaylists()
        if (typeof onDone === "function") onDone(result ?? ({}), null)
      }, function(error) {
        root.librarySaveBusy = false
        const message = error !== null && error !== undefined
          && error.message ? String(error.message) : ""
        root.likeErrorText = message !== ""
          ? "Couldn't create playlist: " + message
          : "Couldn't create playlist"
        if (typeof onDone === "function") onDone(null, error)
      })
  }

  // Edit an owned playlist (playlistEdit): any of title,
  // description, privacy, and a local artwork file (uploaded by the backend
  // before the edit lands). Confirmed-state only, like the other
  // writes; the libraryChanged broadcast re-browses the open page.
  function editPlaylist(playlistId, fields, onDone) {
    const pid = String(playlistId ?? "")
    const f = fields !== null && fields !== undefined && typeof fields === "object"
      ? fields : ({})
    if (pid === "" || root.librarySaveBusy
        || !root._snapshotActionAvailable("editPlaylist")) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument", message: "No playlist to edit" })
      return
    }
    const args = { playlistId: pid }
    if (f.title !== undefined) args.title = String(f.title)
    if (f.description !== undefined) args.description = String(f.description)
    if (f.privacy !== undefined) args.privacy = String(f.privacy)
    if (f.thumbnailPath !== undefined && String(f.thumbnailPath ?? "") !== "")
      args.thumbnailPath = String(f.thumbnailPath)
    root.librarySaveBusy = true
    root.likeErrorText = ""
    root._call("playlistEdit", args, function(result) {
      root.librarySaveBusy = false
      root.likeErrorText = ""
      if (typeof onDone === "function") onDone(result ?? ({}), null)
    }, function(error) {
      root.librarySaveBusy = false
      const message = error !== null && error !== undefined
        && error.message ? String(error.message) : ""
      root.likeErrorText = message !== ""
        ? "Couldn't save playlist: " + message : "Couldn't save playlist"
      if (typeof onDone === "function") onDone(null, error)
    })
  }

  // --- recommendation feedback: Not interested / Hide artist ---
  //
  // Confirmed-state like the other writes: the item is hidden in
  // place on success (the hidden overlay above — section arrays
  // and delegates untouched, only the target collapses) and the
  // notification strip offers Undo (the undo/unhide token);
  // undoing un-hides the same keys locally, no shelf reload.

  function hideItemLocally(item) {
    root._hideKey(root.hiddenKeyFor(item))
  }

  function unhideItemLocally(item) {
    root._unhideKey(root.hiddenKeyFor(item))
  }

  function hideArtistLocally(artistId, artistName) {
    root._hiddenState = Hidden.hideArtist(root._hiddenState, artistId, artistName)
  }

  function unhideArtistLocally(artistId, artistName) {
    root._hiddenState = Hidden.unhideArtist(root._hiddenState, artistId, artistName)
  }

  function _feedback(token, onDone) {
    const mark = root._markApplied("recommendationFeedback", ["home"])
    root._call("recommendationFeedback", { feedbackToken: token },
      function(result) {
        if (typeof onDone === "function") onDone(result ?? ({}), null)
      }, function(error) {
        root._clearApplied(mark)
        if (typeof onDone === "function") onDone(null, error)
      })
  }

  function notInterested(item) {
    const token = String(item?.notInterestedToken ?? "")
    if (token === "") return
    root._feedback(token, function(result, error) {
      void result
      if (error !== null && error !== undefined) {
        root._fail(error)
        return
      }
      root.hideItemLocally(item)
      const undoToken = String(item.notInterestedUndoToken ?? "")
      root.notifyApp("We'll show you less like this", "info",
        undoToken !== "" ? "Undo" : "", function() {
          root._feedback(undoToken, function(r2, e2) {
            void r2
            if (e2 === null || e2 === undefined)
              root.unhideItemLocally(item)
          })
        })
    })
  }

  function hideArtist(item) {
    const hidden = item?.artistHidden === true
    const token = String(hidden
      ? (item?.unhideArtistToken ?? "") : (item?.hideArtistToken ?? ""))
    if (token === "") return
    const artistId = String(item?.artistId ?? item?.artists?.[0]?.id
      ?? (String(item?.kind ?? "") === "artist" ? item?.id : "") ?? "")
    const artistName = String(item?.artist
      ?? item?.artists?.[0]?.name ?? item?.title ?? "")
    root._feedback(token, function(result, error) {
      void result
      if (error !== null && error !== undefined) {
        root._fail(error)
        return
      }
      if (!hidden) {
        root.hideArtistLocally(artistId, artistName)
        const unhideToken = String(item.unhideArtistToken ?? "")
        root.notifyApp("You won't see this artist as much", "info",
          unhideToken !== "" ? "Undo" : "", function() {
            root._feedback(unhideToken, function(r2, e2) {
              void r2
              if (e2 === null || e2 === undefined)
                root.unhideArtistLocally(artistId, artistName)
            })
          })
      } else {
        root.unhideArtistLocally(artistId, artistName)
      }
    })
  }

  // Credits dialog state (kind:"credits" browse).
  property var creditsReply: ({})
  property bool creditsOpen: false

  function viewCredits(item) {
    const cid = String(item?.creditsId ?? "")
    if (cid === "") return
    const token = root._gate("credits")
    root._call("browse", root._browseArgs("credits", cid, "", ""),
      function(result) {
        if (!root._gateOk(token)) return
        root.creditsReply = result !== null && result !== undefined
          && typeof result === "object" ? result : ({})
        root.creditsOpen = true
      }, function(error) {
        if (root._gateOk(token)) root._fail(error)
      })
  }

  function closeCredits() { root.creditsOpen = false }

  // Episodes-for-later toggle (episodeSave); the episode page
  // keeps its local state flip from the confirmed reply.
  function saveEpisode(videoId, saved, onDone) {
    const vid = String(videoId ?? "")
    if (vid === "") {
      root._settleDone(onDone, null,
        { code: "invalid-argument", message: "No episode to save" })
      return
    }
    const mark = root._markApplied("episodeSave",
      ["playlist:VLSE", "library:episodes"])
    root._call("episodeSave", { videoId: vid, saved: saved === true },
      function(result) {
        if (typeof onDone === "function") onDone(result ?? ({}), null)
      }, function(error) {
        root._clearApplied(mark)
        if (typeof onDone === "function") onDone(null, error)
      })
  }

  // --- playlist suggestions (owned playlists) ----------------------
  //
  // The suggestions batch under an owned playlist: browse
  // playlistSuggestions; the reply's continuation is a refresh
  // token (re-browse for a new batch), info.playlistId is the bare
  // id addSuggestion targets. Adding a row drops it locally; the
  // libraryChanged broadcast re-browses the open detail page.

  property var suggestionsItems: []
  property string suggestionsContinuation: ""
  property string suggestionsPlaylistId: ""
  property string suggestionsForId: ""
  property bool suggestionsLoading: false

  function clearSuggestions() {
    root.suggestionsItems = []
    root.suggestionsContinuation = ""
    root.suggestionsPlaylistId = ""
    root.suggestionsForId = ""
  }

  function loadSuggestions(item) {
    if (item === null || item === undefined) return
    const bid = String(item.id ?? "")
    if (bid === "" || root.suggestionsForId === bid) return
    root.suggestionsForId = bid
    root._loadSuggestionsBatch(bid, "")
  }

  function refreshSuggestions() {
    if (root.suggestionsForId === "" || root.suggestionsLoading) return
    root._loadSuggestionsBatch(root.suggestionsForId,
      root.suggestionsContinuation)
  }

  function _loadSuggestionsBatch(browseId, continuation) {
    const token = root._gate("suggestions")
    root.suggestionsLoading = true
    root._call("browse",
      root._browseArgs("playlistSuggestions", browseId, "", continuation),
      function(result) {
        if (!root._gateOk(token)) return
        root.suggestionsLoading = false
        const items = []
        const sections = root._sections(result)
        for (let s = 0; s < sections.length; s++) {
          const secItems = sections[s].items ?? []
          for (let i = 0; i < secItems.length; i++) {
            if (String(secItems[i].kind ?? "track") === "track")
              items.push(secItems[i])
          }
        }
        root.suggestionsItems = items
        root.suggestionsContinuation = String(result?.continuation ?? "")
        root.suggestionsPlaylistId =
          String(result?.info?.playlistId ?? "")
      }, function(error) {
        if (!root._gateOk(token)) return
        root.suggestionsLoading = false
        if (error.code !== "superseded") root._fail(error)
      })
  }

  function addSuggestion(track) {
    if (track === null || track === undefined || root.librarySaveBusy
        || root.suggestionsPlaylistId === "") return
    const tid = String(track.id ?? "")
    if (tid === "") return
    root.librarySaveBusy = true
    root.likeErrorText = ""
    const mark = root._markApplied("playlistEdit",
      root._playlistScopes(root.suggestionsPlaylistId))
    root._call("playlistEdit",
      { playlistId: root.suggestionsPlaylistId, add: [tid] },
      function(result) {
        root.librarySaveBusy = false
        root.likeErrorText = ""
        const setId = root._addedSetIdFor(result, tid)
        const appended = root._appendToOpenPlaylist(
          root.suggestionsPlaylistId, track, setId)
        // Drop the suggestion row: in place by hidden key when
        // the append carried a setVideoId (the appended row's
        // identity differs from the suggestion's, so the key
        // cannot hide it too); otherwise by array filter — with
        // no setVideoId the key would match the appended row.
        if (appended && setId !== "")
          root._hideKey(root.hiddenKeyFor(track))
        else
          root.suggestionsItems = root.suggestionsItems.filter(
            function(it) { return String(it?.id ?? "") !== tid })
        root.notify("Added to playlist")
      }, function(error) {
        root._clearApplied(mark)
        root.librarySaveBusy = false
        const message = error !== null && error !== undefined
          && error.message ? String(error.message) : ""
        root.likeErrorText = message !== ""
          ? "Couldn't add to playlist: " + message
          : "Couldn't add to playlist"
      })
  }

  // Backend write broadcasts: drop session like overrides (the
  // backend is truth again). Own writes (applied marks, command +
  // scopes) are consumed so their mark retires, but reconciliation
  // is unified: open segments/home/liked re-browse behind their
  // existing pages (no skeleton on any of these paths) whether
  // the write was ours or external, with local in-place
  // application as the instant layer on top. The detail reload
  // alone stays skipped for consumed writes, whose local
  // application already landed there. A playlist delete scope
  // matching the open detail leaves that page instead of
  // re-browsing a deleted playlist (the broadcast can land
  // before the write's own reply).
  // Force fetch: drop presentation-side page copies, clear in-flight
  // load flags, and reload the visible surface from cache-less backend
  // reads. Library segments are marked stale so the next visit also
  // fetches fresh data.
  function _onForceFetch() {
    root._cacheForgetAll()
    root._likedOverrides = ({})
    root._dislikedOverrides = ({})
    root._likedLoaded = false
    root.requestLibraryPlaylists()
    for (let i = 0; i < root._librarySegments.length; i++)
      root._markLibSegStale(root._librarySegments[i])
    RequestGate.invalidateScope("ytMusic", "explore")
    root.explorePage = null
    root.exploreLoading = false
    root.homeLoaded = false
    if (root.page === "home") {
      root.homeLoading = false
      root.homeAppending = false
      root.loadHome()
    } else if (root.page === "library") {
      const segs = ({})
      for (let i = 0; i < root._librarySegments.length; i++) {
        const key = root._librarySegments[i]
        const entry = root._libSegs[key]
        if (entry !== undefined)
          segs[key] = Object.assign({}, entry, { loading: false, appending: false })
      }
      root._libSegs = segs
      for (let i = 0; i < root._librarySegments.length; i++)
        root._loadLibrarySegment(root._librarySegments[i], "")
    } else if (root.page === "liked") {
      root.likedLoading = false
      root.loadLiked()
    } else if (root.page === "search") {
      const query = root.searchQuery.trim()
      if (query !== "" && !root._looksLikeMusicUri(query)) {
        root.searchLoading = false
        root.searchAppending = false
        root.runSearch(false)
      }
    } else if (root.page === "explore") {
      root.loadExplore()
    } else if (root.page === "page") {
      if (root.genericPageItem !== null) {
        root.genericPageLoading = false
        root.genericAppending = false
        root._loadGenericPage(root.genericPageItem, "")
      }
    } else if (root.page === "podcast") {
      if (root.podcastItem !== null) {
        root.podcastLoading = false
        root.podcastAppending = false
        root.podcastContinuation = ""
        root.loadPodcast(root.podcastItem)
      }
    } else if (root.page === "episode") {
      if (root.episodeItem !== null) {
        root.episodeLoading = false
        root.loadEpisode(root.episodeItem)
      }
    } else if (root.page === "detail") {
      if (root.detailItem !== null
          && ["album", "playlist", "artist"].includes(root.detailItem.kind)) {
        root.detailLoading = false
        root.detailAppending = false
        root.loadDetail(root.detailItem)
      }
    } else if (root.page === "local") {
      root.localLoading = false
      root.loadLocalLibrary()
    } else if (root.page === "downloads") {
      root.loadDownloads()
    }
  }

  function _onLibraryChanged(payload) {
    const p = payload !== null && payload !== undefined
      && typeof payload === "object" ? payload : ({})
    const scopes = Array.isArray(p.scopes) ? p.scopes : []
    const command = String(p.command ?? "")
    if (command === "forceFetch") {
      root._onForceFetch()
      return
    }
    // Backend is truth again — except a library:liked broadcast
    // landing on the open Liked page: keep the overrides until
    // that reload lands (loadLiked clears them on success), so
    // just-unliked rows don't flicker back while it is pending.
    if (!(scopes.indexOf("library:liked") >= 0 && root.page === "liked")) {
      root._likedOverrides = ({})
      root._dislikedOverrides = ({})
    }
    const segByScope = {
      "library:playlists": "playlists", "library:albums": "albums",
      "library:artists": "artists", "library:subscriptions": "artists",
      "library:podcasts": "podcasts", "library:episodes": "episodes",
      "library:newEpisodes": "newEpisodes", "history": "history"
    }
    // Own writes are consumed (their mark retires) but reconcile
    // exactly like external ones: local in-place application is
    // the instant layer, and the reload below is the backstop
    // that makes every open view converge on server truth
    // instead of depending on each write having applied locally
    // perfectly. The one exception is the detail reload further
    // down, skipped for consumed writes whose local application
    // already landed in place (append/remove/reorder/edit).
    const consumed = root._consumeApplied(command, scopes)
    if (scopes.indexOf("library:playlists") >= 0)
      root.requestLibraryPlaylists()
    if (scopes.indexOf("library:liked") >= 0) {
      root._likedLoaded = false
      if (root.page === "liked") root.loadLiked()
    }
    const reloadedSegs = ({})
    for (let i = 0; i < scopes.length; i++) {
      const seg = segByScope[String(scopes[i] ?? "")]
      if (seg === undefined || reloadedSegs[seg] === true) continue
      reloadedSegs[seg] = true
      // Mark stale, then reload behind the existing page: the
      // stale flag lets _loadLibrarySegment past its cache guard
      // while the old sections stay on screen (no skeleton).
      root._markLibSegStale(seg)
      if (root.page === "library") root._loadLibrarySegment(seg, "")
    }
    if (root.page === "detail" && root.detailItem !== null
        && root.detailItem !== undefined) {
      let playlistScopeHit = false
      for (let i = 0; i < scopes.length; i++) {
        const scope = String(scopes[i] ?? "")
        if (!scope.startsWith("playlist:")) continue
        if (root._barePlaylistId(scope.slice("playlist:".length))
            === root._barePlaylistId(root.detailItem.id)) {
          playlistScopeHit = true
          break
        }
      }
      if (command === "playlistDelete" && playlistScopeHit) {
        root._leaveDeletedPlaylist(root.detailItem.id)
      } else if (!consumed
          && ["album", "playlist", "artist"].includes(root.detailItem?.kind)) {
        root.loadDetail(root.detailItem)
      }
    }
    if (scopes.indexOf("home") >= 0) {
      root.homeLoaded = false
      if (root.page === "home") root.loadHome()
    }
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
