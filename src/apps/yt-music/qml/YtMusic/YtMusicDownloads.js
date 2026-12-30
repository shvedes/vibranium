.pragma library

// Pure download-state projections for YtMusicDownloads.
//
// Every function is a value transform with no Qt/backend access: count
// normalization, summary wording, active-set patches, patch maps for
// open panels, appended done-window dedupe and the completion-toast
// settlement decision. The QML object owns the authoritative state
// and routes its actions and notifications through these helpers so
// the same invariants are unit-testable in node-vm.

function num(value, fallback) {
  const n = Number(value)
  return isFinite(n) ? n : (Number(fallback) || 0)
}

function countsOf(value, fallback) {
  const base = fallback !== null && fallback !== undefined
    && typeof fallback === "object" ? fallback : ({})
  const src = value !== null && value !== undefined
    && typeof value === "object" ? value : ({})
  return {
    queued: num(src.queued, base.queued ?? 0),
    active: num(src.active, base.active ?? 0),
    done: num(src.done, base.done ?? 0),
    failed: num(src.failed, base.failed ?? 0)
  }
}

function countsChanged(previous, counts) {
  return Object.keys(previous).some(key => counts[key] !== previous[key])
}

function summary(result) {
  const queued = num(result !== null && result !== undefined ? result.queued : 0, 0)
  const skipped = result !== null && result !== undefined
    && Array.isArray(result.skipped) ? result.skipped.length : 0
  let text = queued > 0
    ? "Queued " + queued + " download" + (queued === 1 ? "" : "s")
    : "No downloads queued"
  if (skipped > 0) text += " (" + skipped + " skipped)"
  return text
}

function anyCollectionRunning(collections) {
  const colls = collections !== null && collections !== undefined
    && typeof collections === "object" ? collections : ({})
  for (const cid of Object.keys(colls)) {
    const c = colls[cid]
    if (c !== null && c !== undefined
        && (c.preparing === true || c.running === true))
      return true
  }
  return false
}

function activeInLists(id, lists) {
  for (let i = 0; i < lists.length; i++) {
    const list = lists[i] ?? []
    for (let j = 0; j < list.length; j++) {
      if (String(list[j]?.trackId ?? "") === id) return true
    }
  }
  return false
}

// Live active-id set patched from a downloadsChanged event. Returns
// null when nothing moved (so callers avoid publishing a new map).
function activeSetPatch(current, changed) {
  let ids = null
  for (const change of changed ?? []) {
    const tid = String(change?.trackId ?? "")
    if (tid === "") continue
    const st = String(change?.state ?? "")
    if (st === "done" || st === "failed" || st === "cancelled") {
      if (current[tid] === true) {
        if (ids === null) ids = Object.assign({}, current)
        delete ids[tid]
      }
    } else if (st !== "") {
      if (ids === null) ids = Object.assign({}, current)
      ids[tid] = true
    }
  }
  return ids
}

// Patch map for the open panel: counts changing forces a full window
// reload (empty patches), otherwise changed jobs are merged by track id.
function panelPatches(current, changed, countsDidChange) {
  if (countsDidChange) return ({})
  const patches = Object.assign({}, current)
  for (const change of changed ?? []) {
    if (change.trackId)
      patches[change.trackId] = change
  }
  return patches
}

// Append-only done window dedupe by track id (folder/search pages on
// every window repeat their non-track sections; done lists use offset).
function mergeDoneItems(existing, incoming) {
  const seen = ({})
  for (let i = 0; i < existing.length; i++)
    seen[String(existing[i].trackId ?? "")] = true
  const merged = existing.slice()
  for (let j = 0; j < incoming.length; j++) {
    const key = String(incoming[j].trackId ?? "")
    if (seen[key] === true) continue
    seen[key] = true
    merged.push(incoming[j])
  }
  return merged
}

function activeIdsFromLists(lists) {
  const ids = ({})
  for (let i = 0; i < lists.length; i++) {
    const list = Array.isArray(lists[i]) ? lists[i] : []
    for (let j = 0; j < list.length; j++) {
      const tid = String(list[j]?.trackId ?? "")
      if (tid !== "") ids[tid] = true
    }
  }
  return ids
}

function downloadedLiveFromItems(items, current) {
  const live = Object.assign({}, current)
  let dirty = false
  for (let i = 0; i < items.length; i++) {
    const tid = String(items[i]?.trackId ?? "")
    if (tid !== "" && live[tid] !== true) {
      live[tid] = true
      dirty = true
    }
  }
  return dirty ? live : null
}

// Completion-toast wording for an explicit batch or finished collection.
function batchToast(finished, failed) {
  return "Downloaded " + finished + " track" + (finished === 1 ? "" : "s")
    + (failed > 0 ? " (" + failed + " failed)" : "")
}
