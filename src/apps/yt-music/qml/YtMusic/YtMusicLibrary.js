.pragma library

// Pure library, history, episode and override projections for
// YtMusicLibrary / YtMusicAccountWrites. No state, no IPC, no QML
// dependencies: every function takes its inputs and returns a new
// value (or the caller's value unchanged when nothing changed).

var LIBRARY_SEGMENTS = [
  "playlists", "albums", "artists", "podcasts", "channels",
  "episodes", "newEpisodes", "history"
]

var SEGMENT_TITLES = {
  playlists: "Playlists",
  albums: "Albums",
  artists: "Artists",
  podcasts: "Podcasts",
  channels: "Channels",
  episodes: "Episodes",
  newEpisodes: "New episodes",
  history: "History"
}

var SCOPE_TO_SEGMENT = {
  "library:playlists": "playlists",
  "library:albums": "albums",
  "library:artists": "artists",
  "library:subscriptions": "artists",
  "library:podcasts": "podcasts",
  "library:episodes": "episodes",
  "library:newEpisodes": "newEpisodes",
  "history": "history"
}

function segmentTitle(seg) {
  return SEGMENT_TITLES[String(seg ?? "")] ?? ""
}

function barePlaylistId(id) {
  const s = String(id ?? "")
  return s.startsWith("VL") ? s.slice(2) : s
}

function scopeToSegment(scope) {
  return SCOPE_TO_SEGMENT[String(scope ?? "")]
}

function uniqueSegments(scopes) {
  const out = []
  const seen = {}
  for (let i = 0; i < (scopes ?? []).length; i++) {
    const seg = scopeToSegment(scopes[i])
    if (seg === undefined || seen[seg] === true) continue
    seen[seg] = true
    out.push(seg)
  }
  return out
}

function detailPlaylistScopeHit(scopes, detailItemId, bareId) {
  const target = bareId(detailItemId)
  for (let i = 0; i < (scopes ?? []).length; i++) {
    const scope = String(scopes[i] ?? "")
    if (!scope.startsWith("playlist:")) continue
    if (bareId(scope.slice("playlist:".length)) === target) return true
  }
  return false
}

// Segments whose in-flight load flags must be cleared before a force
// fetch re-browses them: returns a new map with only the existing
// entries, loading/appending reset to false.
function clearSegmentLoads(libSegs, segments) {
  const out = {}
  for (let i = 0; i < segments.length; i++) {
    const key = segments[i]
    const entry = libSegs[key]
    if (entry !== undefined)
      out[key] = Object.assign({}, entry, { loading: false, appending: false })
  }
  return out
}

function libraryLoading(libSegs, segments) {
  for (let i = 0; i < segments.length; i++) {
    const e = libSegs[segments[i]]
    if (e !== undefined && e.loading === true) return true
  }
  return false
}

function libraryEmpty(libSegs, segments) {
  let anyLoaded = false
  for (let i = 0; i < segments.length; i++) {
    const e = libSegs[segments[i]]
    if (e === undefined || e.page === null || e.page === undefined)
      return false
    anyLoaded = true
    if (Array.isArray(e.page.sections) && e.page.sections.length > 0)
      return false
  }
  return anyLoaded
}

function likedTracks(page, overrides) {
  const sections = page !== null && page !== undefined
    && Array.isArray(page.sections) ? page.sections : []
  const out = []
  for (let s = 0; s < sections.length; s++) {
    const items = sections[s]?.items ?? []
    for (let i = 0; i < items.length; i++) {
      const item = items[i]
      if (String(item?.kind ?? "track") !== "track") continue
      if ((overrides ?? {})[String(item?.id ?? "")] === false) continue
      out.push(item)
    }
  }
  return out
}

// --- played episodes -----------------------------------------------------------

