// Pure projections and mutations for the media player's saved recent files
// and folders. The window's `editPrefs` (ShellState section "mediaPlayer") is
// the single authoritative owner: helpers return the replacement arrays for
// callers to publish with `ShellState.updateSection`, never mutating inputs.
.pragma library

var CAP = 8

// A JSON array read back from AppState is a sequence wrap, so Array.isArray
// is false for exactly the values that came from disk while it is true for
// the JS arrays written in the same session. One JSON round trip normalizes
// both spellings before either shelf reads them.
function pathList(value) {
  if (value === null || value === undefined) return []
  let list = value
  if (!Array.isArray(list)) {
    // One JSON round trip unwraps a QVariant sequence into a plain array
    // when the value already carries sequence shape; otherwise fall back
    // to walking its numeric indices below.
    try { list = JSON.parse(JSON.stringify(list)) } catch (e) { return [] }
    if (!Array.isArray(list) && list !== null && typeof list === "object") {
      // A QVariant sequence wrapper has `length` and numeric keys, which
      // JSON.stringify does not turn into an array.
      const out = []
      for (let i = 0; i < list.length; i++) out.push(list[i])
      list = out
    }
  }
  if (!Array.isArray(list)) return []
  const out = []
  for (let i = 0; i < list.length; i++) {
    const path = String(list[i] ?? "")
    if (path !== "") out.push(path)
  }
  return out
}

function recentPathList(value) {
  const list = pathList(value)
  return list.length > CAP ? list.slice(0, CAP) : list
}

// Reconcile a ListModel in place using moves rather than recreating rows, so
// live thumbnail decodes and folder listings survive an order change.
function syncPreviewPaths(model, wanted) {
  if (model === null || model === undefined) return
  let target = 0
  while (target < wanted.length) {
    if (target < model.count
        && String(model.get(target, "path")) === wanted[target]) {
      target++
      continue
    }
    let found = -1
    for (let i = target + 1; i < model.count; i++) {
      if (String(model.get(i, "path")) === wanted[target]) {
        found = i
        break
      }
    }
    if (found >= 0) model.move(found, target, 1)
    else model.insert(target, { path: wanted[target] })
    target++
  }
  while (model.count > wanted.length) model.remove(model.count - 1)
}

// Prepend a path, keeping unique entries and the eight-item cap. Returns null
// when the list already starts with it so callers avoid a redundant write.
function note(previousValue, path) {
  const target = String(path ?? "")
  if (target === "") return null
  const previous = pathList(previousValue)
  const list = [target]
  for (let i = 0; i < previous.length && list.length < CAP; i++) {
    if (previous[i] !== target) list.push(previous[i])
  }
  if (previous.length === list.length && previous[0] === target) return null
  return list
}

// Remove every occurrence of `path`. Returns null when nothing changed.
function remove(previousValue, path) {
  const target = String(path ?? "")
  if (target === "") return null
  const previous = pathList(previousValue)
  const next = []
  let found = false
  for (let i = 0; i < previous.length; i++) {
    if (previous[i] === target) found = true
    else next.push(previous[i])
  }
  return found ? next : null
}
