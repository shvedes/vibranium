.pragma library

// Pure hidden-items overlay and confirmed-write marks for YtMusicController.
//
// The controller owns one replacement value, `_hiddenState`, and every
// mutation returns a fresh state object (never mutates its input), so QML
// bindings keyed on `isItemHidden(item)` re-evaluate only when a key set
// changes and unchanged delegates keep their identity and scroll position.
//
// Keys: "set:<setVideoId>" for playlist entries (identity is the entry,
// not the song), "hist:<feedbackToken>" for history rows, else
// "<kind>:<id>". Artist hides live in their own id/name sets; the name
// rule only applies when no artist id is available. Applied-write marks
// let a libraryChanged broadcast from our own write retire without a
// redundant detail reload while still reconciling open views.

function emptyState() {
  return { keys: ({}), artistIds: ({}), artistNames: ({}), applied: [] }
}

function hiddenKeyFor(item) {
  if (item === null || item === undefined || typeof item !== "object")
    return ""
  const setId = String(item.setVideoId ?? "")
  if (setId !== "") return "set:" + setId
  const id = String(item.id ?? "")
  return id !== "" ? String(item.kind ?? "track") + ":" + id : ""
}

function hasHidden(state) {
  return state !== null && state !== undefined
    && (Object.keys(state.keys ?? ({})).length > 0
      || Object.keys(state.artistIds ?? ({})).length > 0
      || Object.keys(state.artistNames ?? ({})).length > 0)
}

function isItemHidden(state, item) {
  if (item === null || item === undefined || typeof item !== "object")
    return false
  // Fast path (hot per-delegate bindings on huge lists): with
  // nothing hidden at all, most lists answer in one check.
  if (state === null || state === undefined || !hasHidden(state)) return false
  const keys = state.keys ?? ({})
  const setId = String(item.setVideoId ?? "")
  if (setId !== "")
    return keys["set:" + setId] === true
  const token = String(item.feedbackToken ?? "")
  if (token !== "" && keys["hist:" + token] === true)
    return true
  const key = hiddenKeyFor(item)
  if (key !== "" && keys[key] === true) return true
  const hiddenIds = state.artistIds ?? ({})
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
  const hiddenNames = state.artistNames ?? ({})
  if (String(item.kind ?? "") !== "artist"
      && hiddenNames[String(item.artist ?? "")] === true)
    return true
  return false
}

function hideKey(state, key) {
  const k = String(key ?? "")
  const prev = state ?? emptyState()
  if (k === "" || prev.keys[k] === true) return { state: prev, changed: false }
  const nextKeys = Object.assign({}, prev.keys)
  nextKeys[k] = true
  return { state: Object.assign({}, prev, { keys: nextKeys }), changed: true }
}

function unhideKey(state, key) {
  const k = String(key ?? "")
  const prev = state ?? emptyState()
  if (k === "" || prev.keys[k] !== true) return { state: prev, changed: false }
  const nextKeys = Object.assign({}, prev.keys)
  delete nextKeys[k]
  return { state: Object.assign({}, prev, { keys: nextKeys }), changed: true }
}

function hideArtist(state, artistId, artistName) {
  const prev = state ?? emptyState()
  const aid = String(artistId ?? "")
  const aname = String(artistName ?? "")
  let next = prev
  if (aid !== "" && (prev.artistIds ?? ({})[aid] !== true))
    next = Object.assign({}, next,
      { artistIds: Object.assign({}, prev.artistIds, { [aid]: true }) })
  // The name rule only ever applied with no artist id (the byline
  // text was the only identity available).
  if (aid === "" && aname !== ""
      && (prev.artistNames ?? ({})[aname] !== true))
    next = Object.assign({}, next,
      { artistNames: Object.assign({}, prev.artistNames, { [aname]: true }) })
  return next
}

function unhideArtist(state, artistId, artistName) {
  const prev = state ?? emptyState()
  const aid = String(artistId ?? "")
  const aname = String(artistName ?? "")
  let next = prev
  if (aid !== "" && (prev.artistIds ?? ({})[aid] === true)) {
    const ids = Object.assign({}, prev.artistIds)
    delete ids[aid]
    next = Object.assign({}, next, { artistIds: ids })
  }
  if (aid === "" && aname !== ""
      && (prev.artistNames ?? ({})[aname] === true)) {
    const names = Object.assign({}, prev.artistNames)
    delete names[aname]
    next = Object.assign({}, next, { artistNames: names })
  }
  return next
}

function visibleItems(state, items) {
  if (items === null || items === undefined
      || typeof items.length !== "number") return []
  // Identity fast path: with nothing hidden the caller's own
  // array is returned untouched (delegate/sibling bindings
  // keyed on it never churn).
  let anyHidden = false
  for (let i = 0; i < items.length; i++) {
    if (isItemHidden(state, items[i])) { anyHidden = true; break }
  }
  if (!anyHidden) return items
  const out = []
  for (let i = 0; i < items.length; i++) {
    if (!isItemHidden(state, items[i])) out.push(items[i])
  }
  return out
}

function allItemsHidden(state, items) {
  if (items === null || items === undefined
      || typeof items.length !== "number" || items.length === 0)
    return false
  for (let i = 0; i < items.length; i++) {
    if (!isItemHidden(state, items[i])) return false
  }
  return true
}

function markApplied(state, command, scopes) {
  const mark = { command: String(command ?? ""),
    scopes: (scopes ?? []).map(function(s) { return String(s ?? "") }) }
  const prev = state ?? emptyState()
  return {
    state: Object.assign({}, prev,
      { applied: prev.applied.concat([mark]).slice(-8) }),
    mark: mark
  }
}

function clearApplied(state, mark) {
  const prev = state ?? emptyState()
  if (mark === null || mark === undefined) return prev
  return Object.assign({}, prev,
    { applied: prev.applied.filter(function(m) { return m !== mark }) })
}

function consumeApplied(state, command, scopes) {
  const prev = state ?? emptyState()
  const list = prev.applied
  for (let i = 0; i < list.length; i++) {
    const m = list[i]
    if (m.command !== String(command ?? "")) continue
    if (m.scopes.length !== scopes.length) continue
    let same = true
    for (let j = 0; j < scopes.length; j++) {
      if (m.scopes.indexOf(String(scopes[j] ?? "")) < 0) { same = false; break }
    }
    if (!same) continue
    return {
      state: Object.assign({}, prev,
        { applied: list.slice(0, i).concat(list.slice(i + 1)) }),
      consumed: true
    }
  }
  return { state: prev, consumed: false }
}

function playlistScopes(bareId) {
  return ["playlist:VL" + String(bareId ?? ""), "library:playlists"]
}
