pragma ComponentBehavior: Bound

import QtQuick
import qs.common
import "../../../common/NowPlaying.js" as NP

// The MPD Player controller: the single owner between the native backend's
// snapshots and what the window shows.
//
//   - Persisted intent (connection settings, panel toggles, the library
//     tab) lives in the ShellState `mpdPlayer` section and is written
//     through here. The open view is deliberately not persisted: the
//     player always launches on Home.
//   - External facts (status, current song, outputs, stats) are wholesale
//     replacements from backend `changed` events; nothing derives a second
//     copy that could drift.
//   - The displayed position is anchored on each snapshot's `elapsed` and
//     advanced by a local clock, exactly the Now Playing island's rule.
//   - Lyrics resolve in the backend (embedded first, then the API) and are
//     seeded into the shared NowPlaying cache, so the shared LyricsPane
//     renders them without re-asking; the pane's own LRCLIB fetch stays as
//     the fallback for a sheet opened before the backend answered.
//
// The backend session lives and dies with this controller, i.e. with the
// window: playback itself is the daemon's, so closing the window discards
// nothing but this view of it.
Item {
  id: root

  // The attached MpdPlayerWindow content (null until the facade's surface
  // has compiled and created it).
  readonly property var window: MpdPlayerApp.contentView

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
        if (root.view !== "lyrics") root._enterView(root.view)
      },
      function(error) { root._fail(error) })
    if (root.view === "lyrics") root._resetLyrics()
    if (root.settings.artistBanners !== true) root.releaseArtistBanner()
  }

  Timer {
    id: prefsClock
    interval: 250
    repeat: false
    onTriggered: root._writeSettings()
  }

  // --- backend session --------------------------------------------------------
  MpdPlayerBackend {
    id: backend
  }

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
            if (root.view !== "lyrics") root._enterView(root.view)
          },
          function() { })
    }
    function onSnapshotChanged(snapshot, subsystems) {
      root._onSnapshot(snapshot, subsystems ?? [])
    }
    function onMpdMessage(channel, text) {
      root.notify(channel !== "" ? channel + ": " + text : text)
    }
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
      root._libraryStale = true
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

  readonly property var displaySearchResults: root._sorted(root.searchResults)
  readonly property var displayLibraryTracks: root._sorted(root.libraryTracks)
  readonly property var displayCollectionSongs: root._sorted(root.collectionSongs)
  readonly property var displayTrackSearchResults: root._sorted(root.libraryTrackResults)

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

  // Incremental ListModel mirror of queueSongs for the panel queue list.
  // queueSongs itself is replaced wholesale on every sync, which would
  // reset every delegate; the mirror diffs by song id (common prefix and
  // suffix) so appends, removals and consumes land as single-row model
  // operations the view can animate.
  readonly property ListModel queueModel: queueListModel

  ListModel { id: queueListModel }

  property var _queueMirror: []

  onQueueSongsChanged: root._syncQueueModel()

  function _syncQueueModel() {
    const next = root.queueSongs ?? []
    const prev = root._queueMirror
    const keyOf = function(s) {
      return s && s.id !== undefined ? "id:" + s.id : "f:" + (s ? String(s.file ?? "") : "")
    }
    let lo = 0
    while (lo < prev.length && lo < next.length && keyOf(prev[lo]) === keyOf(next[lo])) lo++
    let hiPrev = prev.length - 1
    let hiNext = next.length - 1
    while (hiPrev >= lo && hiNext >= lo && keyOf(prev[hiPrev]) === keyOf(next[hiNext])) {
      hiPrev--
      hiNext--
    }
    for (let i = hiPrev; i >= lo; i--) {
      queueListModel.remove(i, 1)
      prev.splice(i, 1)
    }
    for (let i = lo; i <= hiNext; i++) {
      queueListModel.insert(i, { modelData: next[i] })
      prev.splice(i, 0, next[i])
    }
    for (let i = 0; i < next.length; i++) {
      if (prev[i] !== next[i]) {
        queueListModel.set(i, { modelData: next[i] })
        prev[i] = next[i]
      }
    }
    root._queueMirror = prev
  }

  property bool queueLoaded: false
  property bool queueLoading: false
  property bool _queueStale: true
  property int _queueGeneration: 0

  // The window sets this while the now-playing panel (which carries the
  // queue list) is shown; idle playlist changes then keep it live.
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
    if (root.queueVisible) root.ensureQueue()
  }

  function setPanelForcedHidden(forced) {
    root.panelForcedHidden = forced === true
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
      root._fetchQueueChanges(version, Math.min(root.queueSongs.length, 5000), generation)
      return
    }
    // Window refetch bracket: remember the version/length the fetch is
    // FOR. Pages are verified against it on completion (see
    // _verifyQueueFetch); a later status is never used to label older
    // records as current.
    root._queueFetchVersion = version
    root._queueFetchLength = length
    root._fetchQueuePage(0, target, generation)
  }

  property int _queueFetchVersion: -1
  property int _queueFetchLength: -1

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
        root._queueFetchVersion = root._statusQueueVersion()
        root._queueFetchLength = root._statusQueueLength()
        root._fetchQueuePage(0, Math.max(300, root.queueSongs.length), generation)
      }, "queue")
  }

  function _queueRetryOrStale(generation) {
    if (root._queueSyncRetry < 2 && root.queueVisible) {
      root._queueSyncRetry++
      root._queueStale = true
      Qt.callLater(root.loadQueue)
    } else {
      root._queueVersion = -1
      root._queueLength = -1
      root._queueStale = true
      root.queueLoading = false
    }
  }

  // Verify a completed window refetch against its captured bracket via
  // playlistChanges(baseVersion): same length => consistent (splice any
  // late changes, commit the batch version); different length => the
  // queue moved during paging: bounded retry or explicit stale.
  function _verifyQueueFetch(generation) {
    const baseVersion = root._queueFetchVersion
    const baseLength = root._queueFetchLength
    const windowSize = Math.min(5000, Math.max(300, root.queueSongs.length))
    backend.requestOwned("playlistChanges",
      { version: Math.max(0, baseVersion), offset: 0, limit: windowSize, replaceKey: "queue" },
      function(result) {
        if (generation !== root._queueGeneration) return
        const batchLength = Number(result.length ?? -1)
        root.queueLoading = false
        if (batchLength === baseLength) {
          const changed = result.songs ?? []
          if (changed.length > 0) {
            const next = root.queueSongs.slice()
            for (let i = 0; i < changed.length; i++) {
              const song = changed[i]
              const pos = Number(song.pos ?? -1)
              if (pos >= 0 && pos < next.length) next[pos] = song
            }
            root.queueSongs = next
          }
          root.queueLoaded = true
          root._queueVersion = Number(result.version ?? baseVersion)
          root._queueLength = batchLength
          root._queueSyncRetry = 0
        } else {
          root._queueRetryOrStale(generation)
        }
      },
      function(error) {
        if (generation !== root._queueGeneration) return
        root.queueLoading = false
        root._queueRetryOrStale(generation)
      }, "queue")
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
    if (root.queueLoading) return
    root.queueLoading = true
    root._fetchQueuePage(root.queueSongs.length, root.queueSongs.length + 500,
      root._queueGeneration)
  }

  // Force the next loadQueue past the version gate (own mutations whose
  // snapshot has not landed yet still converge via the playlist wakeup).
  function _invalidateQueueVersion() {
    root._queueVersion = -1
    root._queueLength = -1
  }

  function _fetchQueuePage(offset, target, generation) {
    const limit = Math.min(500, Math.max(1, target - offset))
    backend.requestOwned("playlist", { offset: offset, limit: limit, replaceKey: "queue" },
      function(result) {
        if (generation !== root._queueGeneration) return
        const songs = result.songs ?? []
        root.queueSongs = offset === 0 ? songs : root.queueSongs.concat(songs)
        if (songs.length >= limit && root.queueSongs.length < target) {
          root._fetchQueuePage(root.queueSongs.length, target, generation)
          return
        }
        root.queueLoaded = true
        if (offset === 0) {
          // Window refetch: verify against the captured bracket before
          // claiming any version for this data.
          root._verifyQueueFetch(generation)
        } else {
          root.queueLoading = false
        }
      },
      function(error) {
        if (generation !== root._queueGeneration) return
        root.queueLoading = false
        root._fail(error)
      }, "queue")
  }

  function playQueueSong(song) {
    if (song === null || song === undefined) return
    if (song.id !== undefined) root._request("playId", { songId: Number(song.id) })
    else if (song.pos !== undefined) root._request("playPos", { pos: Number(song.pos) })
  }

  function removeQueueSong(song) {
    if (song === null || song === undefined || song.id === undefined) return
    backend.request("deleteId", { songId: Number(song.id) },
      function() { root._invalidateQueueVersion(); root.loadQueue() },
      function(error) { root._fail(error) })
  }

  function moveQueueSongTo(song, to) {
    if (song === null || song === undefined || song.pos === undefined) return
    const from = Number(song.pos)
    const dest = Math.max(0, Math.round(Number(to) || 0))
    const length = Number(root.status.playlistlength ?? 0)
    if (dest === from || (length > 0 && dest >= length)) return
    backend.request("movePos", { from: from, to: dest },
      function() { root._invalidateQueueVersion(); root.loadQueue() },
      function(error) { root._fail(error) })
  }

  function moveQueueSong(song, direction) {
    if (song === null || song === undefined || song.pos === undefined) return
    const from = Number(song.pos)
    const to = from + (Number(direction) < 0 ? -1 : 1)
    const length = Number(root.status.playlistlength ?? 0)
    if (to < 0 || (length > 0 && to >= length)) return
    backend.request("movePos", { from: from, to: to },
      function() { root._invalidateQueueVersion(); root.loadQueue() },
      function(error) { root._fail(error) })
  }

  // Clears everything except the currently playing song (which keeps
  // playing uninterrupted); falls back to a full clear when stopped.
  function clearQueue() {
    const current = root.currentSong
    const songs = (root.queueSongs ?? []).filter(function(s) { return s && s.id !== undefined })
    const curId = current ? current.id : undefined
    const curFile = current ? String(current.file ?? "") : ""
    const victims = current
      ? songs.filter(function(s) {
          return curId !== undefined && s.id !== undefined
            ? Number(s.id) !== Number(curId)
            : String(s.file ?? "") !== curFile
        })
      : []
    function doneAll(failed) {
      root._invalidateQueueVersion()
      root.loadQueue()
      if (!failed) root.notify("Queue cleared")
    }
    if (!current || victims.length === 0) {
      backend.request("clearQueue", {},
        function() { doneAll(false) },
        function(error) { root._fail(error) })
      return
    }
    let remaining = victims.length
    let failed = false
    const step = function() {
      remaining--
      if (remaining === 0) doneAll(failed)
    }
    for (let i = 0; i < victims.length; i++) {
      backend.request("deleteId", { songId: Number(victims[i].id) },
        step,
        function(error) { failed = true; step() })
    }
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

  // The MPD filter grammar has no OR operator, so an "anywhere" search is
  // two scoped searches (metadata `any` + `file`) merged client-side and
  // deduped by file+id+duration. onDone receives the merged list, or
  // null when both halves failed.
  function _anySearch(query, offset, limit, onDone, owner) {
    let pending = 2
    let firstError = null
    const parts = { any: null, file: null }
    function settle(part, songs, error) {
      parts[part] = songs
      if (error && firstError === null) firstError = error
      if (--pending > 0) return
      if (parts.any === null && parts.file === null) {
        onDone(null, firstError)
        return
      }
      const seen = ({})
      const merged = []
      const both = (parts.any ?? []).concat(parts.file ?? [])
      for (let i = 0; i < both.length; i++) {
        const song = both[i]
        const key = String(song.file ?? "") + "|" + String(song.id ?? "")
          + "|" + String(song.duration ?? "")
        if (seen[key] === true) continue
        seen[key] = true
        merged.push(song)
      }
      onDone(merged, firstError)
    }
    const keyBase = owner ?? "search"
    backend.requestOwned("search", { tag: "any", query: query, offset: offset, limit: limit, replaceKey: keyBase + ":any" },
      function(result) { settle("any", result.songs ?? [], null) },
      function(error) { settle("any", null, error) }, keyBase)
    backend.requestOwned("search", { tag: "file", query: query, offset: offset, limit: limit, replaceKey: keyBase + ":file" },
      function(result) { settle("file", result.songs ?? [], null) },
      function(error) { settle("file", null, error) }, keyBase)
  }

  function _dedupeAppend(existing, incoming) {
    const seen = ({})
    for (let i = 0; i < existing.length; i++) {
      const song = existing[i]
      seen[String(song.file ?? "") + "|" + String(song.id ?? "")
        + "|" + String(song.duration ?? "")] = true
    }
    const extra = (incoming ?? []).filter(function(song) {
      const key = String(song.file ?? "") + "|" + String(song.id ?? "")
        + "|" + String(song.duration ?? "")
      return seen[key] !== true
    })
    return existing.concat(extra)
  }

  // Search-field edits and scope chips enter through here; the window
  // debounces edits before calling runSearch().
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
      // server's full name list), not tracks matching the tag. Handled
      // before the empty-query return so the full list shows (no
      // placeholder) even with no query typed.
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
      root.searchDone = false
      root.searchLoading = false
      return
    }
    root.searchLoading = true
    root._searchCapped = false
    root._searchAnyOffset = 0
    root._searchFileOffset = 0
    root._searchAnyExhausted = false
    root._searchFileExhausted = false
    backend.releaseOwner("search")
    if (root.searchTag === "any") {
      root._anySearch(query, 0, 200, function(merged, error) {
        if (generation !== root._searchGeneration) return
        root.searchLoading = false
        root.searchDone = true
        root.searchResults = merged ?? []
        if (merged === null && error) root._fail(error)
      }, "search")
      return
    }
    backend.requestOwned("search", { tag: root.searchTag, query: query, offset: 0, limit: 200, replaceKey: "search:scoped" },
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

  // Paged dual search with independent per-half cursors. Halves that
  // returned fewer than `limit` songs are exhausted and not queried again.
  function _anySearchPaged(query, limit, onDone) {
    let pending = 0
    let firstError = null
    const parts = { any: null, file: null }
    function settle(part, songs, error) {
      parts[part] = songs
      if (error && firstError === null) firstError = error
      if (--pending > 0) return
      if (parts.any === null && parts.file === null) { onDone(null, firstError); return }
      const seen = ({})
      const merged = []
      const both = (parts.any ?? []).concat(parts.file ?? [])
      for (let i = 0; i < both.length; i++) {
        const song = both[i]
        const key = String(song.file ?? "") + "|" + String(song.id ?? "") + "|" + String(song.duration ?? "")
        if (seen[key] === true) continue
        seen[key] = true
        merged.push(song)
      }
      onDone(merged, firstError)
    }
    if (!root._searchAnyExhausted) {
      pending++
      backend.requestOwned("search", { tag: "any", query: query, offset: root._searchAnyOffset, limit: limit, replaceKey: "search:any" },
        function(result) {
          const songs = result.songs ?? []
          root._searchAnyOffset += songs.length
          if (songs.length < limit) root._searchAnyExhausted = true
          settle("any", songs, null)
        },
        function(error) { settle("any", null, error) }, "search")
    }
    if (!root._searchFileExhausted) {
      pending++
      backend.requestOwned("search", { tag: "file", query: query, offset: root._searchFileOffset, limit: limit, replaceKey: "search:file" },
        function(result) {
          const songs = result.songs ?? []
          root._searchFileOffset += songs.length
          if (songs.length < limit) root._searchFileExhausted = true
          settle("file", songs, null)
        },
        function(error) { settle("file", null, error) }, "search")
    }
    if (pending === 0) onDone([], null)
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

  // Per-half pagination cursors for the dual any/file search. The merged
  // deduped count is NOT a valid offset for either half.
  property int _searchAnyOffset: 0
  property int _searchFileOffset: 0
  property bool _searchAnyExhausted: false
  property bool _searchFileExhausted: false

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
    if (root.searchLoading || !root.searchDone || root.searchResults.length === 0) return
    const generation = root._searchGeneration
    const offset = root.searchResults.length
    root.searchLoading = true
    if (root.searchTag === "any") {
      root._anySearchPaged(String(root.searchQuery ?? "").trim(), 200,
        function(merged, error) {
          if (generation !== root._searchGeneration) return
          root.searchLoading = false
          if (merged === null) {
            if (error) root._fail(error)
            return
          }
          root.searchResults = root._dedupeAppend(root.searchResults, merged)
        })
      return
    }
    backend.requestOwned("search", { tag: root.searchTag, query: String(root.searchQuery ?? "").trim(),
      offset: offset, limit: 200, replaceKey: "search:scoped" },
      function(result) {
        if (generation !== root._searchGeneration) return
        root.searchLoading = false
        root.searchResults = root.searchResults.concat(result.songs ?? [])
      },
      function(error) {
        if (generation !== root._searchGeneration) return
        root.searchLoading = false
        root._fail(error)
      })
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
    if (root.libraryMode === "tracks") {
      if (root._libraryStale || !root.tracksLoaded) root.loadLibraryTracks(true)
    } else if (root.libraryMode === "albums") {
      if (root._libraryStale || root._listsLoadedFlags.albums !== true)
        root.loadListInto("album", "albums")
    } else if (root.libraryMode === "artists") {
      if (root._libraryStale || root._listsLoadedFlags.artists !== true)
        root.loadListInto("artist", "artists")
    } else if (root.libraryMode === "genres") {
      if (root._libraryStale || root._listsLoadedFlags.genres !== true)
        root.loadListInto("genre", "genres")
    }
  }

  // Album -> artist, derived lazily from the library (one `find` per
  // distinct album a tile actually shows) and cached for the session.
  // Tiles paint it as their subtext once albumArtistReady lands.
  signal albumArtistReady(string album, string artist)

  property var _albumArtists: ({})
  property var _albumArtistPending: ({})

  function cachedAlbumArtist(album) {
    return String(root._albumArtists[album] ?? "")
  }

  function ensureAlbumArtist(album) {
    if (album === "" || album === null || album === undefined) return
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

  function loadListInto(kind, propertyName, onDone) {
    backend.requestOwned("libraryList", { kind: kind, replaceKey: "libList:" + propertyName },
      function(result) {
        // Untagged tracks contribute an empty album/artist value on some
        // servers; a blank card or row helps nobody.
        root[propertyName] = (result.values ?? []).filter(function(v) { return String(v) !== "" })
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
    backend.requestOwned("libraryTracks", { offset: offset, limit: 300, replaceKey: "libTracks" },
      function(result) {
        if (generation !== root._tracksGeneration) return
        const songs = result.songs ?? []
        root.libraryTracks = offset === 0 ? songs : root.libraryTracks.concat(songs)
        root.tracksLoaded = true
        root.tracksLoading = false
        root._libraryStale = false
      },
      function(error) {
        if (generation !== root._tracksGeneration) return
        root.tracksLoading = false
        root._fail(error)
      }, "libTracks")
  }

  property bool _libTracksCapped: false

  function loadMoreLibraryTracks() {
    if (root.libraryTracks.length >= 5000) {
      if (!root._libTracksCapped) {
        root._libTracksCapped = true
        root.notify("5000 library tracks loaded — use library search for the rest")
      }
      return
    }
    if (!root.tracksLoading) root.loadLibraryTracks(false)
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

  function _filterNames(list, query) {
    const source = list ?? []
    const q = String(query ?? "").trim().toLowerCase()
    if (q === "") return source
    return source.filter(function(name) { return String(name).toLowerCase().indexOf(q) >= 0 })
  }

  function runLibraryTrackSearch() {
    const query = String(root.libraryTrackQuery ?? "").trim()
    if (query === "") {
      root.libraryTrackResults = []
      root.libraryTrackSearchDone = false
      root.libraryTrackSearching = false
      return
    }
    root._libTrackGeneration++
    const generation = root._libTrackGeneration
    root.libraryTrackSearching = true
    root._libAnyOffset = 0
    root._libFileOffset = 0
    root._libAnyExhausted = false
    root._libFileExhausted = false
    backend.releaseOwner("libTrackSearch")
    root._anySearch(query, 0, 300, function(merged, error) {
      if (generation !== root._libTrackGeneration) return
      root.libraryTrackSearching = false
      root.libraryTrackSearchDone = true
      root.libraryTrackResults = merged ?? []
      if (merged === null && error) root._fail(error)
    }, "libTrackSearch")
  }

  property int _libAnyOffset: 0
  property int _libFileOffset: 0
  property bool _libAnyExhausted: false
  property bool _libFileExhausted: false

  function loadMoreLibraryTrackSearch() {
    if (root.libraryTrackSearching || !root.libraryTrackSearchDone) return
    const generation = root._libTrackGeneration
    root.libraryTrackSearching = true
    root._anySearchPagedLib(String(root.libraryTrackQuery ?? "").trim(), 300,
      function(merged, error) {
        if (generation !== root._libTrackGeneration) return
        root.libraryTrackSearching = false
        if (merged === null) {
          if (error) root._fail(error)
          return
        }
        root.libraryTrackResults = root._dedupeAppend(root.libraryTrackResults, merged)
      })
  }

  function _anySearchPagedLib(query, limit, onDone) {
    let pending = 0
    let firstError = null
    const parts = { any: null, file: null }
    function settle(part, songs, error) {
      parts[part] = songs
      if (error && firstError === null) firstError = error
      if (--pending > 0) return
      if (parts.any === null && parts.file === null) { onDone(null, firstError); return }
      const seen = ({})
      const merged = []
      const both = (parts.any ?? []).concat(parts.file ?? [])
      for (let i = 0; i < both.length; i++) {
        const song = both[i]
        const key = String(song.file ?? "") + "|" + String(song.id ?? "") + "|" + String(song.duration ?? "")
        if (seen[key] === true) continue
        seen[key] = true
        merged.push(song)
      }
      onDone(merged, firstError)
    }
    if (!root._libAnyExhausted) {
      pending++
      backend.requestOwned("search", { tag: "any", query: query, offset: root._libAnyOffset, limit: limit, replaceKey: "libTrackSearch:any" },
        function(result) {
          const songs = result.songs ?? []
          root._libAnyOffset += songs.length
          if (songs.length < limit) root._libAnyExhausted = true
          settle("any", songs, null)
        },
        function(error) { settle("any", null, error) }, "libTrackSearch")
    }
    if (!root._libFileExhausted) {
      pending++
      backend.requestOwned("search", { tag: "file", query: query, offset: root._libFileOffset, limit: limit, replaceKey: "libTrackSearch:file" },
        function(result) {
          const songs = result.songs ?? []
          root._libFileOffset += songs.length
          if (songs.length < limit) root._libFileExhausted = true
          settle("file", songs, null)
        },
        function(error) { settle("file", null, error) }, "libTrackSearch")
    }
    if (pending === 0) onDone([], null)
  }

  property int _collectionGeneration: 0

  function _openCollection(title, subtitle, request) {
    root._collectionGeneration++
    const generation = root._collectionGeneration
    root.collectionTitle = title
    root.collectionSubtitle = subtitle
    root._collectionRequest = request
    root.collectionSongs = []
    root.artistAlbums = []
    root.collectionLoading = true
    root._collectionExhausted = false
    root._collectionCapped = false
    backend.releaseOwner("collection")
    root.setView("collection")
    const args = Object.assign({}, request.args, { replaceKey: "collection" })
    backend.requestOwned(request.cmd, args,
      function(result) {
        if (generation !== root._collectionGeneration) return
        root.collectionSongs = result.songs ?? []
        root.collectionLoading = false
        if (subtitle === "Artist") root.loadArtistBanner()
        if ((result.songs ?? []).length < Number(request.args.limit ?? 500))
          root._collectionExhausted = true
        if (subtitle === "Artist") {
          const seen = ({})
          const albums = []
          for (let i = 0; i < root.collectionSongs.length; i++) {
            const album = root.songAlbum(root.collectionSongs[i])
            if (album !== "" && seen[album] !== true) {
              seen[album] = true
              albums.push(album)
            }
          }
          albums.sort(function(a, b) {
            const ka = a.toLowerCase()
            const kb = b.toLowerCase()
            return ka < kb ? -1 : (ka > kb ? 1 : 0)
          })
          root.artistAlbums = albums
        }
      },
      function(error) {
        if (generation !== root._collectionGeneration) return
        root.collectionLoading = false
        root._fail(error)
      }, "collection")
  }

  property bool _collectionExhausted: false

  property bool _collectionCapped: false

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
    const generation = root._collectionGeneration
    const request = root._collectionRequest
    const args = Object.assign({}, request.args, {
      offset: root.collectionSongs.length,
      replaceKey: "collection"
    })
    root.collectionLoading = true
    backend.requestOwned(request.cmd, args,
      function(result) {
        if (generation !== root._collectionGeneration) return
        const songs = result.songs ?? []
        root.collectionSongs = root.collectionSongs.concat(songs)
        root.collectionLoading = false
        if (songs.length < Number(request.args.limit ?? 500))
          root._collectionExhausted = true
        if (root.collectionSubtitle === "Artist") {
          const seen = ({})
          const albums = []
          for (let i = 0; i < root.collectionSongs.length; i++) {
            const album = root.songAlbum(root.collectionSongs[i])
            if (album !== "" && seen[album] !== true) {
              seen[album] = true
              albums.push(album)
            }
          }
          albums.sort(function(a, b) {
            const ka = a.toLowerCase()
            const kb = b.toLowerCase()
            return ka < kb ? -1 : (ka > kb ? 1 : 0)
          })
          root.artistAlbums = albums
        }
      },
      function(error) {
        if (generation !== root._collectionGeneration) return
        root.collectionLoading = false
        root._fail(error)
      }, "collection")
  }

  function openAlbum(album) {
    if (album === "") return
    root._openCollection(album, "Album",
      { cmd: "find", args: { tag: "album", query: album, offset: 0, limit: 500 } })
  }

  function openArtist(artist) {
    if (artist === "") return
    root._openCollection(artist, "Artist",
      { cmd: "find", args: { tag: "artist", query: artist, offset: 0, limit: 500 } })
  }

  function openGenre(genre) {
    if (genre === "") return
    root._openCollection(genre, "Genre",
      { cmd: "find", args: { tag: "genre", query: genre, offset: 0, limit: 500 } })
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
      root._requestArtworkKey(key, "artworkForAlbum",
        { album: String(album), albumArtist: String(artist ?? ""),
          edge: Math.round(Number(edge) || 0) }, false)
    }
    return key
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
  property string _viewBeforeLyrics: "home"

  property var _viewHistory: []
  readonly property bool canGoBack: root._viewHistory.length > 0
  property var _viewForward: []
  readonly property bool canGoForward: root._viewForward.length > 0

  function setView(next, record) {
    if (next === root.view) {
      if (next === "lyrics") root._resetLyrics()
      return
    }
    if (record !== false && next !== "lyrics" && root.view !== "lyrics") {
      const history = root._viewHistory.slice()
      history.push(root.view)
      root._viewHistory = history.length > 20 ? history.slice(history.length - 20) : history
      root._viewForward = []
    }
    if (next === "lyrics") root._viewBeforeLyrics = root.view
    root.view = next
    root._enterView(next)
  }

  function goBack() {
    if (root.view === "lyrics") {
      root.closeLyrics()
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
    if (root.view === "lyrics") return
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
        root.loadLibraryTracks(true)
        root.loadRecentTracks()
        root.loadRecentlyPlayed()
      }
    } else if (next === "settings") {
      root.loadServerLists()
    } else if (next === "playlists") {
      root.loadPlaylists()
    } else if (next === "folders") {
      if (!root.folderLoading && !root.folderLoaded) root.loadFolder(root.folderPath)
    } else if (next === "lyrics") {
      // Re-resolve on entry: the lyrics source may have changed in
      // settings since the sheet was seeded for this track.
      root._resetLyrics()
    }
  }

  function closeLyrics() {
    root.setView(root._viewBeforeLyrics)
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
  Component.onCompleted: {
    root._loadSettings()
    backend.startSession()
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

  function focusWindow() {
    const win = root.window?.window
    if (!win?.visible) return false
    win.requestActivate()
    return true
  }
}
