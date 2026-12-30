.pragma library

// Pure file-picker model helpers (Vibranium.Common.Io), shared with the
// File Manager window, which uses the same sorting, merging and formatting
// rules for its own listings. Moved here from the shell picker feature in
// so the standalone portal picker (and the shell File Manager) read one
// copy.
//
// Everything here is data in, data out: request normalization, legacy glob
// and size gates, exact portal filter matching, GTK bookmark
// parsing/serialization, lexical path math, sorting and the formatted
// readouts the windows render. No Qt imports, no filesystem calls - the
// native vb-app-file-manager backend owns enumeration, metadata, mounts and
// media facts, and the service owns the request lifecycle.

var MODES = ["open", "save", "folder"]

const MAX_FILTERS = 32
const MAX_GLOBS = 64
// Compiled globs are immutable and shared by every row in a scan. Filtering a
// 6,000-entry folder used to allocate the same RegExp once per name.
var GLOB_CACHE = Object.create(null)
var GLOB_CACHE_KEYS = []
const GLOB_CACHE_LIMIT = 512

function text(value) {
  return String(value === undefined || value === null ? "" : value)
}

function finiteNumber(value) {
  if (value === null || value === undefined || value === "") return null
  const n = Number(value)
  return Number.isFinite(n) ? n : null
}

function escapeRegExp(value) {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
}

// A filter glob as one case-insensitive regular expression. `*` spans any
// characters, `?` spans one, and every other character is literal. A bare
// extension (`.png`) means every file with it, and a bare word (`png`) means
// the same; the conventional spellings all work without a caller having to
// remember which one the matcher wants.
function globToRegExp(glob) {
  let g = text(glob).trim()
  if (g === "") g = "*"
  if (g.startsWith(".")) g = "*" + g
  else if (!/[*?]/.test(g) && !g.includes("/")) g = "*." + g
  const cached = GLOB_CACHE[g]
  if (cached !== undefined) return cached
  let out = "^"
  for (let i = 0; i < g.length; i++) {
    const c = g[i]
    if (c === "*") out += ".*"
    else if (c === "?") out += "."
    else out += escapeRegExp(c)
  }
  out += "$"
  let compiled
  try {
    compiled = new RegExp(out, "i")
  } catch (error) {
    compiled = /^.*$/
  }
  GLOB_CACHE[g] = compiled
  GLOB_CACHE_KEYS.push(g)
  while (GLOB_CACHE_KEYS.length > GLOB_CACHE_LIMIT)
    delete GLOB_CACHE[GLOB_CACHE_KEYS.shift()]
  return compiled
}

function nameMatchesGlob(name, glob) {
  return globToRegExp(glob).test(text(name))
}

// One filter's globs, normalized. A glob list with no usable entry accepts
// every name, which is the "All files" behavior rather than an empty listing.
function normalizeGlobs(globs) {
  const raw = Array.isArray(globs) ? globs : [globs]
  const out = []
  for (let i = 0; i < raw.length && out.length < MAX_GLOBS; i++) {
    const g = text(raw[i]).trim()
    if (g !== "") out.push(g)
  }
  return out.length > 0 ? out : ["*"]
}

function allFilesFilter() {
  return { name: "All files", globs: ["*"] }
}

// A request's filters, in the window's declared shape. Strings are one
// unnamed filter, objects may carry `globs`, `extensions` or `patterns`, and
// every missing name becomes a stable one the selector can render.
function normalizeFilters(filters) {
  const out = []
  if (Array.isArray(filters)) {
    for (let i = 0; i < filters.length && out.length < MAX_FILTERS; i++) {
      const entry = filters[i]
      let name = ""
      let globs = null
      if (typeof entry === "string") {
        globs = [entry]
      } else if (entry && typeof entry === "object") {
        name = text(entry.name).trim()
        globs = entry.globs ?? entry.patterns ?? entry.extensions ?? null
        if (globs === null && text(entry.extension) !== "") globs = [entry.extension]
      }
      if (globs === null) continue
      const list = normalizeGlobs(globs)
      if (list.length === 1 && list[0] === "*") continue
      out.push({ name: name !== "" ? name : "Filter " + (out.length + 1), globs: list })
    }
  }
  if (out.length === 0) return [allFilesFilter()]
  out.push(allFilesFilter())
  return out
}

