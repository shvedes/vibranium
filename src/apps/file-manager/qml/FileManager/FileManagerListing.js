.pragma library

.import Vibranium.Common.Io as Io

// The caller owns the tab array, but individual tabs may be shared with a
// view or an in-progress switch. Replace only the objects we evict.
function trimTabListings(tabs, budget) {
  const cached = []
  let total = 0
  for (let i = 0; i < tabs.length; i++) {
    const tab = tabs[i]
    if (!tab.listing) continue
    const count = tab.listing.entries.length
    if (count > budget) {
      tabs[i] = Object.assign({}, tab, { listing: null })
      continue
    }
    cached.push(i)
    total += count
  }
  if (total <= budget) return tabs

  cached.sort((a, b) => (tabs[a].listingUse ?? 0) - (tabs[b].listingUse ?? 0))
  for (const i of cached) {
    const tab = tabs[i]
    total -= tab.listing.entries.length
    tabs[i] = Object.assign({}, tab, { listing: null })
    if (total <= budget) break
  }
  return tabs
}

function isRemoteUri(value) {
  const text = String(value ?? "").trim()
  if (!/^[A-Za-z][A-Za-z0-9+.-]*:\/\//.test(text)) return false
  return !/^(file|admin):\/\//i.test(text)
}

function parentLocation(path) {
  const text = String(path ?? "")
  if (!isRemoteUri(text)) return Io.FilePickerModel.parentPath(text)
  const clean = text.replace(/\/+$/, "")
  const schemeAt = clean.indexOf("://")
  const authorityEnd = clean.indexOf("/", schemeAt + 3)
  if (schemeAt < 0 || authorityEnd < 0) return ""
  const slash = clean.lastIndexOf("/")
  return slash > authorityEnd ? clean.slice(0, slash)
    : clean.slice(0, authorityEnd)
}

function decodeUriPart(value) {
  try {
    return decodeURIComponent(String(value ?? ""))
  } catch (error) {
    return String(value ?? "")
  }
}

// Only a local file URI maps to a folder here; another host is not a local
// path. Percent escapes are decoded, and a query or fragment is not part of
// the name.
function pathFromFileUri(value) {
  const text = String(value ?? "").trim()
  if (!/^file:\/\//i.test(text)) return ""
  let rest = text.slice("file://".length)
  const slash = rest.indexOf("/")
  const authority = slash < 0 ? rest : rest.slice(0, slash)
  if (authority !== "" && authority.toLowerCase() !== "localhost") return ""
  rest = slash < 0 ? "/" : rest.slice(slash)
  const cut = rest.search(/[?#]/)
  if (cut >= 0) rest = rest.slice(0, cut)
  try {
    return decodeURIComponent(rest)
  } catch (error) {
    return rest
  }
}

function normalizeLocation(path, base) {
  const text = String(path ?? "").trim()
  if (isRemoteUri(text)) return text
  if (/^file:\/\//i.test(text)) {
    const local = pathFromFileUri(text)
    if (local !== "") return Io.FilePickerModel.normalizePath(local, base)
  }
  return Io.FilePickerModel.normalizePath(text, base)
}

function remoteOrigin(path) {
  const clean = String(path ?? "")
  if (!isRemoteUri(clean)) return ""
  const end = clean.indexOf("/", clean.indexOf("://") + 3)
  return end < 0 ? clean : clean.slice(0, end)
}

function buildCrumbs(path, rootBrowse, rootPath, home, originLabel) {
  const clean = String(path ?? "")
  const base = String(rootPath ?? "")
  if (clean === "" || clean === "/")
    return [{ label: "File System", path: "/", ellipsis: false }]
  if (isRemoteUri(clean)) {
    const schemeAt = clean.indexOf("://")
    const authorityStart = schemeAt + 3
    const pathStart = clean.indexOf("/", authorityStart)
    const base = pathStart < 0 ? clean.replace(/\/+$/, "") : clean.slice(0, pathStart)
    const out = [{ label: originLabel !== "" ? originLabel
        : decodeUriPart(base), path: base, ellipsis: false }]
    const rest = pathStart < 0 ? "" : clean.slice(pathStart + 1)
    const parts = rest.split("/").filter(part => part !== "")
    let at = base
    for (let i = 0; i < parts.length; i++) {
      at += "/" + parts[i]
      out.push({ label: decodeUriPart(parts[i]), path: at, ellipsis: false })
    }
    if (out.length > 6)
      return [out[0], { label: "...", path: "", ellipsis: true }].concat(out.slice(-4))
    return out
  }
  if (rootBrowse === true && base !== "") {
    const out = [{ label: "/", path: base, ellipsis: false }]
    let at = base
    const parts = clean.substring(base.length)
      .split("/").filter(part => part !== "")
    for (let i = 0; i < parts.length; i++) {
      at += "/" + parts[i]
      out.push({ label: parts[i], path: at, ellipsis: false })
    }
    return out
  }
  if (clean === home)
    return [{ label: "Home", path: home, ellipsis: false }]
  const homePrefix = home + "/"
  const underHome = clean.startsWith(homePrefix)
  const parts = (underHome ? clean.substring(homePrefix.length) : clean.substring(1))
    .split("/").filter(part => part !== "")
  const out = [underHome
    ? { label: "Home", path: home, ellipsis: false }
    : { label: "File System", path: "/", ellipsis: false }]
  let at = underHome ? home : ""
  for (let i = 0; i < parts.length; i++) {
    at += "/" + parts[i]
    out.push({ label: parts[i], path: at, ellipsis: false })
  }
  return out
}

// The established elision shape: the root, one segment that opens the path
// editor, and the four nearest ancestors. It is only used when the measured
// strip cannot fit the whole path at its current width.
function fitCrumbs(items, fullWidth, availableWidth) {
  if (items.length <= 6 || availableWidth <= 0 || fullWidth <= availableWidth + 0.5)
    return items
  return [items[0], { label: "...", path: "", ellipsis: true }].concat(items.slice(-4))
}

function rowIdentity(row) {
  // An explicit key or local path key wins; remote and admin rows have no
  // local key and fall back to their path/URI instead of an empty identity.
  const key = row?.key
  if (key !== undefined && key !== null && String(key) !== "") return String(key)
  const pathKey = row?.pathKey
  if (pathKey !== undefined && pathKey !== null && String(pathKey) !== "")
    return String(pathKey)
  return String(row?.path ?? "")
}

function indexRows(rows) {
  const byKey = Object.create(null)
  const byPath = Object.create(null)
  for (let i = 0; i < rows.length; i++) {
    const row = rows[i]
    const key = rowIdentity(row)
    if (key !== "" && byKey[key] === undefined) byKey[key] = i
    const path = row.path
    const first = byPath[path]
    if (first === undefined) byPath[path] = i
    else if (first >= 0 && rowIdentity(rows[first]) !== key) byPath[path] = -1
  }
  return { byKey, byPath }
}

function indexDisplayRows(rows, display) {
  if (display === rows) return null
  const byKey = Object.create(null)
  for (let i = 0; i < display.length; i++) {
    if (display[i].pending !== true) byKey[rowIdentity(display[i])] = i
  }
  return byKey
}

function rowsForKeys(keys, rows, byKey) {
  const indices = []
  let ordered = true
  let last = -1
  for (let i = 0; i < keys.length; i++) {
    const index = byKey[keys[i]]
    if (index === undefined) continue
    if (index < last) ordered = false
    indices.push(index)
    last = index
  }
  if (!ordered) indices.sort((a, b) => a - b)
  const selected = []
  for (let i = 0; i < indices.length; i++) {
    if (indices[i] !== indices[i - 1]) selected.push(rows[indices[i]])
  }
  return selected
}

function keysForPaths(paths, rows) {
  if (!paths.length) return []
  // Resolve a path-only selection in a single pass over this pane. A
  // display collision stays unkeyed, so it can never choose one inode.
  const wanted = Object.create(null)
  for (const path of paths) wanted[path] = null
  for (const row of rows) {
    const current = wanted[row.path]
    if (current === undefined) continue
    const key = rowIdentity(row)
    if (current === null) wanted[row.path] = key
    else if (current !== key) wanted[row.path] = row.path
  }
  return paths.map(path => wanted[path] ?? String(path))
}

function escapeHtml(value) {
  return String(value ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;")
    .replace(/>/g, "&gt;").replace(/"/g, "&quot;")
}

function searchPathHtml(path, query, highlight) {
  return searchMatchHtml(Io.FilePickerModel.parentPath(String(path ?? "")), query, highlight)
}

function searchMatchHtml(name, query, highlight) {
  const text = String(name ?? "")
  const needle = String(query ?? "")
  if (needle === "" || text === "") return ""
  const lower = text.toLowerCase()
  const target = needle.toLowerCase()
  let at = lower.indexOf(target)
  if (at < 0) return ""
  let out = ""
  let cursor = 0
  while (at >= 0) {
    out += escapeHtml(text.substring(cursor, at))
    out += '<span style="background-color: ' + highlight + '">'
      + escapeHtml(text.substring(at, at + target.length)) + '</span>'
    cursor = at + target.length
    at = lower.indexOf(target, cursor)
  }
  return out + escapeHtml(text.substring(cursor))
}

function sameModelRow(a, b) {
  return a === b || rowIdentity(a) === rowIdentity(b)
}

// An insertion uses its final position. A removal uses the number of
// matched rows, which accounts for earlier removals in the same diff.
function subsequenceEdits(shorter, longer, start, inserting) {
  const end = longer.length
  const edits = []
  let matched = start
  let i = start
  while (i < end) {
    if (matched < shorter.length && sameModelRow(shorter[matched], longer[i])) {
      matched++
      i++
      continue
    }
    const first = i++
    while (i < end
        && (matched >= shorter.length || !sameModelRow(shorter[matched], longer[i])))
      i++
    edits.push({ kind: inserting ? "insert" : "remove",
      index: inserting ? first : matched, count: i - first })
  }
  return matched === shorter.length ? edits : null
}

// A refreshed page can gain a row near the top and lose one at the end.
// Retain the shared rows when the new page keeps their relative order.
function membershipEdits(previous, out, prefix, suffix) {
  const end = out.length - suffix
  const incoming = Object.create(null)
  for (let i = prefix; i < end; i++) incoming[rowIdentity(out[i])] = true

  const survivors = previous.slice(0, prefix)
  const previousEnd = previous.length - suffix
  for (let i = prefix; i < previousEnd; i++) {
    if (incoming[rowIdentity(previous[i])] === true) survivors.push(previous[i])
  }
  if (survivors.length === prefix) return null
  for (let i = previousEnd; i < previous.length; i++) survivors.push(previous[i])

  const inserts = subsequenceEdits(survivors, out, prefix, true)
  if (inserts === null) return null
  const removals = subsequenceEdits(survivors, previous, prefix, false)
  return removals.concat(inserts)
}

function pathModelEdits(previous, out) {
  const count = previous.length
  let prefix = 0
  while (prefix < out.length && prefix < count
         && sameModelRow(previous[prefix], out[prefix]))
    prefix++
  if (prefix === count && prefix === out.length) return []
  if (count < out.length) {
    const runs = subsequenceEdits(previous, out, prefix, true)
    if (runs !== null) return runs
  } else if (count > out.length) {
    const runs = subsequenceEdits(out, previous, prefix, false)
    if (runs !== null) return runs
  }
  let suffix = 0
  while (suffix < out.length - prefix && suffix < count - prefix
         && sameModelRow(previous[count - 1 - suffix], out[out.length - 1 - suffix]))
    suffix++
  const removeCount = count - prefix - suffix
  const insertCount = out.length - prefix - suffix
  if (removeCount === insertCount && removeCount > 1) {
    const last = prefix + removeCount - 1
    if (previous[prefix].pending === true && sameModelRow(previous[prefix], out[last])
        && previous.slice(prefix + 1, last + 1)
          .every((row, i) => sameModelRow(row, out[prefix + i]))) {
      return [{ kind: "move", index: prefix, to: last }]
    }
    if (previous[last].pending === true && sameModelRow(previous[last], out[prefix])
        && previous.slice(prefix, last)
          .every((row, i) => sameModelRow(row, out[prefix + 1 + i]))) {
      return [{ kind: "move", index: last, to: prefix }]
    }
  }
  if (removeCount > 1 && insertCount > 1) {
    const edits = membershipEdits(previous, out, prefix, suffix)
    if (edits !== null) return edits
  }
  const edits = []
  if (removeCount > 0) edits.push({ kind: "remove", index: prefix, count: removeCount })
  if (insertCount > 0) edits.push({ kind: "insert", index: prefix, count: insertCount })
  return edits
}
