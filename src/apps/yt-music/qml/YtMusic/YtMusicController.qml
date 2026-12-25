pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Core 1.0
import Vibranium.Host 1.0
import "../Vibranium/Common/Ui/NowPlaying.js" as NP
import "../Vibranium/Common/Core/collections/BoundedCache.js" as BoundedCache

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
  readonly property real durationSec: root._snapshotDuration(root.snapshot)

  function _snapshotDuration(snapshot) {
    const duration = root._num(snapshot.durationSec, 0)
    return duration > 0 ? duration : root._num(snapshot.track?.durationSec, 0)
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
  readonly property string errorScopeLabel: root.errorScope === "track" ? "This track"
    : root.errorScope === "provider" ? "Provider"
    : root.errorScope === "request" ? "Request" : ""
  readonly property string playbackErrorText: root.errorString === "" ? ""
    : (root.errorScopeLabel !== "" ? root.errorScopeLabel + ": " + root.errorString
       : root.errorString)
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
  readonly property string signInRequiredReason: root.accountAuthenticated ? ""
    : root.accountState === "invalid"
      ? (root.accountReason === "verification-failed" || root.accountReason === "verification-timeout"
         ? "Couldn't verify sign-in — sign in again in Settings"
         : "Session expired — sign in again in Settings")
    : root.accountState === "verifying" ? "Checking sign-in…"
    : "Sign in in Settings to use this"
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
  // Recent searches (frontend-owned, persisted via the backend
  // recentSearches setting): newest first, deduped by query+type,
  // capped. Entries normalize to {q, t} (query + search type);
  // legacy plain strings read as type "all".
  readonly property var recentSearches: {
    const v = root.settings.recentSearches
    if (!Array.isArray(v)) return []
    const out = []
    for (let i = 0; i < v.length; i++) {
      const entry = root._recentEntry(v[i])
      if (entry !== null) out.push(entry)
    }
    return out
  }
  // The recents page projects these as typed sections in chip
  // order (songs list, collection tiles,...), like All results.
  readonly property var recentSections: {
    const order = root.searchTypeList
      .map(function(e) { return e.t })
      .filter(function(t) { return t !== "all" })
      .concat(["all"])
    const labels = {}
    for (let i = 0; i < root.searchTypeList.length; i++)
      labels[root.searchTypeList[i].t] = root.searchTypeList[i].label
    const byType = {}
    const all = root.recentSearches
    for (let i = 0; i < all.length; i++) {
      const t = all[i].t
      if (byType[t] === undefined) byType[t] = []
      byType[t].push(all[i])
    }
    const out = []
    for (let i = 0; i < order.length; i++) {
      const t = order[i]
      if (byType[t] !== undefined && byType[t].length > 0)
        out.push({ type: t, label: labels[t], entries: byType[t] })
    }
    return out
  }

  function _recentEntry(value) {
    if (typeof value === "string") {
      const q = value.trim()
      return q !== "" ? { q: q, t: "all" } : null
    }
    if (value === null || value === undefined || typeof value !== "object")
      return null
    const q = String(value.q ?? "").trim()
    if (q === "") return null
    return { q: q, t: root._normalizeSearchType(String(value.t ?? "all")) }
  }

  function _recordRecentSearch(query, type) {
    const q = String(query ?? "").trim()
    if (q === "") return
    const t = root._normalizeSearchType(
      type !== null && type !== undefined ? type : root.searchType)
    const lower = q.toLowerCase()
    const kept = root.recentSearches.filter(function(prev) {
      return !(String(prev.q).toLowerCase() === lower && prev.t === t)
    })
    kept.unshift({ q: q, t: t })
    root.setSetting("recentSearches", kept.slice(0, 24))
  }

  function removeRecentSearch(entry) {
    const norm = root._recentEntry(
      entry !== null && entry !== undefined && typeof entry === "object"
        ? entry : String(entry ?? ""))
    if (norm === null) return
    const lower = norm.q.toLowerCase()
    root.setSetting("recentSearches", root.recentSearches.filter(function(prev) {
      return !(String(prev.q).toLowerCase() === lower && prev.t === norm.t)
    }))
  }

  // "All" clears everything; any other type clears only its own.
  function clearRecentSearches(type) {
    const t = type !== null && type !== undefined ? String(type) : "all"
    if (t === "all") {
      root.setSetting("recentSearches", [])
      return
    }
    root.setSetting("recentSearches", root.recentSearches.filter(function(e) {
      return e.t !== t
    }))
  }

  // Recents as the page shows them for a chip: every type grouped
  // for "all", only that type's section otherwise (live binding).
  function recentSectionsFor(type) {
    const t = String(type ?? "all")
    if (t === "all") return root.recentSections
    return root.recentSections.filter(function(sec) { return sec.type === t })
  }

  function submitRecentSearch(entry) {
    const norm = root._recentEntry(
      entry !== null && entry !== undefined && typeof entry === "object"
        ? entry : String(entry ?? ""))
    if (norm === null) return
    root.setSearchType(norm.t)
    root.editSearchQuery(norm.q)
    root.runSearch(true)
  }
  readonly property string playbackUnavailableText: root.canPlay ? ""
    : String(root.capabilities.playbackReason ?? "") === "no-authorized-source"
      ? "Playback is unavailable: YouTube Music offers no authorized audio source for native playback. Browsing and search still work."
      : String(root.capabilities.playbackReason ?? "") === "fixture-media-unconfigured"
        ? "Playback is unavailable: no fixture media source is configured."
        : "Playback is unavailable for this provider."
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
    if (root._seekTargetSec >= 0) {
      const targetDuration = root.durationSec
      return targetDuration > 0
        ? Math.min(root._seekTargetSec, targetDuration)
        : root._seekTargetSec
    }
    const sample = root.snapshot
    const base = root._num(sample.positionSec, 0)
    if (sample.state !== "playing" || sample._receivedAtMs === undefined) return base
    const advanced = base + (Date.now() - sample._receivedAtMs) / 1000
    const duration = root._snapshotDuration(sample)
    return duration > 0 ? Math.min(advanced, duration) : advanced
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
  readonly property real bufferedEndSec: {
    const end = Math.max(root.position + root.bufferedSec,
      root._bufferedEndMax)
    const duration = root.durationSec
    return duration > 0 ? Math.min(end, duration) : end
  }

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
      root._hiddenKeys = ({})
      root._hiddenArtistIds = ({})
      root._hiddenArtistNames = ({})
      root._hasHiddenItems = false
      root._appliedWrites = []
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
    // The elapsed bar follows the target instantly, even while
    // the seek itself is still in flight behind an earlier one.
    root._seekTargetSec = level
    if (root._seekInFlight) {
      root._seekPendingValue = level
      return
    }
    root._seekInFlight = true
    root._seekPendingValue = -1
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
    root.setVolume(Math.max(0, Math.min(1, Number(value01) || 0)))
  }

  function setVolume(value) {
    const level = Math.max(0, Math.min(1, Number(value) || 0))
    if (root._volumeInFlight) {
      root._volumePendingValue = level
      return
    }
    root._volumeInFlight = true
    root._volumePendingValue = -1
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
    const allowed = ["off", "all", "one"]
    root._call("setRepeat", { mode: allowed.indexOf(mode) >= 0 ? mode : "off" },
      function() { }, null)
  }

  function cycleRepeat() {
    const mode = root.repeat
    root.setRepeat(mode === "off" ? "all" : mode === "all" ? "one" : "off")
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

  // Credits sanitize mirrors the backend caps (Track::fromJson
  // re-validates regardless): array, max 16, each a non-empty
  // trimmed name ≤256 chars, id only when UC/MPSP-prefixed ≤64.
  // Junk entries coerce out; the key is omitted entirely when
  // nothing valid remains.
  function _artistsPayload(track) {
    // Duck-typed, not Array.isArray: row objects delivered through QML
    // list delegates carry `artists` as a sequence (V4Sequence) where
    // Array.isArray is false; queuing those rows must keep the credits.
    const list = track.artists
    const count = list !== null && list !== undefined
      && typeof list.length === "number" ? list.length : 0
    const out = []
    for (let i = 0; i < count && out.length < 16; i++) {
      const entry = list[i]
      if (entry === null || entry === undefined || typeof entry !== "object"
          || typeof entry.name !== "string")
        continue
      const name = entry.name.trim()
      if (name === "") continue
      const clean = { name: name.slice(0, 256) }
      const id = String(entry.id ?? "")
      if ((id.startsWith("UC") || id.startsWith("MPSP")) && id.length <= 64)
        clean.id = id
      out.push(clean)
    }
    return out.length > 0 ? out : null
  }

  function _trackPayload(track) {
    const t = track && typeof track === "object" ? track : ({})
    const payload = {
      id: String(t.id ?? ""),
      title: String(t.title ?? ""),
      artist: String(t.artist ?? t.subtitle ?? ""),
      album: String(t.album ?? ""),
      artistId: String(t.artistId ?? ""),
      albumId: String(t.albumId ?? ""),
      durationSec: Number(t.durationSec ?? 0) || 0,
      artworkUrl: String(t.artworkUrl ?? ""),
      kind: "track"
    }
    // Per-artist credits and the explicit badge must survive
    // frontend queueing (row play, queue append, downloads) —
    // dropping them left restored queue entries credit-less.
    const artists = root._artistsPayload(t)
    if (artists !== null) payload.artists = artists
    if (t.explicit === true) payload.explicit = true
    // Release type drives the title-click rule (album page vs
    // track page for singles/EPs); forward it like the credits.
    const itemType = String(t.itemType ?? "")
    if (itemType !== "") payload.itemType = itemType
    const videoType = String(t.videoType ?? "")
    if (videoType !== "") payload.videoType = videoType
    // Episode identity must survive queueing so the player
    // panel can route the show name to the podcast page.
    const podcastId = String(t.podcastId ?? "")
    if (podcastId.startsWith("MPSP") && podcastId.length <= 64)
      payload.podcastId = podcastId
    const podcast = String(t.podcast ?? "")
    if (podcast !== "") payload.podcast = podcast.slice(0, 256)
    const episodeId = String(t.episodeId ?? "")
    if (episodeId.startsWith("MPED") && episodeId.length <= 64)
      payload.episodeId = episodeId
    return payload
  }

  function _isTrack(item) {
    return item !== null && item !== undefined
      && String(item.kind ?? "track") === "track"
  }

  function _sameItem(a, b) {
    if (a === b) return true
    if (a === null || b === null || a === undefined || b === undefined) return false
    const aid = String(a.id ?? "")
    if (aid !== "" && aid === String(b.id ?? "")) return true
    return String(a.title ?? "") !== ""
      && String(a.title ?? "") === String(b.title ?? "")
      && String(a.artist ?? a.subtitle ?? "") === String(b.artist ?? b.subtitle ?? "")
  }

  function _queueable(item) {
    return root._isTrack(item) && String(item.id ?? "") !== "" && item.playable !== false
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

  // The one action predicate (backend "Actions" rule): the holder
  // (a browse item, or a page header's info) structurally offers the
  // id in its `actions` list AND the snapshot publishes it available
  // (and not hidden). Menu entries, header buttons and the writes
  // behind them all gate on this, so shown and runnable agree.
  // The list read is duck-typed (length + index), not Array.isArray:
  // lists arriving as QML `var` arrays from other contexts can fail
  // Array.isArray while being perfectly good arrays.
  function _actionsInclude(holder, id) {
    if (holder === null || holder === undefined || typeof holder !== "object")
      return false
    const actions = holder.actions
    if (actions === null || actions === undefined
        || typeof actions.length !== "number") return false
    for (let i = 0; i < actions.length; i++) {
      if (String(actions[i] ?? "") === String(id ?? "")) return true
    }
    return false
  }

  function _snapshotActionAvailable(id) {
    const action = root.snapshot.actions?.[String(id ?? "")]
    return action !== null && action !== undefined
      && action.available === true && action.hidden !== true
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
  property var _hiddenKeys: ({})
  property var _hiddenArtistIds: ({})
  property var _hiddenArtistNames: ({})
  // Maintained alongside the sets so per-delegate isItemHidden
  // bindings on huge resident lists answer in one check.
  property bool _hasHiddenItems: false
  property var _appliedWrites: []

  function hiddenKeyFor(item) {
    if (item === null || item === undefined || typeof item !== "object")
      return ""
    const setId = String(item.setVideoId ?? "")
    if (setId !== "") return "set:" + setId
    const id = String(item.id ?? "")
    return id !== "" ? String(item.kind ?? "track") + ":" + id : ""
  }

  function isItemHidden(item) {
    if (item === null || item === undefined || typeof item !== "object")
      return false
    // Fast path (hot per-delegate bindings on huge lists): with
    // nothing hidden at all, most lists answer in one check.
    if (!root._hasHiddenItems) return false
    const setId = String(item.setVideoId ?? "")
    if (setId !== "")
      return root._hiddenKeys["set:" + setId] === true
    const token = String(item.feedbackToken ?? "")
    if (token !== "" && root._hiddenKeys["hist:" + token] === true)
      return true
    const key = root.hiddenKeyFor(item)
    if (key !== "" && root._hiddenKeys[key] === true) return true
    const hiddenIds = root._hiddenArtistIds
    if (Object.keys(hiddenIds).length > 0) {
      if (String(item.kind ?? "") === "artist"
          && hiddenIds[String(item.id ?? "")] === true) return true
      if (String(item.artistId ?? "") !== ""
          && hiddenIds[String(item.artistId)] === true) return true
      const credits = item.artists !== null && item.artists !== undefined
        && typeof item.artists.length === "number" ? item.artists : []
      for (let i = 0; i < credits.length; i++) {
        if (hiddenIds[String(credits[i]?.id ?? "")] === true) return true
      }
    }
    if (String(item.kind ?? "") !== "artist"
        && root._hiddenArtistNames[String(item.artist ?? "")] === true)
      return true
    return false
  }

  function _hideKey(key) {
    const k = String(key ?? "")
    if (k === "" || root._hiddenKeys[k] === true) return false
    const next = Object.assign({}, root._hiddenKeys)
    next[k] = true
    root._hiddenKeys = next
    root._hasHiddenItems = true
    return true
  }

  function _unhideKey(key) {
    const k = String(key ?? "")
    if (k === "" || root._hiddenKeys[k] !== true) return false
    const next = Object.assign({}, root._hiddenKeys)
    delete next[k]
    root._hiddenKeys = next
    root._refreshHasHiddenItems()
    return true
  }

  function _refreshHasHiddenItems() {
    root._hasHiddenItems = Object.keys(root._hiddenKeys).length > 0
      || Object.keys(root._hiddenArtistIds).length > 0
      || Object.keys(root._hiddenArtistNames).length > 0
  }

  function visibleItems(items) {
    if (items === null || items === undefined
        || typeof items.length !== "number") return []
    // Identity fast path: with nothing hidden the caller's own
    // array is returned untouched (delegate/sibling bindings
    // keyed on it never churn).
    let anyHidden = false
    for (let i = 0; i < items.length; i++) {
      if (root.isItemHidden(items[i])) { anyHidden = true; break }
    }
    if (!anyHidden) return items
    const out = []
    for (let i = 0; i < items.length; i++) {
      if (!root.isItemHidden(items[i])) out.push(items[i])
    }
    return out
  }

  function allItemsHidden(items) {
    if (items === null || items === undefined
        || typeof items.length !== "number" || items.length === 0)
      return false
    for (let i = 0; i < items.length; i++) {
      if (!root.isItemHidden(items[i])) return false
    }
    return true
  }

  function _markApplied(command, scopes) {
    const mark = { command: String(command ?? ""),
      scopes: (scopes ?? []).map(function(s) { return String(s ?? "") }) }
    root._appliedWrites = root._appliedWrites.concat([mark]).slice(-8)
    return mark
  }

  function _clearApplied(mark) {
    if (mark === null || mark === undefined) return
    root._appliedWrites = root._appliedWrites.filter(
      function(m) { return m !== mark })
  }

  function _consumeApplied(command, scopes) {
    const list = root._appliedWrites
    for (let i = 0; i < list.length; i++) {
      const m = list[i]
      if (m.command !== String(command ?? "")) continue
      if (m.scopes.length !== scopes.length) continue
      let same = true
      for (let j = 0; j < scopes.length; j++) {
        if (m.scopes.indexOf(String(scopes[j] ?? "")) < 0) { same = false; break }
      }
      if (!same) continue
      root._appliedWrites = list.slice(0, i).concat(list.slice(i + 1))
      return true
    }
    return false
  }

  function _playlistScopes(playlistId) {
    return ["playlist:VL" + root._barePlaylistId(playlistId),
      "library:playlists"]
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
    const args = { kind: kind, replaceKey: kind === "search" || kind === "home" ? kind
      : kind === "library" ? "library-" + String(sub ?? "playlists")
      : kind === "history" ? "history"
      : (kind === "page" || kind === "track") ? "page"
      : kind === "radio" ? "radio" : "detail" }
    if (id !== null && id !== undefined && String(id) !== "") args.browseId = String(id)
    if (query !== null && query !== undefined && String(query) !== "") args.query = String(query)
    if (continuation !== null && continuation !== undefined && String(continuation) !== "")
      args.continuation = String(continuation)
    if (sub !== null && sub !== undefined && String(sub) !== "") args.sub = String(sub)
    // The backend reads this on search only: "songs" keeps the songs
    // filter, "all" asks for the unfiltered typed shelves.
    if (kind === "search")
      args.searchType = root._normalizeSearchType(searchType)
    return args
  }

  // The one search-type list: chips, recents sections and the
  // normalizer all derive from it, so a new type lands everywhere.
  readonly property var searchTypeList: [
    { t: "all", label: "All" }, { t: "songs", label: "Songs" },
    { t: "videos", label: "Videos" }, { t: "artists", label: "Artists" },
    { t: "albums", label: "Albums" }, { t: "playlists", label: "Playlists" },
    { t: "podcasts", label: "Podcasts" }, { t: "episodes", label: "Episodes" }]

  function _normalizeSearchType(value) {
    const type = String(value ?? "")
    return root.searchTypeList.some(function(e) { return e.t === type })
      ? type : "songs"
  }

  function searchTypeLabel(type) {
    const found = root.searchTypeList.find(function(e) {
      return e.t === String(type ?? "")
    })
    return found !== undefined ? found.label : ""
  }

  function _sections(result) {
    return result && Array.isArray(result.sections) ? result.sections : []
  }

  function _flatten(sections) {
    const out = []
    for (let s = 0; s < (sections ?? []).length; s++) {
      const items = sections[s].items ?? []
      for (let i = 0; i < items.length; i++)
        out.push(items[i])
    }
    return out
  }

  function _flattenKind(sections, kind) {
    const out = []
    for (const section of sections ?? []) {
      for (const item of section.items ?? []) {
        if (String(item.kind ?? "track") === kind) out.push(item)
      }
    }
    return out
  }

  function _itemKey(item) {
    return String(item.kind ?? "track") + ":" + String(item.id ?? item.title ?? "")
  }

  function _dedupeAppend(existing, incoming) {
    const seen = ({})
    for (let i = 0; i < existing.length; i++)
      seen[root._itemKey(existing[i])] = true
    const out = existing.slice()
    for (let j = 0; j < incoming.length; j++) {
      const key = root._itemKey(incoming[j])
      if (seen[key] === true) continue
      seen[key] = true
      out.push(incoming[j])
    }
    return out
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
    return items.length > limit ? items.slice(items.length - limit) : items
  }

  function _trimSections(sections, limit) {
    let total = 0
    for (let i = 0; i < sections.length; i++)
      total += Array.isArray(sections[i].items) ? sections[i].items.length : 0
    if (total <= limit) return sections
    let excess = total - limit
    const out = []
    for (let i = 0; i < sections.length; i++) {
      const sec = sections[i]
      const items = Array.isArray(sec.items) ? sec.items : []
      if (excess >= items.length) {
        excess -= items.length
        continue
      }
      if (excess > 0) {
        const copy = Object.assign({}, sec)
        copy.items = items.slice(excess)
        excess = 0
        out.push(copy)
      } else {
        out.push(sec)
      }
    }
    return out
  }

  // Home (paginated: the backend returns home in pages of
  // shelves; `homeContinuation` scopes to kind+params, so appends
  // must send it back with the same homeMoodParams they came from)
  property var homeSections: []
  property string homeTitle: ""
  property bool homeLoading: false
  property bool homeLoaded: false
  property string homeContinuation: ""
  // A page beyond the first is in flight (the first-page skeleton
  // belongs to homeLoading alone) / the last page failed and the
  // footer offers a retry (never a page-level error for appends).
  property bool homeAppending: false
  property bool homePageFailed: false
  // Render model for HomePage, kept in sync incrementally: a
  // pure append to homeSections appends to the model, so existing
  // section delegates keep their identity and the scroll position
  // is untouched; any wholesale replacement resets the model.
  property ListModel homeSectionModel: ListModel {}
  property var _homeSectionsRendered: []

  function _syncHomeSectionModel() {
    const secs = Array.isArray(root.homeSections) ? root.homeSections : []
    const prev = root._homeSectionsRendered
    let appendOnly = secs.length >= prev.length
    for (let i = 0; appendOnly && i < prev.length; i++)
      appendOnly = secs[i] === prev[i]
    if (!appendOnly) root.homeSectionModel.clear()
    for (let i = appendOnly ? prev.length : 0; i < secs.length; i++)
      root.homeSectionModel.append({ section: secs[i] })
    root._homeSectionsRendered = secs.slice()
  }

  onHomeSectionsChanged: root._syncHomeSectionModel()

  // Mood chips of the current home reply (info.chips); tapping one
  // re-browses home with its params (deselectParams to leave it).
  property var homeInfo: ({})
  property string homeMoodParams: ""

  function tapHomeChip(chip) {
    if (chip === null || chip === undefined) return
    const wasSelected = chip.selected === true
    root.homeMoodParams = wasSelected
      ? String(chip.deselectParams ?? "") : String(chip.params ?? "")
    // The selection flips locally now; the sections themselves
    // fade out in HomePage (like tab switches) and clear at fade
    // zero if this load is still in flight — see
    // _clearHomeSectionsForSwitch.
    const chips = Array.isArray(root.homeInfo.chips) ? root.homeInfo.chips : []
    // Identity never matches: an array model's modelData is a
    // copy of the element, not the element itself — match the
    // chip by its params+title instead, or every chip would
    // deselect and the Home pill would light during the load.
    const sameChip = function(c) {
      return String(c.params ?? "") === String(chip.params ?? "")
        && String(c.title ?? "") === String(chip.title ?? "")
    }
    root.homeInfo = Object.assign({}, root.homeInfo, {
      chips: chips.map(function(c) {
        return Object.assign({}, c,
          { selected: !wasSelected && sameChip(c) })
      }) })
    root.homeContinuation = ""
    root.loadHome()
  }

  // HomePage's fade-out landing edge: drop the outgoing sections
  // for the skeleton. Only called while a switch load is still
  // in flight, so a reply that already replaced them stands.
  function _clearHomeSectionsForSwitch() {
    root.homeSections = []
  }

  function loadHome() {
    const token = root._gate("home")
    root.homeLoading = true
    root.homeAppending = false
    root.homePageFailed = false
    root.homeContinuation = ""
    const args = root._browseArgs("home", "", "", "")
    if (root.homeMoodParams !== "") args.params = root.homeMoodParams
    root._call("browse", args,
      function(result) {
        if (!root._gateOk(token)) return
        root.homeLoading = false
        root.homeLoaded = true
        root.homeTitle = String(result.title ?? "")
        root.homeInfo = result.info !== null && result.info !== undefined
          && typeof result.info === "object" ? result.info : ({})
        root.homeSections = root._sections(result)
        root.homeContinuation = String(result.continuation ?? "")
      },
      function(error) {
        if (!root._gateOk(token)) return
        root.homeLoading = false
        root._fail(error)
      })
  }

  // Next home page, appended (never replacing): same RequestGate
  // scope as loadHome, so a chip change or reload retires an
  // in-flight page. One append in flight at a time; a failure
  // keeps the continuation for the footer's retry.
  function loadMoreHome() {
    if (root.homeLoading || root.homeAppending
        || root.homeContinuation === "") return
    const token = root._gate("home")
    const continuation = root.homeContinuation
    root.homeAppending = true
    root.homePageFailed = false
    const args = root._browseArgs("home", "", "", continuation)
    if (root.homeMoodParams !== "") args.params = root.homeMoodParams
    root._call("browse", args,
      function(result) {
        if (!root._gateOk(token)) return
        root.homeAppending = false
        root.homeSections = root.homeSections.concat(root._sections(result))
        root.homeContinuation = String(result.continuation ?? "")
      },
      function(error) {
        void error
        if (!root._gateOk(token)) return
        root.homeAppending = false
        root.homePageFailed = true
      })
  }

  // Search (paginated through the reply continuation)
  property string searchQuery: ""
  // One of all|songs|videos|artists|albums|playlists ("songs" is
  // the default); sent as browse arg `searchType` on every search.
  // Switching types re-runs through the same RequestGate scope, so
  // a stale reply can never land on the new type.
  property string searchType: "songs"
  property var searchItems: []
  // All-mode keeps the backend section structure (titles, more
  // targets, per-section item kinds) for the sectioned results
  // view; other modes leave it empty and use searchItems.
  property var searchSections: []
  property string searchContinuation: ""
  property bool searchLoading: false
  // Append (load-more) is NOT the initial loading flag: flipping
  // searchLoading swapped the whole results view to its skeleton
  // mid-scroll. Initial loads show the skeleton; appends keep the
  // loaded results on screen and only the footer button reacts.
  property bool searchAppending: false
  property bool searchDone: false
  property var _searchToken: null
  property string _activeSearch: ""
  property string _activeSearchType: "songs"

  function editSearchQuery(text) {
    root.searchQuery = String(text ?? "")
  }

  function _looksLikeMusicUri(query) {
    return /^(ytmusic:|https?:\/\/music\.youtube\.com(?:[:/?#]|$))/i.test(query)
  }

  function openUri(uri) {
    const token = root._gate("uri")
    root._call("resolveUri", { uri: uri }, function(target) {
      if (!root._gateOk(token)) return
      if (target.kind === "home") root.setPage("home")
      else if (target.kind === "track") root.openPage(target)
      else root.openItem(target)
    }, function(error) {
      if (root._gateOk(token)) root._fail(error)
    })
  }

  // Enter in the field: the typed query is the final one.
  function submitSearch() {
    root.runSearch(true)
  }

  // Opening a result while on the search page commits the query
  // those results belong to (the last preview that landed), even
  // when the user never pressed Enter or picked a suggestion.
  function _recordActiveSearch() {
    if (root.page !== "search") return
    const q = String(root._activeSearch ?? "").trim()
    if (q === "") return
    const t = root._normalizeSearchType(root._activeSearchType)
    const front = root.recentSearches[0]
    if (front !== undefined && front.q === q && front.t === t) return
    root._recordRecentSearch(q, t)
  }

  function setSearchType(type) {
    const next = root._normalizeSearchType(type)
    if (next === root.searchType) return
    root.searchType = next
    // Instant mode switch: drop the previous type's results now so
    // the new mode's skeleton fills the view while loading,
    // instead of rendering stale items in the new layout.
    root.searchItems = []
    root.searchSections = []
    root.searchContinuation = ""
    root.searchDone = false
    root.runSearch()
  }

  // Only committed searches enter the recents: typing previews
  // through the debounce keep commitRecent falsy, while Enter,
  // a picked suggestion/recent and opening a result (see
  // _recordActiveSearch) pass/record true. Intermediate queries
  // typed past mid-word never land in the history.
  function runSearch(commitRecent) {
    const query = root.searchQuery.trim()
    const uri = root._looksLikeMusicUri(query)
    const token = root._gate("search")
    root._searchToken = token
    if (query === "" || uri) {
      RequestGate.invalidate(token)
      root._call("cancelRead", { replaceKey: "search" }, null, function() { })
      root.searchItems = []
      root.searchSections = []
      root.searchContinuation = ""
      root.searchLoading = false
      root.searchAppending = false
      root.searchDone = false
      root._activeSearch = ""
      root._activeSearchType = root._normalizeSearchType(root.searchType)
      if (uri && commitRecent === true) root.openUri(query)
      return
    }
    root._activeSearch = query
    root._activeSearchType = root._normalizeSearchType(root.searchType)
    root.searchAppending = false
    root.searchLoading = true
    root._call("browse", root._browseArgs("search", "", query, "", root._activeSearchType),
      function(result) {
        if (!root._gateOk(token)) return
        root.searchLoading = false
        root.searchDone = true
        root.searchItems = root._trimFront(root._flatten(root._sections(result)),
          root.searchResidentLimit)
        root.searchSections = root._activeSearchType === "all"
          ? root._trimSections(root._sections(result), root.searchResidentLimit)
          : []
        if (commitRecent === true)
          root._recordRecentSearch(query, root._activeSearchType)
        root.searchContinuation = String(result.continuation ?? "")
      },
      function(error) {
        if (!root._gateOk(token)) return
        root.searchLoading = false
        root.searchDone = true
        root._fail(error)
      })
  }

  function loadMoreSearch() {
    if (root.searchLoading || root.searchAppending || !root.searchDone
        || root.searchContinuation === ""
        || root._searchToken === null || !root._gateOk(root._searchToken))
      return
    const token = root._searchToken
    root.searchAppending = true
    root._call("browse",
      root._browseArgs("search", "", root._activeSearch, root.searchContinuation,
        root._activeSearchType),
      function(result) {
        if (!root._gateOk(token)) return
        root.searchAppending = false
        root.searchItems = root._trimFront(root._dedupeAppend(root.searchItems,
          root._flatten(root._sections(result))), root.searchResidentLimit)
        if (root._activeSearchType === "all")
          root.searchSections = root._trimSections(
            root.searchSections.concat(root._sections(result)),
            root.searchResidentLimit)
        root.searchContinuation = String(result.continuation ?? "")
      },
      function(error) {
        if (!root._gateOk(token)) return
        root.searchAppending = false
        root._fail(error)
      })
  }

  // Detail (artist / album / playlist)
  property var detailItem: null
  property var detail: null
  // Initial-load flag only: the page skeleton keys off it. Append
  // (load-more) uses detailAppending so paging never swaps the
  // loaded page out for its skeleton mid-scroll.
  property bool detailLoading: false
  property bool detailAppending: false
  // Share one budget across detail and generic browse pages. A small
  // recently visited page can reopen immediately during revalidation;
  // the backend disk cache handles older and oversized pages.
  property var _browsePageCache: BoundedCache.create(12, 1200)
  property int _browseRepliesSinceTrim: 0

  Timer {
    id: browseReclaimTimer
    interval: 2500
    onTriggered: {
      if (root.detailLoading || root.detailAppending
          || root.genericPageLoading || root.genericAppending) return
      root._browseRepliesSinceTrim = 0
      root.backend?.reclaimMemory()
    }
  }

  function _browseReplyReceived() {
    if (++root._browseRepliesSinceTrim >= 4) browseReclaimTimer.restart()
  }

  function _detailKey(item) {
    return "detail|" + String(item !== null && item !== undefined
        ? (item.kind ?? "playlist") : "playlist") + "|"
      + String(item !== null && item !== undefined ? (item.id ?? "") : "")
  }

  function _genericKey(item) {
    return "page|" + String(item !== null && item !== undefined
        ? (item.kind ?? "page") : "page") + "|"
      + String(item !== null && item !== undefined ? (item.id ?? "") : "") + "|"
      + String(item !== null && item !== undefined ? (item.params ?? "") : "")
  }

  function _cachePage(key, page) {
    if (page === null || page === undefined) return
    let weight = 1
    for (const section of page.sections ?? [])
      weight += 1 + (section.items?.length ?? 0)
    BoundedCache.put(root._browsePageCache, key, page, weight)
  }

  function _cacheForgetAll() {
    BoundedCache.clear(root._browsePageCache)
  }
  property string _detailReturnPage: "home"
  // Detail-to-detail navigation stack (Artist -> Album ->...):
  // Back pops the previous detail instead of jumping straight to
  // the tab the FIRST detail was opened from.
  property var _detailStack: []
  // The artist whose page frames the current detail stack, when
  // any: the open artist page itself, or an album reached through
  // one (the stack's nearest artist entry). Lists suppress their
  // stacked artist line for this artist (it would only repeat the
  // page framing).
  readonly property string contextArtistId: {
    if (root.page !== "detail" || root.detailItem === null
        || root.detailItem === undefined) return ""
    if (String(root.detailItem.kind ?? "") === "artist")
      return String(root.detailItem.id ?? "")
    if (String(root.detailItem.kind ?? "") === "album") {
      for (let i = root._detailStack.length - 1; i >= 0; i--) {
        if (String(root._detailStack[i].kind ?? "") === "artist")
          return String(root._detailStack[i].id ?? "")
      }
    }
    return ""
  }
  // Disc layouts per album (albumDiscs): browseId -> per-disc track
  // counts ([13, 13]); [] when the backend found no confident layout.
  // YouTube Music itself has no disc numbers (backend album_discs.h).
  property var _albumDiscLayouts: BoundedCache.create(64)
  property var _albumDiscRequests: new Set()
  property var _currentAlbumDiscs: null
  readonly property var detailDiscLayout: {
    if (root.detail === null || root.detailItem === null
        || String(root.detailItem.kind ?? "") !== "album") return []
    return root._currentAlbumDiscs?.browseId === root.detailItem.id
      ? root._currentAlbumDiscs.discs : []
  }
  // The open detail with disc facts applied: album tracks carry
  // discNumber and a per-disc trackNumber, so rows, playback and
  // download tags all see the same numbering. The New Episodes
  // playlist also hides locally played episodes here, like the
  // library segment.
  readonly property bool detailIsNewEpisodes: root.isNewEpisodesSource(root.detailItem)
  readonly property var detailView: {
    const view = root._withDiscs(root.detail, root.detailDiscLayout)
    if (!root.detailIsNewEpisodes || view === null || view === undefined
        || !Array.isArray(view.sections)) return view
    return root._withoutPlayedEpisodesPage(view)
  }
  onDetailChanged: root._requestAlbumDiscs()

  function _withDiscs(detail, layout) {
    if (detail === null || detail === undefined || !Array.isArray(layout) || layout.length < 2
        || !Array.isArray(detail.sections)) return detail
    const total = layout.reduce((sum, n) => sum + Number(n), 0)
    let count = 0
    for (const section of detail.sections)
      for (const item of (section.items ?? []))
        if (String(item.kind ?? "track") === "track") count++
    if (count !== total) return detail
    let running = 0
    const sections = detail.sections.map(function(section) {
      const items = (section.items ?? []).map(function(item) {
        if (String(item.kind ?? "track") !== "track") return item
        running++
        // YouTube's continuous album index when present (stable even
        // if rows are hidden), else the loaded position.
        const global = Number(item.trackNumber) > 0 ? Number(item.trackNumber) : running
        let disc = 0
        let before = 0
        while (disc < layout.length && global > before + Number(layout[disc])) {
          before += Number(layout[disc])
          disc++
        }
        if (disc >= layout.length) return item
        return Object.assign({}, item, { discNumber: disc + 1, trackNumber: global - before })
      })
      return Object.assign({}, section, { items: items })
    })
    return Object.assign({}, detail, { sections: sections })
  }

  function _requestAlbumDiscs() {
    if (root.detail === null || root.detailItem === null
        || String(root.detailItem.kind ?? "") !== "album") return
    const browseId = String(root.detailItem.id ?? "")
    const title = String(root.detail.title ?? "")
    const artist = String(root.detail.info?.artist ?? "")
    if (!browseId.startsWith("MPRE") || title === "" || artist === ""
        || String(root.detail.continuation ?? "") !== "") return
    let trackCount = 0
    for (const section of root.detail.sections ?? []) {
      for (const item of section.items ?? []) {
        if (String(item.kind ?? "track") === "track") trackCount++
      }
    }
    if (trackCount < 2) return
    const key = browseId + "|" + trackCount
    const hit = BoundedCache.get(root._albumDiscLayouts, key)
    if (hit !== undefined) {
      root._currentAlbumDiscs = hit
      return
    }
    if (root._albumDiscRequests.has(key)) return
    root._albumDiscRequests.add(key)
    root._call("albumDiscs", { browseId: browseId, title: title, artist: artist,
                               trackCount: trackCount },
      function(result) {
        root._albumDiscRequests.delete(key)
        // A transient failure leaves the album eligible for a later lookup.
        if (result.transient === true) return
        const layout = { browseId: browseId,
          discs: Array.isArray(result.discs) ? result.discs : [] }
        BoundedCache.put(root._albumDiscLayouts, key, layout)
        if (String(root.detailItem?.id ?? "") === browseId)
          root._currentAlbumDiscs = layout
      }, function() {
        root._albumDiscRequests.delete(key)
      })
  }

  readonly property var detailTracks: root._flattenKind(
    root.detailView !== null ? (root.detailView.sections ?? []) : [], "track")
  // Sections in backend order, titles intact: the detail page
  // renders each section where the backend put it (heading when
  // titled, its own tracks as rows, its own cards as a flow).
  readonly property var detailSections: root.detailView !== null
    && Array.isArray(root.detailView.sections) ? root.detailView.sections : []
  readonly property string detailTitle: root.detail !== null && String(root.detail.title ?? "") !== ""
    ? String(root.detail.title)
    : (root.detailItem !== null ? String(root.detailItem.title ?? "") : "")
  readonly property string detailContinuation: root.detail !== null
    ? String(root.detail.continuation ?? "") : ""

  function _pushDetailStack(item) {
    const cur = root.page === "detail" ? root.detailItem
      : root.page === "podcast" ? root.podcastItem
      : root.page === "episode" ? root.episodeItem : null
    if (cur !== null && cur !== undefined
        && String(cur.id ?? "") !== String(item.id ?? "")) {
      const entry = root._sessionEntry(cur)
      if (entry !== null) {
        // The live back stack also supplies the detail header before
        // the refreshed page arrives.
        entry.artworkUrl = String(cur.artworkUrl ?? "")
        entry.subtitle = String(cur.subtitle ?? "")
        root._detailStack = root._detailStack.concat([entry])
      }
    } else if (cur === null || cur === undefined) {
      root._detailReturnPage = root.page
      root._detailStack = []
    }
  }

  // Resolve an unlinked byline name (search rows link only the
  // primary artist; featuring credits arrive as plain text) to
  // its artist page by an artists search, exact-name first.
  function openArtistByName(name) {
    const query = String(name ?? "").trim()
    if (query === "") return
    const token = root._gate("artistLookup")
    root._call("browse",
      root._browseArgs("search", "", query, "", "artists"),
      function(result) {
        if (!root._gateOk(token)) return
        const items = root._flatten(root._sections(result))
        const found = items.find(function(it) {
          return String(it?.kind ?? "") === "artist"
            && String(it?.title ?? it?.artist ?? "")
              .trim().toLowerCase() === query.toLowerCase()
        }) ?? items.find(function(it) {
          return String(it?.kind ?? "") === "artist"
        })
        if (found !== null && found !== undefined) root.openItem(found)
        else root.notify("Artist not found")
      }, function(error) {
        if (!root._gateOk(token)) return
        if (error.code !== "superseded") root._fail(error)
      })
  }

  function openItem(item) {
    if (item === null || item === undefined) return
    root._recordActiveSearch()
    // Id shape wins over the declared kind: an MPSP id carried as
    // an "artist" credit (episode tracks credit the show that
    // way) is a podcast page, an MPED id an episode page — never
    // the generic detail page those ids render empty on.
    const idStr = String(item.id ?? "")
    if (idStr.startsWith("MPSP") && String(item.kind ?? "") !== "podcast") {
      root.openItem(Object.assign({}, item, { kind: "podcast" }))
      return
    }
    if (idStr.startsWith("MPED") && String(item.kind ?? "") !== "episode") {
      root.openItem(Object.assign({}, item, { kind: "episode" }))
      return
    }
    const kind = String(item.kind ?? "track")
    if (kind === "page") {
      root.openPage(item)
      return
    }
    if (kind === "track") {
      root.playTracks([item], 0)
      return
    }
    if (kind === "radio") {
      root.startRadio(item)
      return
    }
    if (kind === "playlist" && String(item.id ?? "").startsWith("RD")) {
      root.startRadio(item)
      return
    }
    if (kind === "podcast") {
      root._pushDetailStack(item)
      root.podcastItem = item
      root.setPage("podcast")
      root.loadPodcast(item)
      return
    }
    if (kind === "episode") {
      root._pushDetailStack(item)
      root.episodeItem = item
      root.setPage("episode")
      root.loadEpisode(item)
      return
    }
    root._pushDetailStack(item)
    root.detailItem = item
    root.setPage("detail")
    root.loadDetail(item)
  }

  function loadDetail(item) {
    const token = root._gate("detail")
    const key = root._detailKey(item)
    const hit = BoundedCache.get(root._browsePageCache, key)
    root.detailAppending = false
    if (hit !== undefined) {
      // Warm open: show the cached page right away (no skeleton)
      // and revalidate silently below.
      root.detail = hit
      root.detailLoading = false
    } else {
      root.detail = null
      root.detailLoading = true
    }
    root._call("browse",
      root._browseArgs(String(item.kind ?? "playlist"), String(item.id ?? ""), "", ""),
      function(result) {
        if (!root._gateOk(token)) return
        root.detailLoading = false
        const reply = Object.assign({}, result ?? ({}))
        if (String(reply.title ?? "") === "")
          reply.title = String(item.title ?? "")
        if (!Array.isArray(reply.sections)) reply.sections = []
        reply.sections = root._trimSections(reply.sections, root.detailResidentLimit)
        root._browseReplyReceived()
        const unchanged = hit !== undefined
          && JSON.stringify(hit) === JSON.stringify(reply)
        root._cachePage(key, unchanged ? hit : reply)
        // Identical revalidation: keep the page object the user is
        // already looking at - no delegate rebuild, no reflow.
        if (!unchanged && root.detailItem !== null
            && root._detailKey(root.detailItem) === key)
          root.detail = reply
      },
      function(error) {
        if (!root._gateOk(token)) return
        root.detailLoading = false
        // A failed silent revalidation must not banner over a page
        // that is already on screen from cache.
        if (hit === undefined) root._fail(error)
      })
  }

  function loadMoreDetail() {
    if (root.detailLoading || root.detailAppending || root.detail === null
        || root.detailContinuation === "" || root.detailItem === null)
      return
    const token = root._gate("detail")
    const item = root.detailItem
    root.detailAppending = true
    root._call("browse",
      root._browseArgs(String(item.kind ?? "playlist"), String(item.id ?? ""), "",
        root.detailContinuation),
      function(result) {
        if (!root._gateOk(token)) return
        root.detailAppending = false
        if (root.detail === null) return
        const merged = Object.assign({}, root.detail)
        merged.sections = root._trimSections(
          (root.detail.sections ?? []).concat(root._sections(result)),
          root.detailResidentLimit)
        merged.continuation = String(result.continuation ?? "")
        root._browseReplyReceived()
        root.detail = merged
        // The cache now holds the merged page: a warm reopen shows
        // everything loaded so far, continuation included.
        root._cachePage(root._detailKey(item), merged)
      },
      function(error) {
        if (!root._gateOk(token)) return
        root.detailAppending = false
        root._fail(error)
      })
  }

  function closeDetail() {
    RequestGate.invalidateScope("ytMusic", "detail")
    RequestGate.invalidateScope("ytMusic", "podcast")
    RequestGate.invalidateScope("ytMusic", "episode")
    root.detailLoading = false
    root.detailAppending = false
    root.podcastLoading = false
    root.podcastAppending = false
    root.episodeLoading = false
    root._call("cancelRead", { replaceKey: "detail" }, null, function() { })
    if (root._detailStack.length > 0) {
      const prev = root._detailStack[root._detailStack.length - 1]
      root._detailStack = root._detailStack.slice(0, -1)
      const pk = String(prev.kind ?? "")
      if (pk === "podcast") {
        root.podcastItem = prev
        root.setPage("podcast")
        root.loadPodcast(prev)
      } else if (pk === "episode") {
        root.episodeItem = prev
        root.setPage("episode")
        root.loadEpisode(prev)
      } else {
        root.detailItem = prev
        root.setPage("detail")
        root.loadDetail(prev)
      }
      return
    }
    root._detailStack = []
    root.setPage(root._detailReturnPage !== "" ? root._detailReturnPage : "home")
  }

  function closePodcast() { root.closeDetail() }
  function closeEpisode() { root.closeDetail() }

  // --- podcast show + episode pages -----------------------------------------

  property var podcastItem: null
  property var podcastReply: ({})
  property bool podcastLoading: false
  property bool podcastAppending: false
  property string podcastContinuation: ""
  readonly property var podcastInfo: root.podcastReply.info ?? ({})
  readonly property var podcastEpisodes: {
    const out = []
    const sections = root.podcastReply.sections ?? []
    for (let i = 0; i < sections.length; i++) {
      const items = sections[i].items ?? []
      for (let j = 0; j < items.length; j++) {
        if (String(items[j].kind ?? "track") === "track")
          out.push(items[j])
      }
    }
    return out
  }

  function loadPodcast(item) {
    if (item === null || item === undefined) return
    const token = root._gate("podcast")
    const id = String(item.podcastId ?? item.id ?? "")
    if (id === "") return
    const appending = root.podcastReply !== null
      && root.podcastItem !== null && root.podcastItem !== undefined
      && String(root.podcastItem.id ?? "") === id
      && root.podcastContinuation !== ""
    if (appending) root.podcastAppending = true
    else root.podcastLoading = true
    const args = root._browseArgs("podcast", id, "",
      appending ? root.podcastContinuation : "")
    root._call("browse", args, function(result) {
      if (!root._gateOk(token)) return
      root.podcastLoading = false
      root.podcastAppending = false
      const reply = result !== null && result !== undefined
        && typeof result === "object" ? result : ({})
      root.podcastContinuation = String(reply.continuation ?? "")
      if (appending) {
        const merged = Object.assign({}, root.podcastReply)
        merged.sections = (root.podcastReply.sections ?? [])
          .concat(root._sections(reply))
        merged.continuation = root.podcastContinuation
        root.podcastReply = merged
      } else {
        root.podcastReply = reply
      }
    }, function(error) {
      if (!root._gateOk(token)) return
      root.podcastLoading = false
      root.podcastAppending = false
      if (error.code !== "superseded") root._fail(error)
    })
  }

  function loadMorePodcast() {
    if (root.podcastLoading || root.podcastAppending
        || root.podcastContinuation === "" || root.podcastItem === null)
      return
    root.loadPodcast(root.podcastItem)
  }

  property var episodeItem: null
  property var episodeReply: ({})
  property bool episodeLoading: false
  readonly property var episodeInfo: root.episodeReply.info ?? ({})
  readonly property var episodeTrack: root.episodeInfo.track ?? null

  function loadEpisode(item) {
    if (item === null || item === undefined) return
    const token = root._gate("episode")
    const id = String(item.episodeId ?? item.id ?? "")
    if (id === "") return
    root.episodeLoading = true
    root._call("browse", root._browseArgs("episode", id, "", ""),
      function(result) {
        if (!root._gateOk(token)) return
        root.episodeLoading = false
        root.episodeReply = result !== null && result !== undefined
          && typeof result === "object" ? result : ({})
      }, function(error) {
        if (!root._gateOk(token)) return
        root.episodeLoading = false
        root._fail(error)
      })
  }

  property bool collectionLoading: false
  // A queue replacement can be acknowledged during the outgoing fade.
  // The next snapshot of that queue (or a newer one) takes over.
  property var _acknowledgedPlay: null

  function playActionUsed(kind, id) {
    const ack = root._acknowledgedPlay
    const origin = ack !== null && ack.revision > Number(root.snapshot.queueRevision ?? -1)
      ? ack : root.snapshot.playOrigin
    return id !== "" && origin?.kind === kind && origin?.id === id
  }

  function _acceptPlayAction(kind, id, result) {
    const revision = Number(result?.queueRevision ?? -1)
    if (revision > Number(root.snapshot.queueRevision ?? -1))
      root._acknowledgedPlay = { kind: kind, id: id, revision: revision }
    root.collectionLoading = false
  }

  function _failPlayAction(error) {
    root.collectionLoading = false
    if (error.code !== "superseded") root._fail(error)
  }

  function playPageCollection(kind, id) {
    if (!root.playActionUsed(kind, id))
      root.playCollectionItem({ kind: kind, id: id }, false)
  }

  function playDetail() {
    const item = root.detailItem
    if (item !== null)
      root.playPageCollection(String(item.kind ?? "playlist"), String(item.id ?? ""))
  }

  // --- explore landing + generic pages ------------------------------------------
  //
  // browse{kind:"page", id/browseld, params?} pages (explore landing,
  // charts, new releases, moods, categories, see-all lists) over the
  // same gated browse machinery. The landing reply persists in
  // explorePage (loaded once, like home); generic pages stack for
  // back navigation: opening a page from a page pushes the current
  // one, closePage pops or returns to the originating tab.

  property var explorePage: null
  property bool exploreLoading: false
  property var trackListMetadata: ({})
  property var _trackMetadataQueue: []
  property var _trackMetadataPending: new Set()
  property var _trackMetadataResults: ({})
  property var _trackMetadataGate: null
  readonly property var exploreSections: root.explorePage !== null
    && Array.isArray(root.explorePage.sections) ? root.explorePage.sections : []
  readonly property bool exploreLoaded: root.explorePage !== null
  // True when the landing reply itself links the canonical targets
  // (section more, item ids, or titles); when false the explore page
  // shows its fallback shortcuts row instead of duplicating links.
  readonly property bool exploreLinksCanonical: {
    const targets = ["FEmusic_charts", "FEmusic_new_releases",
      "FEmusic_moods_and_genres"]
    const sections = root.exploreSections
    for (let s = 0; s < sections.length; s++) {
      const section = sections[s]
      const more = section.more
      if (more !== null && more !== undefined
          && targets.indexOf(String(more.id ?? "")) >= 0) return true
      const title = String(section.title ?? "").toLowerCase()
      if (title.indexOf("chart") >= 0 || title.indexOf("new release") >= 0
          || title.indexOf("mood") >= 0) return true
      const items = Array.isArray(section.items) ? section.items : []
      for (let i = 0; i < items.length; i++) {
        if (targets.indexOf(String(items[i].id ?? "")) >= 0) return true
      }
    }
    return false
  }

  function loadExplore() {
    if (root.exploreLoading || root.explorePage !== null) return
    const token = root._gate("explore")
    root.exploreLoading = true
    root._call("browse", root._browseArgs("page", "FEmusic_explore", "", ""),
      function(result) {
        if (!root._gateOk(token)) return
        root.exploreLoading = false
        const reply = Object.assign({}, result ?? ({}))
        if (!Array.isArray(reply.sections)) reply.sections = []
        reply.sections = root._trimSections(reply.sections, root.detailResidentLimit)
        root.explorePage = reply
        root._queueTrackListMetadata(reply.sections)
      },
      function(error) {
        if (!root._gateOk(token)) return
        root.exploreLoading = false
        root._fail(error)
      })
  }

  // Fill missing Explore facts after the browse result is displayed.
  // The small shared queue also covers pages opened from Explore.
  function _queueTrackListMetadata(sections) {
    if (!root.backendReady || root.snapshot.providerMode !== "innertube") return
    for (const section of sections) {
      for (const track of section.items ?? []) {
        if (root._trackMetadataQueue.length >= 16) break
        const id = String(track.id ?? "")
        if (track.kind !== "track" || !/^[a-zA-Z0-9_-]{11}$/.test(id)
            || (track.album && Number(track.year) > 0 && Number(track.durationSec) > 0)
            || Object.prototype.hasOwnProperty.call(root.trackListMetadata, id)
            || Object.prototype.hasOwnProperty.call(root._trackMetadataResults, id)
            || root._trackMetadataPending.has(id) || root._trackMetadataQueue.includes(id))
          continue
        root._trackMetadataQueue.push(id)
      }
    }
    if (root._trackMetadataGate === null)
      root._trackMetadataGate = root._gate("trackListMetadata")
    root._pumpTrackListMetadata()
  }

  function _pumpTrackListMetadata() {
    while (root._trackMetadataPending.size < 2 && root._trackMetadataQueue.length > 0) {
      const id = root._trackMetadataQueue.shift()
      const token = root._trackMetadataGate
      root._trackMetadataPending.add(id)
      root._call("browse", { kind: "trackMetadata", browseId: id },
        function(reply) {
          root._finishTrackListMetadata(token, id, reply?.track)
        },
        function(error) {
          if (!root._gateOk(token)) return
          if (error?.code === "rate-limited") root._trackMetadataQueue = []
          root._finishTrackListMetadata(token, id, null)
        })
    }
  }

  function _finishTrackListMetadata(token, id, track) {
    if (!root._gateOk(token)) return
    root._trackMetadataPending.delete(id)
    root._trackMetadataResults[id] = track?.id === id ? track : null
    if (root._trackMetadataPending.size === 0 && root._trackMetadataQueue.length === 0) {
      const updated = Object.assign({}, root.trackListMetadata, root._trackMetadataResults)
      const keys = Object.keys(updated)
      for (let i = 0; i < keys.length - 256; i++)
        delete updated[keys[i]]
      root._trackMetadataResults = ({})
      root.trackListMetadata = updated
    }
    root._pumpTrackListMetadata()
  }

  property var genericPageItem: null
  property var genericPage: null
  // Initial-load flag only (the skeleton keys off it); appends use
  // genericAppending so paging keeps the loaded page on screen.
  property bool genericPageLoading: false
  property bool genericAppending: false
  property var _pageStack: []
  property string _pageReturnPage: "home"
  readonly property bool genericPageFromExplore: root._pageReturnPage === "explore"
  readonly property bool genericPageIsNewEpisodes: root.isNewEpisodesSource(root.genericPageItem)
  readonly property var genericPageView: root.genericPageIsNewEpisodes
    ? root._withoutPlayedEpisodesPage(root.genericPage) : root.genericPage
  readonly property var genericPageSections: root.genericPageView !== null
    && Array.isArray(root.genericPageView.sections) ? root.genericPageView.sections : []
  readonly property var genericPageTracks: root._flattenKind(
    root.genericPageSections, "track")
  readonly property string genericPageTitle: root.genericPage !== null
    && String(root.genericPage.title ?? "") !== ""
    ? String(root.genericPage.title)
    : (root.genericPageItem !== null
      ? String(root.genericPageItem.title ?? "") : "")
  readonly property string genericPageContinuation: root.genericPage !== null
    ? String(root.genericPage.continuation ?? "") : ""

  // Details-mode columns (shared by TrackRow and every details
  // header, so header cells and row cells align pixel-perfectly):
  // [#] [Title] [Album] [Streams] [Duration]. The artist rides
  // under the title (player-panel style), never a column. The
  // title column flexes; everything else is fixed, and the
  // trailing hover-action buttons keep their reserved lane.
  readonly property int detailsNumW: 28
  readonly property int detailsThumbW: 40
  readonly property int detailsAlbumW: 150
  readonly property int detailsDurationW: 64
  readonly property int detailsButtonsW: 108
  // Streams shares the Album column's responsive rule: both hide
  // at or below the 900px row-width threshold, together.
  readonly property int detailsStreamsW: 84

  readonly property int detailsYearW: 52

  // Card grid sizing: one rule for every tile Flow. Columns are the
  // most 168px-minimum cards (+14px gaps) that fit the row width,
  // and the card width then stretches to fill the row exactly - no
  // ragged empty lane on the right at any window width (1080p with
  // the collapsed queue peek included).
  readonly property int cardGap: 14
  readonly property int cardMinW: 168

  function cardColumnsForWidth(w) {
    const width = Math.max(0, Number(w) || 0)
    return Math.max(1, Math.floor((width + root.cardGap)
      / (root.cardMinW + root.cardGap)))
  }

  function cardWidthForWidth(w) {
    const width = Math.max(0, Number(w) || 0)
    const cols = root.cardColumnsForWidth(width)
    return Math.max(120, (width - (cols - 1) * root.cardGap) / cols)
  }

  // The one column-visibility rule for every details list: a data
  // column (Album/Year/Streams/Duration) exists iff at least one
  // track in the list actually carries that fact - no per-page
  // opt-in/opt-out patches. The secondary columns additionally keep
  // the responsive rule (hidden at or below 900px row width);
  // Title/Duration are structural and only the data gate applies
  // to Duration. TrackRow derives this from its siblings and
  // DetailsHeader from its tracks, both through here, so header
  // and rows can never disagree.
  function trackColumns(tracks, rowWidth) {
    const cols = { album: false, year: false, streams: false, duration: false }
    // Duck-typed, not Array.isArray: lists arrive as QML `var` arrays
    // from other contexts, where Array.isArray can report false for a
    // perfectly good JS array (the probe's grouped modelData does).
    const list = tracks !== null && tracks !== undefined
      && typeof tracks.length === "number" ? tracks : []
    for (let i = 0; i < list.length; i++) {
      const t = list[i] ?? {}
      if (String(t.album ?? "") !== "") cols.album = true
      if (Number(t.year ?? 0) > 0) cols.year = true
      if (Number(t.plays ?? 0) > 0 || String(t.playsText ?? "") !== "")
        cols.streams = true
      if (Number(t.durationSec ?? 0) > 0) cols.duration = true
      if (cols.album && cols.year && cols.streams && cols.duration) break
    }
    if (Number(rowWidth) <= 900) {
      cols.album = false
      cols.year = false
      cols.streams = false
    }
    return cols
  }

  function detailsTitleWidth(rowWidth, columns, extraW) {
    const w = Number(rowWidth) || 0
    const cols = columns ?? {}
    // Left+right margins (8+8) plus every visible cell and the
    // 12px gaps between them, in layout order. extraW is a
    // list-specific lane before the thumbnail (the owned-playlist
    // reorder grip): rows and their header both subtract it, so
    // the columns after Title keep their shared alignment.
    let used = 16 + root.detailsNumW + root.detailsThumbW
      + root.detailsButtonsW + 12 * 4 + Math.max(0, Number(extraW) || 0)
    if (cols.album === true) used += 12 + root.detailsAlbumW
    if (cols.year === true) used += 12 + root.detailsYearW
    if (cols.streams === true) used += 12 + root.detailsStreamsW
    if (cols.duration === true) used += 12 + root.detailsDurationW
    return Math.max(80, w - used)
  }

  // Client-side stable sort over one loaded track list. Column
  // "" / "index" restores the loaded order. Duration is numeric;
  // title/artist/album compare case-insensitively. Ties keep the
  // loaded order.
  function sortTrackItems(items, column, descending) {
    const source = Array.isArray(items) ? items : []
    const col = String(column ?? "")
    if (col === "" || col === "index") return source
    return root.trackOrder(source, col, descending).map(index => source[index])
  }

  function trackOrder(source, col, descending) {
    const order = Array.from({ length: source.length }, (_, index) => index)
    if (col === "" || col === "index") return order
    const dir = descending === true ? -1 : 1
    order.sort(function(a, b) {
      const ta = source[a] ?? {}
      const tb = source[b] ?? {}
      let cmp = 0
      if (col === "duration") {
        cmp = (Number(ta.durationSec ?? 0) || 0)
          - (Number(tb.durationSec ?? 0) || 0)
      } else if (col === "year") {
        cmp = (Number(ta.year ?? 0) || 0) - (Number(tb.year ?? 0) || 0)
      } else if (col === "streams") {
        // Numeric by plays; a missing count sorts last ascending
        // (first descending), present counts order numerically.
        const pa = ta.plays === undefined || ta.plays === null
          ? null : Number(ta.plays) || 0
        const pb = tb.plays === undefined || tb.plays === null
          ? null : Number(tb.plays) || 0
        if (pa === null && pb === null) cmp = 0
        else if (pa === null) cmp = dir
        else if (pb === null) cmp = -dir
        else cmp = (pa - pb) * dir
        if (cmp !== 0) return cmp
        return a - b
      } else {
        const keyA = col === "title" ? String(ta.title ?? "")
          : col === "artist" ? String(ta.artist ?? ta.subtitle ?? "")
          : String(ta.album ?? "")
        const keyB = col === "title" ? String(tb.title ?? "")
          : col === "artist" ? String(tb.artist ?? tb.subtitle ?? "")
          : String(tb.album ?? "")
        const sa = keyA.toLowerCase()
        const sb = keyB.toLowerCase()
        cmp = sa < sb ? -1 : sa > sb ? 1 : 0
      }
      if (cmp !== 0) return cmp * dir
      return a - b
    })
    return order
  }

  function _pageArgs(item, continuation) {
    // track pages ride the generic page machinery with their
    // own browse kind (browse{kind:"track", id:<videoId>}); page
    // continuations keep carrying params verbatim.
    const pkind = String(item.kind ?? "page") === "track" ? "track" : "page"
    const args = root._browseArgs(pkind, String(item.id ?? ""), "", continuation)
    if (pkind === "page") {
      const params = String(item.params ?? "")
      if (params !== "") args.params = params
    }
    return args
  }

  function openPage(item) {
    if (item === null || item === undefined) return
    const id = String(item.id ?? "")
    if (id === "") return
    const target = {
      kind: String(item.kind ?? "page") === "track" ? "track" : "page",
      id: id,
      params: String(item.params ?? ""),
      title: String(item.title ?? "")
    }
    if (root.page === "page" && root.genericPageItem !== null
        && root.genericPageItem.id !== id) {
      root._pageStack = root._pageStack.concat([root.genericPageItem])
    } else if (root.page !== "page") {
      root._pageReturnPage = root.page
    }
    root.genericPageItem = target
    root.setPage("page")
    root._loadGenericPage(target, "")
  }

  function closePage() {
    RequestGate.invalidateScope("ytMusic", "page")
    root.genericPageLoading = false
    root.genericAppending = false
    root._call("cancelRead", { replaceKey: "page" }, null, function() { })
    if (root._pageStack.length > 0) {
      const previous = root._pageStack[root._pageStack.length - 1]
      root._pageStack = root._pageStack.slice(0, root._pageStack.length - 1)
      root.genericPageItem = previous
      root._loadGenericPage(previous, "")
      return
    }
    root.setPage(root._pageReturnPage !== "" ? root._pageReturnPage : "home")
  }

  function _loadGenericPage(item, continuation) {
    const token = root._gate("page")
    const key = root._genericKey(item)
    const hit = continuation === "" ? BoundedCache.get(root._browsePageCache, key) : undefined
    if (continuation === "") {
      root.genericAppending = false
      if (hit !== undefined) {
        // Warm open (see loadDetail): cached page now, silent
        // revalidation below, skeleton only on a true first fetch.
        root.genericPage = hit
        root.genericPageLoading = false
      } else {
        root.genericPage = null
        root.genericPageLoading = true
      }
    } else {
      root.genericAppending = true
    }
    root._call("browse", root._pageArgs(item, continuation), function(result) {
      if (!root._gateOk(token)) return
      root.genericPageLoading = false
      root.genericAppending = false
      const reply = Object.assign({}, result ?? ({}))
      if (!Array.isArray(reply.sections)) reply.sections = []
      reply.sections = root._trimSections(reply.sections, root.detailResidentLimit)
      root._browseReplyReceived()
      if (continuation !== "" && root.genericPage !== null) {
        const merged = Object.assign({}, root.genericPage)
        merged.sections = root._trimSections(
          (root.genericPage.sections ?? []).concat(reply.sections),
          root.detailResidentLimit)
        merged.continuation = String(reply.continuation ?? "")
        root.genericPage = merged
        root._cachePage(key, merged)
      } else {
        const unchanged = hit !== undefined
          && JSON.stringify(hit) === JSON.stringify(reply)
        root._cachePage(key, unchanged ? hit : reply)
        // Identical revalidation keeps the warm page object (no
        // delegate rebuild); a changed page swaps in whole, once.
        if (!unchanged && root.genericPageItem !== null
            && root._genericKey(root.genericPageItem) === key)
          root.genericPage = reply
      }
      if (root.genericPageFromExplore)
        root._queueTrackListMetadata(reply.sections)
    }, function(error) {
      if (!root._gateOk(token)) return
      root.genericPageLoading = false
      root.genericAppending = false
      if (hit === undefined) root._fail(error)
    })
  }

  function loadMoreGenericPage() {
    if (root.genericPageLoading || root.genericAppending
        || root.genericPage === null
        || root.genericPageContinuation === "" || root.genericPageItem === null)
      return
    root._loadGenericPage(root.genericPageItem, root.genericPageContinuation)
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

  // --- queue ------------------------------------------------------------------
  //
  // Queue entries come from the queueWindow{offset,limit} reply
  // {entries:[{entryId,track}], revision, length}; the snapshot's
  // queueRevision is the freshness edge while the page is shown.

  property var queueEntries: []
  property int queueLength: -1
  property int _queueOffset: 0
  property bool queueLoading: false
  property bool queueVisible: false
  property double _queueRevisionLoaded: -1
  readonly property bool queueHasMore: queueLength >= 0 && _queueOffset < queueLength
  // The queue lives in the window's right sidebar panel (toggled
  // from the playback bar), not on a page: queueVisible tracks the
  // panel, and opening it refreshes the window. The panel follows
  // the mpd-player pattern exactly: visibility is persisted intent
  // (settings.queuePanelShown + queuePanelWidth), the window owns
  // the effective shown state (forced hidden when too narrow,
  // peeking strip when closed) and reports it back through
  // noteQueueVisible; queuePanelOpen is that effective mirror.
  property bool queuePanelOpen: false
  readonly property bool queuePanelPref: root.settings.queuePanelShown === true
  readonly property int queuePanelWidthSetting: {
    const w = Number(root.settings.queuePanelWidth) || 360
    return Math.max(360, Math.min(560, w))
  }

  function noteQueueVisible(on) {
    const shown = on === true
    if (root.queueVisible === shown && root.queuePanelOpen === shown)
      return
    root.queueVisible = shown
    root.queuePanelOpen = shown
    if (shown) root.loadQueue()
  }

  function toggleQueuePanel() {
    root.setSetting("queuePanelShown", !root.queuePanelPref)
  }

  function closeQueuePanel() {
    if (!root.queuePanelPref) return
    root.setSetting("queuePanelShown", false)
  }

  function loadQueue() {
    root._loadQueueWindow(0, true)
  }

  function loadMoreQueue() {
    if (root.queueLoading) return
    if (!root.queueHasMore) return
    root._loadQueueWindow(root._queueOffset, false)
  }

  function _trimQueue(entries) {
    if (entries.length <= root.queueResidentLimit) return entries
    const current = root.currentEntryId
    const out = entries.slice()
    let i = 0
    while (out.length > root.queueResidentLimit && i < out.length) {
      if (String(out[i].entryId ?? "") !== current) {
        out.splice(i, 1)
      } else {
        i++
      }
    }
    return out
  }

  function _loadQueueWindow(offset, replace) {
    const token = root._gate("queue")
    root.queueLoading = true
    root._call("queueWindow", { offset: offset, limit: 200 },
      function(result) {
        if (!root._gateOk(token)) return
        root.queueLoading = false
        const revision = Number(result.revision ?? root.snapshot.queueRevision ?? -1)
        if (!replace && root._queueRevisionLoaded !== revision) {
          root.loadQueue()
          return
        }
        const start = Number(result.offset ?? offset)
        const entries = Array.isArray(result.entries) ? result.entries.map((entry, index) =>
          Object.assign({}, entry, { queueIndex: start + index })) : []
        root._queueOffset = start + entries.length
        if (replace || offset === 0) {
          root.queueEntries = root._trimQueue(entries)
        } else {
          const seen = ({})
          for (let i = 0; i < root.queueEntries.length; i++)
            seen[String(root.queueEntries[i].entryId ?? "")] = true
          const merged = root.queueEntries.slice()
          for (let j = 0; j < entries.length; j++) {
            const key = String(entries[j].entryId ?? "")
            if (seen[key] === true) continue
            seen[key] = true
            merged.push(entries[j])
          }
          root.queueEntries = root._trimQueue(merged)
        }
        root._queueRevisionLoaded = revision
        root.queueLength = Number(result.length ?? entries.length)
      },
      function(error) {
        if (!root._gateOk(token)) return
        root.queueLoading = false
        root._fail(error)
      })
  }

  function playQueueEntry(entryId) {
    if (!root._playbackAllowed()) return
    root._call("playQueueEntry", { entryId: String(entryId ?? "") },
      function() { }, null)
  }

  function addToQueue(track) {
    if (!root._queueable(track)) return
    root._call("queueAppend", { track: root._trackPayload(track) },
      function() {
        root.notify("Added to queue")
        if (root.queueVisible) root.loadQueue()
      }, null)
  }

  function playNext(track) {
    if (!root._queueable(track)) return
    root._call("queuePlayNext", { track: root._trackPayload(track) },
      function() {
        root.notify("Playing next")
        if (root.queueVisible) root.loadQueue()
      }, null)
  }

  // Play a collection card replaces the queue (playDetail's IPC);
  // append queues it behind the current queue without disturbing
  // playback (the card menu's Add to queue).
  function playCollectionItem(item, append) {
    if (item === null || item === undefined || root.collectionLoading) return
    if (append !== true && !root._playbackAllowed()) return
    const browseId = String(item.id ?? "")
    if (browseId === "") return
    root.collectionLoading = true
    const args = { kind: String(item.kind ?? "playlist"), browseId: browseId }
    if (append === true) args.mode = "append"
    root._call("playCollection", args,
      function(result) {
        if (append === true) {
          root.collectionLoading = false
          root.notify("Added to queue")
          if (root.queueVisible) root.loadQueue()
        } else {
          root._acceptPlayAction(args.kind, browseId, result)
        }
      },
      root._failPlayAction)
  }

  function removeQueueEntry(entryId) {
    root._call("queueRemove", { entryId: String(entryId ?? "") },
      function() { if (root.queueVisible) root.loadQueue() }, null)
  }

  function moveQueueEntry(entryId, toIndex, localToIndex) {
    // Optimistic local reorder, same turn as the engine's drop:
    // the cancel edge would otherwise paint the dragged entry
    // back at its origin slot until the backend reply reloads
    // the window (the flash on release). The reload below
    // replaces this with the server's order; a failure resyncs
    // the same way instead of leaving the optimistic order.
    const entries = root.queueEntries.slice()
    const from = entries.findIndex(function(e) {
      return String(e.entryId ?? "") === String(entryId ?? "")
    })
    if (from >= 0) {
      let to = localToIndex !== null && localToIndex !== undefined
        ? Math.round(Number(localToIndex)) : -1
      if (to < 0) {
        const global = Math.round(Number(toIndex) || 0)
        to = entries.findIndex(function(e) {
          return Number(e.queueIndex ?? -999) === global
        })
      }
      if (to >= 0 && to < entries.length && to !== from) {
        const moved = entries.splice(from, 1)[0]
        entries.splice(to, 0, moved)
        root.queueEntries = entries
      }
    }
    root._call("queueMove", {
      entryId: String(entryId ?? ""),
      toIndex: Math.max(0, Math.round(Number(toIndex) || 0)),
      revision: root._queueRevisionLoaded
    }, function() { if (root.queueVisible) root.loadQueue() },
    function(error) {
      if (root.queueVisible) root.loadQueue()
      if (error.code !== "stale-queue") root._fail(error)
    })
  }

  function clearQueue() {
    root._call("queueClear", {}, function() {
      root.queueEntries = []
      root._queueRevisionLoaded = Number(root.snapshot.queueRevision ?? -1)
      root.queueLength = 0
      root.notify("Queue cleared")
    }, null)
  }

  // --- downloads --------------------------------------------------------------
  //
  // The snapshot owns row membership. Patch progress independently so a
  // download event can update a delegate without rebuilding the list.
  property var downloadCounts: ({ queued: 0, active: 0, done: 0, failed: 0 })

  // Is a download of this track queued or transferring right now?
  // Fed by downloads{} replies AND downloadsChanged patches on
  // every surface (the job lists only refresh while the Downloads
  // page is open, which starved the player/sidebar indication).
  property var _downloadActiveIds: ({})

  // Live downloaded set: seeded from downloads{} done windows and
  // maintained from downloadsChanged patches, so rows flip to the
  // downloaded indicator the moment their track lands on disk -
  // no page reopen. Browse annotations (`downloaded`/`local` on the
  // item itself) remain the at-load source; this covers live
  // completions while a page is open.
  property var _downloadedLive: ({})

  function isTrackDownloaded(track) {
    if (track === null || track === undefined) return false
    if (track.downloaded === true || track.local === true) return true
    const id = String(track.id ?? "")
    return id !== "" && root._downloadedLive[id] === true
  }

  function downloadActive(trackId) {
    const id = String(trackId ?? "")
    if (id === "") return false
    if (root._downloadActiveIds[id] === true) return true
    const lists = [root.activeDownloads, root.queuedDownloads]
    for (let i = 0; i < lists.length; i++) {
      const list = lists[i] ?? []
      for (let j = 0; j < list.length; j++) {
        if (String(list[j]?.trackId ?? "") === id) return true
      }
    }
    return false
  }
  property var downloadBatch: ({})
  // Per-collection download progress, keyed by browse id:
  // {total, finished, failed, preparing, running, progress}. The
  // backend owns the counts (finished includes already-downloaded
  // songs); the controller replaces the whole map whenever a
  // downloads{} reply or downloadsChanged event carries it, so
  // surfaces bind to live values with no refetch. A payload without
  // the field (older backend) leaves the map untouched.
  property var downloadCollections: ({})
  property var downloadChanges: ({})
  property var activeDownloads: []
  property var queuedDownloads: []
  property var failedDownloads: []
  property var doneDownloads: []
  property int doneDownloadsTotal: 0
  property bool downloadsLoading: false
  property bool downloadsVisible: false
  property int _downloadsSeq: 0
  property int _downloadRevision: 0

  function _settleDone(onDone, result, error) {
    if (typeof onDone === "function") {
      onDone(result, error)
      return
    }
    if (error !== null && error !== undefined) root._fail(error)
  }

  function _countsOf(value, fallback) {
    const base = fallback !== null && fallback !== undefined
      && typeof fallback === "object" ? fallback : ({})
    return {
      queued: root._num(value.queued, base.queued ?? 0),
      active: root._num(value.active, base.active ?? 0),
      done: root._num(value.done, base.done ?? 0),
      failed: root._num(value.failed, base.failed ?? 0)
    }
  }

  function _downloadSummary(result) {
    const queued = root._num(result !== null && result !== undefined ? result.queued : 0, 0)
    const skipped = result !== null && result !== undefined
      && Array.isArray(result.skipped) ? result.skipped.length : 0
    var text = queued > 0
      ? "Queued " + queued + " download" + (queued === 1 ? "" : "s")
      : "No downloads queued"
    if (skipped > 0) text += " (" + skipped + " skipped)"
    return text
  }

  // Completion-toast bookkeeping: singles announce by title when
  // their job lands; explicit multi-track calls announce once when
  // the whole set settles; collection batches announce from the
  // collections transition in _applyCollections (never per track).
  property var _singleDoneWait: ({})
  property var _batchWait: null

  function downloadTracks(tracks, onDone) {
    const list = Array.isArray(tracks) ? tracks
      : (tracks !== null && tracks !== undefined ? [tracks] : [])
    const payload = []
    for (let i = 0; i < list.length; i++) {
      if (String(list[i].id ?? "") !== "") payload.push(list[i])
    }
    if (payload.length === 0) {
      root._settleDone(onDone, null,
        { code: "invalid-argument", message: "No playable track to download" })
      return
    }
    // Register completion expectations before the call so the
    // downloadsChanged done-edge finds them.
    if (payload.length === 1) {
      const one = Object.assign({}, root._singleDoneWait)
      one[String(payload[0].id)] = String(payload[0].title ?? "")
      root._singleDoneWait = one
    } else {
      const ids = {}
      for (let i = 0; i < payload.length; i++)
        ids[String(payload[i].id)] = false
      root._batchWait = { ids: ids, finished: 0, failed: 0 }
    }
    root._call("download", { tracks: payload }, function(result) {
      root.notify(payload.length === 1
        ? "Downloading \"" + String(payload[0].title ?? "") + "\""
        : root._downloadSummary(result), "download")
      root._settleDone(onDone, result, null)
    }, function(error) { root._settleDone(onDone, null, error) })
  }

  function _applyCollections(collections) {
    if (collections === null || collections === undefined
        || typeof collections !== "object") return
    // Batch completion edge: a collection that was preparing/
    // running and no longer is announces once, with its finished
    // count - never per track.
    const prev = root.downloadCollections ?? ({})
    for (const id of Object.keys(prev)) {
      const was = prev[id]
      if (was === null || typeof was !== "object") continue
      if (was.preparing !== true && was.running !== true) continue
      const now = collections[id]
      if (now !== null && now !== undefined && typeof now === "object"
          && (now.preparing === true || now.running === true)) continue
      const fin = Number(now?.finished ?? was.finished ?? 0) || 0
      const fail = Number(now?.failed ?? was.failed ?? 0) || 0
      if (fin > 0)
        root.notify("Downloaded " + fin + " track" + (fin === 1 ? "" : "s")
          + (fail > 0 ? " (" + fail + " failed)" : ""), "check")
    }
    root.downloadCollections = collections
  }

  // Live progress for one collection browse id, or null when the
  // backend has no entry (this collection was not downloaded).
  function collectionDownload(browseId) {
    const entry = root.downloadCollections[String(browseId ?? "")]
    return entry !== null && entry !== undefined
      && typeof entry === "object" ? entry : null
  }

  function downloadCollection(kind, browseId, onDone) {
    const id = String(browseId ?? "")
    if (id === "") {
      root._settleDone(onDone, null,
        { code: "invalid-argument", message: "No collection to download" })
      return
    }
    // Optimistic preparing entry: the backend emits its own
    // beginCollection event, but the button must answer the click at
    // once. The first collections-carrying event replaces this
    // wholesale; a failure before any event drops it again below.
    const previous = root.collectionDownload(id) ?? ({})
    const optimistic = Object.assign({}, root.downloadCollections)
    optimistic[id] = Object.assign({}, previous, {
      total: root._num(previous.total, 0),
      finished: root._num(previous.finished, 0),
      failed: root._num(previous.failed, 0),
      preparing: true,
      running: true,
      progress: root._num(previous.progress, 0)
    })
    root.downloadCollections = optimistic
    root._call("downloadCollection",
      { kind: String(kind ?? "playlist"), browseId: id }, function(result) {
        const queued = root._num(result?.queued, 0)
        root.notify(queued > 0
          ? "Downloading " + queued + " track" + (queued === 1 ? "" : "s")
          : root._downloadSummary(result), "download")
        root._settleDone(onDone, result, null)
      }, function(error) {
        const current = root.collectionDownload(id)
        if (current !== null && current.preparing === true
            && root._num(current.total, 0) === 0) {
          const next = Object.assign({}, root.downloadCollections)
          delete next[id]
          root.downloadCollections = next
        }
        root._settleDone(onDone, null, error)
      })
  }

  // One job by trackId; trackId "" (or absent) cancels every
  // active and queued job.
  function cancelDownload(trackId, onDone) {
    const tid = String(trackId ?? "")
    root._call("downloadCancel", tid !== "" ? { trackId: tid } : {},
      function(result) {
        root.notify(tid !== "" ? "Download cancelled" : "All downloads cancelled")
        root._settleDone(onDone, result, null)
      }, function(error) { root._settleDone(onDone, null, error) })
  }

  function removeDownload(trackId, deleteFile, onDone) {
    const tid = String(trackId ?? "")
    if (tid === "") {
      root._settleDone(onDone, null,
        { code: "invalid-argument", message: "No download to remove" })
      return
    }
    root._call("downloadRemove",
      { trackId: tid, deleteFile: deleteFile === true }, function(result) {
        if (root._downloadedLive[tid] === true) {
          const live = Object.assign({}, root._downloadedLive)
          delete live[tid]
          root._downloadedLive = live
        }
        root.notify("Download removed")
        root._settleDone(onDone, result, null)
      }, function(error) { root._settleDone(onDone, null, error) })
  }

  function retryDownload(trackId) {
    root._call("downloadRetry", trackId ? { trackId } : {}, null, null)
  }

  function clearFinishedDownloads() {
    root._call("downloadsClear", { what: "done" }, function() {
      root._downloadedLive = ({})
    }, null)
  }

  function loadDownloads() {
    root._loadDownloadsWindow(0, false)
  }

  function loadMoreDownloads() {
    if (root.downloadsLoading) return
    if (root.doneDownloads.length >= root.doneDownloadsTotal) return
    root._loadDownloadsWindow(root.doneDownloads.length, true)
  }

  function _loadDownloadsWindow(offset, append) {
    const seq = ++root._downloadsSeq
    const revision = root._downloadRevision
    root.downloadsLoading = true
    root._call("downloads", { offset: offset, limit: 100 }, function(result) {
      if (seq !== root._downloadsSeq) return
      root.downloadsLoading = false
      const reply = result ?? ({})
      if (root._downloadRevision === revision) {
        root.downloadChanges = ({})
        root.downloadBatch = reply.batch ?? ({})
        if (reply.counts)
          root.downloadCounts = root._countsOf(reply.counts, root.downloadCounts)
        root._applyCollections(reply.collections)
      }
      if (Array.isArray(reply.active)) root.activeDownloads = reply.active
      if (Array.isArray(reply.queued)) root.queuedDownloads = reply.queued
      {
        const ids = {}
        const lists = [reply.active, reply.queued]
        for (let i = 0; i < lists.length; i++) {
          const list = Array.isArray(lists[i]) ? lists[i] : []
          for (let j = 0; j < list.length; j++) {
            const tid = String(list[j]?.trackId ?? "")
            if (tid !== "") ids[tid] = true
          }
        }
        root._downloadActiveIds = ids
      }
      {
        const live = Object.assign({}, root._downloadedLive)
        let dirty = false
        for (let i = 0; i < doneItems.length; i++) {
          const tid = String(doneItems[i]?.trackId ?? "")
          if (tid !== "" && live[tid] !== true) {
            live[tid] = true
            dirty = true
          }
        }
        if (dirty) root._downloadedLive = live
      }
      if (Array.isArray(reply.failed)) root.failedDownloads = reply.failed
      const doneReply = reply.done !== null && reply.done !== undefined
        && typeof reply.done === "object" ? reply.done : null
      const doneItems = doneReply !== null && Array.isArray(doneReply.items)
        ? doneReply.items : []
      root.doneDownloadsTotal = doneReply !== null
        ? root._num(doneReply.total, doneItems.length) : doneItems.length
      if (append) {
        const seen = ({})
        for (let i = 0; i < root.doneDownloads.length; i++)
          seen[String(root.doneDownloads[i].trackId ?? "")] = true
        const merged = root.doneDownloads.slice()
        for (let j = 0; j < doneItems.length; j++) {
          const key = String(doneItems[j].trackId ?? "")
          if (seen[key] === true) continue
          seen[key] = true
          merged.push(doneItems[j])
        }
        root.doneDownloads = merged
      } else {
        root.doneDownloads = doneItems
      }
      // A failed window keeps the last lists: the action paths above
      // surface their own errors, and a stale panel beats an empty one.
    }, function() {
      if (seq !== root._downloadsSeq) return
      root.downloadsLoading = false
    })
  }

  function _onDownloadsChanged(event) {
    root._downloadRevision++
    const previous = root.downloadCounts
    const counts = event.counts ? root._countsOf(event.counts, previous) : previous
    const countsChanged = Object.keys(previous).some(key => counts[key] !== previous[key])
    root.downloadCounts = counts
    root.downloadBatch = event.batch ?? root.downloadBatch
    // Collections update on every surface (the detail header's
    // Download button), not only while the downloads page is shown.
    // Completion toasts: singles by title, explicit batches once
    // fully settled, collection tracks suppressed while any
    // collection runs (its transition toast covers the batch).
    {
      let anyRunning = false
      const colls = root.downloadCollections ?? ({})
      for (const cid of Object.keys(colls)) {
        const c = colls[cid]
        if (c !== null && c !== undefined
            && (c.preparing === true || c.running === true)) {
          anyRunning = true
          break
        }
      }
      let singles = null
      let batch = root._batchWait
      let batchDirty = false
      for (const change of event.changed ?? []) {
        const tid = String(change?.trackId ?? "")
        const st = String(change?.state ?? "")
        if (tid === "" || (st !== "done" && st !== "failed")) continue
        // Live downloaded set first (rows flip their indicator now,
        // including explicit batches whose branch continues below).
        if (st === "done") {
          const live = Object.assign({}, root._downloadedLive)
          live[tid] = true
          root._downloadedLive = live
        } else if (root._downloadedLive[tid] === true) {
          const live = Object.assign({}, root._downloadedLive)
          delete live[tid]
          root._downloadedLive = live
        }
        if (batch !== null && batch.ids[tid] === false) {
          batch.ids[tid] = st
          if (st === "done") batch.finished++
          else batch.failed++
          batchDirty = true
          continue
        }
        if (root._singleDoneWait[tid] !== undefined) {
          if (singles === null)
            singles = Object.assign({}, root._singleDoneWait)
          const title = singles[tid]
          delete singles[tid]
          if (st === "done") {
            if (!anyRunning)
              root.notify(title !== ""
                ? "Downloaded \"" + title + "\""
                : "Download finished", "check")
          }
        } else if (st === "done" && !anyRunning) {
          // A job we did not register this session (retry from the
          // downloads page, restart mid-flight): announce generically.
          root.notify("Download finished", "check")
        }
        // The playing track just landed in the index: refresh the
        // snapshot now so the panel checkmark flips immediately
        // (backend also republishes; harmless if it already did).
        if (st === "done" && root.currentTrack !== null
            && String(root.currentTrack.id ?? "") === tid)
          root.requestSnapshot()
      }
      if (singles !== null) root._singleDoneWait = singles
      if (batch !== null && batch._settled !== true
          && Object.values(batch.ids).every(v => v !== false)) {
        batch._settled = true
        root._batchWait = null
        if (batch.finished > 0)
          root.notify("Downloaded " + batch.finished + " track"
            + (batch.finished === 1 ? "" : "s")
            + (batch.failed > 0 ? " (" + batch.failed + " failed)" : ""),
            "check")
      } else if (batchDirty) {
        root._batchWait = batch
      }
    }
    root._applyCollections(event.collections)
    // Active-set tracking on every surface (see downloadActive).
    {
      let ids = null
      for (const change of event.changed ?? []) {
        const tid = String(change?.trackId ?? "")
        if (tid === "") continue
        const st = String(change?.state ?? "")
        if (st === "done" || st === "failed" || st === "cancelled") {
          if (root._downloadActiveIds[tid] === true) {
            if (ids === null) ids = Object.assign({}, root._downloadActiveIds)
            delete ids[tid]
          }
        } else if (st !== "") {
          if (ids === null) ids = Object.assign({}, root._downloadActiveIds)
          ids[tid] = true
        }
      }
      if (ids !== null) root._downloadActiveIds = ids
    }
    if (!root.downloadsVisible) return
    const patches = countsChanged ? ({}) : Object.assign({}, root.downloadChanges)
    for (const change of event.changed ?? []) {
      if (change.trackId)
        patches[change.trackId] = change
    }
    root.downloadChanges = patches
    if (countsChanged) root.loadDownloads()
  }

  // --- Local library -----------------------------------------------------------

  property var localQuery: ({ view: "home" })
  property var localPage: null
  property var localSummary: ({})
  property bool localLoading: false
  property var _localHistory: []

  readonly property bool localCanGoBack: root._localHistory.length > 0
  readonly property var localInfo: root.localPage?.info ?? ({})

  function showLocalLibrary(view, args) {
    root._localHistory = []
    root._openLocalView(Object.assign({ view }, args ?? ({})))
  }

  function _openLocalView(query) {
    root.localQuery = query
    root.localPage = null
    root.loadLocalLibrary()
    root.setPage("local")
  }

  function openLocalCollection(view, item) {
    const target = String((view === "album" ? item.localAlbumId : item.localArtistId) ?? item.id ?? "")
    if (target === "") return
    const previous = root.page === "local" ? root.localQuery : { view: "home" }
    root._localHistory = root._localHistory.concat([previous])
    root._openLocalView({ view, target })
  }

  function backLocalLibrary() {
    if (!root.localCanGoBack) return
    const previous = root._localHistory[root._localHistory.length - 1]
    root._localHistory = root._localHistory.slice(0, -1)
    root._openLocalView(previous)
  }

  function loadLocalLibrary(offset) {
    const start = offset ?? 0
    const token = root._gate("localLibrary")
    root.localLoading = true
    root._call("localLibrary", Object.assign({}, root.localQuery, { offset: start, limit: 100 }),
      function(reply) {
        if (!root._gateOk(token)) return
        root.localLoading = false
        if (start > 0 && root.localPage !== null) {
          const sections = (root.localPage.sections ?? []).slice()
          // Folder and search pages repeat their non-track sections on
          // every page. Only the track section uses the page offset.
          for (const section of reply.sections ?? []) {
            if (!(section.items ?? []).every(item => item.kind === "track")) continue
            const index = sections.findIndex(previous => previous.title === section.title)
            if (index < 0)
              sections.push(section)
            else
              sections[index] = Object.assign({}, section, {
                items: sections[index].items.concat(section.items)
              })
          }
          reply = Object.assign({}, reply, { sections })
        }
        root.localPage = reply
        root.localSummary = reply.info ?? ({})
      }, function(error) {
        if (!root._gateOk(token)) return
        root.localLoading = false
        root._fail(error)
      })
  }

  function rescanLocalLibrary() {
    root._call("localRescan", {}, function(summary) { root.localSummary = summary }, null)
  }

  function deleteLocalTrack(trackId) {
    root._call("localDelete", { trackId }, null, null)
  }

  // --- lyrics -------------------------------------------------------------------
  //
  // Current-track lyrics are one backend-owned fact with states
  // idle|loading|ready|none|error. The controller seeds via lyrics{}
  // (no args) on every track identity change, applies lyricsChanged
  // events fenced by trackId, and keeps the older on-demand
  // lyrics{title,artist,album,durationSec} ask working for callers
  // that name their own track (fetchLyrics settles (lyrics, error)
  // and never touches the current-track state).

  property string currentLyricsTrackId: ""
  property string lyricsStatus: "idle"
  property var currentLyrics: null
  property bool lyricsVisible: false
  readonly property bool lyricsReady: root.lyricsStatus === "ready"
    && root.currentLyrics !== null
  readonly property var lyricsLines: root.currentLyrics !== null
    && Array.isArray(root.currentLyrics.lines) ? root.currentLyrics.lines : []
  // Read directly, not through lyricsReady: when currentLyrics is
  // cleared the chained binding can re-evaluate against the still-
  // cached ready flag and dereference null.
  readonly property bool lyricsSynced: root.lyricsStatus === "ready"
    && root.currentLyrics !== null && root.currentLyrics.synced === true
    && root.lyricsLines.length > 0
  readonly property string lyricsText: {
    if (root.currentLyrics === null) return ""
    const text = String(root.currentLyrics.text ?? "")
    if (text !== "") return text
    return root.lyricsLines.map(function(line) {
      return String(line !== null && line !== undefined ? (line.x ?? "") : "")
    }).join("\n")
  }

  // The player-shaped adapter the shared LyricsPane reads, in the
  // exact shape MpdPlayerController.playerAdapter uses: normalized
  // title/artist/album, a length read through NP.playerLength
  // (length + lengthSupported), and metadata carrying any plain text
  // as xesam:asText. Duration/position/seek facts come from the
  // snapshot, so the pane's cache key is the snapshot track's key.
  QtObject {
    id: fakePlayer

    readonly property string trackTitle: NP.displayText(
      root.currentTrack !== null ? String(root.currentTrack.title ?? "") : "")
    readonly property string trackArtist: NP.displayText(
      root.currentTrack !== null ? String(root.currentTrack.artist ?? "") : "")
    readonly property string trackAlbum: NP.displayText(
      root.currentTrack !== null ? String(root.currentTrack.album ?? "") : "")
    // Direct null guard (not via lyricsReady): the chained binding
    // can re-evaluate against a stale ready flag when the sheet is
    // cleared, and must never dereference the null it just lost.
    readonly property var metadata: root.lyricsStatus === "ready"
      && root.currentLyrics !== null
      && String(root.currentLyrics.text ?? "") !== ""
      ? ({ "xesam:asText": String(root.currentLyrics.text) }) : ({})
    // Length is the stable lyrics-key duration (track-first, see
    // _keyDurationFor), never the settling snapshot duration: the
    // NP cache key includes a rounded length, and a 0 -> settled
    // transition between seeding and the pane's read must not move
    // the key out from under the seeded entry.
    readonly property real length: root._lyricsKeyDuration()
    readonly property bool lengthSupported: root._lyricsKeyDuration() > 0
  }

  readonly property var playerAdapter: fakePlayer

  // The pane's external-state vocabulary ("pending" | "ready" |
  // "none" | "error"), mapped once from the backend's status so the
  // panel binds it verbatim and the pane never fetches itself.
  readonly property string lyricsPaneState: root.lyricsStatus === "loading" ? "pending"
    : root.lyricsStatus === "ready" ? "ready"
    : root.lyricsStatus === "none" ? "none"
    : root.lyricsStatus === "error" ? "error" : "idle"

  // Lines the shared pane can actually render for a sheet: the
  // backend's timed/untimed lines as sent, or the plain text parsed
  // the NP way (the shape NP.lyricsFromSearch gives untimed sheets).
  function _renderableLyricsLines(lyrics) {
    if (lyrics === null || lyrics === undefined || typeof lyrics !== "object")
      return []
    if (Array.isArray(lyrics.lines) && lyrics.lines.length > 0) return lyrics.lines
    const text = String(lyrics.text ?? "")
    if (text === "") return []
    return NP.parsePlainLyrics(text).map(function(x) { return { t: 0, x: x } })
  }

  // The pane's `unavailable` answer, at controller level: a backend
  // "none", or a ready sheet with nothing renderable in it. The
  // playback bar's pad dims/refuses on this exactly as the island's
  // pad refuses a none pane (closing an open panel stays allowed).
  readonly property bool lyricsUnavailable: {
    if (root.lyricsStatus === "none") return true
    if (root.lyricsStatus !== "ready") return false
    const lyrics = root.currentLyrics
    return lyrics === null || root._renderableLyricsLines(lyrics).length === 0
  }

  // The duration the lyrics cache key is built from: the track's
  // own duration first (known from queue time, stable), then the
  // snapshot duration. The pane keys off the adapter length, which
  // reads this same hel, so seeding and reading cannot disagree
  // about identity the way 0-early snapshot durations made them.
  function _keyDurationFor(track, snap) {
    const trackDur = track !== null && track !== undefined
      ? (Number(track.durationSec ?? 0) || 0) : 0
    if (trackDur > 0) return trackDur
    const snapDur = snap !== null && snap !== undefined
      ? root._num(snap.durationSec, 0) : 0
    return snapDur > 0 ? snapDur : root.durationSec
  }

  function _lyricsKeyDuration() {
    return root._keyDurationFor(root.currentTrack, root.snapshot)
  }

  function _lyricsKeyFor(track, duration) {
    return NP.lyricsCacheKey(
      NP.displayText(String(track.title ?? "")),
      NP.displayText(String(track.artist ?? "")),
      NP.displayText(String(track.album ?? "")), duration)
  }

  // Seed the shared NowPlaying cache exactly as MpdPlayerController
  // does ({synced, lines}, null for a negative answer), keyed on the
  // adapter's recording identity. This only runs inside
  // _applyLyrics (fenced by trackId by its callers, key built from
  // the snapshot track they matched — a sheet for track A can never
  // be seeded under track B's key) or from _onSnapshot's
  // pre-assignment reseed below. Every seed also lands under the
  // length-0 key: while the duration is still settling the pane
  // may legitimately compute either identity, and both must hit.
  function _seedLyricsCacheFor(track, duration, status, lyrics) {
    if (track === null || track === undefined) return
    const keys = [root._lyricsKeyFor(track, duration)]
    const zeroKey = root._lyricsKeyFor(track, 0)
    if (zeroKey !== keys[0]) keys.push(zeroKey)
    if (status === "none") {
      for (let i = 0; i < keys.length; i++) NP.lyricsCachePut(keys[i], null)
      return
    }
    if (status !== "ready") return
    const lines = root._renderableLyricsLines(lyrics)
    const fromLines = lyrics !== null && lyrics !== undefined
      && Array.isArray(lyrics.lines) && lyrics.lines.length > 0
    const value = lines.length === 0 ? null : {
      synced: fromLines && lyrics.synced === true,
      lines: lines
    }
    for (let i = 0; i < keys.length; i++) NP.lyricsCachePut(keys[i], value)
  }

  function _seedLyricsCache(status, lyrics) {
    root._seedLyricsCacheFor(root.currentTrack, root._lyricsKeyDuration(),
      status, lyrics)
  }

  function _applyLyrics(trackId, status, lyrics) {
    const nextStatus = String(status ?? "idle")
    const nextLyrics = nextStatus === "ready"
      && lyrics !== null && lyrics !== undefined && typeof lyrics === "object"
      ? lyrics : null
    // Seed before the status flips: the pane is notified
    // synchronously on the flip and reads the cache on that edge,
    // so a seed that lands after "ready" would miss and stick on
    // its negative answer (the mpd-player ordering).
    root._seedLyricsCache(nextStatus, nextLyrics)
    root.currentLyricsTrackId = String(trackId ?? "")
    root.lyricsStatus = nextStatus
    root.currentLyrics = nextLyrics
  }

  function _onLyricsChanged(payload) {
    const event = payload !== null && payload !== undefined
      && typeof payload === "object" ? payload : ({})
    const trackId = String(event.trackId ?? "")
    // Fenced by trackId: a stale track's sheet never lands on the
    // current one (the snapshot seed covers the opposite race).
    if (trackId !== root.currentLyricsTrackId) return
    root._applyLyrics(trackId, String(event.status ?? "idle"), event.lyrics)
  }

  function refreshLyrics() {
    const trackId = root.currentLyricsTrackId
    if (trackId === "") return
    root._call("lyrics", {}, function(result) {
      if (trackId !== root.currentLyricsTrackId) return
      const reply = result !== null && result !== undefined
        && typeof result === "object" ? result : ({})
      const replyId = String(reply.trackId ?? "")
      if (replyId !== "" && replyId !== trackId) return
      root._applyLyrics(trackId, String(reply.status ?? "idle"), reply.lyrics)
    }, function() {
      if (trackId === root.currentLyricsTrackId
          && root.lyricsStatus === "loading")
        root.lyricsStatus = "error"
    })
  }

  function setLyricsVisible(visible) {
    if (visible === true && root.idleEmpty) return
    root.lyricsVisible = visible === true
    if (root.lyricsVisible) root.refreshLyrics()
  }

  function toggleLyrics() {
    root.setLyricsVisible(!root.lyricsVisible)
  }

  // Enlarged artwork overlay (window-hosted, opened from the
  // playback bar's artwork): opening demands the large tier so the
  // enlarged view never waits on the bar's 128px thumbnail.
  property bool artworkExpanded: false
  // Which artwork the overlay shows (player bar vs a detail cover);
  // empty falls back to the current track's artwork.
  property string artworkExpandedUrl: ""

  property string _expandedArtUrl: ""

  function _setExpandedArtwork(url) {
    const u = String(url ?? "")
    if (u === root._expandedArtUrl) return
    if (root._expandedArtUrl !== "")
      root.releaseArtworkDemand(root._expandedArtUrl, 640)
    root._expandedArtUrl = u
    if (u !== "") root.ensureArtwork(u, 640)
  }

  function openArtwork() {
    if (root.currentArtworkUrl === "") return
    root.artworkExpandedUrl = root.currentArtworkUrl
    root._setExpandedArtwork(root.currentArtworkUrl)
    root.artworkExpanded = true
  }

  function openArtworkUrl(url) {
    const u = String(url ?? "")
    if (u === "") return
    root.artworkExpandedUrl = u
    root._setExpandedArtwork(u)
    root.artworkExpanded = true
  }

  function closeArtwork() {
    root._setExpandedArtwork("")
    root.artworkExpanded = false
    root.artworkExpandedUrl = ""
  }

  function fetchLyrics(title, artist, album, durationSec, onDone) {
    root._call("lyrics", {
      title: String(title ?? ""), artist: String(artist ?? ""),
      album: String(album ?? ""), durationSec: root._num(durationSec, 0)
    }, function(result) {
      const lyrics = result !== null && result !== undefined
        && typeof result === "object" && result.lyrics !== undefined
        ? result.lyrics : result
      root._settleDone(onDone, lyrics ?? null, null)
    }, function(error) { root._settleDone(onDone, null, error) })
  }

  // Save the current track's lyrics beside its file. A code "exists"
  // failure settles through onDone so the panel can offer the force
  // re-save instead of the generic notification.
  function saveLyrics(force, onDone) {
    root._call("lyricsSave", force === true ? { force: true } : {},
      function(result) {
        const path = result !== null && result !== undefined
          && typeof result === "object" ? String(result.path ?? "") : ""
        if (path !== "") root.notify("Lyrics saved to " + path)
        else root.notify("Lyrics saved")
        root._settleDone(onDone, result ?? ({}), null)
      }, function(error) { root._settleDone(onDone, null, error) })
  }

  // --- artwork demand cache (bounded LRU, retrying) --------------------------
  //
  // Demand-tracked: cards register want on ensureArtwork and
  // release on destruction/model change; a wanted key is never
  // evicted. Failures (error/empty reply, disconnect) schedule a
  // backoff retry (1s/4s/15s/60s cap) driven by ONE timer for the
  // earliest due key; reconnects re-request every wanted key;
  // artworkReady events fill wanted keys as a fallback. The cap is
  // 512 entries, least-recently-DEMANDED first (ensureArtwork and
  // stores touch; reads never do).
  //
  // artworkSourceForUrl is a read evaluated inside every card's
  // Image.source binding: it must not write anything. A read that
  // touched _artworkOrder made every card's binding depend on, and
  // then rewrite, the same list, so each arriving image re-ran every
  // other card's binding in a ping-pong that never settled (offscreen
  // repro: 60 cards x 60 replies, >25 s, versus instant without the
  // write); that was the multi-second whole-shell hang on page load.
  //
  // _artworkPaths is the one observable fact (card bindings depend on
  // it). Arriving paths are coalesced and published once per event
  // loop turn (_flushArtwork), so a burst of replies re-runs each card
  // binding once, not once per image. _artworkTiers (url -> cached
  // keys) is private bookkeeping updated in lockstep with every
  // _artworkPaths publication; reads go through it instead of
  // scanning every cached key.

  property var _artworkPaths: ({})
  property var _artworkTiers: ({})
  property var _artworkIncoming: ({})
  property bool _artworkFlushQueued: false
  property var _artworkPending: ({})
  property string _barArtUrl: ""
  property var _artworkOrder: []
  property var _artworkWanted: ({})
  property var _artworkFailed: ({})
  property var _artworkInvalidated: BoundedCache.create(512)
  readonly property int artworkCacheLimit: 512

  Timer {
    id: artworkRetryTimer

    repeat: false
    onTriggered: root._artworkRetryDue()
  }

  function _artKey(url, size) {
    return String(Math.round(Number(size) || 96)) + ":" + String(url ?? "")
  }

  function _artUrlOfKey(key) {
    const text = String(key ?? "")
    const cut = text.indexOf(":")
    return cut >= 0 ? text.slice(cut + 1) : text
  }

  function _artTouch(key) {
    const order = root._artworkOrder.filter(function(k) { return k !== key })
    order.push(key)
    root._artworkOrder = order
  }

  // Pure read (see the block comment above): no writes, no touches.
  function artworkSourceForUrl(url, size) {
    const u = String(url ?? "")
    if (u === "") return ""
    const paths = root._artworkPaths
    const hit = paths[root._artKey(u, size)]
    if (hit !== undefined) return hit
    const bare = paths[u]
    if (bare !== undefined) return bare
    // Any cached tier for this URL beats a blank: a failed or
    // pruned exact-tier demand must not leave a header placeholder
    // sitting next to the same artwork already decoded at 80/128.
    const tiers = root._artworkTiers[u]
    if (tiers !== undefined) {
      for (let i = 0; i < tiers.length; i++) {
        const p = paths[tiers[i]]
        if (p !== undefined) return p
      }
    }
    return ""
  }

  // Publishes a new path map and keeps the url -> keys index in step.
  function _publishArtworkPaths(paths) {
    const tiers = {}
    for (const key of Object.keys(paths)) {
      const u = root._artUrlOfKey(key)
      if (tiers[u] === undefined) tiers[u] = []
      tiers[u].push(key)
    }
    root._artworkTiers = tiers
    root._artworkPaths = paths
  }

  function artworkSourceForTrack(track, size) {
    return track !== null && track !== undefined
      ? root.artworkSourceForUrl(track.artworkUrl, size) : ""
  }

  // Shared-kit artwork surface (qs.common.music): {key, url} reads
  // and demand registration keyed by "<edge>:<url>", matching the
  // cache keys _artKey already builds. Inputs are normalized
  // tracks, browse items, or {artworkUrl} wrappers — all carry the
  // URL the same way.
  function _artUrlOfInput(input) {
    if (input === null || input === undefined) return ""
    if (typeof input === "string") return input
    return String(input.artworkUrl ?? "")
  }

  function artworkFor(input, edge) {
    const u = root._artUrlOfInput(input)
    if (u === "") return { key: "", url: "" }
    const sz = Math.round(Number(edge) || 96)
    return { key: root._artKey(u, sz), url: root.artworkSourceForUrl(u, sz) }
  }

  function ensureArtworkFor(input, edge) {
    const u = root._artUrlOfInput(input)
    if (u === "") return ""
    const sz = Math.round(Number(edge) || 96)
    root.ensureArtwork(u, sz)
    return root._artKey(u, sz)
  }

  function _artParseKey(key, edge) {
    const text = String(key ?? "")
    const cut = text.indexOf(":")
    if (cut > 0) {
      const sz = Number(text.slice(0, cut))
      if (sz > 0) return { url: text.slice(cut + 1), size: Math.round(sz) }
    }
    return { url: text, size: Math.round(Number(edge) || 96) }
  }

  function releaseArtworkFor(key, edge) {
    const parsed = root._artParseKey(key, edge)
    if (parsed.url !== "") root.releaseArtworkDemand(parsed.url, parsed.size)
  }

  function invalidateArtworkFor(key, edge) {
    const parsed = root._artParseKey(key, edge)
    if (parsed.url !== "") root.invalidateArtwork(parsed.url, parsed.size)
  }

  function ensureArtwork(url, size) {
    const u = String(url ?? "")
    if (u === "" || root.backend === null) return
    const sz = Math.round(Number(size) || 96)
    const key = root._artKey(u, sz)
    const previous = root._artworkWanted[key]
    if (previous !== undefined) previous.refs += 1
    else root._artworkWanted[key] = { url: u, size: sz, refs: 1 }
    if (root._artworkPaths[key] !== undefined) {
      root._artTouch(key)
      return
    }
    if (root._artworkPending[key] === true) return
    const failed = root._artworkFailed[key]
    if (failed !== undefined && Date.now() < failed.nextAt) {
      root._armArtworkRetry()
      return
    }
    root._fetchArtwork(key, u, sz)
  }

  function _fetchArtwork(key, url, size) {
    if (root._artworkPending[key] === true) return
    root._artworkPending[key] = true
    root._call("artwork", { url: url, size: size },
      function(result) {
        delete root._artworkPending[key]
        const path = String(result?.path ?? "")
        if (path !== "") root._storeArtwork(key, path)
        else root._failArtwork(key)
      },
      function() {
        delete root._artworkPending[key]
        root._failArtwork(key)
      })
  }

  function _failArtwork(key) {
    if (root._artworkWanted[key] === undefined) return
    const attempts = (root._artworkFailed[key]?.attempts ?? 0) + 1
    const delays = [1000, 4000, 15000, 60000]
    const delay = delays[Math.min(attempts - 1, delays.length - 1)]
    const next = Object.assign({}, root._artworkFailed)
    next[key] = { at: Date.now(), nextAt: Date.now() + delay,
      attempts: attempts }
    root._artworkFailed = next
    root._armArtworkRetry()
  }

  function _armArtworkRetry() {
    let earliest = Infinity
    for (const key of Object.keys(root._artworkFailed)) {
      if (root._artworkWanted[key] === undefined) continue
      earliest = Math.min(earliest, root._artworkFailed[key].nextAt)
    }
    if (!isFinite(earliest)) {
      artworkRetryTimer.stop()
      return
    }
    artworkRetryTimer.interval = Math.max(50, earliest - Date.now())
    artworkRetryTimer.restart()
  }

  function _artworkRetryDue() {
    const now = Date.now()
    const next = Object.assign({}, root._artworkFailed)
    let changed = false
    for (const key of Object.keys(next)) {
      if (root._artworkWanted[key] === undefined
          || root._artworkPaths[key] !== undefined) {
        delete next[key]
        changed = true
        continue
      }
      if (next[key].nextAt > now) continue
      delete next[key]
      changed = true
      if (root._artworkPending[key] !== true) {
        const w = root._artworkWanted[key]
        root._fetchArtwork(key, w.url, w.size)
      }
    }
    if (changed) root._artworkFailed = next
    root._armArtworkRetry()
  }

  // Queues an arriving path; _flushArtwork publishes the whole burst
  // once per event loop turn (Qt.callLater coalesces).
  function _storeArtwork(key, path) {
    if (key === "" || path === "") return
    root._artworkIncoming[key] = path
    if (root._artworkFlushQueued) return
    root._artworkFlushQueued = true
    Qt.callLater(root._flushArtwork)
  }

  function _flushArtwork() {
    root._artworkFlushQueued = false
    const incoming = root._artworkIncoming
    root._artworkIncoming = ({})
    const keys = Object.keys(incoming)
    if (keys.length === 0) return
    const failed = Object.assign({}, root._artworkFailed)
    const paths = Object.assign({}, root._artworkPaths)
    const fresh = {}
    for (let i = 0; i < keys.length; i++) {
      delete failed[keys[i]]
      BoundedCache.remove(root._artworkInvalidated, keys[i])
      paths[keys[i]] = incoming[keys[i]]
      fresh[keys[i]] = true
    }
    // Recency: stored keys move to the back (one pass, no per-key filter).
    const order = root._artworkOrder.filter(function(k) { return fresh[k] !== true })
    for (let i = 0; i < keys.length; i++) order.push(keys[i])
    // Evict least-recently-demanded unwanted keys; wanted keys stay.
    let over = order.length - root.artworkCacheLimit
    const kept = []
    for (let i = 0; i < order.length; i++) {
      const k = order[i]
      if (over > 0 && root._artworkWanted[k] === undefined) {
        delete paths[k]
        over--
        continue
      }
      kept.push(k)
    }
    root._artworkFailed = failed
    root._artworkOrder = kept
    root._publishArtworkPaths(paths)
  }

  function releaseArtworkDemand(url, size) {
    const key = root._artKey(url, size)
    const want = root._artworkWanted[key]
    if (want === undefined) return
    want.refs -= 1
    if (want.refs > 0) return
    delete root._artworkWanted[key]
    if (root._artworkFailed[key] !== undefined) {
      delete root._artworkFailed[key]
      root._armArtworkRetry()
    }
  }

  // An Image that failed to load a remembered path (backend disk
  // eviction): drop it and re-request, at most once a minute per key.
  function invalidateArtwork(url, size) {
    const u = String(url ?? "")
    if (u === "") return
    const requestedKey = root._artKey(u, size)
    const stalePath = root.artworkSourceForUrl(u, size)
    if (stalePath === "") return
    const now = Date.now()
    if (now - (BoundedCache.get(root._artworkInvalidated, requestedKey) ?? 0) < 60000
        && root._artworkFailed[requestedKey] === undefined
        && root._artworkPaths[requestedKey] !== undefined) return
    // The Image may be showing a fallback tier (bare URL or another
    // size) rather than the requested key: drop every cache key for
    // this URL that resolves to the same dead file.
    const suffix = ":" + u
    const deadKeys = Object.keys(root._artworkPaths).filter(function(k) {
      return (k === u || k.endsWith(suffix))
        && root._artworkPaths[k] === stalePath
    })
    if (deadKeys.length === 0) return
    const wantedKeys = Object.keys(root._artworkWanted).filter(function(k) {
      return root._artworkWanted[k].url === u
    })
    const rateKeys = [requestedKey].concat(deadKeys, wantedKeys)
    for (let i = 0; i < rateKeys.length; i++) {
      const invalidatedAt = BoundedCache.get(root._artworkInvalidated, rateKeys[i])
      if (invalidatedAt !== undefined && now - invalidatedAt < 60000)
        return
    }
    const failed = Object.assign({}, root._artworkFailed)
    for (let i = 0; i < rateKeys.length; i++) {
      BoundedCache.put(root._artworkInvalidated, rateKeys[i], now)
      delete failed[rateKeys[i]]
    }
    root._artworkFailed = failed
    const paths = Object.assign({}, root._artworkPaths)
    for (let i = 0; i < deadKeys.length; i++) {
      delete paths[deadKeys[i]]
      delete root._artworkIncoming[deadKeys[i]]
    }
    root._publishArtworkPaths(paths)
    root._artworkOrder = root._artworkOrder.filter(function(k) {
      return deadKeys.indexOf(k) < 0
    })
    for (let i = 0; i < wantedKeys.length; i++) {
      const key = wantedKeys[i]
      if (root._artworkPaths[key] === undefined
          && root._artworkPending[key] !== true) {
        const w = root._artworkWanted[key]
        root._fetchArtwork(key, w.url, w.size)
      }
    }
  }

  function _reRequestWantedArtwork() {
    let failed = null
    for (const key of Object.keys(root._artworkWanted)) {
      if (root._artworkPaths[key] !== undefined
          || root._artworkPending[key] === true) continue
      if (root._artworkFailed[key] !== undefined) {
        if (failed === null)
          failed = Object.assign({}, root._artworkFailed)
        delete failed[key]
      }
      const w = root._artworkWanted[key]
      root._fetchArtwork(key, w.url, w.size)
    }
    if (failed !== null) root._artworkFailed = failed
  }

  function _onArtworkReady(url, size, path) {
    const u = String(url ?? "")
    const p = String(path ?? "")
    if (u === "" || p === "") return
    const key = root._artKey(u, size)
    if (root._artworkWanted[key] === undefined
        || root._artworkPaths[key] !== undefined) return
    delete root._artworkPending[key]
    root._storeArtwork(key, p)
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

  // --- settings, diagnostics, backend lifecycle -------------------------------

  property var settings: ({})
  readonly property string settingsText: JSON.stringify(root.settings ?? ({}), null, 2)
  // Wave-2 download/lyrics settings, projected once here so every
  // surface reads the same normalized value. Absent keys keep the
  // backend defaults: folder empty, quality best,
  // sidecar lyrics on, concurrency 2, automatic lyrics on.
  readonly property string downloadDirSetting: String(root.settings.downloadDir ?? "")
  readonly property string downloadQualitySetting: String(
    root.settings.downloadQuality ?? "") === "bandwidth-conscious"
    ? "bandwidth-conscious" : "best"
  readonly property bool downloadLyricsSetting: root.settings.downloadLyrics !== false
  readonly property bool lyricsAutoSetting: root.settings.lyricsAuto !== false
  // The rail lock (mpd-player semantics): locked shut means the
  // sidebar never hover-expands. Default false (absent = unlocked).
  readonly property bool sidebarLockedSetting: root.settings.sidebarLocked === true
  readonly property int downloadConcurrencySetting: {
    const level = Math.round(root._num(root.settings.downloadConcurrency, 2))
    return Math.max(1, Math.min(4, level > 0 ? level : 2))
  }
  // The remaining backend settings, projected once here with the
  // backend's own defaults for absent keys (settingsGet): quality
  // default, songs off, sidecar off, track cache 1024 MiB, tray on,
  // discord off. providerMode prefers the confirmed settings write
  // and falls back to the snapshot's provider fact.
  readonly property string qualityPolicySetting: String(
    root.settings.qualityPolicy ?? "") === "bandwidth-conscious"
    ? "bandwidth-conscious" : "default"
  readonly property bool songsOnlySetting: root.settings.songsOnly === true
  readonly property bool lyricsSidecarSetting: root.settings.lyricsSidecar === true
  readonly property int trackCacheMiBSetting: {
    const level = Math.round(root._num(root.settings.trackCacheMiB, 1024))
    return Math.max(0, Math.min(16384, level))
  }
  readonly property bool trayEnabledSetting: root.settings.trayEnabled !== false
  readonly property bool trayHintShownSetting: root.settings.trayHintShown === true
  readonly property bool discordPresenceSetting: root.settings.discordPresence === true
  readonly property string providerModeSetting: {
    const confirmed = String(root.settings.providerMode ?? "")
    const mode = confirmed !== "" ? confirmed : root.providerMode
    return mode === "fixture" ? "fixture" : "innertube"
  }
  // Per-key write state for the settings card: busy while that
  // key's settingsSet is in flight, and the backend's refusal
  // message under the row afterwards. Both maps are replaced
  // wholesale so bindings re-evaluate; a successful write or a
  // fresh settingsGet clears the key's error.
  property var _settingBusy: ({})
  property var _settingErrors: ({})

  function settingBusy(key) {
    return root._settingBusy[String(key ?? "")] === true
  }

  function settingError(key) {
    return String(root._settingErrors[String(key ?? "")] ?? "")
  }

  property string diagnosticsText: ""
  property bool diagnosticsLoading: false
  // The structured diagnostics reply, replaced wholesale per load:
  // artworkDiskBytes and trackCache.bytes feed the settings card's
  // usage labels, the rest feeds the diagnostics sub-view.
  property var diagnosticsData: ({})
  readonly property real artworkDiskBytes: {
    const value = Number(root.diagnosticsData.artworkDiskBytes ?? -1)
    return Number.isFinite(value) && value >= 0 ? value : -1
  }
  readonly property real trackCacheBytes: {
    const value = Number(root.diagnosticsData.trackCache?.bytes ?? -1)
    return Number.isFinite(value) && value >= 0 ? value : -1
  }
  property bool cacheClearBusy: false
  // The backend's own lifecycle word for the settings footer,
  // with its version when the reply carries one.
  readonly property string backendStateText: root.backendFailed ? "failed"
    : root.backendReady
      ? String(root.snapshot.lifecycle
          ?? root.diagnosticsData.lifecycle ?? "ready")
      : "not running"
  readonly property string backendVersionText: String(
    root.diagnosticsData.version ?? root.snapshot.version ?? "")

  // The last settings write the backend refused, as one line. The
  // window banner is its only surface (visible from every page,
  // including the rail the lock toggle lives on); a successful
  // write or a fresh settingsGet clears it. Kept separate from
  // notifyText so a refusal never notifies twice.
  property string settingsErrorText: ""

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
    const aid = String(artistId ?? "")
    const aname = String(artistName ?? "")
    if (aid !== "" && root._hiddenArtistIds[aid] !== true) {
      const next = Object.assign({}, root._hiddenArtistIds)
      next[aid] = true
      root._hiddenArtistIds = next
    }
    // The name rule only ever applied with no artist id (the
    // byline text was the only identity available).
    if (aid === "" && aname !== ""
        && root._hiddenArtistNames[aname] !== true) {
      const nextNames = Object.assign({}, root._hiddenArtistNames)
      nextNames[aname] = true
      root._hiddenArtistNames = nextNames
    }
    root._refreshHasHiddenItems()
  }

  function unhideArtistLocally(artistId, artistName) {
    const aid = String(artistId ?? "")
    const aname = String(artistName ?? "")
    if (aid !== "" && root._hiddenArtistIds[aid] === true) {
      const next = Object.assign({}, root._hiddenArtistIds)
      delete next[aid]
      root._hiddenArtistIds = next
    }
    if (aid === "" && aname !== ""
        && root._hiddenArtistNames[aname] === true) {
      const nextNames = Object.assign({}, root._hiddenArtistNames)
      delete nextNames[aname]
      root._hiddenArtistNames = nextNames
    }
    root._refreshHasHiddenItems()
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

  // --- search suggestions ------------------------------------------
  //
  // suggest{query} answers immediate candidates plus the signed-in
  // user's matching history (with per-entry feedback tokens the
  // dropdown's remove affordance replays verbatim).

  property var suggestQueries: []
  property var suggestHistory: []
  property var suggestItems: []
  property string _suggestForQuery: ""

  function requestSuggest(query) {
    const q = String(query ?? "").trim()
    const token = root._gate("suggest")
    if (q === "" || root._looksLikeMusicUri(q)) {
      root.suggestQueries = []
      root.suggestHistory = []
      root.suggestItems = []
      root._suggestForQuery = ""
      return
    }
    root._suggestForQuery = q
    root._call("suggest", { query: q }, function(result) {
      if (!root._gateOk(token)) return
      root.suggestQueries = Array.isArray(result?.queries)
        ? result.queries : []
      root.suggestHistory = Array.isArray(result?.history)
        ? result.history : []
      root.suggestItems = Array.isArray(result?.items)
        ? result.items : []
    }, function() { })
  }

  function suggestionRemove(feedbackToken) {
    const tok = String(feedbackToken ?? "")
    if (tok === "") return
    root._call("suggestionRemove", { feedbackToken: tok }, function() {
      root.suggestHistory = root.suggestHistory.filter(function(h) {
        return String(h?.feedbackToken ?? "") !== tok
      })
    }, function() { })
  }

  function submitSuggestion(query) {
    root.editSearchQuery(String(query ?? ""))
    root.runSearch(true)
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

  function loadSettings() {
    root._call("settingsGet", {}, function(result) {
      const value = result && result.settings && typeof result.settings === "object"
        ? result.settings : result
      root.settings = value && typeof value === "object" ? value : ({})
      root.settingsErrorText = ""
      root._settingErrors = ({})
    }, function() { })
  }

  // One settingsSet per call, confirmed-state only: local settings
  // are written solely from the successful reply, so a refusal
  // leaves every surface bound to the previous value (lock icon
  // included) exactly as it was. Callers that pass onDone own the
  // refusal inline (the settings card reads settingError(key) and
  // resets its fields from the callback); callers without one keep
  // the window banner line via settingsErrorText.
  function setSetting(key, value, onDone) {
    const name = String(key ?? "")
    const settle = function(result, error) {
      if (typeof onDone === "function") onDone(result, error)
    }
    if (name === "" || root._settingBusy[name] === true) {
      settle(null, { code: "invalid-argument",
                     message: "That setting is already being saved." })
      return
    }
    const busy = Object.assign({}, root._settingBusy)
    busy[name] = true
    root._settingBusy = busy
    const clearBusy = function() {
      const next = Object.assign({}, root._settingBusy)
      delete next[name]
      root._settingBusy = next
    }
    root._call("settingsSet", { key: name, value: value },
      function(result) {
        clearBusy()
        const errors = Object.assign({}, root._settingErrors)
        delete errors[name]
        root._settingErrors = errors
        const next = Object.assign({}, root.settings)
        next[name] = value
        if (result && typeof result === "object" && result.settings
            && typeof result.settings === "object")
          root.settings = Object.assign(next, result.settings)
        else
          root.settings = next
        root.settingsErrorText = ""
        settle(result ?? ({}), null)
      }, function(error) {
        clearBusy()
        const message = error !== null && error !== undefined
          && error.message ? String(error.message) : ""
        const errors = Object.assign({}, root._settingErrors)
        errors[name] = message !== "" ? message : "Couldn't save setting"
        root._settingErrors = errors
        if (typeof onDone !== "function") {
          root.settingsErrorText = message !== ""
            ? "Couldn't save setting: " + message : "Couldn't save setting"
        }
        settle(null, error)
      })
  }

  // Crossfade seconds (0 = off; the backend keeps 0.1s precision
  // and rejects anything outside 0..12, which lands in
  // settingError("crossfadeSec") for the row's inline line).
  function setCrossfade(sec) {
    const raw = Number(sec)
    const value = Math.round(Math.max(0, Math.min(12, raw)) * 10) / 10
    root.setSetting("crossfadeSec", value, function() { })
  }

  function loadDiagnostics() {
    root.diagnosticsLoading = true
    root._call("diagnostics", {},
      function(result) {
        root.diagnosticsLoading = false
        const data = result && typeof result === "object"
          && result.diagnostics && typeof result.diagnostics === "object"
          ? result.diagnostics : result
        root.diagnosticsData = data && typeof data === "object" ? data : ({})
        if (result && typeof result.text === "string" && result.text !== "")
          root.diagnosticsText = result.text
        else
          root.diagnosticsText = JSON.stringify(
            root.diagnosticsData ?? ({}), null, 2)
      },
      function(error) {
        root.diagnosticsLoading = false
        root._fail(error)
      })
  }

  function clearCache(onDone) {
    if (root.cacheClearBusy) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument",
                       message: "The cache is already being cleared." })
      return
    }
    root.cacheClearBusy = true
    root._call("cacheClear", {}, function(result) {
      root.cacheClearBusy = false
      root._artworkIncoming = ({})
      root._publishArtworkPaths(({}))
      root._artworkOrder = []
      root._artworkPending = ({})
      root._artworkFailed = ({})
      BoundedCache.clear(root._artworkInvalidated)
      artworkRetryTimer.stop()
      root._cacheForgetAll()
      root.notify("Cache cleared")
      // The usage labels read diagnostics; refresh them so the
      // cleared size lands instead of the pre-clear figure.
      root.loadDiagnostics()
      if (typeof onDone === "function") onDone(result ?? ({}), null)
    }, function(error) {
      root.cacheClearBusy = false
      if (typeof onDone === "function") onDone(null, error)
      else root._fail(error)
    })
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
