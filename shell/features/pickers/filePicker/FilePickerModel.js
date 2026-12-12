.pragma library

// Pure file-picker model helpers (qs.features.pickers.filePicker).
//
// Everything here is data in, data out: request normalization, glob and size
// gates, GTK bookmark parsing/serialization, lexical path math, sorting and
// the two formatted readouts the window renders. No Qt imports, no filesystem
// calls - the window owns FolderListModel and FileView, and the service owns
// the request lifecycle.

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

function compareText(a, b) {
  const x = text(a).toLowerCase()
  const y = text(b).toLowerCase()
  return x < y ? -1 : x > y ? 1 : 0
}

function isHiddenName(name) {
  return text(name).startsWith(".")
}

// Directories first, then the requested column. `descending` reverses only
// the rows inside each group, so a descending sort never buries folders under
// files. The sort is stable for equal keys (creation order), which keeps two
// files with the same timestamp from swapping on every repaint.
//
// `options.foldersFirst` (default true) turns the directory grouping off, so a
// name sort interleaves folders and files. `options.hiddenLast` pins dot
// entries to the end regardless of the column direction, matching the two
// checkboxes in the picker's sort menu.
// One comparator factory, so a full sort and a streamed merge can never
// disagree about where a row belongs. Building it once per batch keeps the
// per-row cost to the actual field comparison.
function rowComparator(key, descending, options) {
  const field = ["name", "size", "modified", "type"].includes(key) ? key : "name"
  const dir = descending === true
  const opts = options && typeof options === "object" ? options : {}
  // Type sorting is a request to see types together. Folder grouping would
  // split those groups, so it is ignored for this column only; the stored
  // preference is untouched and applies again on the next sort column.
  const foldersFirst = field !== "type" && opts.foldersFirst !== false
  const hiddenLast = opts.hiddenLast === true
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
    if (result === 0 && (field === "size" || field === "modified"))
      return compareText(a?.name, b?.name)
    return dir ? -result : result
  }
}

function sortRows(rows, key, descending, options) {
  const list = Array.isArray(rows) ? rows.slice() : []
  list.sort(rowComparator(key, descending, options))
  return list
}

// Merge one streamed batch into an already sorted list. `existing` is sorted
// with the same preferences, `incoming` is arbitrary backend order. Linear
// merge keeps the list ordered after every batch without re-sorting every row
// that has already painted.
function mergeRows(existing, incoming, key, descending, options) {
  const left = Array.isArray(existing) ? existing : []
  const compare = rowComparator(key, descending, options)
  const right = Array.isArray(incoming) ? incoming.slice() : []
  right.sort(compare)
  if (left.length === 0) return right
  if (right.length === 0) return left
  if (compare(left[left.length - 1], right[0]) <= 0) return left.concat(right)
  if (compare(right[right.length - 1], left[0]) < 0) return right.concat(left)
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

// Pseudo filesystems and system mounts that a file picker should never offer
// as a destination. `/proc/mounts` carries dozens of them and only the real,
// user-visible mounts belong in the sidebar.
const PSEUDO_FS = {
  proc: true, sysfs: true, devtmpfs: true, devpts: true, tmpfs: true,
  ramfs: true, cgroup: true, cgroup2: true, securityfs: true, pstore: true,
  efivarfs: true, bpf: true, autofs: true, debugfs: true, tracefs: true,
  configfs: true, mqueue: true, hugetlbfs: true, fusectl: true,
  binfmt_misc: true, rpc_pipefs: true, nsfs: true, selinuxfs: true,
  nfsd: true, overlay: true, squashfs: true, "fuse.gvfsd-fuse": true,
  "fuse.gvfs": true, "fuse.portal": true, "fuse.lxcfs": true,
  "fuse.doc": true, none: true
}

const SYSTEM_MOUNT_ROOTS = ["/proc", "/sys", "/dev", "/run/user",
  "/run/credentials", "/run/lock", "/boot", "/efi", "/snap",
  "/var/lib", "/var/snap", "/etc", "/tmp"]

// /proc/mounts escapes space, tab, newline and backslash as three octal
// digits. A mount label with a space would otherwise split the line.
function mountUnescape(value) {
  return text(value).replace(/\\([0-7]{3})/g, function(_, oct) {
    return String.fromCharCode(parseInt(oct, 8))
  })
}

function visibleMount(source, target, fstype) {
  if (target === "" || target === "/" || source === "") return false
  if (fstype === "" || PSEUDO_FS[fstype] === true) return false
  // A removable drive under /run/media is a real destination even though the
  // rest of /run is system state.
  if (!target.startsWith("/run/media/")) {
    for (let i = 0; i < SYSTEM_MOUNT_ROOTS.length; i++) {
      const root = SYSTEM_MOUNT_ROOTS[i]
      if (target === root || target.startsWith(root + "/")) return false
    }
  }
  if (source.startsWith("/dev/")) return true
  if (target.startsWith("/media/") || target.startsWith("/mnt/")
    || target.startsWith("/run/media/")) return true
  // Network mounts can live anywhere under the home folder.
  return fstype === "nfs" || fstype === "nfs4" || fstype === "cifs"
    || fstype === "smb3" || fstype === "sshfs" || fstype === "davfs"
    || fstype === "9p" || fstype === "ceph" || fstype === "glusterfs"
    || fstype.startsWith("fuse.sshfs") || fstype.startsWith("fuse.davfs")
}

// The Devices section's rows, from the text of /proc/mounts. The target's leaf
// is the label (underscores become spaces, as udisks2 formats them); the path
// is what the row opens. Duplicate targets are collapsed, and the list is
// alphabetical so a replugged drive keeps its place.
function parseMounts(raw) {
  const out = []
  const seen = {}
  const lines = text(raw).split("\n")
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i].trim()
    if (line === "" || line.startsWith("#")) continue
    const parts = line.split(/\s+/)
    if (parts.length < 3) continue
    const source = mountUnescape(parts[0])
    const target = mountUnescape(parts[1])
    const fstype = mountUnescape(parts[2])
    if (!visibleMount(source, target, fstype)) continue
    const path = normalizePath(target)
    if (path === "" || path === "/" || seen[path] === true) continue
    seen[path] = true
    let label = basename(path).replace(/_/g, " ")
    if (label === "") label = source
    out.push({ label: label, path: path, icon: "hard-drive" })
  }
  out.sort(function(a, b) { return compareText(a.label, b.label) })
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