function nameMatchesFilter(name, filter) {
  if (!filter || !Array.isArray(filter.globs)) return true
  for (let i = 0; i < filter.globs.length; i++) {
    if (nameMatchesGlob(name, filter.globs[i])) return true
  }
  return false
}

// Portal filter matching: exact specification semantics, deliberately
// separate from the legacy internal matcher above. Portal patterns are
// case-sensitive (callers spell `*.[iI][cC][oO]` when they want both cases),
// support character classes, and MIME patterns may carry
// a wildcard subtype. Directories are never filtered by the caller.
var EXACT_GLOB_CACHE = Object.create(null)
var EXACT_GLOB_CACHE_KEYS = []
const EXACT_GLOB_CACHE_LIMIT = 512

function globToRegExpExact(glob) {
  const g = text(glob)
  const cached = EXACT_GLOB_CACHE[g]
  if (cached !== undefined) return cached
  let out = "^"
  for (let i = 0; i < g.length; i++) {
    const c = g[i]
    if (c === "*") out += ".*"
    else if (c === "?") out += "."
    else if (c === "[") {
      let j = i + 1
      let negate = false
      if (j < g.length && (g[j] === "!" || g[j] === "^")) {
        negate = true
        j++
      }
      let body = ""
      if (j < g.length && g[j] === "]") {
        body += "\\]"
        j++
      }
      while (j < g.length && g[j] !== "]") {
        body += g[j] === "\\" ? "\\\\" : g[j]
        j++
      }
      if (j >= g.length || body === "") {
        out += "\\["
      } else {
        out += "[" + (negate ? "^" : "") + body + "]"
        i = j
      }
    } else out += escapeRegExp(c)
  }
  out += "$"
  let compiled
  try {
    compiled = new RegExp(out)
  } catch (error) {
    compiled = /^.*$/
  }
  EXACT_GLOB_CACHE[g] = compiled
  EXACT_GLOB_CACHE_KEYS.push(g)
  while (EXACT_GLOB_CACHE_KEYS.length > EXACT_GLOB_CACHE_LIMIT)
    delete EXACT_GLOB_CACHE[EXACT_GLOB_CACHE_KEYS.shift()]
  return compiled
}

function mimeMatchesPattern(mime, pattern) {
  const m = text(mime).toLowerCase()
  const p = text(pattern).trim().toLowerCase()
  if (p === "" || p === "*" || p === "*/*") return true
  if (p.endsWith("/*")) return m.startsWith(p.slice(0, -1))
  if (p.includes("*") || p.includes("?")) return globToRegExpExact(p).test(m)
  return m === p
}

// One portal filter ({name, patterns:[{type, pattern}]}) against a listing
// entry. Type 0 is a case-sensitive glob on the name, type 1 a MIME pattern
// matched against the backend-reported MIME type.
function portalFilterMatches(entry, filter) {
  if (!entry || entry.isDir === true) return true
  if (!filter || !Array.isArray(filter.patterns) || filter.patterns.length === 0) return true
  for (let i = 0; i < filter.patterns.length; i++) {
    const pattern = filter.patterns[i]
    if (!pattern) continue
    if (Number(pattern.type) === 1) {
      if (mimeMatchesPattern(entry.mime, pattern.pattern)) return true
    } else if (globToRegExpExact(pattern.pattern).test(text(entry.name))) return true
  }
  return false
}

// Portal accept labels may carry a Gtk mnemonic ("_Open"); the button shows
// the label without the marker.
function stripMnemonic(label) {
  return text(label).replace(/_([^_])/, "$1").replace(/__/g, "_")
}

