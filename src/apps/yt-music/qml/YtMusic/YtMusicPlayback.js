.pragma library

// Pure playback projection and transport-option normalization for
// YtMusicController.
//
// The snapshot remains the single owner of playback facts; these helpers
// derive display strings, the interpolated playhead and normalized
// transport arguments without owning state or triggering side effects.
// Volume and mute mirror the live PipeWire stream node, so the app keeps
// no software level of its own.

function num(value, fallback) {
  const n = Number(value)
  return isFinite(n) ? n : (Number(fallback) || 0)
}

function snapshotDuration(snapshot) {
  const duration = num(snapshot.durationSec, 0)
  return duration > 0 ? duration : num(snapshot.track?.durationSec, 0)
}

function clamp01(value) {
  return Math.max(0, Math.min(1, Number(value) || 0))
}

function normalizeRepeat(mode) {
  const allowed = ["off", "all", "one"]
  return allowed.indexOf(mode) >= 0 ? mode : "off"
}

function cycleRepeat(mode) {
  const current = String(mode ?? "off")
  return current === "off" ? "all" : current === "all" ? "one" : "off"
}

function labelForErrorScope(scope) {
  return scope === "track" ? "This track"
    : scope === "provider" ? "Provider"
    : scope === "request" ? "Request" : ""
}

function errorText(errorString, scopeLabel) {
  if (errorString === "") return ""
  return scopeLabel !== "" ? scopeLabel + ": " + errorString : errorString
}

function signInRequiredReason(account) {
  if (account.authenticated === true) return ""
  const state = String(account.state ?? "signedOut")
  const reason = String(account.reason ?? "")
  if (state === "invalid") {
    return (reason === "verification-failed" || reason === "verification-timeout")
      ? "Couldn't verify sign-in — sign in again in Settings"
      : "Session expired — sign in again in Settings"
  }
  return state === "verifying" ? "Checking sign-in…"
    : "Sign in in Settings to use this"
}

function playbackUnavailableText(capabilities) {
  const reason = String(capabilities?.playbackReason ?? "")
  if (reason === "no-authorized-source")
    return "Playback is unavailable: YouTube Music offers no authorized audio source for native playback. Browsing and search still work."
  if (reason === "fixture-media-unconfigured")
    return "Playback is unavailable: no fixture media source is configured."
  return "Playback is unavailable for this provider."
}

// Position is anchored on `snapshot.positionSec` and advanced from the
// anchor's arrival timestamp only while playing; an optimistic seek
// target overrides the anchor until the snapshot confirms it.
function position(snapshot, seekTargetSec, duration) {
  const target = num(seekTargetSec, -1)
  if (target >= 0)
    return duration > 0 ? Math.min(target, duration) : target
  const base = num(snapshot.positionSec, 0)
  if (snapshot.state !== "playing" || snapshot._receivedAtMs === undefined)
    return base
  const advanced = base + (Date.now() - snapshot._receivedAtMs) / 1000
  return duration > 0 ? Math.min(advanced, duration) : advanced
}

function bufferedEndSec(positionSec, bufferedMs, bufferedEndMax, duration) {
  const end = Math.max(positionSec + Math.max(0, num(bufferedMs, 0)) / 1000,
    num(bufferedEndMax, -1))
  return duration > 0 ? Math.min(end, duration) : end
}

// Single in-flight intent per control: while a seek or volume command is
// running, the newest requested value supersedes earlier pending ones.
function pendingValue(inFlight, pending, next) {
  if (!inFlight) return { inFlight: true, pending: -1, send: true }
  return { inFlight: true, pending: next, send: false }
}

// --- track payloads and item predicates ------------------------------------

// Credits sanitize mirrors the backend caps (Track::fromJson
// re-validates regardless): array, max 16, each a non-empty
// trimmed name <=256 chars, id only when UC/MPSP-prefixed <=64.
// Junk entries coerce out; the key is omitted entirely when
// nothing valid remains.
function artistsPayload(track) {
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

function trackPayload(track) {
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
  // frontend queueing (row play, queue append, downloads) -
  // dropping them left restored queue entries credit-less.
  const artists = artistsPayload(t)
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

function isTrack(item) {
  return item !== null && item !== undefined
    && String(item.kind ?? "track") === "track"
}

function sameItem(a, b) {
  if (a === b) return true
  if (a === null || b === null || a === undefined || b === undefined) return false
  const aid = String(a.id ?? "")
  if (aid !== "" && aid === String(b.id ?? "")) return true
  return String(a.title ?? "") !== ""
    && String(a.title ?? "") === String(b.title ?? "")
    && String(a.artist ?? a.subtitle ?? "") === String(b.artist ?? b.subtitle ?? "")
}

function queueable(item) {
  return isTrack(item) && String(item.id ?? "") !== "" && item.playable !== false
}

// The one action predicate (backend "Actions" rule): the holder
// (a browse item, or a page header's info) structurally offers the
// id in its `actions` list AND the snapshot publishes it available
// (and not hidden). Menu entries, header buttons and the writes
// behind them all gate on this, so shown and runnable agree.
// The list read is duck-typed (length + index), not Array.isArray:
// lists arriving as QML `var` arrays from other contexts can fail
// Array.isArray while being perfectly good arrays.
function actionsInclude(holder, id) {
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

function snapshotActionAvailable(snapshot, id) {
  const action = snapshot?.actions?.[String(id ?? "")]
  return action !== null && action !== undefined
    && action.available === true && action.hidden !== true
}
