pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Host 1.0
import "../Vibranium/Common/Ui/NowPlaying.js" as NP
import "../Vibranium/Common/Core/collections/BoundedCache.js" as BoundedCache

// The MPD Player controller: the single owner between the native backend's
// snapshots and what the window shows.
//
// - Persisted intent (connection settings, panel toggles, the library
// tab) lives in the ShellState `mpdPlayer` section and is written
// through here. The open view is deliberately not persisted: the
// player always launches on Home.
// - External facts (status, current song, outputs, stats) are wholesale
// replacements from backend `changed` events; nothing derives a second
// copy that could drift.
// - The displayed position is anchored on each snapshot's `elapsed` and
// advanced by a local clock, exactly the Now Playing island's rule.
// - Lyrics resolve in the backend (embedded first, then the API) and are
// seeded into the shared NowPlaying cache, so the shared LyricsPane
// renders them without re-asking; the pane's own LRCLIB fetch stays as
// the fallback for a sheet opened before the backend answered.
//
// The backend session lives and dies with this controller, i.e. with the
// window: playback itself is the daemon's, so closing the window discards
// nothing but this view of it.
Item {
  id: root

  // The attached MpdPlayerWindow content (null until the facade's surface
  // has compiled and created it).
  readonly property var window: root.app !== null && root.app !== undefined ? root.app.contentView : null
  property var app: null

  // --- persisted settings ---------------------------------------------------
  property var settings: ({
    host: "",
    port: 0,
    socketPath: "",
    password: "",
    timeoutMs: 0,
    musicDirectory: "",
    lyricsSource: "embedded-first",
    artworkMode: "mpd-first",
    artistBanners: false,
    fanartApiKey: "",

    libraryMode: "tracks",
    showRightPanel: true,
    rightPanelWidth: 320,
    sidebarLocked: false,
    sortKey: "",
    sortAsc: true
  })

  property bool _sessionInitialized: false

  function _initializeSession() {
    if (root._sessionInitialized) return
    root._sessionInitialized = true
    root._loadSettings()
    // The settings load above must land before the backend's
    // ready edge configures it; the singleton backend may already
    // be running from an earlier controller, so configure
    // explicitly when it already is.
    backend.startSession()
    if (backend.ready === true)
      backend.configure(root.settings,
        function(result) {
          root.connectionInfo = result
          root._enterView(root.view)
        },
        function() { })
  }

  function _loadSettings() {
    let saved = null
    try { saved = ShellState.section("mpdPlayer") } catch (e) { saved = null }
    if (saved === null || saved === undefined || typeof saved !== "object") return
    const merged = Object.assign({}, root.settings)
    const keys = ["host", "port", "socketPath", "password", "timeoutMs",
      "musicDirectory", "lyricsSource", "artworkMode", "artistBanners", "fanartApiKey",
      "libraryMode",
      "showRightPanel", "rightPanelWidth", "sidebarLocked", "sortKey", "sortAsc"]
    for (let i = 0; i < keys.length; i++) {
      const key = keys[i]
      if (saved[key] !== undefined) merged[key] = saved[key]
    }
    // Migrations: our own first-run defaults (localhost:6600, expanded
    // sidebar) were persisted over the user's mpd.conf before auto-discovery
    // existed; hand those exact values back to auto instead of freezing them.
    if (merged.host === "localhost" && Number(merged.port) === 6600
        && String(merged.socketPath ?? "") === "" && String(merged.password ?? "") === "") {
      merged.host = ""
      merged.port = 0
    }
    if (merged.sidebarLocked === undefined && saved.sidebarExpanded !== undefined)
      merged.sidebarLocked = saved.sidebarExpanded !== true
    root.settings = merged
    root.sortKey = String(merged.sortKey ?? "")
    root.sortAsc = merged.sortAsc !== false
    // The launch tab is never restored: the player always opens on Home.
    if (["tracks", "albums", "artists", "genres"].indexOf(String(merged.libraryMode)) >= 0)
      root.libraryMode = String(merged.libraryMode)
  }

  function _persistSettings(immediate) {
    if (immediate === true) {
      prefsClock.stop()
      root._writeSettings()
      return
    }
    prefsClock.restart()
  }

  function _writeSettings() {
    try {
      ShellState.updateSection("mpdPlayer", root.settings)
    } catch (e) { }
  }

  function setSetting(key, value) {
    const next = Object.assign({}, root.settings)
    next[key] = value
    root.settings = next
    root._persistSettings()
  }

  // Applying connection/preference settings: persist now, then hand the
  // whole block to the backend, which reconnects only if the connection
  // fields actually changed.
  property var connectionInfo: ({})

  // The one write path for a whole settings block (the settings page's
  // connection draft): merge onto the current block, replace the object
  // so bindings notify, then apply through here.
  function applySettingsPatch(patch) {
    root.settings = Object.assign({}, root.settings, patch ?? {})
    root.applySettings()
  }

  function applySettings() {
    root._persistSettings(true)
    backend.configure(root.settings,
      function(result) {
        root.connectionInfo = result
        root._enterView(root.view)
      },
      function(error) { root._fail(error) })
    if (root.lyricsVisible) root._resetLyrics()
    if (root.settings.artistBanners !== true) root.releaseArtistBanner()
  }

  Timer {
    id: prefsClock
    interval: 250
    repeat: false
    onTriggered: root._writeSettings()
  }

  // --- backend session --------------------------------------------------------
  // The backend client is a singleton (as in the shell facade): the
  // controller binds it here instead of constructing a child.
  readonly property var backend: MpdPlayerBackend

  property Connections backendEvents: Connections {
    target: backend
    function onReadyChanged() {
      if (backend.ready)
        backend.configure(root.settings,
          function(result) {
            root.connectionInfo = result
            // Startup gate: initial data acquisition begins only now that
            // the backend is configured (queueing loads before configure
            // used to flush them into an unconfigured backend to fail).
            root._enterView(root.view)
          },
          function() { })
    }
    function onSnapshotChanged(snapshot, subsystems) {
      root._onSnapshot(snapshot, subsystems ?? [])
    }
    function onMpdMessage(channel, text) {
      root.notify(channel !== "" ? channel + ": " + text : text)
    }
    function onLibraryChanged(status) {
      root._onLibrary(status)
    }
  }

  // --- library index ---------------------------------------------------------
  // The backend keeps an in-memory index of the MPD database (rebuilt on
  // connect and on `database` idle, see native ARCHITECTURE "Library
  // index"). Search, entity lists, sorting and collections are served
  // from it in ~1 ms; until it is ready the same commands fall back to
  // MPD with identical reply shapes. A new revision refreshes whatever
  // library-derived data is loaded, and retires cached collections.
  property var libraryStatus: ({ ready: false, building: false, revision: 0 })
  readonly property bool libraryIndexed: root.libraryStatus.ready === true
  property double _libraryRevision: 0

  function _onLibrary(status) {
    if (status === null || status === undefined) return
    root.libraryStatus = status
    const revision = Number(status.revision ?? 0)
    if (status.ready !== true || revision === root._libraryRevision) return
    const first = root._libraryRevision === 0
    root._libraryRevision = revision
    BoundedCache.clear(root._collectionCache)
    root._libraryStale = true
    root._listsLoadedFlags = ({})
    // Re-read what is on screen from the fresh index. The first commit
    // after launch also upgrades lists that were answered by the MPD
    // fallback (e.g. album artists, server-side sort and totals).
    if (first || root.view === "home" || root.view === "library") root._enterView(root.view)
    if (root.view === "search" && String(root.searchQuery ?? "").trim() !== "") root.runSearch()
    if (root.view === "collection" && root._collectionRequest !== null) root._reopenCollection()
  }

  function _fail(error) {
    const message = error && error.message ? String(error.message) : "MPD request failed"
    root.notify(message)
  }

  // --- snapshot facts ---------------------------------------------------------
  property bool connected: false
  property string serverVersion: ""
  property string connectionError: ""
  property var status: ({})
  property var currentSong: null
  property var nextSong: null
  property var outputs: []
  property var stats: ({})

  readonly property string playState: root.status ? String(root.status.state ?? "") : ""
  readonly property bool isPlaying: root.playState === "play"
  readonly property bool isPaused: root.playState === "pause"
  readonly property real durationSec: root._songDuration(root.currentSong)
  readonly property real volume: Number(root.status ? root.status.volume : -1)
  readonly property string currentTitle: root.displayTitle(root.currentSong)
  readonly property string currentArtist: root.songArtist(root.currentSong)

  // --- shared music adapter surface (qs.common.music) --------------------------
  // Normalized current track for the shared components; toTrack is
  // defined with the queue contract below.
  readonly property var currentTrack: root.toTrack(root.currentSong)
  readonly property bool backendReady: root.connected
  readonly property bool canPlay: root.connected && root.currentSong !== null
  readonly property bool idleEmpty: root.currentSong === null
  readonly property bool seekable: root.connected && root.durationSec > 0
  readonly property real bufferedEndSec: root.durationSec
  readonly property bool playbackBusy: false
  readonly property bool wantPlay: root.isPlaying
  readonly property bool shuffle: root.status?.random === true
  readonly property string repeat: String(root.status?.singleMode ?? "off") !== "off"
    ? "one" : (root.status?.repeat === true ? "all" : "off")
  readonly property real volume01: root.volume >= 0
    ? Math.min(1, root.volume / 100) : 0
  readonly property bool liked: false
  readonly property bool disliked: false
  readonly property bool likedKnown: false
  readonly property bool dislikedKnown: false
  readonly property bool accountWrites: false
  readonly property string signInRequiredReason: ""
  readonly property bool offline: false
  readonly property string contextArtistId: ""
  readonly property string playbackErrorText: ""
  readonly property bool errorRetryable: false
  readonly property bool canConfirmContent: false
  // Capabilities: local playback has no like/download/plays surface,
  // so the shared rows and bar hide those lanes entirely.
  readonly property bool canLike: false
  readonly property bool canDislike: false
  readonly property bool canDownload: false
  readonly property bool hasPlays: false
  readonly property bool canEditPlaylist: false
  // MPD exposes its own mixer volume; only adapters that set this
  // capability show the shared bar's volume controls.
  readonly property bool volumeControl: true

  property real _elapsedBase: 0
  property real _positionStamp: 0
  property int _tick: 0
  // One clock: the snapshot anchors elapsed, the 250ms tick only re-reads
  // the anchor. `root._tick` is read so the binding re-evaluates per tick.
  readonly property real position: {
    const tick = root._tick
    void tick
    if (!root.isPlaying) return root._elapsedBase
    const advanced = root._elapsedBase + (Date.now() - root._positionStamp) / 1000
    return root.durationSec > 0 ? Math.min(advanced, root.durationSec) : advanced
  }

  Timer {
    id: positionClock
    interval: 250
    repeat: true
    running: root.isPlaying
    onTriggered: root._tick++
  }

  property string _currentFile: ""
  property bool _libraryStale: true

  property var _revs: ({})

  function _onSnapshot(snapshot, subsystems) {
    if (snapshot === null || snapshot === undefined || typeof snapshot !== "object") return
    const wasConnected = root.connected
    root.connected = snapshot.connected === true
    root.serverVersion = String(snapshot.serverVersion ?? "")
    root.connectionError = String(snapshot.error ?? "")
    if (!root.connected) {
      root.status = ({})
      root.currentSong = null
      root.nextSong = null
      root._revs = ({})
      if (root._currentFile !== "") {
        root._currentFile = ""
        root._resetLyrics()
      }
      return
    }
    if (!wasConnected) {
      // Reconnect/endpoint change: transient artwork failures are retryable again.
      root._artFailed = ({})
      root._queueVersion = -1
      root._queueLength = -1
    }
    // Fragment revisions: replace only what actually changed so unrelated
    // consumers (and the position anchor) are not disturbed.
    const revs = snapshot.revs ?? ({})
    const statusChanged = Number(revs.status ?? 1) !== Number(root._revs.status ?? 0)
    const songChanged = Number(revs.currentSong ?? 1) !== Number(root._revs.currentSong ?? 0)
    if (statusChanged) root.status = snapshot.status ?? ({})
    if (songChanged) root.currentSong = snapshot.currentSong ?? null
    if (Number(revs.nextSong ?? 1) !== Number(root._revs.nextSong ?? 0))
      root.nextSong = snapshot.nextSong ?? null
    if (Number(revs.outputs ?? 1) !== Number(root._revs.outputs ?? 0))
      root.outputs = snapshot.outputs ?? []
    if (Number(revs.stats ?? 1) !== Number(root._revs.stats ?? 0))
      root.stats = snapshot.stats ?? ({})
    root._revs = revs
    const dbStamp = Number(root.stats.dbUpdate ?? 0) || 0
    if (root.databaseUpdating && dbStamp > 0 && dbStamp !== root._dbUpdateStamp) {
      root.databaseUpdating = false
      root.notify(root.databaseRescan ? "Database rescanned" : "Database updated")
    }
    if (dbStamp > 0) root._dbUpdateStamp = dbStamp
    if (statusChanged || songChanged) {
      root._elapsedBase = Number(root.status.elapsed ?? 0) || 0
      root._positionStamp = Date.now()
    }
    const file = root.currentSong ? String(root.currentSong.file ?? "") : ""
    if (file !== root._currentFile) {
      root._currentFile = file
      root._resetLyrics()
      if (root.view === "home") root.loadRecentlyPlayed()
    }
    if (subsystems.indexOf("playlist") >= 0) {
      root._queueStale = true
      if (root.queueVisible) root.loadQueue()
    }
    if (subsystems.indexOf("database") >= 0 || subsystems.indexOf("update") >= 0
        || subsystems.indexOf("stored_playlist") >= 0) {
      // With an index, the backend rebuilds on `database` and its
      // `library` event (see _onLibrary) is the freshness edge; reloading
      // here would read the pre-rebuild index and then read again.
      if (!root.libraryIndexed) {
        root._libraryStale = true
        root._listsLoadedFlags = ({})
      }
      root.loadPlaylists()
    }
  }

  // --- song field helpers -------------------------------------------------------
  function songTag(song, key, fallback) {
    if (song === null || song === undefined || typeof song !== "object") return fallback ?? ""
    const value = song[key]
    if (Array.isArray(value)) {
      for (let i = 0; i < value.length; i++) {
        if (value[i] !== "" && value[i] !== null && value[i] !== undefined)
          return String(value[i])
      }
      return fallback ?? ""
    }
    return value === undefined || value === null || value === ""
      ? (fallback ?? "") : String(value)
  }

  function displayTitle(song) {
    const title = root.songTag(song, "title", "")
    if (title !== "") return title
    const file = root.songTag(song, "file", "")
    if (file === "") return ""
    const base = file.split("/").pop()
    return base.replace(/\.[^.]*$/, "")
  }

  function songArtist(song) {
    const artist = root.songTag(song, "artist", "")
    return artist !== "" ? artist : root.songTag(song, "albumArtist", "")
  }

  // Every credited artist as its own entry: the backend packs repeated
  // artist tags as an array; a single comma-joined tag splits on ", ".
  // Display joins these back with ", "; navigation uses them singly.
  function songArtists(song) {
    if (song === null || song === undefined || typeof song !== "object") return []
    let raw = song.artist
    if (raw === undefined || raw === null || raw === "") raw = song.albumArtist
    if (Array.isArray(raw))
      return raw.map(function(v) { return String(v) }).filter(function(v) { return v !== "" })
    if (typeof raw === "string" && raw !== "")
      return raw.split(", ").map(function(v) { return v.trim() })
        .filter(function(v) { return v !== "" })
    return []
  }

  function songAlbum(song) {
    return root.songTag(song, "album", "")
  }

  function _songDuration(song) {
    if (song === null || song === undefined) return Number(root.status.duration ?? 0) || 0
    const duration = Number(song.duration ?? 0)
    return duration > 0 ? duration : (Number(root.status.duration ?? 0) || 0)
  }

  function fmtTime(seconds) {
    return NP.fmtTime(seconds)
  }

  // --- sorting -----------------------------------------------------------------------
  // Display-only ordering for the details lists: the server order stays in
  // the source arrays (queue positions and ids keep meaning what the
  // daemon thinks they mean), these projections reorder for the eye.
  property string sortKey: ""
  property bool sortAsc: true

  function setSort(key) {
    if (root.sortKey === key) root.sortAsc = !root.sortAsc
    else {
      root.sortKey = key
      root.sortAsc = true
    }
    root.setSetting("sortKey", root.sortKey)
    root.setSetting("sortAsc", root.sortAsc)
    // Index-backed lists re-read in the new order (the backend sorts the
    // whole result set, not just the loaded window); others re-project.
    if (root.libraryIndexed) {
      if (root.tracksLoaded) root.loadLibraryTracks(true)
      if (root.searchDone && !root.searchEntityMode) root.runSearch()
      if (root.libraryTrackSearchDone) root.runLibraryTrackSearch()
    }
  }

  // Backend sort arguments for the current display order. "pos" (queue
  // order) and unknown keys are display-only and stay client-side.
  readonly property string _sortSig: root.sortKey === "" ? "" : root.sortKey + "|" + (root.sortAsc ? "asc" : "desc")
  readonly property bool _serverSortable: ["title", "artist", "album", "duration"].indexOf(root.sortKey) >= 0
  function _sortArgs(args) {
    if (root._serverSortable) {
      args.sort = root.sortKey
      args.desc = !root.sortAsc
    }
    return args
  }
  // A list is already in display order when the backend sorted it with
  // the current signature (or no sort is active).
  function _displayOrder(list, sortedSig) {
    if (root._sortSig === "" || sortedSig === root._sortSig) return list ?? []
    return root._sorted(list)
  }
  function _sigFor(result) {
    return result && result.sorted === true ? root._sortSig : ""
  }

  function _sortValue(song, key) {
    if (key === "duration") return Number(song.duration ?? song.time ?? 0) || 0
    if (key === "pos") return Number(song.pos ?? 0) || 0
    if (key === "artist") return root.songArtist(song).toLowerCase()
    if (key === "album") return root.songAlbum(song).toLowerCase()
    return root.displayTitle(song).toLowerCase()
  }

  function _sorted(list) {
    const source = list ?? []
    if (root.sortKey === "" || source.length < 2) return source
    const arr = source.slice()
    const key = root.sortKey
    const dir = root.sortAsc ? 1 : -1
    const decorated = arr.map(function(song, i) { return { song: song, i: i } })
    decorated.sort(function(a, b) {
      const va = root._sortValue(a.song, key)
      const vb = root._sortValue(b.song, key)
      let cmp = 0
      if (typeof va === "number" && typeof vb === "number") cmp = va - vb
      else cmp = String(va).localeCompare(String(vb))
      return cmp !== 0 ? dir * cmp : a.i - b.i
    })
    return decorated.map(function(d) { return d.song })
  }

  readonly property var displaySearchResults: root._displayOrder(root.searchResults, root._searchSortedSig)
  readonly property var displayLibraryTracks: root._displayOrder(root.libraryTracks, root._tracksSortedSig)
  readonly property var displayCollectionSongs: root._sorted(root.collectionSongs)
  readonly property var displayTrackSearchResults: root._displayOrder(root.libraryTrackResults, root._libTrackSortedSig)

  // Incremental ListModel mirrors of the display lists: the source
  // arrays are replaced wholesale per page (concat), which would
  // reset every delegate and lose scroll if bound directly. The
  // mirror diffs by song identity (common prefix/suffix) so appends
  // land as single-row inserts and existing delegates keep their
  // identity, scroll offset and artwork demand.
  function _songKey(song) {
    if (song === null || song === undefined || typeof song !== "object")
      return ""
    return String(song.file ?? "") + "|" + String(song.id ?? "")
  }

  function _mirrorInto(model, prev, next) {
    const keyOf = root._songKey
    let lo = 0
    while (lo < prev.length && lo < next.length
        && keyOf(prev[lo]) === keyOf(next[lo])) lo++
    let hiPrev = prev.length - 1
    let hiNext = next.length - 1
    while (hiPrev >= lo && hiNext >= lo
        && keyOf(prev[hiPrev]) === keyOf(next[hiNext])) {
      hiPrev--
      hiNext--
    }
    for (let i = hiPrev; i >= lo; i--) {
      model.remove(i, 1)
      prev.splice(i, 1)
    }
    for (let i = lo; i <= hiNext; i++) {
      model.insert(i, { modelData: next[i] })
      prev.splice(i, 0, next[i])
    }
    for (let i = 0; i < next.length; i++) {
      if (prev[i] !== next[i]) {
        model.set(i, { modelData: next[i] })
        prev[i] = next[i]
      }
    }
    return prev
  }

  readonly property ListModel searchModel: searchListModel
  ListModel { id: searchListModel }
  property var _searchMirror: []
  onDisplaySearchResultsChanged: root._searchMirror = root._mirrorInto(
    searchListModel, root._searchMirror, root.displaySearchResults ?? [])

  readonly property ListModel libraryTracksModel: libraryTracksListModel
  ListModel { id: libraryTracksListModel }
  property var _libraryTracksMirror: []
  onDisplayLibraryTracksChanged: root._libraryTracksMirror = root._mirrorInto(
    libraryTracksListModel, root._libraryTracksMirror,
    root.displayLibraryTracks ?? [])

  readonly property ListModel libraryTrackSearchModel: libraryTrackSearchListModel
  ListModel { id: libraryTrackSearchListModel }
  property var _libraryTrackMirror: []
  onDisplayTrackSearchResultsChanged: root._libraryTrackMirror = root._mirrorInto(
    libraryTrackSearchListModel, root._libraryTrackMirror,
    root.displayTrackSearchResults ?? [])

  readonly property ListModel collectionModel: collectionListModel
  ListModel { id: collectionListModel }
  property var _collectionMirror: []
  onDisplayCollectionSongsChanged: root._collectionMirror = root._mirrorInto(
    collectionListModel, root._collectionMirror,
    root.displayCollectionSongs ?? [])
  property string _searchSortedSig: ""
  property string _tracksSortedSig: ""
  property string _libTrackSortedSig: ""

  // Recently added, for Home: the database `Added` stamp the server sends
  // with every song record, newest first.
  property var _recentTracks: []

  readonly property var recentTracks: root._recentTracks

  // Recently played (backend-tracked play starts; empty until the
  // backend has observed playback in this or a previous session).
  property var recentlyPlayed: []

  function loadRecentlyPlayed() {
    backend.requestOwned("recentlyPlayed", { limit: 8, replaceKey: "recentPlayed" },
      function(result) { root.recentlyPlayed = result.songs ?? [] },
      function() { }, "recentPlayed")
  }

  // Artist banner (fanart.tv via backend; only while enabled and only
  // for the active Artist collection). Empty string = existing header.
  property string artistBannerUrl: ""
  property int _bannerGen: 0

  function loadArtistBanner() {
    if (root.settings.artistBanners !== true || root.collectionSubtitle !== "Artist") {
      root.artistBannerUrl = ""
      return
    }
    const generation = ++root._bannerGen
    let mbid = ""
    const first = root.collectionSongs && root.collectionSongs.length > 0
      ? root.collectionSongs[0] : null
    if (first)
      mbid = String(root.songTag(first, "musicbrainzArtistid", "")
                    || root.songTag(first, "musicbrainzArtistId", ""))
    backend.requestOwned("artistBanner",
      { artist: root.collectionTitle, mbid: mbid, edge: 1600, priority: true,
        requestKey: "banner:current", replaceKey: "banner:current" },
      function(result) {
        if (generation !== root._bannerGen) return
        const path = String(result.thumbPath ?? result.path ?? "")
        root.artistBannerUrl = path === "" ? "" : Paths.toFileUrl(path)
      },
      function() {
        if (generation === root._bannerGen) root.artistBannerUrl = ""
      }, "banner:current")
  }

  function releaseArtistBanner() {
    root._bannerGen++
    root.artistBannerUrl = ""
    backend.releaseOwner("banner:current")
  }

  function loadRecentTracks() {
    backend.requestOwned("recentTracks", { limit: 8, replaceKey: "recent" },
      function(result) {
        const songs = result.songs ?? []
        if (result.sorted === true) {
          root._recentTracks = songs
        } else {
          const arr = songs.slice()
          arr.sort(function(a, b) {
            const ta = Date.parse(String(a.added ?? "")) || 0
            const tb = Date.parse(String(b.added ?? "")) || 0
            return tb - ta
          })
          root._recentTracks = arr.slice(0, 8)
        }
      },
      function(error) {
        const arr = (root.libraryTracks ?? []).slice()
        arr.sort(function(a, b) {
          const ta = Date.parse(String(a.added ?? "")) || 0
          const tb = Date.parse(String(b.added ?? "")) || 0
          return tb - ta
        })
        root._recentTracks = arr.slice(0, 8)
      }, "recent")
  }

  // --- transport and options ----------------------------------------------------
  function togglePlay() {
    root._request("pause", { mode: "toggle" })
  }

  function play() { root._request("play", {}) }
  function pausePlayback() { root._request("pause", { mode: "pause" }) }
  function stopPlayback() { root._request("stop", {}) }
  function nextTrack() { root._request("next", {}) }
  function previousTrack() { root._request("previous", {}) }

  property real _seekPendingValue: -1
  property bool _seekInFlight: false

  function seekTo(seconds) {
    const level = Math.max(0, Number(seconds) || 0)
    if (root._seekInFlight) {
      root._seekPendingValue = level
      return
    }
    root._seekInFlight = true
    root._seekPendingValue = -1
    backend.request("seekCur", { seconds: level },
      function() {
        root._seekInFlight = false
        if (root._seekPendingValue >= 0 && root._seekPendingValue !== level)
          root.seekTo(root._seekPendingValue)
      },
      function(error) {
        root._seekInFlight = false
        root._fail(error)
      })
  }

  property int _volumePendingValue: -1
  property bool _volumeInFlight: false

  function setVolume(value) {
    const level = Math.max(0, Math.min(100, Math.round(Number(value) || 0)))
    if (root._volumeInFlight) {
      root._volumePendingValue = level
      return
    }
    root._volumeInFlight = true
    root._volumePendingValue = -1
    backend.request("setVolume", { volume: level },
      function() {
        root._volumeInFlight = false
        if (root._volumePendingValue >= 0 && root._volumePendingValue !== level)
          root.setVolume(root._volumePendingValue)
      },
      function(error) {
        root._volumeInFlight = false
        root._fail(error)
      })
  }

  property int _volumeBeforeMute: -1

  // MPD has no mute: zero is silence, and a click restores the level it
  // silenced (50 when nothing was ever silenced), the volume rows' rule.
  function toggleMute() {
    if (!root.connected || root.volume < 0) return
    if (root.volume > 0) {
      root._volumeBeforeMute = root.volume
      root.setVolume(0)
    } else {
      root.setVolume(root._volumeBeforeMute > 0 ? root._volumeBeforeMute : 50)
    }
  }

  function adjustVolume(delta) {
    if (!root.connected || root.volume < 0) return
    root.setVolume(root.volume + Math.round(Number(delta) || 0))
  }

  function setRepeat(on) { root._request("setRepeat", { on: on === true }) }
  function setRandom(on) { root._request("setRandom", { on: on === true }) }
  function setSingleMode(mode) { root._request("setSingle", { mode: mode }) }

  // Shared-bar intents over the same setters: shuffle toggles the
  // random flag; repeat cycles off -> all -> one -> off.
  function toggleShuffle() {
    if (root.connected) root.setRandom(root.status?.random !== true)
  }

  function cycleRepeat() {
    const single = String(root.status?.singleMode ?? "off") !== "off"
    const repeating = root.status?.repeat === true
    if (single) {
      root.setSingleMode("off")
      if (repeating) root.setRepeat(false)
    } else if (repeating) {
      root.setSingleMode("on")
    } else {
      root.setRepeat(true)
    }
  }

  function setVolume01(value01) {
    const level = Math.max(0, Math.min(1, Number(value01) || 0))
    root.setVolume(Math.round(level * 100))
  }

  // Details-list column contract for the shared TrackRow /
  // DetailsHeader (same derivation rule as YT Music: a column exists
  // iff some track carries the fact; secondary columns hide at
  // <=900px). Raw local songs carry duration/date instead of the
  // normalized durationSec/year, so both shapes read here.
  readonly property int detailsNumW: 28
  readonly property int detailsThumbW: 40
  readonly property int detailsAlbumW: 170
  readonly property int detailsDurationW: 64
  readonly property int detailsButtonsW: 68
  readonly property int detailsStreamsW: 84
  readonly property int detailsYearW: 52

  function trackColumns(tracks, rowWidth) {
    const cols = { album: false, year: false, streams: false, duration: false }
    const list = tracks !== null && tracks !== undefined
      && typeof tracks.length === "number" ? tracks : []
    for (let i = 0; i < list.length; i++) {
      const t = list[i] ?? {}
      const song = t.song ?? t
      if (String(t.album ?? song.album ?? "") !== "") cols.album = true
      const year = Number(t.year ?? 0) > 0 ? Number(t.year)
        : Number(String(song.date ?? "").slice(0, 4)) || 0
      if (year > 0) cols.year = true
      const dur = Number(t.durationSec ?? song.duration ?? song.time ?? 0) || 0
      if (dur > 0) cols.duration = true
      if (cols.album && cols.year && cols.duration) break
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
    let used = 16 + root.detailsNumW + root.detailsThumbW
      + root.detailsButtonsW + 12 * 4 + Math.max(0, Number(extraW) || 0)
    if (cols.album === true) used += 12 + root.detailsAlbumW
    if (cols.year === true) used += 12 + root.detailsYearW
    if (cols.streams === true) used += 12 + root.detailsStreamsW
    if (cols.duration === true) used += 12 + root.detailsDurationW
    return Math.max(80, w - used)
  }
  function setConsumeMode(mode) { root._request("setConsume", { mode: mode }) }
  function setCrossfade(seconds) {
    root._request("setCrossfade", { seconds: Math.round(Number(seconds) || 0) })
  }
  function setMixRampDb(db) { root._request("setMixRampDb", { db: Number(db) || 0 }) }
  function setMixRampDelay(seconds) {
    root._request("setMixRampDelay", { seconds: Number(seconds) || 0 })
  }
  function setReplayGainMode(mode) { root._request("setReplayGainMode", { mode: mode }) }
  function setReplayGainPreamp(db) { root._request("setReplayGainPreamp", { db: Number(db) || 0 }) }
  function setReplayGainMissingPreamp(db) {
    root._request("setReplayGainMissingPreamp", { db: Number(db) || 0 })
  }

  function cycleSingle() {
    const mode = String(root.status.singleMode ?? "off")
    root.setSingleMode(mode === "off" ? "on" : mode === "on" ? "oneshot" : "off")
  }

  function cycleConsume() {
    const mode = String(root.status.consumeMode ?? "off")
    root.setConsumeMode(mode === "off" ? "on" : mode === "on" ? "oneshot" : "off")
  }

  function disconnectServer() {
    backend.disconnect()
  }

  function reconnectServer() {
    backend.forceReconnect(
      function() { root.notify("Reconnecting to MPD") },
      function(error) { root._fail(error) })
  }

  function _filterEscape(value) {
    return String(value).replace(/\\/g, "\\").replace(/'/g, "\'")
  }

  function _playFilterExpression(expression) {
    backend.request("searchAdd", { expression: expression },
      function(result) {
        const from = Number(result.from ?? -1)
        if (from < 0) { root._queueStale = true; return }
        backend.requestOwned("playlist", { offset: from, limit: 1, replaceKey: "queue" },
          function(page) {
            const songs = page.songs ?? []
            if (songs.length > 0 && songs[0].id !== undefined)
              root._request("playId", { songId: Number(songs[0].id) })
            root._queueStale = true
          },
          function(error) { root._fail(error) }, "queue")
      },
      function(error) {
        // Unsupported searchadd (capability): bounded paginated fallback.
        root._playFilterFallback(expression)
      })
  }

  function _playFilterFallback(expression) {
    const tagMatch = expression.match(/\((\w+) == '((?:[^'\\]|\\.)*)'\)/)
    if (!tagMatch) { root._queueStale = true; return }
    const tag = tagMatch[1]
    const query = tagMatch[2].replace(/\\'/g, "'").replace(/\\\\/g, "\\")
    let offset = 0
    let firstId = -1
    const page = function() {
      backend.request("find", { tag: tag, query: query, offset: offset, limit: 500 },
        function(result) {
          const songs = result.songs ?? []
          if (songs.length === 0) {
            if (firstId >= 0) root._request("playId", { songId: firstId })
            root._queueStale = true
            return
          }
          const uris = songs.map(function(sg) { return root.songTag(sg, "file", "") }).filter(function(u) { return u !== "" })
          if (uris.length === 0) return
          backend.request("addMany", { uris: uris, playFirst: firstId < 0 },
            function(r2) {
              if (firstId < 0) firstId = Number(r2.firstId ?? -1)
              offset += songs.length
              if (songs.length >= 500) page()
              else {
                if (firstId >= 0) root._request("playId", { songId: firstId })
                root._queueStale = true
              }
            },
            function(error) { root._fail(error) })
        },
        function(error) { root._fail(error) })
    }
    page()
  }

  function playAlbum(album) {
    if (album === "") return
    root._playFilterExpression("(album == '" + root._filterEscape(album) + "')")
  }

  function playArtist(artist) {
    if (artist === "") return
    root._playFilterExpression("(artist == '" + root._filterEscape(artist) + "')")
  }

  function _request(command, args) {
    return backend.request(command, args, function() {}, function(error) { root._fail(error) })
  }

  // --- queue ----------------------------------------------------------------------
  property var queueSongs: []

  property bool queueLoaded: false
  property bool queueLoading: false
  property bool _queueStale: true
  property int _queueGeneration: 0

  // The window sets this while the panel carrying the queue list is
  // shown; idle playlist changes then keep it live.
  property bool queueVisible: false

  // The window sets this while the panel toggle is on but the window is
  // too narrow to show the panel: the toggle stays preserved but disabled.
  property bool panelForcedHidden: false

  function ensureQueue() {
    if (root.queueVisible && (root._queueStale || !root.queueLoaded)) root.loadQueue()
  }

  // The window reports panel/peek visibility through these actions: the
  // fact is the window's, the loading consequence is the controller's.
  function noteQueueVisible(visible) {
    root.queueVisible = visible === true
    root.queuePanelOpen = root.queueVisible
    if (root.queueVisible) root.ensureQueue()
  }

  function setPanelForcedHidden(forced) {
    root.panelForcedHidden = forced === true
  }

  // --- shared queue-panel contract (same surface as YtMusicController) --------
  // queueEntries: [{entryId, track, queueIndex}] where entryId is the MPD
  // song id (string), queueIndex the queue position and track the
  // normalized row (see toTrack). Derived from queueSongs, the one
  // authoritative resident window.
  readonly property var queueEntries: (root.queueSongs ?? []).map(function(song, i) {
    return {
      entryId: String(song.id ?? ""),
      queueIndex: Number(song.pos ?? i),
      track: root.toTrack(song)
    }
  })
  readonly property int queueLength: root._queueLength >= 0 ? root._queueLength
    : Number(root.status?.playlistlength ?? root.queueSongs.length)
  readonly property bool queueHasMore: root.queueSongs.length < root.queueLength
    && root.queueSongs.length < 10000
  readonly property string currentEntryId: root.currentSong && root.currentSong.id !== undefined
    ? String(root.currentSong.id) : ""
  property bool queuePanelOpen: false
  readonly property bool queuePanelPref: root.settings.showRightPanel === true
  readonly property int queuePanelWidthSetting: {
    const w = Number(root.settings.rightPanelWidth) || 360
    return Math.max(320, Math.min(560, w))
  }

  function toggleQueuePanel() { root.setSetting("showRightPanel", !root.queuePanelPref) }
  function closeQueuePanel() { if (root.queuePanelPref) root.setSetting("showRightPanel", false) }

  // Normalized track row shared with the YT Music surfaces: the fields a
  // shared TrackRow reads, plus `song` (the raw MPD record) for
  // MPD-specific actions. `id` is the file URI (stable library identity).
  function toTrack(song) {
    if (song === null || song === undefined) return null
    const artists = root.songArtists(song)
    return {
      id: root.songTag(song, "file", ""),
      title: root.displayTitle(song),
      artist: artists.join(", "),
      artists: artists.map(function(name) { return { name: name } }),
      album: root.songAlbum(song),
      albumArtist: root.songTag(song, "albumArtist", ""),
      durationSec: root._songDuration(song),
      trackNumber: Number(String(song.track ?? "").split("/")[0]) || 0,
      year: Number(String(song.date ?? "").slice(0, 4)) || 0,
      songId: song.id !== undefined ? Number(song.id) : -1,
      pos: song.pos !== undefined ? Number(song.pos) : -1,
      local: true,
      song: song
    }
  }

  function playQueueEntry(entryId) {
    const id = Number(entryId)
    if (String(entryId ?? "") === "" || !(id >= 0)) return
    root._request("playId", { songId: id })
  }

  function removeQueueEntry(entryId) {
    const song = (root.queueSongs ?? []).find(function(s) { return String(s.id ?? "") === String(entryId ?? "") })
    if (song) root.removeQueueSong(song)
  }

  // toIndex: global queue position; localToIndex: slot in the resident
  // window (identical unless the window does not start at 0).
  function moveQueueEntry(entryId, toIndex, localToIndex) {
    const song = (root.queueSongs ?? []).find(function(s) { return String(s.id ?? "") === String(entryId ?? "") })
    if (song) root.moveQueueSongTo(song, Number(toIndex))
  }

  property int _queueVersion: -1
  property int _queueLength: -1
  property int _queueSyncRetry: 0

  function _statusQueueVersion() { return Number(root.status?.playlist ?? -1) }
  function _statusQueueLength() { return Number(root.status?.playlistlength ?? -1) }

  function loadQueue() {
    const version = root._statusQueueVersion()
    const length = root._statusQueueLength()
    // Unchanged version+length: nothing to do (own mutations re-enter via
    // the following snapshot's playlist wakeup).
    if (root.queueLoaded && version >= 0 && version === root._queueVersion
        && length === root._queueLength) {
      root._queueStale = false
      return
    }
    root._queueGeneration++
    const generation = root._queueGeneration
    const target = Math.min(10000, Math.max(300, root.queueSongs.length))
    root.queueLoading = true
    root._queueStale = false
    // Same length, version advanced, bounded window: incremental sync.
    if (root.queueLoaded && length >= 0 && length === root._queueLength
        && version > root._queueVersion && root.queueSongs.length <= 5000) {
      root._fetchQueueChanges(root._queueVersion, Math.min(root.queueSongs.length, 5000), generation)
      return
    }
    root._fetchQueueWindow(0, target, generation, -1)
  }

  function _fetchQueueChanges(baseVersion, windowSize, generation) {
    backend.requestOwned("playlistChanges",
      { version: baseVersion, offset: 0, limit: windowSize, replaceKey: "queue" },
      function(result) {
        if (generation !== root._queueGeneration) return
        const changed = result.songs ?? []
        const batchLength = Number(result.length ?? -1)
        if (batchLength !== root._queueLength) {
          // Length moved during the batch: data may not cover the window
          // consistently. Bounded retry via full window refetch, else
          // remain explicitly stale (version stays uncommitted).
          root.queueLoading = false
          root._queueRetryOrStale(generation)
          return
        }
        const next = root.queueSongs.slice()
        for (let i = 0; i < changed.length; i++) {
          const song = changed[i]
          const pos = Number(song.pos ?? -1)
          if (pos >= 0 && pos < next.length) next[pos] = song
        }
        root.queueSongs = next
        root.queueLoaded = true
        root.queueLoading = false
        // The batch's status+plchanges bracket: version and length were
        // read server-side in the same batch as the changes, so this
        // label never claims fresher data than was fetched.
        root._queueVersion = Number(result.version ?? baseVersion)
        root._queueLength = batchLength
        root._queueSyncRetry = 0
      },
      function(error) {
        if (generation !== root._queueGeneration) return
        // Unsupported/failing incremental sync: bounded window refetch.
        root._fetchQueueWindow(0, Math.max(300, root.queueSongs.length), generation, -1)
      }, "queue")
  }

  function _queueRetryOrStale(generation) {
    if (root._queueSyncRetry < 2 && root.queueVisible) {
      root._queueSyncRetry++
      root._queueStale = true
      root._invalidateQueueVersion()
      Qt.callLater(root.loadQueue)
    } else {
      root._queueVersion = -1
      root._queueLength = -1
      root._queueStale = true
      root.queueLoading = false
    }
  }

  property bool _queueCapped: false

  function loadMoreQueue() {
    if (root.queueSongs.length >= 10000) {
      if (!root._queueCapped) {
        root._queueCapped = true
        root.notify("10000 queue entries loaded — the panel window is bounded")
      }
      return
    }
    if (root.queueLoading || !root.queueHasMore) return
    root.queueLoading = true
    root._fetchQueueWindow(root.queueSongs.length, root.queueSongs.length + 500,
      root._queueGeneration, root._queueVersion)
  }

  // Force the next loadQueue past the version gate (own mutations whose
  // snapshot has not landed yet still converge via the playlist wakeup).
  function _invalidateQueueVersion() {
    root._queueVersion = -1
    root._queueLength = -1
  }

  // `queueWindow` reads status + playlistinfo in one server-side command
  // list (MPD never interleaves another client inside it), so its
  // version/length label exactly the rows returned: no verify read.
  // Pages after the first must carry the same version (`expectVersion`),
  // else the queue moved mid-paging and the window is refetched.
  function _fetchQueueWindow(offset, target, generation, expectVersion) {
    const limit = Math.min(5000, Math.max(1, target - offset))
    backend.requestOwned("queueWindow", { offset: offset, limit: limit, replaceKey: "queue" },
      function(result) {
        if (generation !== root._queueGeneration) return
        const version = Number(result.version ?? -1)
        if (offset > 0 && expectVersion >= 0 && version !== expectVersion) {
          root.queueLoading = false
          root._queueRetryOrStale(generation)
          return
        }
        const songs = result.songs ?? []
        root.queueSongs = offset === 0 ? songs : root.queueSongs.concat(songs)
        root._queueVersion = version
        root._queueLength = Number(result.length ?? root.queueSongs.length)
        if (songs.length >= limit && root.queueSongs.length < target
            && root.queueSongs.length < root._queueLength) {
          root._fetchQueueWindow(root.queueSongs.length, target, generation, version)
          return
        }
        root.queueLoaded = true
        root.queueLoading = false
        root._queueSyncRetry = 0
      },
      function(error) {
        if (generation !== root._queueGeneration) return
        root.queueLoading = false
        root._fail(error)
      }, "queue")
  }

  // Optimistic local edits: applied in the same frame as the gesture, then
  // reconciled by the playlist wakeup (version gate forced open). A
  // failed mutation reloads the window from the server.
  function _optimisticQueue(next) {
    root.queueSongs = next.map(function(song, i) {
      return Number(song.pos ?? -1) === i ? song : Object.assign({}, song, { pos: i })
    })
    root._invalidateQueueVersion()
  }

  function _queueMutationFailed(error) {
    root._invalidateQueueVersion()
    root._queueStale = true
    if (root.queueVisible) root.loadQueue()
    root._fail(error)
  }

  function playQueueSong(song) {
    if (song === null || song === undefined) return
    if (song.id !== undefined) root._request("playId", { songId: Number(song.id) })
    else if (song.pos !== undefined) root._request("playPos", { pos: Number(song.pos) })
  }

  function removeQueueSong(song) {
    if (song === null || song === undefined || song.id === undefined) return
    const id = Number(song.id)
    root._optimisticQueue((root.queueSongs ?? []).filter(function(s) { return Number(s.id) !== id }))
    backend.request("deleteId", { songId: id },
      function() { },
      function(error) { root._queueMutationFailed(error) })
  }

  function moveQueueSongTo(song, to) {
    if (song === null || song === undefined || song.id === undefined) return
    const from = Number(song.pos)
    const dest = Math.max(0, Math.round(Number(to) || 0))
    const length = Number(root.status.playlistlength ?? 0)
    if (dest === from || (length > 0 && dest >= length)) return
    const next = (root.queueSongs ?? []).slice()
    const at = next.findIndex(function(s) { return Number(s.id) === Number(song.id) })
    if (at >= 0 && dest < next.length) {
      const moved = next.splice(at, 1)[0]
      next.splice(dest, 0, moved)
      root._optimisticQueue(next)
    }
    backend.request("queueMove", { songId: Number(song.id), to: dest },
      function() { },
      function(error) { root._queueMutationFailed(error) })
  }

  function moveQueueSong(song, direction) {
    if (song === null || song === undefined || song.pos === undefined) return
    const to = Number(song.pos) + (Number(direction) < 0 ? -1 : 1)
    const length = Number(root.status.playlistlength ?? 0)
    if (to < 0 || (length > 0 && to >= length)) return
    root.moveQueueSongTo(song, to)
  }

  // Clears everything except the currently playing song (which keeps
  // playing uninterrupted); falls back to a full clear when stopped.
  // Clears everything except the currently playing song (which keeps
  // playing uninterrupted); a full clear when stopped. One backend
  // command (two range deletes server-side), never one request per entry.
  function clearQueue() {
    const current = root.currentSong
    const keep = current && root.playState !== "stop" && root.playState !== ""
    root._optimisticQueue(keep
      ? (root.queueSongs ?? []).filter(function(s) { return Number(s.id) === Number(current.id) })
      : [])
    backend.request("queueClear", { keepCurrent: keep === true },
      function() { root.notify("Queue cleared") },
      function(error) { root._queueMutationFailed(error) })
  }

  function shuffleQueue() {
    backend.request("shuffleQueue", {},
      function() { root._invalidateQueueVersion(); root.loadQueue(); root.notify("Queue shuffled") },
      function(error) { root._fail(error) })
  }

  function addToQueue(song) {
    const uri = root.songTag(song, "file", "")
    if (uri === "") return
    backend.request("add", { uri: uri },
      function() {
        root.notify("Added to queue")
        root._queueStale = true
        if (root.queueVisible) root.loadQueue()
      },
      function(error) { root._fail(error) })
  }

  function playSong(song) {
    const uri = root.songTag(song, "file", "")
    if (uri === "") return
    backend.request("addId", { uri: uri },
      function(result) {
        const id = Number(result.id ?? -1)
        if (id >= 0) root._request("playId", { songId: id })
        root._queueStale = true
      },
      function(error) { root._fail(error) })
  }

  function playNextSong(song) {
    const uri = root.songTag(song, "file", "")
    if (uri === "") return
    const currentId = root.currentSong ? Number(root.currentSong.id ?? -1) : -1
    const args = { uri: uri }
    if (currentId >= 0) args.afterId = currentId
    backend.request("insertId", args,
      function(result) {
        const id = Number(result.id ?? -1)
        root.notify("Will play next")
        root._queueStale = true
        void id
      },
      function(error) { root._fail(error) })
  }

  function playSongs(songs) {
    if (!songs || songs.length === 0) return
    const uris = []
    for (let i = 0; i < songs.length; i++) {
      const uri = root.songTag(songs[i], "file", "")
      if (uri !== "") uris.push(uri)
    }
    if (uris.length === 0) return
    backend.request("addMany", { uris: uris, playFirst: true },
      function(result) {
        const id = Number(result.firstId ?? -1)
        if (id >= 0) root._request("playId", { songId: id })
        root._queueStale = true
      },
      function(error) { root._fail(error) })
  }

  function addSongsToQueue(songs) {
    if (!songs || songs.length === 0) return
    const uris = []
    for (let i = 0; i < songs.length; i++) {
      const uri = root.songTag(songs[i], "file", "")
      if (uri !== "") uris.push(uri)
    }
    if (uris.length === 0) return
    backend.request("addMany", { uris: uris, playFirst: false },
      function() {
        root.notify("Added " + uris.length + " tracks to the queue")
        root._queueStale = true
        if (root.view === "queue") root.loadQueue()
      },
      function(error) { root._fail(error) })
  }

  // --- search -----------------------------------------------------------------------
  property string searchQuery: ""
  property string searchTag: "any"
  property var searchResults: []
  property bool searchLoading: false

  // Scopes that list entities instead of tracks.
  readonly property bool searchEntityMode: ["artist", "album", "genre"].indexOf(root.searchTag) >= 0

  readonly property var displaySearchEntities: {
    if (!root.searchEntityMode) return []
    const source = root.searchTag === "artist" ? root.artists
      : root.searchTag === "album" ? root.albums : root.genres
    return root._filterNames(source ?? [], root.searchQuery)
  }

  function openSearchEntity(name) {
    if (name === "" || name === null || name === undefined) return
    if (root.searchTag === "artist") root.openArtist(name)
    else if (root.searchTag === "album") root.openAlbum(name)
    else if (root.searchTag === "genre") root.openGenre(name)
  }
  property bool searchDone: false
  property int _searchGeneration: 0

  // Search-field edits and scope chips enter through here; the window
  // debounces edits before calling runSearch.
  function editSearchQuery(text) {
    root.searchQuery = String(text ?? "")
  }

  function selectSearchTag(tag) {
    root.searchTag = String(tag ?? "any")
    root.runSearch()
  }

  function runSearch() {
    const query = String(root.searchQuery ?? "").trim()
    root._searchGeneration++
    const generation = root._searchGeneration
    if (root.searchEntityMode) {
      // Artist/Album/Genre scopes list entities (filtered locally over the
      // full name list), not tracks matching the tag. Handled before the
      // empty-query return so the full list shows with no query typed.
      root.searchLoading = true
      root.searchResults = []
      const prop = root.searchTag === "artist" ? "artists"
        : root.searchTag === "album" ? "albums" : "genres"
      const finishEntities = function() {
        if (generation !== root._searchGeneration) return
        root.searchResults = []
        root.searchDone = true
        root.searchLoading = false
      }
      if ((root._listsLoadedFlags ?? {})[prop] === true || root[prop].length > 0)
        finishEntities()
      else root.loadListInto(root.searchTag, prop, finishEntities)
      return
    }
    if (query === "") {
      root.searchResults = []
      root.searchTotal = -1
      root.searchDone = false
      root.searchLoading = false
      return
    }
    root.searchLoading = true
    root._searchCapped = false
    backend.releaseOwner("search")
    root._searchPage(query, 0, generation)
  }

  function _searchPage(query, offset, generation) {
    const limit = 200
    backend.requestOwned("librarySearch", root._sortArgs({
      query: query, tag: root.searchTag, offset: offset, limit: limit, replaceKey: "search" }),
      function(result) {
        if (generation !== root._searchGeneration) return
        const songs = result.songs ?? []
        root._searchSortedSig = root._sigFor(result)
        root.searchResults = offset === 0 ? songs : root.searchResults.concat(songs)
        root.searchTotal = Number(result.total ?? -1)
        root._searchLastPageFull = songs.length >= limit
        root.searchDone = true
        root.searchLoading = false
      },
      function(error) {
        if (generation !== root._searchGeneration) return
        root.searchLoading = false
        root.searchDone = true
        root._fail(error)
      }, "search")
  }

  function runSearchExpression(expression) {
    const expr = String(expression ?? "").trim()
    if (expr === "") return
    root._searchGeneration++
    const generation = root._searchGeneration
    root.searchLoading = true
    backend.requestOwned("searchExpression", { expression: expr, offset: 0, limit: 200, replaceKey: "search:expr" },
      function(result) {
        if (generation !== root._searchGeneration) return
        root.searchResults = result.songs ?? []
        root.searchDone = true
        root.searchLoading = false
      },
      function(error) {
        if (generation !== root._searchGeneration) return
        root.searchLoading = false
        root.searchDone = true
        root._fail(error)
      }, "search")
  }

  // One `librarySearch` per page: the backend matches every token across
  // all tags and the path (the old metadata+file double scan), so the
  // offset is a true offset into one result list and `total` is known
  // when the index answered (-1 = unknown, MPD fallback).
  property int searchTotal: -1
  readonly property bool searchHasMore: root.searchTotal < 0
    ? root._searchLastPageFull : root.searchResults.length < root.searchTotal
  property bool _searchLastPageFull: false

  property bool _searchCapped: false

  function loadMoreSearch() {
    if (root.searchEntityMode) return
    if (root.searchResults.length >= 5000) {
      if (!root._searchCapped) {
        root._searchCapped = true
        root.notify("5000 results loaded — refine your search to see more")
      }
      return
    }
    if (root.searchLoading || !root.searchDone || !root.searchHasMore) return
    root.searchLoading = true
    root._searchPage(String(root.searchQuery ?? "").trim(), root.searchResults.length,
      root._searchGeneration)
  }

  function searchArtist(artist) {
    if (artist === "") return
    root.searchTag = "artist"
    root.searchQuery = artist
    root.setView("search")
    root.runSearch()
  }

  // --- library and collections --------------------------------------------------------
  property string libraryMode: "tracks"
  property var libraryTracks: []
  property bool tracksLoading: false
  property bool tracksLoaded: false
  property int _tracksGeneration: 0
  property var albums: []
  property var artists: []
  property var genres: []

  property var collectionSongs: []
  property var artistAlbums: []
  property bool collectionLoading: false
  property string collectionTitle: ""
  property string collectionSubtitle: ""
  property var _collectionRequest: null

  property var _listsLoadedFlags: ({})

  function setLibraryMode(mode) {
    root.libraryMode = mode
    root.setSetting("libraryMode", mode)
    root.loadLibraryMode()
  }

  // Freshness-gated: switching tabs reuses already-loaded data instead
  // of refetching it (the snapshot handler marks _libraryStale on
  // database changes, which is what forces a refetch).
  function loadLibraryMode() {
    const fresh = function(prop) {
      return !root._libraryStale && root._listsLoadedFlags[prop] === true
    }
    if (root.libraryMode === "tracks") {
      if (!root.tracksLoaded || root._tracksRevision !== root._libraryRevision) root.loadLibraryTracks(true)
    } else if (root.libraryMode === "albums") {
      if (!fresh("albums")) root.loadListInto("album", "albums")
    } else if (root.libraryMode === "artists") {
      if (!fresh("artists")) root.loadListInto("artist", "artists")
    } else if (root.libraryMode === "genres") {
      if (!fresh("genres")) root.loadListInto("genre", "genres")
    }
  }

  // Album -> artist, derived lazily from the library (one `find` per
  // distinct album a tile actually shows) and cached for the session.
  // Tiles paint it as their subtext once albumArtistReady lands.
  signal albumArtistReady(string album, string artist)

  property var _albumArtists: ({})
  property var _albumArtistPending: ({})

  function cachedAlbumArtist(album) {
    const info = root._albumInfoByName[album]
    if (info !== undefined) return String(info.artist ?? "")
    return String(root._albumArtists[album] ?? "")
  }

  // Album tiles used to issue one `find` each to learn their artist; the
  // album list now carries it, so this only fires for names the loaded
  // list does not know (e.g. an album card fed from a song record).
  function ensureAlbumArtist(album) {
    if (album === "" || album === null || album === undefined) return
    if (root._albumInfoByName[album] !== undefined) return
    if (root._albumArtists[album] !== undefined || root._albumArtistPending[album] === true) return
    root._albumArtistPending[album] = true
    backend.request("find", { tag: "album", query: album, offset: 0, limit: 1 },
      function(result) {
        const songs = result.songs ?? []
        const artist = songs.length > 0 ? root.songArtist(songs[0]) : ""
        root._albumArtists[album] = artist
        delete root._albumArtistPending[album]
        root.albumArtistReady(album, artist)
      },
      function() {
        delete root._albumArtistPending[album]
        root._albumArtists[album] = ""
        root.albumArtistReady(album, "")
      })
  }

  // Entity lists. `albums`/`artists`/`genres` stay plain name arrays
  // (existing string delegates); the *Entries arrays carry the rich rows
  // the backend now returns:
  // albumEntries: {key, album, artist, year, tracks, duration, addedMs, uri}
  // artistEntries: {name, tracks, albums} genreEntries: {name, tracks, albums}
  // (MPD fallback rows carry only album+artist / name.)
  property var albumEntries: []
  property var artistEntries: []
  property var genreEntries: []
  // album name -> first album entry (artist, uri, year) for name-keyed
  // consumers (album tiles, artwork); replaced wholesale per load.
  property var _albumInfoByName: ({})

  // Newest albums first (Home "recently added"); index-only (needs addedMs).
  readonly property var recentAlbums: {
    const list = root.albumEntries ?? []
    if (list.length === 0 || list[0].addedMs === undefined) return []
    return list.slice().sort(function(a, b) {
      return Number(b.addedMs ?? 0) - Number(a.addedMs ?? 0)
    }).slice(0, 24)
  }

  // Bounded Home rows, owned here so the window binds models
  // directly instead of slicing on every albums/artists change.
  // Recent-album rows prefer the truly-recent list and fall back to
  // the album entries while the index has no added stamps (MPD
  // fallback before indexing completes).
  readonly property var homeQuickAlbums: {
    const recent = root.recentAlbums
    return recent.length > 0 ? recent.slice(0, 8)
      : (root.albumEntries ?? []).slice(0, 8)
  }
  readonly property var homeAlbumEntries: {
    const recent = root.recentAlbums
    return recent.length > 0 ? recent.slice(0, 12)
      : (root.albumEntries ?? []).slice(0, 12)
  }
  readonly property var homeArtistItems: (root.artistEntries ?? []).slice(0, 12).map(
    function(e) {
      return { kind: "artist", title: String(e.name ?? ""), subtitle: "Artist",
        name: String(e.name ?? ""), tracks: e.tracks, albums: e.albums }
    })
  readonly property var homeGenreNames: (root.genreEntries ?? []).slice(0, 16).map(
    function(e) { return String(e.name ?? "") })

  function loadListInto(kind, propertyName, onDone) {
    const command = kind === "album" ? "libraryAlbums"
      : kind === "artist" ? "libraryArtists" : "libraryGenres"
    backend.requestOwned(command, { replaceKey: "libList:" + propertyName },
      function(result) {
        if (kind === "album") {
          const entries = (result.albums ?? []).filter(function(a) { return String(a.album ?? "") !== "" })
          const info = ({})
          const names = []
          for (let i = 0; i < entries.length; i++) {
            const name = String(entries[i].album)
            if (info[name] === undefined) {
              info[name] = entries[i]
              names.push(name)
            }
          }
          root._albumInfoByName = info
          root.albumEntries = entries
          root.albums = names
        } else {
          const key = kind === "artist" ? "artists" : "genres"
          const entries = (result[key] ?? []).filter(function(e) { return String(e.name ?? "") !== "" })
          if (kind === "artist") root.artistEntries = entries
          else root.genreEntries = entries
          // Untagged tracks contribute an empty value on some servers; a
          // blank card or row helps nobody (filtered above).
          root[propertyName] = entries.map(function(e) { return String(e.name) })
        }
        const flags = Object.assign({}, root._listsLoadedFlags)
        flags[propertyName] = true
        root._listsLoadedFlags = flags
        root._libraryStale = false
        if (typeof onDone === "function") onDone()
      },
      function(error) {
        root._fail(error)
        if (typeof onDone === "function") onDone()
      }, "libList:" + propertyName)
  }

  function loadLibraryTracks(reset) {
    root._tracksGeneration++
    const generation = root._tracksGeneration
    const offset = reset === true ? 0 : root.libraryTracks.length
    root.tracksLoading = true
    backend.requestOwned("libraryTracks", root._sortArgs({ offset: offset, limit: 300, replaceKey: "libTracks" }),
      function(result) {
        if (generation !== root._tracksGeneration) return
        const songs = result.songs ?? []
        root._tracksSortedSig = root._sigFor(result)
        root.libraryTracks = offset === 0 ? songs : root.libraryTracks.concat(songs)
        root.libraryTracksTotal = Number(result.total ?? -1)
        root._tracksLastPageFull = songs.length >= 300
        root.tracksLoaded = true
        root.tracksLoading = false
        root._tracksRevision = root._libraryRevision
        root._libraryStale = false
      },
      function(error) {
        if (generation !== root._tracksGeneration) return
        root.tracksLoading = false
        root._fail(error)
      }, "libTracks")
  }

  property int libraryTracksTotal: -1
  property bool _tracksLastPageFull: false
  property double _tracksRevision: -1
  readonly property bool libraryTracksHasMore: root.libraryTracksTotal < 0
    ? root._tracksLastPageFull : root.libraryTracks.length < root.libraryTracksTotal

  property bool _libTracksCapped: false

  function loadMoreLibraryTracks() {
    if (root.libraryTracks.length >= 5000) {
      if (!root._libTracksCapped) {
        root._libTracksCapped = true
        root.notify("5000 library tracks loaded — use library search for the rest")
      }
      return
    }
    if (!root.tracksLoading && root.libraryTracksHasMore) root.loadLibraryTracks(false)
  }

  // --- folder browser (lsinfo) ----------------------------------------------------------------------
  property string folderPath: ""
  property var folderEntries: []
  property bool folderLoading: false
  property bool folderLoaded: false
  property int _folderGeneration: 0

  function _folderBase(path) {
    const parts = String(path ?? "").split("/")
    return parts[parts.length - 1]
  }

  function _folderSort(list, key) {
    return list.slice().sort(function(a, b) {
      const ka = String(key(a) ?? "").toLowerCase()
      const kb = String(key(b) ?? "").toLowerCase()
      return ka < kb ? -1 : (ka > kb ? 1 : 0)
    })
  }

  function loadFolder(path) {
    root._folderGeneration++
    const generation = root._folderGeneration
    root.folderPath = String(path ?? "")
    root.folderEntries = []
    root.folderLoading = true
    root.folderLoaded = false
    backend.releaseOwner("folder")
    backend.requestOwned("lsinfo", { uri: root.folderPath, replaceKey: "folder" },
      function(result) {
        if (generation !== root._folderGeneration) return
        const dirs = _folderSort((result.directories ?? []).map(function(d) {
          const dir = String(d.directory ?? "")
          return { kind: "directory", directory: dir, name: _folderBase(dir) }
        }), function(e) { return e.name })
        const pls = _folderSort((result.playlists ?? []).map(function(p) {
          const name = String(p.playlist ?? "")
          return { kind: "playlist", playlist: name, name: name }
        }), function(e) { return e.name })
        const files = _folderSort((result.files ?? []).map(function(f) {
          return Object.assign({}, f, { kind: "file" })
        }), function(e) { return e.file })
        root.folderEntries = dirs.concat(pls).concat(files)
        root.folderLoading = false
        root.folderLoaded = true
      },
      function(error) {
        if (generation !== root._folderGeneration) return
        root.folderLoading = false
        root._fail(error)
      }, "folder")
  }

  function openFolder(path) {
    root.loadFolder(path)
  }

  function goFolderParent() {
    if (root.folderPath === "") return
    const cut = root.folderPath.lastIndexOf("/")
    root.loadFolder(cut >= 0 ? root.folderPath.slice(0, cut) : "")
  }

  // Per-mode scoped search. Albums/artists/genres filter the loaded name
  // lists locally (instant); tracks run a server search scoped to the
  // library, because the paged library list is only a window into it.
  property string libraryTrackQuery: ""
  property string libraryAlbumQuery: ""
  property string libraryArtistQuery: ""
  property string libraryGenreQuery: ""
  property var libraryTrackResults: []
  property bool libraryTrackSearching: false
  property bool libraryTrackSearchDone: false
  property int _libTrackGeneration: 0

  // The library search field's one write path, scoped by the active mode.
  function setScopedLibraryQuery(text) {
    if (root.libraryMode === "albums") root.libraryAlbumQuery = text
    else if (root.libraryMode === "artists") root.libraryArtistQuery = text
    else if (root.libraryMode === "genres") root.libraryGenreQuery = text
    else root.libraryTrackQuery = text
  }

  readonly property var filteredAlbums: root._filterNames(root.albums, root.libraryAlbumQuery)
  readonly property var filteredArtists: root._filterNames(root.artists, root.libraryArtistQuery)
  readonly property var filteredGenres: root._filterNames(root.genres, root.libraryGenreQuery)

  // Rich-row counterparts for the album/artist/genre views: the
  // grids render entries (artist, year, counts) instead of bare
  // names, under the same local filter.
  readonly property var filteredAlbumEntries: root._filterEntries(
    root.albumEntries, root.libraryAlbumQuery, "album")
  readonly property var filteredArtistEntries: root._filterEntries(
    root.artistEntries, root.libraryArtistQuery, "name")
  readonly property var filteredGenreEntries: root._filterEntries(
    root.genreEntries, root.libraryGenreQuery, "name")

  function _filterEntries(list, query, key) {
    const source = list ?? []
    const q = String(query ?? "").trim().toLowerCase()
    if (q === "") return source
    return source.filter(function(e) {
      return String(e?.[key] ?? "").toLowerCase().indexOf(q) >= 0
    })
  }

  function _filterNames(list, query) {
    const source = list ?? []
    const q = String(query ?? "").trim().toLowerCase()
    if (q === "") return source
    return source.filter(function(name) { return String(name).toLowerCase().indexOf(q) >= 0 })
  }

  function runLibraryTrackSearch() {
    const query = String(root.libraryTrackQuery ?? "").trim()
    root._libTrackGeneration++
    if (query === "") {
      root.libraryTrackResults = []
      root.libraryTrackTotal = -1
      root.libraryTrackSearchDone = false
      root.libraryTrackSearching = false
      return
    }
    root.libraryTrackSearching = true
    backend.releaseOwner("libTrackSearch")
    root._libTrackPage(query, 0, root._libTrackGeneration)
  }

  function _libTrackPage(query, offset, generation) {
    const limit = 300
    backend.requestOwned("librarySearch", root._sortArgs({
      query: query, tag: "any", offset: offset, limit: limit, replaceKey: "libTrackSearch" }),
      function(result) {
        if (generation !== root._libTrackGeneration) return
        const songs = result.songs ?? []
        root._libTrackSortedSig = root._sigFor(result)
        root.libraryTrackResults = offset === 0 ? songs : root.libraryTrackResults.concat(songs)
        root.libraryTrackTotal = Number(result.total ?? -1)
        root._libTrackLastPageFull = songs.length >= limit
        root.libraryTrackSearching = false
        root.libraryTrackSearchDone = true
      },
      function(error) {
        if (generation !== root._libTrackGeneration) return
        root.libraryTrackSearching = false
        root.libraryTrackSearchDone = true
        root._fail(error)
      }, "libTrackSearch")
  }

  property int libraryTrackTotal: -1
  property bool _libTrackLastPageFull: false
  readonly property bool libraryTrackSearchHasMore: root.libraryTrackTotal < 0
    ? root._libTrackLastPageFull
    : root.libraryTrackResults.length < root.libraryTrackTotal

  function loadMoreLibraryTrackSearch() {
    if (root.libraryTrackSearching || !root.libraryTrackSearchDone) return
    const more = root.libraryTrackTotal < 0 ? root._libTrackLastPageFull
      : root.libraryTrackResults.length < root.libraryTrackTotal
    if (!more) return
    root.libraryTrackSearching = true
    root._libTrackPage(String(root.libraryTrackQuery ?? "").trim(), root.libraryTrackResults.length,
      root._libTrackGeneration)
  }

  // Collections (album / artist / genre / stored playlist). Library
  // collections are one `collection` request answered by the index
  // (songs in reading order, real total, and for artists the
  // discography newest first); playlists keep `listPlaylist`.
  // Keep recent completed collections within one song/album record
  // budget. The native index serves older and oversized collections.
  property var artistAlbumEntries: []
  property int collectionTotal: -1
  property var _collectionCache: BoundedCache.create(12, 2500)
  property int _collectionGeneration: 0
  property bool _collectionExhausted: false
  // Real collection tail: with a known total the loaded count
  // decides; without one the last page's short read does.
  readonly property bool collectionHasMore: root.collectionTotal >= 0
    ? root.collectionSongs.length < root.collectionTotal
    : !root._collectionExhausted
  property bool _collectionCapped: false

  function _collectionCacheKey(request) {
    return request.cmd + "|" + JSON.stringify(request.args)
  }

  function _collectionCachePut(key, entry) {
    BoundedCache.put(root._collectionCache, key, entry,
      1 + entry.songs.length + entry.albums.length)
  }

  function _applyCollectionAlbums(result, subtitle) {
    if (subtitle !== "Artist") {
      root.artistAlbums = []
      root.artistAlbumEntries = []
      return
    }
    const entries = (result.albums ?? []).filter(function(a) { return String(a.album ?? "") !== "" })
    root.artistAlbumEntries = entries
    const seen = ({})
    const names = []
    for (let i = 0; i < entries.length; i++) {
      const name = String(entries[i].album)
      if (seen[name] === true) continue
      seen[name] = true
      names.push(name)
    }
    root.artistAlbums = names
  }

  function _openCollection(title, subtitle, request) {
    root._collectionGeneration++
    root.collectionTitle = title
    root.collectionSubtitle = subtitle
    root._collectionRequest = request
    root._collectionCapped = false
    backend.releaseOwner("collection")
    const cached = BoundedCache.get(root._collectionCache, root._collectionCacheKey(request))
    if (cached !== undefined) {
      root.collectionSongs = cached.songs
      root.collectionTotal = cached.total
      root._applyCollectionAlbums(cached, subtitle)
      root._collectionExhausted = true
      root.collectionLoading = false
      root.setView("collection")
      if (subtitle === "Artist") root.loadArtistBanner()
      return
    }
    root.collectionSongs = []
    root.artistAlbums = []
    root.artistAlbumEntries = []
    root.collectionTotal = -1
    root.collectionLoading = true
    root._collectionExhausted = false
    root.setView("collection")
    root._fetchCollectionPage(0, root._collectionGeneration, true)
  }

  // Re-read the open collection in place (index revision): no blanking.
  function _reopenCollection() {
    if (root._collectionRequest === null) return
    root._collectionGeneration++
    root._collectionExhausted = false
    root._fetchCollectionPage(0, root._collectionGeneration, true)
  }

  function _fetchCollectionPage(offset, generation, replace) {
    const request = root._collectionRequest
    const subtitle = root.collectionSubtitle
    const limit = Number(request.args.limit ?? 500)
    const args = Object.assign({}, request.args, { offset: offset, replaceKey: "collection" })
    root.collectionLoading = true
    backend.requestOwned(request.cmd, args,
      function(result) {
        if (generation !== root._collectionGeneration) return
        const songs = result.songs ?? []
        root.collectionSongs = replace ? songs : root.collectionSongs.concat(songs)
        const total = Number(result.total ?? -1)
        root.collectionTotal = total
        root._collectionExhausted = songs.length < limit
          || (total >= 0 && root.collectionSongs.length >= total)
        if (replace) root._applyCollectionAlbums(result, subtitle)
        root.collectionLoading = false
        if (replace && subtitle === "Artist") root.loadArtistBanner()
        if (root._collectionExhausted && result.source === "index")
          root._collectionCachePut(root._collectionCacheKey(request), {
            songs: root.collectionSongs, total: total,
            albums: subtitle === "Artist" ? root.artistAlbumEntries : []
          })
      },
      function(error) {
        if (generation !== root._collectionGeneration) return
        root.collectionLoading = false
        root._fail(error)
      }, "collection")
  }

  function loadMoreCollection() {
    if (root.collectionSongs.length >= 10000) {
      if (!root._collectionCapped) {
        root._collectionCapped = true
        root.notify("10000 tracks loaded — refine the collection to see more")
      }
      return
    }
    if (root.collectionLoading || root._collectionExhausted || root._collectionRequest === null)
      return
    root._fetchCollectionPage(root.collectionSongs.length, root._collectionGeneration, false)
  }

  // `artist` narrows same-named albums ("Greatest Hits"); `key` (from an
  // albumEntries / artistAlbumEntries row) names one album exactly.
  function openAlbum(album, artist, key) {
    if (album === "" || album === null || album === undefined) return
    const args = { kind: "album", name: String(album), limit: 2000 }
    if (artist) args.artist = String(artist)
    if (key) args.key = String(key)
    root._openCollection(String(album), "Album", { cmd: "collection", args: args })
  }

  function openAlbumEntry(entry) {
    if (!entry) return
    root.openAlbum(String(entry.album ?? ""), String(entry.artist ?? ""), String(entry.key ?? ""))
  }

  function openArtist(artist) {
    if (artist === "") return
    root._openCollection(artist, "Artist",
      { cmd: "collection", args: { kind: "artist", name: String(artist), limit: 2000 } })
  }

  function openGenre(genre) {
    if (genre === "") return
    root._openCollection(genre, "Genre",
      { cmd: "collection", args: { kind: "genre", name: String(genre), limit: 2000 } })
  }

  function playCollection() {
    root.playSongs(root.collectionSongs)
  }

  function addCollectionToQueue() {
    root.addSongsToQueue(root.collectionSongs)
  }

  // --- stored playlists -----------------------------------------------------------------
  property var playlists: []
  property bool playlistsLoaded: false

  function loadPlaylists() {
    backend.request("listPlaylists", {},
      function(result) {
        root.playlists = result.playlists ?? []
        root.playlistsLoaded = true
      },
      function(error) { root._fail(error) })
  }

  function openStoredPlaylist(name) {
    if (name === "") return
    root._openCollection(name, "Playlist",
      { cmd: "listPlaylist", args: { name: name, offset: 0, limit: 500 } })
  }

  function loadStoredPlaylist(name, mode) {
    backend.request("loadPlaylist", { name: name, mode: mode },
      function() {
        root._queueStale = true
        root.notify(mode === "append" ? "Playlist added to the queue" : "Playlist loaded")
        if (root.queueVisible) root.loadQueue()
      },
      function(error) { root._fail(error) })
  }

  function saveQueueAsPlaylist(name) {
    const trimmed = String(name ?? "").trim()
    if (trimmed === "") return
    backend.request("savePlaylist", { name: trimmed },
      function() {
        root.notify("Saved queue as " + trimmed)
        root.loadPlaylists()
      },
      function(error) { root._fail(error) })
  }

  function deleteStoredPlaylist(name) {
    backend.request("deletePlaylist", { name: name },
      function() {
        root.notify("Deleted playlist " + name)
        root.loadPlaylists()
      },
      function(error) { root._fail(error) })
  }

  // --- database, outputs, server lists ------------------------------------------------------
  property bool databaseUpdating: false
  property bool databaseRescan: false
  property real _dbUpdateStamp: 0

  function updateDatabase(rescan) {
    root.databaseRescan = rescan === true
    root.databaseUpdating = true
    backend.request(rescan ? "rescanDatabase" : "updateDatabase", {},
      function() {
        root.databaseRescan = rescan === true
        root.databaseUpdating = true
        root.notify(rescan ? "Rescanning database" : "Updating database")
      },
      function(error) {
        root.databaseUpdating = false
        root._fail(error)
      })
  }

  function setOutputEnabled(id, on) {
    root._request(on ? "enableOutput" : "disableOutput", { outputId: Number(id) })
  }

  function renameOutput(id, name) {
    const trimmed = String(name ?? "").trim()
    if (trimmed === "") return
    root._request("setOutputName", { outputId: Number(id), name: trimmed })
  }

  property var partitions: []
  property var neighbors: []
  property var mounts: []
  property var channelsList: []
  property var serverInfoData: ({})

  function loadServerLists() {
    backend.request("partitions", {},
      function(result) { root.partitions = result.partitions ?? [] },
      function(error) { root._fail(error) })
    backend.request("neighbors", {},
      function(result) { root.neighbors = result.neighbors ?? [] },
      function() { })
    backend.request("mounts", {},
      function(result) { root.mounts = result.mounts ?? [] },
      function() { })
    backend.request("channels", {},
      function(result) { root.channelsList = result.channels ?? [] },
      function() { })
    backend.request("serverInfo", {},
      function(result) { root.serverInfoData = result },
      function() { })
    backend.request("outputs", {},
      function(result) {
        // The snapshot carries outputs too; this refresh covers a settings
        // page opened before the first snapshot landed.
        if (root.outputs.length === 0) root.outputs = result.outputs ?? []
      },
      function() { })
  }

  function switchPartition(name) {
    root._request("switchPartition", { name: name })
    Qt.callLater(root.loadServerLists)
  }

  function newPartition(name) {
    const trimmed = String(name ?? "").trim()
    if (trimmed === "") return
    backend.request("newPartition", { name: trimmed },
      function() { root.loadServerLists() },
      function(error) { root._fail(error) })
  }

  function deletePartition(name) {
    backend.request("deletePartition", { name: name },
      function() { root.loadServerLists() },
      function(error) { root._fail(error) })
  }

  function mountStorage(storage, url) {
    if (String(storage ?? "").trim() === "" || String(url ?? "").trim() === "") return
    backend.request("mount", { storage: storage, url: url },
      function() { root.loadServerLists(); root.notify("Mounted " + storage) },
      function(error) { root._fail(error) })
  }

  function unmountStorage(storage) {
    backend.request("unmount", { storage: storage },
      function() { root.loadServerLists() },
      function(error) { root._fail(error) })
  }

  function sendMpdMessage(channel, text) {
    if (String(channel ?? "").trim() === "" || String(text ?? "") === "") return
    backend.request("sendMessage", { channel: channel, message: text },
      function() { root.notify("Message sent") },
      function(error) { root._fail(error) })
  }

  // --- raw command ---------------------------------------------------------------------------
  property var rawPairs: []
  property string rawError: ""

  function runRawCommand(line) {
    const trimmed = String(line ?? "").trim()
    if (trimmed === "") return
    root.rawError = ""
    backend.request("rawCommand", { line: trimmed },
      function(result) { root.rawPairs = result.pairs ?? [] },
      function(error) {
        root.rawPairs = []
        root.rawError = error && error.message ? String(error.message) : "Command failed"
      })
  }

  // --- artwork ----------------------------------------------------------------------------------
  // Keyed by uri/album + edge. The caches are plain objects mutated in
  // place and never reassigned: delegates hold a local copy of their URL
  // and refresh it from the artworkReady signal, so a cache fill never
  // re-evaluates every row's binding (that storm stalled the whole shell
  // GUI thread and inflated RSS with full-size pixmaps).
  signal artworkReady(string key, string url)

  property var _artCache: ({})
  property var _artPending: ({})
  // Per-key consumer count: many rows share one album key, so demand is
  // only withdrawn (queued entry dropped, pending fetch cancelled) when
  // the last consumer releases — one delegate's death must never cancel
  // artwork its visible siblings still need.
  property var _artDemand: ({})
  // Transient failure marks with timestamps: retryable after a cooldown
  // (and immediately after reconnect), never permanent session poison.
  property var _artFailed: ({})
  property var _artFreshTried: ({})
  property int _artActiveCount: 0
  property var _artWaitQueue: []

  function artworkKeyForSong(song, edge) {
    const uri = root.songTag(song, "file", "")
    return uri === "" ? "" : "u:" + uri + "@" + Math.round(Number(edge) || 0)
  }

  function artworkKeyForAlbum(album, artist, edge) {
    return album === "" || album === null || album === undefined
      ? "" : "a:" + String(album) + "|" + String(artist ?? "") + "@" + Math.round(Number(edge) || 0)
  }

  function cachedArtwork(key) {
    return key === "" ? "" : String(root._artCache[key] ?? "")
  }

  property var _artCacheOrder: []

  function _artCachePut(key, url) {
    root._artCache[key] = url
    const at = root._artCacheOrder.indexOf(key)
    if (at >= 0) root._artCacheOrder.splice(at, 1)
    root._artCacheOrder.push(key)
    while (root._artCacheOrder.length > 4096) {
      const oldest = root._artCacheOrder.shift()
      delete root._artCache[oldest]
    }
  }

  function _artFailedRecently(key) {
    const at = Number(root._artFailed[key] ?? 0)
    return at > 0 && (Date.now() - at) < 60000
  }

  // Admission: at most ~16 artwork requests registered with the backend
  // at once (current-track priority bypasses the queue), so artwork
  // bursts can never exhaust NativeBackend's pending budget that
  // interactive commands need. Excess demand waits here, ordered by
  // arrival, and is pumped on completion.
  function _requestArtworkKey(key, command, args, priority) {
    if (key === "" || root._artPending[key] === true || root._artCache[key] !== undefined)
      return
    if (root._artFailedRecently(key))
      return
    const entry = { key: key, command: command, args: args, priority: priority === true }
    if (!priority && root._artActiveCount >= 16) {
      for (let i = 0; i < root._artWaitQueue.length; i++)
        if (root._artWaitQueue[i].key === key) return
      if (root._artWaitQueue.length >= 512) {
        // Bounded waiting demand: show the placeholder; the next display
        // of this delegate re-registers (no failure mark is set).
        root.artworkReady(key, "")
        return
      }
      root._artWaitQueue.push(entry)
      return
    }
    root._dispatchArtwork(entry)
  }

  function _dispatchArtwork(entry) {
    const key = entry.key
    root._artPending[key] = true
    root._artActiveCount++
    const args = Object.assign({}, entry.args, {
      priority: entry.priority,
      requestKey: key,
      replaceKey: "art:" + key
    })
    backend.requestOwned(entry.command, args,
      function(result) {
        root._artActiveCount--
        delete root._artPending[key]
        root._pumpArtworkQueue()
        const path = String((result.thumbPath ?? result.path) ?? "")
        if (path === "") {
          root._artFailed[key] = Date.now()
          root.artworkReady(key, "")
          return
        }
        const url = Paths.toFileUrl(path)
        root._artCachePut(key, url)
        delete root._artFreshTried[key]
        root.artworkReady(key, url)
      },
      function(error) {
        root._artActiveCount--
        delete root._artPending[key]
        root._pumpArtworkQueue()
        // Transient failures (busy/disconnect/cancelled) stay retryable.
        if (Object.keys(root._artFailed).length > 4096)
          root._artFailed = ({})
        root._artFailed[key] = Date.now()
        root.artworkReady(key, "")
      }, key)
  }

  function _pumpArtworkQueue() {
    while (root._artActiveCount < 16 && root._artWaitQueue.length > 0) {
      const entry = root._artWaitQueue.shift()
      if (root._artPending[entry.key] === true || root._artCache[entry.key] !== undefined)
        continue
      if (root._artFailedRecently(entry.key))
        continue
      root._dispatchArtwork(entry)
    }
  }

  // Delegate lifecycle: withdraw one consumer's demand when a delegate
  // is destroyed or its identity changes (ArtImage releases the old key
  // before ensuring the new one); the queued/pending work is retired
  // only when the last consumer for the key releases.
  function releaseArtworkDemand(key) {
    if (key === "") return
    const demand = Number(root._artDemand[key] ?? 0)
    if (demand > 1) {
      root._artDemand[key] = demand - 1
      return
    }
    delete root._artDemand[key]
    for (let i = root._artWaitQueue.length - 1; i >= 0; i--) {
      if (root._artWaitQueue[i].key === key)
        root._artWaitQueue.splice(i, 1)
    }
    if (root._artPending[key] === true) {
      delete root._artPending[key]
      root._artActiveCount = Math.max(0, root._artActiveCount - 1)
      backend.releaseOwner(key)
      root._pumpArtworkQueue()
    }
  }

  // Frontend decode failure recovery: evict the cached entry and refetch
  // once per key (`fresh` makes the backend drop its cached files first).
  function artworkDecodeFailed(key, command, args) {
    if (key === "" || root._artFreshTried[key] === true)
      return
    root._artFreshTried[key] = true
    delete root._artCache[key]
    root.artworkReady(key, "")
    delete root._artFailed[key]
    const freshArgs = Object.assign({}, args, { fresh: true })
    root._requestArtworkKey(key, command, freshArgs, false)
  }

  function ensureSongArtwork(song, edge) {
    const key = root.artworkKeyForSong(song, edge)
    if (key !== "") {
      root._artDemand[key] = Number(root._artDemand[key] ?? 0) + 1
      const uri = root.songTag(song, "file", "")
      const isCurrent = root.currentSong !== null && root.currentSong !== undefined
        && String(root.currentSong.file ?? "") === uri
      root._requestArtworkKey(key, "artwork",
        { uri: uri, edge: Math.round(Number(edge) || 0) }, isCurrent)
    }
    return key
  }

  function ensureAlbumArtwork(album, artist, edge) {
    const key = root.artworkKeyForAlbum(album, artist, edge)
    if (key !== "") {
      root._artDemand[key] = Number(root._artDemand[key] ?? 0) + 1
      // The indexed album list names a representative track: fetch its
      // artwork directly instead of resolving the album with a `find`.
      const info = root._albumInfoByName[String(album)]
      const uri = info !== undefined ? String(info.uri ?? "") : ""
      const artistMatches = artist === undefined || artist === null || String(artist) === ""
        || String(info?.artist ?? "") === String(artist)
      if (uri !== "" && artistMatches)
        root._requestArtworkKey(key, "artwork",
          { uri: uri, edge: Math.round(Number(edge) || 0) }, false)
      else
        root._requestArtworkKey(key, "artworkForAlbum",
          { album: String(album), albumArtist: String(artist ?? ""),
            edge: Math.round(Number(edge) || 0) }, false)
    }
    return key
  }

  // Shared-kit artwork surface (qs.common.music): one {key, url}
  // read plus demand registration for every input shape the kit
  // hands over — normalized track (`song` raw record), raw song,
  // album entry {album, artist, uri}, or a bare album name.
  function _artSongOf(input) {
    if (input === null || input === undefined || typeof input !== "object")
      return null
    if (input.song !== null && input.song !== undefined) return input.song
    if (input.file !== undefined) return input
    return null
  }

  function artworkFor(input, edge) {
    if (input === null || input === undefined) return { key: "", url: "" }
    if (typeof input === "string") {
      const k = root.artworkKeyForAlbum(input, "", edge)
      return { key: k, url: root.cachedArtwork(k) }
    }
    const song = root._artSongOf(input)
    if (song !== null) {
      const k = root.artworkKeyForSong(song, edge)
      return k === "" ? { key: "", url: "" }
        : { key: k, url: root.cachedArtwork(k) }
    }
    const album = String(input.album ?? "")
    if (album !== "") {
      const k = root.artworkKeyForAlbum(album,
        String(input.artist ?? input.albumArtist ?? ""), edge)
      return { key: k, url: root.cachedArtwork(k) }
    }
    return { key: "", url: "" }
  }

  function ensureArtworkFor(input, edge) {
    if (input === null || input === undefined) return ""
    if (typeof input === "string") return root.ensureAlbumArtwork(input, "", edge)
    const song = root._artSongOf(input)
    if (song !== null) return root.ensureSongArtwork(song, edge)
    const album = String(input.album ?? "")
    if (album !== "")
      return root.ensureAlbumArtwork(album,
        String(input.artist ?? input.albumArtist ?? ""), edge)
    return ""
  }

  function releaseArtworkFor(key, edge) {
    root.releaseArtworkDemand(String(key ?? ""))
  }

  // Decode-failure recovery for the kit: the demand key alone names
  // the song ("u:<uri>@<edge>") or album ("a:<album>|<artist>@<edge>")
  // the cached file came from.
  function invalidateArtworkFor(key, edge) {
    const k = String(key ?? "")
    const at = k.lastIndexOf("@")
    const e = Math.round(Number(edge) || 0)
    if (k.startsWith("u:")) {
      const uri = at > 2 ? k.slice(2, at) : k.slice(2)
      root.artworkDecodeFailed(k, "artwork", { uri: uri, edge: e })
      return
    }
    if (k.startsWith("a:")) {
      const body = at > 2 ? k.slice(2, at) : k.slice(2)
      const bar = body.indexOf("|")
      root.artworkDecodeFailed(k, "artworkForAlbum", {
        album: bar >= 0 ? body.slice(0, bar) : body,
        albumArtist: bar >= 0 ? body.slice(bar + 1) : "",
        edge: e })
    }
  }

  // --- lyrics --------------------------------------------------------------------------------------
  property var _playerMetadata: ({})
  property string lyricsSourceUsed: ""
  property int lyricsGeneration: 0
  property int _lyricsGeneration: 0

  // The player-shaped adapter the shared LyricsPane reads: title/artist/
  // album/length plus metadata carrying any embedded text as xesam:asText.
  QtObject {
    id: fakePlayer

    readonly property string trackTitle: root.displayTitle(root.currentSong)
    readonly property string trackArtist: root.songArtist(root.currentSong)
    readonly property string trackAlbum: root.songAlbum(root.currentSong)
    readonly property var metadata: root._playerMetadata
    readonly property real length: root.durationSec
    readonly property bool lengthSupported: root.durationSec > 0
  }

  readonly property var playerAdapter: fakePlayer

  function _embeddedFromSong(song) {
    if (song === null || song === undefined || typeof song !== "object") return ""
    const preferred = ["lyrics", "unsyncedLyrics", "syncedLyrics", "lrc"]
    for (let i = 0; i < preferred.length; i++) {
      const value = root.songTag(song, preferred[i], "")
      if (value.trim() !== "") return value
    }
    const keys = Object.keys(song).sort()
    for (let i = 0; i < keys.length; i++) {
      if (keys[i].toLowerCase().indexOf("lyric") < 0) continue
      const value = root.songTag(song, keys[i], "")
      if (value.trim() !== "") return value
    }
    return ""
  }

  // Backend-sole acquisition state for the shared pane (externalLyrics):
  // "pending" | "ready" | "none" | "error". The pane never fetches itself
  // in this mode; results arrive via the NowPlaying cache seed below.
  property string lyricsState: "idle"

  // Shared LyricsPanel surface (qs.common.music): the local
  // pending/ready/none/error state under the bar's vocabulary.
  readonly property string lyricsStatus: root.lyricsState === "pending"
    ? "loading" : root.lyricsState
  readonly property bool lyricsReady: root.lyricsState === "ready"
  readonly property bool lyricsUnavailable: root.lyricsState === "none"
  readonly property string lyricsPaneState: root.lyricsState

  // Lyrics are an overlay over the current view (the YT Music
  // shape), never a routed view: showing them leaves the page
  // loaded underneath untouched, and navigating closes them.
  property bool lyricsVisible: false

  function setLyricsVisible(visible) {
    root.lyricsVisible = visible === true
    if (root.lyricsVisible) root._resetLyrics()
  }

  function toggleLyrics() {
    root.setLyricsVisible(!root.lyricsVisible)
  }

  function _resetLyrics() {
    root._lyricsGeneration++
    const generation = root._lyricsGeneration
    root.lyricsSourceUsed = ""
    const existing = root._embeddedFromSong(root.currentSong)
    root._playerMetadata = existing !== "" ? { "xesam:asText": existing } : ({})
    root.lyricsGeneration++
    const uri = root._currentFile
    if (uri === "") {
      root.lyricsState = "none"
      return
    }
    root.lyricsState = "pending"
    const song = root.currentSong
    backend.request("lyrics", {
      uri: uri,
      title: root.displayTitle(song),
      artist: root.songArtist(song),
      album: root.songAlbum(song),
      duration: root.durationSec,
      tags: song ?? ({})
    },
      function(result) {
        if (generation !== root._lyricsGeneration || root._currentFile !== uri) return
        root.lyricsSourceUsed = String(result.reason ?? result.source ?? "")
        const text = String(result.text ?? "")
        if (text !== "") {
          root._playerMetadata = { "xesam:asText": text }
        }
        const key = NP.lyricsCacheKey(
          root.displayTitle(song), root.songArtist(song), root.songAlbum(song), root.durationSec)
        if (result.source === "none") {
          NP.lyricsCachePut(key, null)
          root.lyricsState = "none"
        } else if (result.source !== "" && result.source !== undefined) {
          NP.lyricsCachePut(key, {
            synced: result.synced === true,
            lines: result.lines ?? []
          })
          root.lyricsState = text !== "" ? "ready" : "none"
        } else {
          root.lyricsState = "error"
        }
        root.lyricsGeneration++
      },
      function() {
        if (generation !== root._lyricsGeneration || root._currentFile !== uri) return
        // Backend acquisition failed (e.g. transport): the pane shows its
        // embedded-text fallback or the error state — never its own fetch.
        root.lyricsState = "error"
      })
  }

  // --- views -----------------------------------------------------------------------------------------
  property string view: "home"
  onViewChanged: root.app?.noteSessionDirty()

  property var _viewHistory: []
  readonly property bool canGoBack: root._viewHistory.length > 0
  property var _viewForward: []
  readonly property bool canGoForward: root._viewForward.length > 0

  function setView(next, record) {
    // Lyrics never route: setView("lyrics") only raises the
    // overlay over the current page, for callers written against
    // the old view shape.
    if (next === "lyrics") {
      root.setLyricsVisible(true)
      return
    }
    if (next === root.view) return
    // Navigating closes the overlay; the panel slides out over
    // the incoming page.
    root.setLyricsVisible(false)
    if (record !== false) {
      const history = root._viewHistory.slice()
      history.push(root.view)
      root._viewHistory = history.length > 20 ? history.slice(history.length - 20) : history
      root._viewForward = []
    }
    root.view = next
    root._enterView(next)
  }

  function goBack() {
    if (root.lyricsVisible) {
      root.setLyricsVisible(false)
      return
    }
    if (root._viewHistory.length === 0) return
    const prev = root._viewHistory[root._viewHistory.length - 1]
    root._viewHistory = root._viewHistory.slice(0, root._viewHistory.length - 1)
    const forward = root._viewForward.slice()
    forward.push(root.view)
    root._viewForward = forward.length > 20 ? forward.slice(forward.length - 20) : forward
    root.setView(prev, false)
  }

  function goForward() {
    if (root._viewForward.length === 0) return
    const next = root._viewForward[root._viewForward.length - 1]
    root._viewForward = root._viewForward.slice(0, root._viewForward.length - 1)
    const history = root._viewHistory.slice()
    history.push(root.view)
    root._viewHistory = history.length > 20 ? history.slice(history.length - 20) : history
    root.setView(next, false)
  }

  function _enterView(next) {
    if (next !== "collection") root.releaseArtistBanner()
    else if (root.collectionSubtitle === "Artist") root.loadArtistBanner()
    if (next === "library") root.loadLibraryMode()
    else if (next === "home") {
      if (root._libraryStale) {
        root.loadListInto("album", "albums")
        root.loadListInto("artist", "artists")
        root.loadListInto("genre", "genres")
        root.loadRecentTracks()
        root.loadRecentlyPlayed()
      }
    } else if (next === "settings") {
      root.loadServerLists()
    } else if (next === "playlists") {
      root.loadPlaylists()
    } else if (next === "folders") {
      if (!root.folderLoading && !root.folderLoaded) root.loadFolder(root.folderPath)
    }
  }

  function closeLyrics() {
    root.setLyricsVisible(false)
  }

  // --- toast --------------------------------------------------------------------------------------------
  property string toast: ""
  property bool toastActive: false

  function notify(text) {
    root.toast = String(text ?? "")
    root.toastActive = root.toast !== ""
    if (root.toastActive) toastClock.restart()
  }

  Timer {
    id: toastClock
    interval: 2400
    repeat: false
    onTriggered: root.toastActive = false
  }

  // --- lifecycle --------------------------------------------------------------------------------------------
  Connections {
    target: ShellState
    function onLoadedChanged() {
      if (ShellState.loaded === true)
        root._initializeSession()
    }
  }

  Component.onCompleted: {
    if (ShellState.loaded === true)
      root._initializeSession()
    // ShellState loads its file asynchronously. When it finishes later,
    // the Connections handler above loads the persisted endpoint block
    // and starts/configures the backend; configuring against the defaults
    // first would race the state read and dial the wrong MPD endpoint.
    // No view entry here: _enterView fires from the configure completion
    // in onReadyChanged (and from applySettings), once the backend lane
    // and endpoint generation are usable.
  }

  Component.onDestruction: {
    toastClock.stop()
    prefsClock.stop()
    root._writeSettings()
    backend.endSession()
  }

  // The accepted close path: the facade owns the process in the
  // standalone app, so an accepted close quits it.
  function requestQuit() {
    root.app?.requestQuit()
  }

  Connections {
    target: root.window
    ignoreUnknownSignals: true
    function onWidthChanged() { root.app?.noteSessionDirty() }
    function onHeightChanged() { root.app?.noteSessionDirty() }
    function onXChanged() { root.app?.noteSessionDirty() }
    function onYChanged() { root.app?.noteSessionDirty() }
  }

  function focusWindow() {
    const win = root.window?.window
    if (!win?.visible) return false
    win.requestActivate()
    return true
  }
}