// Legacy internal filters ({globs:[...]}) become backend patterns (type 2 =
// case-insensitive glob) with exactly the normalization globToRegExp above
// has always applied: a bare extension gains "*.", a leading dot gains
// "*", and literal brackets are escaped for fnmatch's "[[]" idiom. Sending
// pre-normalized patterns lets the native backend filter before paging
// while preserving the internal semantics existing callers rely on.
function legacyFilterPatterns(filter) {
  if (!filter || !Array.isArray(filter.globs)) return []
  const out = []
  for (let i = 0; i < filter.globs.length; i++) {
    let g = text(filter.globs[i]).trim()
    if (g === "") continue
    if (g.startsWith(".")) g = "*" + g
    else if (!/[*?]/.test(g) && !g.includes("/")) g = "*." + g
    g = g.replace(/\[/g, "[[]")
    out.push({ type: 2, pattern: g })
  }
  return out
}

function nameMatchesQuery(name, query) {
  const q = text(query).trim().toLowerCase()
  if (q === "") return true
  return text(name).toLowerCase().includes(q)
}

function sizeAllowed(size, minSize, maxSize) {
  if (size === undefined || size === null || size === "") return true
  const n = Number(size)
  if (!Number.isFinite(n)) return true
  const min = finiteNumber(minSize)
  const max = finiteNumber(maxSize)
  if (min !== null && n < min) return false
  if (max !== null && n > max) return false
  return true
}

function expandHome(path, home) {
  const p = text(path)
  const h = text(home)
  if (h === "") return p
  if (p === "~") return h
  if (p.startsWith("~/")) return h + p.slice(1)
  return p
}

function isAbsolutePath(path) {
  return text(path).startsWith("/")
}

// Lexical path normalization. Segments are folded, `.` and empty segments are
// dropped, `..` pops a real segment, and a leading root is preserved. Symlinks
// are not resolved: this is the spelling the picker navigates by, not a
// filesystem identity.
function normalizePath(path, base) {
  let p = text(path)
  if (p === "") return ""
  if (p.includes("\0")) return ""
  if (!p.startsWith("/")) {
    const b = text(base)
    if (b === "") return ""
    p = b + "/" + p
  }
  const out = []
  const parts = p.split("/")
  for (let i = 0; i < parts.length; i++) {
    const part = parts[i]
    if (part === "" || part === ".") continue
    if (part === "..") {
      if (out.length > 0) out.pop()
      continue
    }
    out.push(part)
  }
  return "/" + out.join("/")
}

function joinPath(dir, name) {
  const d = text(dir).replace(/\/+$/, "")
  const n = text(name).replace(/^\/+/, "")
  if (n === "") return d === "" ? "/" : d
  return d === "" || d === "/" ? "/" + n : d + "/" + n
}

function parentPath(path) {
  const p = normalizePath(path)
  if (p === "" || p === "/") return "/"
  const at = p.lastIndexOf("/")
  return at <= 0 ? "/" : p.substring(0, at)
}

function basename(path) {
  const p = text(path).replace(/\/+$/, "")
  if (p === "") return ""
  const at = p.lastIndexOf("/")
  return at < 0 ? p : p.substring(at + 1)
}

function leafExtension(name) {
  const leaf = basename(name)
  const at = leaf.lastIndexOf(".")
  if (at <= 0 || at === leaf.length - 1) return ""
  return leaf.substring(at + 1).toLowerCase()
}

function nameWithoutExtension(name) {
  const leaf = basename(name)
  const at = leaf.lastIndexOf(".")
  return at <= 0 ? leaf : leaf.substring(0, at)
}

// A save-mode name keeps one leaf and no control characters. `/` is refused
// rather than flattened: a name field is not a path field, and a slash there
// would silently choose a different location than the one shown.
function cleanName(name) {
  let n = text(name).trim()
  if (n === "" || n === "." || n === "..") return ""
  n = n.replace(/[\u0000-\u001f\u007f]/g, "")
  if (n.includes("/")) return ""
  return n
}

function toFileUri(path) {
  const p = text(path)
  if (p === "") return "file:///"
  const parts = p.split("/")
  let out = ""
  for (let i = 0; i < parts.length; i++) {
    if (parts[i] === "") continue
    out += "/" + encodeURIComponent(parts[i])
  }
  return out === "" ? "file:///" : "file://" + out
}

function pathFromUri(uri) {
  const u = text(uri)
  const match = /^file:\/\/([^/]*)(\/.*)?$/i.exec(u)
  if (match === null) return ""
  const authority = match[1]
  if (authority !== "" && authority.toLowerCase() !== "localhost") return ""
  let p = match[2] ?? ""
  try {
    p = decodeURIComponent(p)
  } catch (error) {
    return ""
  }
  if (!p.startsWith("/") || p.includes("\0")) return ""
  return normalizePath(p)
}

// GTK's bookmark file: one `URI Label` line per entry, comments allowed, the
// label optional. Remote and non-file entries are kept verbatim so adding or
// removing one local bookmark never drops somebody else's network place.
function parseBookmarks(text) {
  const lines = text.split(/\r?\n/)
  const out = []
  const seen = Object.create(null)
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i]
    const trimmed = line.trim()
    if (trimmed === "" || trimmed.startsWith("#")) continue
    const space = trimmed.indexOf(" ")
    const uri = space < 0 ? trimmed : trimmed.substring(0, space)
    if (uri === "" || seen[uri]) continue
    seen[uri] = true
    const label = space < 0 ? "" : trimmed.substring(space + 1).trim()
    const path = pathFromUri(uri)
    out.push({
      uri: uri,
      path: path,
      label: label !== "" ? label : basename(path),
      local: path !== "",
      raw: line
    })
  }
  return out
}

