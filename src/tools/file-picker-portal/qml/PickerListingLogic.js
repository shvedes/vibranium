// Pure folder-listing projection helpers for the portal file picker.
//
// Extracted from FilePickerWindow.qml. Data in, data out: sorting stamps,
// backend server parameters, entry-to-row mapping, filter gates, streamed
// batch merges, tail-aware row projection, ListModel diff boundaries and
// directory-change patch planning. No Qt/Quickshell imports; `model` and
// `fileIcons` are injected so the same rules run in node-vm unit tests.
.pragma library

function sortStamp(prefs) {
  // Same field order as the layout key in onPrefsChanged.
  return [prefs.sortKey, prefs.sortDescending === true,
    prefs.hiddenLast === true, prefs.foldersFirst !== false].join("|")
}

function isNativeOrder(prefs) {
  return prefs.sortKey === "name" && prefs.sortDescending !== true
    && prefs.foldersFirst !== false && prefs.hiddenLast !== true
}

function sortOptions(prefs) {
  return {
    foldersFirst: prefs.foldersFirst !== false,
    hiddenLast: prefs.hiddenLast === true
  }
}

function iconOf(row, fileIcons) {
  if (row.isDir) return "file-folder"
  const icon = fileIcons.extIconName(row.name)
  return icon !== "" ? icon : row.kind === "text" ? "file-code" : "file"
}

// One listing entry from the native backend becomes one view row. The
// backend's kind/mime/typeLabel are authoritative; the icon glyph keeps
// the picker's extension-based painter for continuity with the shell.
function makeRow(entry, fileIcons) {
  const row = {
    name: String(entry?.name ?? ""),
    path: String(entry?.path ?? ""),
    pathKey: String(entry?.pathKey ?? ""),
    isDir: entry?.isDir === true,
    size: Number(entry?.size) || 0,
    modified: Number(entry?.modified) || 0,
    mime: String(entry?.mime ?? ""),
    kind: String(entry?.kind ?? "file"),
    typeLabel: String(entry?.typeLabel ?? ""),
    created: Number(entry?.created) || 0,
    permissions: String(entry?.permissions ?? ""),
    octal: String(entry?.octal ?? ""),
    owner: String(entry?.owner ?? ""),
    group: String(entry?.group ?? ""),
    isSymlink: entry?.isSymlink === true,
    target: String(entry?.target ?? ""),
    hidden: entry?.hidden === true,
    stripe: 0,
    icon: ""
  }
  row.icon = iconOf(row, fileIcons)
  return row
}

function rowAllowed(row, o) {
  if (o.folderMode && !row.isDir) return false
  if (row.isDir) return true
  if (o.loadServerSorted) return true
  if (o.portalFilters !== null)
    return o.model.portalFilterMatches(row, o.activeFilter)
  if (!o.model.nameMatchesFilter(row.name, o.activeFilter)) return false
  return o.model.sizeAllowed(row.size, o.request?.minSize, o.request?.maxSize)
}

// All requests process ordering/filtering in the native backend (portal
// patterns verbatim; legacy internal globs pre-normalized by the model into
// case-insensitive patterns, plus the size gate). The backend-native order
// with no filter takes the historic fast path (empty server params).
function serverParams(o) {
  let patterns = []
  if (o.portalFilters !== null) {
    patterns = Array.isArray(o.activeFilter?.patterns)
      ? o.activeFilter.patterns : []
    patterns = patterns.map(function(p) {
      return { type: Number(p?.type) === 1 ? 1 : 0, pattern: String(p?.pattern ?? "") }
    })
  } else {
    const globs = Array.isArray(o.activeFilter?.globs) ? o.activeFilter.globs : []
    const allFiles = globs.length === 1 && globs[0] === "*"
    if (!allFiles) patterns = o.model.legacyFilterPatterns(o.activeFilter)
  }
  const prefs = o.prefs
  const sortNative = prefs.sortKey === "name"
    && prefs.sortDescending !== true
    && prefs.foldersFirst !== false
    && prefs.hiddenLast !== true
  const minSize = o.portalFilters !== null ? null : o.model.finiteNumber(o.request?.minSize)
  const maxSize = o.portalFilters !== null ? null : o.model.finiteNumber(o.request?.maxSize)
  if (sortNative && patterns.length === 0 && minSize === null && maxSize === null)
    return ({})
  const params = {
    sortKey: prefs.sortKey,
    sortDescending: prefs.sortDescending === true,
    foldersFirst: prefs.foldersFirst !== false,
    hiddenLast: prefs.hiddenLast === true,
    filterPatterns: patterns
  }
  if (minSize !== null) params.minSize = minSize
  if (maxSize !== null) params.maxSize = maxSize
  return params
}

