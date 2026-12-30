.pragma library

// Pure browse/search data helpers for YtMusicController.
//
// All functions are value transforms with no Qt/backend access: argument
// construction, search-type normalization, bounded section residency,
// deduplicated appends and recent-search normalization/grouping. The
// controller keeps the authoritative properties (searchType, searchItems,
// settings.recentSearches, ...) and calls these helpers so the same
// invariants are unit-testable in node-vm.

var SEARCH_TYPES = [
  { t: "all", label: "All" }, { t: "songs", label: "Songs" },
  { t: "videos", label: "Videos" }, { t: "artists", label: "Artists" },
  { t: "albums", label: "Albums" }, { t: "playlists", label: "Playlists" },
  { t: "podcasts", label: "Podcasts" }, { t: "episodes", label: "Episodes" }]

function normalizeSearchType(value, types) {
  const type = String(value ?? "")
  return (types ?? SEARCH_TYPES).some(function(e) { return e.t === type })
    ? type : "songs"
}

function searchTypeLabel(type, types) {
  const found = (types ?? SEARCH_TYPES).find(function(e) {
    return e.t === String(type ?? "")
  })
  return found !== undefined ? found.label : ""
}

function looksLikeMusicUri(query) {
  return /^(ytmusic:|https?:\/\/music\.youtube\.com(?:[:/?#]|$))/i.test(query)
}

function browseArgs(kind, id, query, continuation, searchType, sub, normType) {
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
    args.searchType = typeof normType === "function"
      ? normType(searchType) : normalizeSearchType(searchType)
  return args
}

function sections(result) {
  return result && Array.isArray(result.sections) ? result.sections : []
}

function flatten(list) {
  const out = []
  for (let s = 0; s < (list ?? []).length; s++) {
    const items = list[s].items ?? []
    for (let i = 0; i < items.length; i++)
      out.push(items[i])
  }
  return out
}

function flattenKind(list, kind) {
  const out = []
  for (const section of list ?? []) {
    for (const item of section.items ?? []) {
      if (String(item.kind ?? "track") === kind) out.push(item)
    }
  }
  return out
}

function itemKey(item) {
  return String(item.kind ?? "track") + ":" + String(item.id ?? item.title ?? "")
}

function dedupeAppend(existing, incoming) {
  const seen = ({})
  for (let i = 0; i < existing.length; i++)
    seen[itemKey(existing[i])] = true
  const out = existing.slice()
  for (let j = 0; j < incoming.length; j++) {
    const key = itemKey(incoming[j])
    if (seen[key] === true) continue
    seen[key] = true
    out.push(incoming[j])
  }
  return out
}

function trimFront(items, limit) {
  return items.length > limit ? items.slice(items.length - limit) : items
}

function trimSections(list, limit) {
  let total = 0
  for (let i = 0; i < list.length; i++)
    total += Array.isArray(list[i].items) ? list[i].items.length : 0
  if (total <= limit) return list
  let excess = total - limit
  const out = []
  for (let i = 0; i < list.length; i++) {
    const sec = list[i]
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

// Entries normalize to {q, t} (query + search type); legacy plain
// strings read as type "all".
function recentEntry(value, normType) {
  if (typeof value === "string") {
    const q = value.trim()
    return q !== "" ? { q: q, t: "all" } : null
  }
  if (value === null || value === undefined || typeof value !== "object")
    return null
  const q = String(value.q ?? "").trim()
  if (q === "") return null
  return { q: q, t: typeof normType === "function"
    ? normType(String(value.t ?? "all")) : normalizeSearchType(String(value.t ?? "all")) }
}

function recentSections(recentSearches, searchTypes) {
  const types = searchTypes ?? SEARCH_TYPES
  const order = types.map(function(e) { return e.t })
    .filter(function(t) { return t !== "all" })
    .concat(["all"])
  const labels = {}
  for (let i = 0; i < types.length; i++)
    labels[types[i].t] = types[i].label
  const byType = {}
  for (let i = 0; i < recentSearches.length; i++) {
    const t = recentSearches[i].t
    if (byType[t] === undefined) byType[t] = []
    byType[t].push(recentSearches[i])
  }
  const out = []
  for (let i = 0; i < order.length; i++) {
    const t = order[i]
    if (byType[t] !== undefined && byType[t].length > 0)
      out.push({ type: t, label: labels[t], entries: byType[t] })
  }
  return out
}

function recentSectionsFor(list, type) {
  const t = String(type ?? "all")
  if (t === "all") return list
  return list.filter(function(sec) { return sec.type === t })
}

function recordRecent(recentSearches, query, type, normType) {
  const q = String(query ?? "").trim()
  if (q === "") return null
  const t = typeof normType === "function"
    ? normType(type) : normalizeSearchType(type)
  const lower = q.toLowerCase()
  const kept = recentSearches.filter(function(prev) {
    return !(String(prev.q).toLowerCase() === lower && prev.t === t)
  })
  kept.unshift({ q: q, t: t })
  return kept.slice(0, 24)
}

function removeRecent(recentSearches, entry, normType) {
  const norm = recentEntry(entry, normType)
  if (norm === null) return null
  const lower = norm.q.toLowerCase()
  return recentSearches.filter(function(prev) {
    return !(String(prev.q).toLowerCase() === lower && prev.t === norm.t)
  })
}

function clearRecent(recentSearches, type) {
  const t = type !== null && type !== undefined ? String(type) : "all"
  if (t === "all") return []
  return recentSearches.filter(function(e) { return e.t !== t })
}