function serializeBookmarks(list) {
  if (!Array.isArray(list)) return ""
  const lines = []
  for (let i = 0; i < list.length; i++) {
    const row = list[i]
    if (!row) continue
    if (row.local && text(row.path) !== "") {
      const uri = toFileUri(row.path)
      const label = text(row.label).replace(/[\r\n]+/g, " ").trim()
      lines.push(label !== "" ? uri + " " + label : uri)
    } else if (text(row.uri) !== "") {
      lines.push(text(row.raw) !== "" ? text(row.raw) : text(row.uri))
    }
  }
  return lines.length > 0 ? lines.join("\n") + "\n" : ""
}

function bookmarkFor(path, label) {
  const p = normalizePath(path)
  if (p === "" || p === "/") return null
  const name = text(label).trim()
  return {
    uri: toFileUri(p),
    path: p,
    label: name !== "" ? name : basename(p),
    local: true,
    raw: ""
  }
}

// The request's start directory and save name, resolved once here so the
// service and the window cannot disagree. `path` names a directory by
// contract; a caller opening a concrete file passes its parent and `name`.
function resolveStart(options, fallbackDir, home) {
  const raw = text(options?.path).trim()
  const expanded = expandHome(raw, home)
  let dir = expanded !== "" ? normalizePath(expanded, home) : ""
  if (dir === "" || !isAbsolutePath(expanded)) dir = normalizePath(fallbackDir, home)
  if (dir === "") dir = normalizePath(home)
  const defaultName = options?.mode === "save"
    ? cleanName(options?.name)
    : ""
  return { dir: dir, name: defaultName }
}

function normalizeOptions(raw) {
  const source = raw && typeof raw === "object" ? raw : {}
  let mode = text(source.mode).trim().toLowerCase()
  if (mode === "directory" || mode === "dir") mode = "folder"
  if (!MODES.includes(mode)) mode = "open"
  const multiple = mode === "save" ? false : source.multiple === true
  let minSize = finiteNumber(source.minSize ?? source.minBytes)
  let maxSize = finiteNumber(source.maxSize ?? source.maxBytes)
  if (minSize !== null && minSize < 0) minSize = null
  if (maxSize !== null && maxSize < 0) maxSize = null
  if (minSize !== null && maxSize !== null && minSize > maxSize) {
    const swap = minSize
    minSize = maxSize
    maxSize = swap
  }
  const title = text(source.title).trim().slice(0, 120)
  return {
    mode: mode,
    title: title !== "" ? title
      : mode === "save" ? "Save File" : mode === "folder" ? "Select Folder" : "Open File",
    multiple: multiple,
    filters: normalizeFilters(source.filters),
    minSize: minSize,
    maxSize: maxSize,
    path: text(source.path),
    name: mode === "save" ? cleanName(source.name) : "",
    source: "internal"
  }
}

function compareFoldedText(a, b) {
  return a < b ? -1 : a > b ? 1 : 0
}

function compareText(a, b) {
  return compareFoldedText(text(a).toLowerCase(), text(b).toLowerCase())
}

function isHiddenName(name) {
  return text(name).startsWith(".")
}

// Git sign bit severity: conflict, deleted, modified, renamed, added,
// untracked, then clean entries. Keep in lockstep with FileManagerGit.js.
function gitStatusRank(status) {
  const mask = Number(status) || 0
  if ((mask & 1) !== 0) return 0
  if ((mask & 2) !== 0) return 1
  if ((mask & 4) !== 0) return 2
  if ((mask & 8) !== 0) return 3
  if ((mask & 16) !== 0) return 4
  if ((mask & 32) !== 0) return 5
  return 6
}