function filterSummary(filters) {
  if (!Array.isArray(filters) || filters.length === 0) return ""
  return filters.map((f) => (Array.isArray(f.globs) ? f.globs.join(" ") : "")).join("; ")
}

function fileNameFor(path) {
  const name = basename(path)
  return name !== "" ? name : "Untitled"
}

// MediaInfo's JSON is much larger than a preview panel. Reduce it to the six
// facts a person actually checks before opening a media file, each paired with
// the icon the panel draws beside it. Malformed or empty output is not an
// error: no rows simply means the panel stays compact.
function mediaSummary(raw) {
  let doc = null
  try {
    doc = JSON.parse(String(raw ?? ""))
  } catch (error) {
    return []
  }
  const media = doc && doc.media
  const tracks = media && media.track
  if (!Array.isArray(tracks)) return []
  const trackOf = (type) => tracks.find((track) => String(track?.["@type"] ?? "").toLowerCase() === type) ?? null
  const general = trackOf("general")
  const video = trackOf("video")
  const audio = trackOf("audio")
  const valueOf = (track, key) => {
    if (!track) return ""
    return text(track[key + "_String"]) || text(track[key])
  }
  const out = []
  const add = (icon, label, value) => {
    const clean = text(value)
    if (clean !== "") out.push({ icon: icon, label: label, value: clean })
  }
  const duration = (track) => {
    if (!track) return ""
    const seconds = Math.round(Number(track.Duration))
    if (!Number.isFinite(seconds) || seconds <= 0) return valueOf(track, "Duration")
    const h = Math.floor(seconds / 3600)
    const m = Math.floor((seconds % 3600) / 60)
    const s = seconds % 60
    return h > 0 ? h + ":" + String(m).padStart(2, "0") + ":" + String(s).padStart(2, "0")
      : m + ":" + String(s).padStart(2, "0")
  }

  add("clock", "Duration", duration(general))
  const width = Number(video?.Width)
  const height = Number(video?.Height)
  if (Number.isFinite(width) && Number.isFinite(height) && width > 0 && height > 0) {
    add("frame", "Resolution", Math.round(width) + " x " + Math.round(height))
  }
  add("clapperboard", "Video", valueOf(video, "Format"))
  add("headphones", "Audio", valueOf(audio, "Format"))
  const channels = Number(audio?.Channels)
  if (Number.isFinite(channels) && channels > 0) add("headset", "Channels", channels + " ch")
  const rate = Number(audio?.SamplingRate)
  if (Number.isFinite(rate) && rate > 0) add("chart", "Sample rate", Math.round(rate / 100) / 10 + " kHz")
  const fps = Number(video?.FrameRate)
  if (Number.isFinite(fps) && fps > 0) add("gauge", "Frame rate", Math.round(fps * 100) / 100 + " fps")
  const bitrate = Number(general?.OverallBitRate) || Number(video?.BitRate) || Number(audio?.BitRate)
  if (Number.isFinite(bitrate) && bitrate > 0) add("gauge", "Bitrate", Math.round(bitrate / 1000) + " kbps")
  if (out.length === 0) add("file", "Format", valueOf(general, "Format"))
  return out.slice(0, 6)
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
    parseMounts,
    formatSize,
    formatModified,
    filterSummary,
    mediaSummary,
    fileNameFor,
    requestFromJson
  }
}