function mapEntries(entries, fileIcons) {
  return (Array.isArray(entries) ? entries : []).map(function(e) {
    return makeRow(e, fileIcons)
  })
}

// Batches arrive in backend order (folders first, then name). Under the
// matching prefs that is already the sort order, so appending is the whole
// merge; anything else goes through the shared merge.
function mergeBatch(base, entries, o) {
  const rows = mapEntries(entries, o.fileIcons)
  if (o.loadServerSorted || (isNativeOrder(o.prefs) && o.sortKey === sortStamp(o.prefs)))
    return base.concat(rows)
  return o.model.mergeRows(base, rows, o.prefs.sortKey,
    o.prefs.sortDescending, sortOptions(o.prefs))
}

// Project the current listing source into visible rows. In streaming/paging
// mode only the tail is filtered and striped; on a settled projection the
// full source is rebuilt and selection is pruned against the result.
function project(source, o) {
  if (!Array.isArray(source)) return null
  const streaming = o.streaming === true && o.updateRoles !== true
  const next = streaming ? o.rows.slice() : []
  const start = streaming ? o.projectedCount : 0
  for (let i = start; i < source.length; i++) {
    const row = source[i]
    if (!rowAllowed(row, o.rowOptions)) continue
    row.stripe = next.length % 2
    next.push(row)
  }
  const hint = o.hintOverride !== undefined
    ? Math.max(0, Number(o.hintOverride) || 0)
    : (streaming ? o.projectedCount : 0)
  return {
    rows: next,
    projectedCount: source.length,
    updateRoles: o.updateRoles === true,
    hint: hint,
    prune: !streaming
  }
}

// Diff the ListModel against `next`, honouring the append-only hint when
// its boundary row matches. `currentPathAt(i)` reads the model's path lazily
// so a 100k-folder sync checks only the boundary instead of materializing
// every path; `next` rows carry their path directly. Surviving rows keep
// their delegates.
function modelDiff(currentCount, currentPathAt, next, hint) {
  const out = Array.isArray(next) ? next : []
  const count = Number(currentCount) || 0
  const pathAt = typeof currentPathAt === "function"
    ? currentPathAt : function() { return "" }
  const nextPath = function(i) { return String(out[i]?.path ?? "") }
  let prefix = 0
  const known = Number(hint) || 0
  if (known > 0 && known <= out.length && known <= count
      && pathAt(known - 1) === nextPath(known - 1)) {
    prefix = known
  }
  while (prefix < out.length && prefix < count
    && pathAt(prefix) === nextPath(prefix)) prefix++
  let suffix = 0
  while (suffix < out.length - prefix && suffix < count - prefix
    && pathAt(count - 1 - suffix) === nextPath(out.length - 1 - suffix)) suffix++
  return {
    prefix: prefix,
    suffix: suffix,
    removeCount: count - prefix - suffix,
    insertCount: out.length - prefix - suffix,
    roleStart: known > 0 ? prefix : 0
  }
}

// Plan an in-place directory-change patch keyed by pathKey (falling back to
// path). Unknown additions or removals require a full reload instead.
function patchDirectory(payload, baseRows, make) {
  if (!Array.isArray(payload.entries) || (payload.removed?.length ?? 0) > 0)
    return { reload: true, patches: [] }
  const updates = new Map()
  for (let i = 0; i < payload.entries.length; i++) {
    const entry = payload.entries[i]
    updates.set(String(entry?.pathKey ?? "") !== "" ? String(entry.pathKey)
      : String(entry?.path ?? ""), entry)
  }
  const patches = []
  for (let i = 0; i < baseRows.length; i++) {
    const row = baseRows[i]
    const key = row.pathKey !== "" ? row.pathKey : row.path
    const update = updates.get(key)
    if (update === undefined) continue
    const fresh = make(update)
    fresh.stripe = row.stripe
    patches.push({ index: i, row: fresh })
    updates.delete(key)
  }
  if (patches.length === 0 || updates.size > 0)
    return { reload: true, patches: [] }
  return { reload: false, patches: patches }
}

if (typeof module !== "undefined") {
  module.exports = {
    sortStamp: sortStamp,
    isNativeOrder: isNativeOrder,
    sortOptions: sortOptions,
    iconOf: iconOf,
    makeRow: makeRow,
    rowAllowed: rowAllowed,
    serverParams: serverParams,
    mapEntries: mapEntries,
    mergeBatch: mergeBatch,
    project: project,
    modelDiff: modelDiff,
    patchDirectory: patchDirectory
  }
}