// Directories first, then the requested column. `descending` reverses only
// the rows inside each group, so a descending sort never buries folders under
// files. Equal keys retain input order. Numeric and type ties use ascending
// names even when the primary field is descending.
//
// `options.foldersFirst` (default true) turns the directory grouping off, so a
// name sort interleaves folders and files. `options.hiddenLast` pins dot
// entries to the end regardless of the column direction, matching the two
// checkboxes in the picker's sort menu.
// Normalize the order once for direct comparisons and projected sort keys.
function rowSortOrder(key, descending, options) {
  const field = ["name", "size", "modified", "created", "type", "git"].includes(key)
    ? key : "name"
  const opts = options && typeof options === "object" ? options : {}
  return {
    field,
    descending: descending === true,
    // Type and Git sorting group every entry regardless of foldersFirst.
    foldersFirst: field !== "type" && field !== "git"
      && opts.foldersFirst !== false,
    hiddenLast: opts.hiddenLast === true
  }
}

// Exported library surface: FileManagerWindow.qml and the JS suites call
// this as Model.rowComparator; intra-file analysis cannot see those uses.
// codeql[js/unused-local-variable]
function rowComparator(key, descending, options) {
  return compareRowsBy(rowSortOrder(key, descending, options))
}

function compareRowsBy(order) {
  const { field, descending: dir, foldersFirst, hiddenLast } = order
  return (a, b) => {
    if (hiddenLast) {
      const ah = isHiddenName(a?.name)
      const bh = isHiddenName(b?.name)
      if (ah !== bh) return ah ? 1 : -1
    }
    if (foldersFirst) {
      const ad = a?.isDir === true
      const bd = b?.isDir === true
      if (ad !== bd) return ad ? -1 : 1
    }
    let result = 0
    if (field === "size") result = (Number(a?.size) || 0) - (Number(b?.size) || 0)
    else if (field === "modified") result = (Number(a?.modified) || 0) - (Number(b?.modified) || 0)
    else if (field === "created") result = (Number(a?.created) || 0) - (Number(b?.created) || 0)
    else if (field === "git") result = gitStatusRank(a?.gitStatus) - gitStatusRank(b?.gitStatus)
    else if (field === "type") {
      const typeOrder = compareText(a?.typeLabel, b?.typeLabel)
      // Direction belongs to the type grouping. Names within one type stay in
      // their natural ascending order, so flipping Type sorting cannot look
      // like a filename sort toggle.
      if (typeOrder !== 0) return dir ? -typeOrder : typeOrder
      return compareText(a?.name, b?.name)
    } else result = compareText(a?.name, b?.name)
    // Timestamps and sizes collide often (a copied folder, several files from
    // one archive). Falling back to the name makes those clicks visibly reorder
    // the listing instead of leaving the previous order untouched.
    if (result === 0 && (field === "size" || field === "modified"
        || field === "created" || field === "git"))
      return compareText(a?.name, b?.name)
    return dir ? -result : result
  }
}

// A large unordered listing makes the comparator revisit each row many
// times. Extract its sort keys once, for this sort only.
function sortProjectedRows(list, order) {
  const { field, descending, foldersFirst, hiddenLast } = order
  const byType = field === "type"
  const byGit = field === "git"
  const numeric = field === "size" || field === "modified" || field === "created"
  const direction = descending ? -1 : 1
  const projected = list.map(row => {
    const name = text(row?.name)
    const group = (hiddenLast && name.startsWith(".") ? 2 : 0)
      + (foldersFirst && row?.isDir !== true ? 1 : 0)
    return {
      row, group, name: name.toLowerCase(),
      primary: numeric ? Number(row?.[field]) || 0
        : byGit ? gitStatusRank(row?.gitStatus)
        : byType ? text(row?.typeLabel).toLowerCase() : ""
    }
  })
  projected.sort((a, b) => {
    const group = a.group - b.group
    if (group !== 0) return group
    if (byType) {
      const type = compareFoldedText(a.primary, b.primary)
      return type !== 0 ? direction * type : compareFoldedText(a.name, b.name)
    }
    if (numeric || byGit) {
      const value = a.primary - b.primary
      return value === 0 ? compareFoldedText(a.name, b.name) : direction * value
    }
    return direction * compareFoldedText(a.name, b.name)
  })
  for (let i = 0; i < projected.length; i++) list[i] = projected[i].row
  return list
}

function sortedRowCopy(rows, order, compare) {
  const list = Array.isArray(rows) ? rows.slice() : []
  // Backend batches can already match the active sort. Preserve that order
  // after a single scan. Only unordered batches pay for key extraction.
  for (let i = 1; i < list.length; i++) {
    if (compare(list[i - 1], list[i]) > 0) {
      if (list.length >= 64 && !list.includes(undefined))
        return sortProjectedRows(list, order)
      list.sort(compare)
      break
    }
  }
  return list
}