function normalizePlayedEpisodes(raw, cap) {
  const limit = cap === undefined ? 500 : cap
  if (!Array.isArray(raw)) return []
  const out = []
  const seen = {}
  for (let i = 0; i < raw.length; i++) {
    const id = String(raw[i] ?? "").trim()
    if (id === "" || id.length > 64 || seen["k:" + id] === true) continue
    seen["k:" + id] = true
    out.push(id)
    if (out.length >= limit) break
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
  if (!isEpisodeEntry(item)) return ""
  const id = String(item.id ?? "").trim()
  if (id !== "" && id.length <= 64) return id
  const episodeId = String(item.episodeId ?? "").trim()
  return episodeId !== "" && episodeId.length <= 64 ? episodeId : ""
}

function isEpisodePlayed(item, list) {
  const key = episodePlayedKey(item)
  if (key === "") return false
  for (let i = 0; i < (list ?? []).length; i++) {
    if (String(list[i]) === key) return true
  }
  return false
}

function isNewEpisodesSource(item, bareIdFn) {
  if (item === null || item === undefined || typeof item !== "object")
    return false
  const kind = String(item.kind ?? "")
  const raw = String(item.id ?? "")
  if (raw === "newEpisodes") return kind !== "track"
  if (kind !== "playlist" && kind !== "page") return false
  const bare = bareIdFn(raw)
  return bare === "RDPN" || bare === "newEpisodes"
}

// Drops locally played episodes only from New Episodes surfaces.
// Returns the caller's sections unchanged when nothing is filtered so
// row delegates and sibling lists keep their identity.
function withoutPlayedEpisodes(sections, isPlayed) {
  if (!Array.isArray(sections)) return []
  let filteredAny = false
  for (let s = 0; s < sections.length && !filteredAny; s++) {
    const items = sections[s].items ?? []
    for (let i = 0; i < items.length; i++) {
      if (isPlayed(items[i])) {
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
      if (!isPlayed(items[i])) kept.push(items[i])
    }
    if (kept.length === items.length) out.push(section)
    else if (kept.length > 0)
      out.push(Object.assign({}, section, { items: kept }))
  }
  return out
}

function withoutPlayedEpisodesPage(page, isPlayed) {
  if (page === null || page === undefined || !Array.isArray(page.sections))
    return page
  const filtered = withoutPlayedEpisodes(page.sections, isPlayed)
  if (filtered === page.sections) return page
  let removed = 0
  for (let s = 0; s < page.sections.length; s++) {
    const items = page.sections[s].items ?? []
    for (let i = 0; i < items.length; i++) {
      if (isPlayed(items[i])) removed++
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

function setPlayedEpisodeKey(list, key, want, cap) {
  const limit = cap === undefined ? 500 : cap
  const current = normalizePlayedEpisodes(list, limit)
  const next = []
  if (want === true) {
    next.push(key)
    for (let i = 0; i < current.length && next.length < limit; i++) {
      if (current[i] !== key) next.push(current[i])
    }
  } else {
    for (let i = 0; i < current.length; i++) {
      if (current[i] !== key) next.push(current[i])
    }
  }
  return next
}

// --- optimistic playlist membership -------------------------------------------

function mergeOptimisticPlaylists(published, current, optimisticIds, isHidden) {
  const known = {}
  for (let i = 0; i < published.length; i++)
    known[String(published[i].id ?? "")] = true
  const merged = published.slice()
  for (let i = 0; i < (current ?? []).length; i++) {
    const item = current[i]
    const id = String(item?.id ?? "")
    if (id !== "" && known[id] !== true
        && (optimisticIds ?? []).indexOf(id) >= 0
        && !isHidden(item))
      merged.push(item)
  }
  const remaining = (optimisticIds ?? []).filter(
    function(oid) { return known[String(oid ?? "")] !== true })
  return { merged: merged, remainingOptimistic: remaining }
}

// Preserve optimistic just-created playlists in the playlists segment
// reply when the server has not propagated them yet.
function applyOptimisticPlaylistsToReply(reply, optimisticIds, sidebarPlaylists) {
  const sections = Array.isArray(reply.sections) ? reply.sections.slice() : []
  const present = {}
  for (let s = 0; s < sections.length; s++) {
    const items = sections[s].items ?? []
    for (let i = 0; i < items.length; i++)
      present[String(items[i]?.id ?? "")] = true
  }
  const stillOptimistic = []
  let nextSections = null
  for (let i = 0; i < optimisticIds.length; i++) {
    const oid = String(optimisticIds[i] ?? "")
    if (present[oid] === true) continue
    stillOptimistic.push(oid)
    const warm = (sidebarPlaylists ?? []).find(function(it) {
      return String(it?.id ?? "") === oid
    })
    if (warm !== undefined && sections.length > 0) {
      if (nextSections === null) nextSections = sections.slice()
      const first = nextSections[0]
      nextSections[0] = Object.assign({}, first,
        { items: (first.items ?? []).concat([warm]) })
    }
  }
  return {
    sections: nextSections !== null ? nextSections : sections,
    remainingOptimistic: stillOptimistic
  }
}

function insertOptimisticPlaylistInSeg(segEntry, newId, title) {
  if (segEntry === undefined || segEntry.page === null
      || segEntry.page === undefined
      || !Array.isArray(segEntry.page.sections)
      || segEntry.page.sections.length === 0)
    return null
  const secs = segEntry.page.sections.slice()
  const firstItems = secs[0].items ?? []
  if (firstItems.some(function(it) { return String(it?.id ?? "") === newId }))
    return null
  secs[0] = Object.assign({}, secs[0],
    { items: firstItems.concat([{ kind: "playlist", id: newId, title: title }]) })
  return Object.assign({}, segEntry.page, { sections: secs })
}

// --- like/dislike override undo ------------------------------------------------

function restoreLikeOverrides(likedOverrides, dislikedOverrides, trackId,
  prevLiked, prevDisliked) {
  const tid = String(trackId ?? "")
  const likedNext = Object.assign({}, likedOverrides)
  if (prevLiked === undefined) delete likedNext[tid]
  else likedNext[tid] = prevLiked === true
  const dislikedNext = Object.assign({}, dislikedOverrides)
  if (prevDisliked === undefined) delete dislikedNext[tid]
  else dislikedNext[tid] = prevDisliked === true
  return { liked: likedNext, disliked: dislikedNext }
}
