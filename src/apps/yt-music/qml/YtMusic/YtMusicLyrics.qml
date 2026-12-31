pragma ComponentBehavior: Bound

import QtQml
import "../Vibranium/Common/Ui/NowPlaying.js" as NP

// Current-track lyrics state, shared-pane adapter and on-demand reads.
//
// Ownership: this object is the single writer of currentLyricsTrackId,
// lyricsStatus, currentLyrics, lyricsVisible and the playerAdapter
// (the shared NowPlaying cache seeding included). The controller aliases
// these properties and forwards `lyricsChanged` events plus the
// snapshot-reseed hook so a duration settling under the same track
// cannot leave the pane with a stale negative answer.
//
// Lifecycle: IPC goes through controller._call, toasts through
// controller.notify, settle callbacks through controller._settleDone.
QtObject {
  id: lyricsObject

  required property var controller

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
  readonly property bool lyricsReady: lyricsObject.lyricsStatus === "ready"
    && lyricsObject.currentLyrics !== null
  readonly property var lyricsLines: lyricsObject.currentLyrics !== null
    && Array.isArray(lyricsObject.currentLyrics.lines) ? lyricsObject.currentLyrics.lines : []
  // Read directly, not through lyricsReady: when currentLyrics is
  // cleared the chained binding can re-evaluate against the still-
  // cached ready flag and dereference null.
  readonly property bool lyricsSynced: lyricsObject.lyricsStatus === "ready"
    && lyricsObject.currentLyrics !== null && lyricsObject.currentLyrics.synced === true
    && lyricsObject.lyricsLines.length > 0
  readonly property string lyricsText: {
    if (lyricsObject.currentLyrics === null) return ""
    const text = String(lyricsObject.currentLyrics.text ?? "")
    if (text !== "") return text
    return lyricsObject.lyricsLines.map(function(line) {
      return String(line !== null && line !== undefined ? (line.x ?? "") : "")
    }).join("\n")
  }

  // The player-shaped adapter the shared LyricsPane reads, in the
  // exact shape MpdPlayerController.playerAdapter uses: normalized
  // title/artist/album, a length read through NP.playerLength
  // (length + lengthSupported), and metadata carrying any plain text
  // as xesam:asText. Duration/position/seek facts come from the
  // snapshot, so the pane's cache key is the snapshot track's key.
  readonly property QtObject playerAdapter: QtObject {

    readonly property string trackTitle: NP.displayText(
      controller.currentTrack !== null ? String(controller.currentTrack.title ?? "") : "")
    readonly property string trackArtist: NP.displayText(
      controller.currentTrack !== null ? String(controller.currentTrack.artist ?? "") : "")
    readonly property string trackAlbum: NP.displayText(
      controller.currentTrack !== null ? String(controller.currentTrack.album ?? "") : "")
    // Direct null guard (not via lyricsReady): the chained binding
    // can re-evaluate against a stale ready flag when the sheet is
    // cleared, and must never dereference the null it just lost.
    readonly property var metadata: lyricsObject.lyricsStatus === "ready"
      && lyricsObject.currentLyrics !== null
      && String(lyricsObject.currentLyrics.text ?? "") !== ""
      ? ({ "xesam:asText": String(lyricsObject.currentLyrics.text) }) : ({})
    // Length is the stable lyrics-key duration (track-first, see
    // _keyDurationFor), never the settling snapshot duration: the
    // NP cache key includes a rounded length, and a 0 -> settled
    // transition between seeding and the pane's read must not move
    // the key out from under the seeded entry.
    readonly property real length: lyricsObject._lyricsKeyDuration()
    readonly property bool lengthSupported: lyricsObject._lyricsKeyDuration() > 0
  }

  // The pane's external-state vocabulary ("pending" | "ready" |
  // "none" | "error"), mapped once from the backend's status so the
  // panel binds it verbatim and the pane never fetches itself.
  readonly property string lyricsPaneState: lyricsObject.lyricsStatus === "loading" ? "pending"
    : lyricsObject.lyricsStatus === "ready" ? "ready"
    : lyricsObject.lyricsStatus === "none" ? "none"
    : lyricsObject.lyricsStatus === "error" ? "error" : "idle"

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
    if (lyricsObject.lyricsStatus === "none") return true
    if (lyricsObject.lyricsStatus !== "ready") return false
    const lyrics = lyricsObject.currentLyrics
    return lyrics === null || lyricsObject._renderableLyricsLines(lyrics).length === 0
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
      ? controller._num(snap.durationSec, 0) : 0
    return snapDur > 0 ? snapDur : controller.durationSec
  }

  function _lyricsKeyDuration() {
    return lyricsObject._keyDurationFor(controller.currentTrack, controller.snapshot)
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
    const keys = [lyricsObject._lyricsKeyFor(track, duration)]
    const zeroKey = lyricsObject._lyricsKeyFor(track, 0)
    if (zeroKey !== keys[0]) keys.push(zeroKey)
    if (status === "none") {
      for (let i = 0; i < keys.length; i++) NP.lyricsCachePut(keys[i], null)
      return
    }
    if (status !== "ready") return
    const lines = lyricsObject._renderableLyricsLines(lyrics)
    const fromLines = lyrics !== null && lyrics !== undefined
      && Array.isArray(lyrics.lines) && lyrics.lines.length > 0
    const value = lines.length === 0 ? null : {
      synced: fromLines && lyrics.synced === true,
      lines: lines
    }
    for (let i = 0; i < keys.length; i++) NP.lyricsCachePut(keys[i], value)
  }

  function _seedLyricsCache(status, lyrics) {
    lyricsObject._seedLyricsCacheFor(controller.currentTrack, lyricsObject._lyricsKeyDuration(),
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
    lyricsObject._seedLyricsCache(nextStatus, nextLyrics)
    lyricsObject.currentLyricsTrackId = String(trackId ?? "")
    lyricsObject.lyricsStatus = nextStatus
    lyricsObject.currentLyrics = nextLyrics
  }

  function _onLyricsChanged(payload) {
    const event = payload !== null && payload !== undefined
      && typeof payload === "object" ? payload : ({})
    const trackId = String(event.trackId ?? "")
    // Fenced by trackId: a stale track's sheet never lands on the
    // current one (the snapshot seed covers the opposite race).
    if (trackId !== lyricsObject.currentLyricsTrackId) return
    lyricsObject._applyLyrics(trackId, String(event.status ?? "idle"), event.lyrics)
  }

  function refreshLyrics() {
    const trackId = lyricsObject.currentLyricsTrackId
    if (trackId === "") return
    controller._call("lyrics", {}, function(result) {
      if (trackId !== lyricsObject.currentLyricsTrackId) return
      const reply = result !== null && result !== undefined
        && typeof result === "object" ? result : ({})
      const replyId = String(reply.trackId ?? "")
      if (replyId !== "" && replyId !== trackId) return
      lyricsObject._applyLyrics(trackId, String(reply.status ?? "idle"), reply.lyrics)
    }, function() {
      if (trackId === lyricsObject.currentLyricsTrackId
          && lyricsObject.lyricsStatus === "loading")
        lyricsObject.lyricsStatus = "error"
    })
  }

  function setLyricsVisible(visible) {
    if (visible === true && controller.idleEmpty) return
    lyricsObject.lyricsVisible = visible === true
    if (lyricsObject.lyricsVisible) lyricsObject.refreshLyrics()
  }

  function toggleLyrics() {
    lyricsObject.setLyricsVisible(!lyricsObject.lyricsVisible)
  }

  function fetchLyrics(title, artist, album, durationSec, onDone) {
    controller._call("lyrics", {
      title: String(title ?? ""), artist: String(artist ?? ""),
      album: String(album ?? ""), durationSec: controller._num(durationSec, 0)
    }, function(result) {
      const lyrics = result !== null && result !== undefined
        && typeof result === "object" && result.lyrics !== undefined
        ? result.lyrics : result
      controller._settleDone(onDone, lyrics ?? null, null)
    }, function(error) { controller._settleDone(onDone, null, error) })
  }

  // Save the current track's lyrics beside its file. A code "exists"
  // failure settles through onDone so the panel can offer the force
  // re-save instead of the generic notification.
  function saveLyrics(force, onDone) {
    controller._call("lyricsSave", force === true ? { force: true } : {},
      function(result) {
        const path = result !== null && result !== undefined
          && typeof result === "object" ? String(result.path ?? "") : ""
        if (path !== "") controller.notify("Lyrics saved to " + path)
        else controller.notify("Lyrics saved")
        controller._settleDone(onDone, result ?? ({}), null)
      }, function(error) { controller._settleDone(onDone, null, error) })
  }
}