function sortRows(rows, key, descending, options) {
  const order = rowSortOrder(key, descending, options)
  return sortedRowCopy(rows, order, compareRowsBy(order))
}

// A small patch needs few comparisons even when its rows land far apart.
// Find each insertion point, then copy the intervening run in one pass.
function mergeSparseRows(left, right, compare) {
  const out = new Array(left.length + right.length)
  let index = 0
  let at = 0
  for (const row of right) {
    let low = index
    let high = left.length
    while (low < high) {
      const mid = Math.floor((low + high) / 2)
      if (compare(left[mid], row) <= 0) low = mid + 1
      else high = mid
    }
    while (index < low) out[at++] = left[index++]
    out[at++] = row
  }
  while (index < left.length) out[at++] = left[index++]
  return out
}

// Merge one streamed batch into an already sorted list. `existing` is sorted
// with the same preferences, `incoming` is arbitrary backend order. Linear
// merge keeps the list ordered after every batch without re-sorting every row
// that has already painted.
function mergeRows(existing, incoming, key, descending, options) {
  const left = Array.isArray(existing) ? existing : []
  const order = rowSortOrder(key, descending, options)
  const compare = compareRowsBy(order)
  const right = sortedRowCopy(incoming, order, compare)
  if (left.length === 0) return right
  if (right.length === 0) return left
  if (compare(left[left.length - 1], right[0]) <= 0) return left.concat(right)
  if (compare(right[right.length - 1], left[0]) < 0) return right.concat(left)
  if (right.length * 64 <= left.length) return mergeSparseRows(left, right, compare)
  const out = []
  out.length = left.length + right.length
  let i = 0
  let j = 0
  let at = 0
  while (i < left.length && j < right.length) {
    if (compare(left[i], right[j]) <= 0) out[at++] = left[i++]
    else out[at++] = right[j++]
  }
  while (i < left.length) out[at++] = left[i++]
  while (j < right.length) out[at++] = right[j++]
  return out
}

function formatSize(bytes) {
  const n = Number(bytes)
  if (!Number.isFinite(n) || n < 0) return ""
  if (n < 1024) return Math.round(n) + " B"
  const units = ["KiB", "MiB", "GiB", "TiB", "PiB"]
  let value = n / 1024
  let unit = 0
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024
    unit++
  }
  return (Math.round(value * 10) / 10).toFixed(1) + " " + units[unit]
}

function formatModified(value) {
  if (value === undefined || value === null || value === "") return ""
  const date = value instanceof Date ? value : new Date(Number(value))
  const ms = date.getTime()
  if (!Number.isFinite(ms) || ms <= 0) return ""
  const pad = (n) => (n < 10 ? "0" : "") + n
  return date.getFullYear() + "-" + pad(date.getMonth() + 1) + "-"
    + pad(date.getDate()) + " " + pad(date.getHours()) + ":" + pad(date.getMinutes())
}

function fileNameFor(path) {
  const name = basename(path)
  return name !== "" ? name : "Untitled"
}

function requestFromJson(raw, home) {
  const source = text(raw).trim()
  if (source === "") return { options: normalizeOptions({}) }
  let parsed = null
  if (source.startsWith("{") || source.startsWith("[")) {
    try {
      parsed = JSON.parse(source)
    } catch (error) {
      return { error: "invalid JSON request" }
    }
  } else {
    parsed = { path: expandHome(source, home) }
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    return { error: "request must be a JSON object" }
  }
  return { options: normalizeOptions(parsed) }
}

if (typeof module !== "undefined") {
  module.exports = {
    MODES,
    globToRegExp,
    nameMatchesGlob,
    normalizeGlobs,
    allFilesFilter,
    normalizeFilters,
    nameMatchesFilter,
    nameMatchesQuery,
    sizeAllowed,
    expandHome,
    isAbsolutePath,
    normalizePath,
    joinPath,
    parentPath,
    basename,
    leafExtension,
    nameWithoutExtension,
    cleanName,
    toFileUri,
    pathFromUri,
    parseBookmarks,
    serializeBookmarks,
    bookmarkFor,
    resolveStart,
    normalizeOptions,
    isHiddenName,
    sortRows,
    mergeRows,
    formatSize,
    formatModified,
    fileNameFor,
    globToRegExpExact,
    mimeMatchesPattern,
    portalFilterMatches,
    legacyFilterPatterns,
    stripMnemonic,
    requestFromJson
  }
}
