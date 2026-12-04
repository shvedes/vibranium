// Pure-JS clipboard helpers: type detection, icons, formatting, search.
// No Qt imports - unit-drivable, fast, allocation-aware. Every derived
// display string lives here so the service stays a thin state machine
// and the unit suite can pin the exact user-facing copy.
.pragma library

.import "../launcher/CalcLib.js" as Calc
.import "../../common/math/FuncLib.js" as Func
.import "../../common/text/SearchLib.js" as SL
.import "../../common/text/Format.js" as Format
.import "../../common/text/Clock.js" as ClockFmt
.import "../../common/text/Duration.js" as DurationFmt
.import "../../common/text/StringUtils.js" as SU
.import "../../common/collections/StoreGuards.js" as StoreGuards
.import "../../common/text/FileUri.js" as FileUri
.import "../../common/theme/FileIcons.js" as FileIcons

// Icon basenames under shell/assets/icons, canonicalized in
// common/theme/FileIcons.js so clipboard rows and file views share one
// table. Kept under this name so the builders below read unchanged.
const ICONS = {
  text: "text",
  math: "math",
  calculator: "calculator",
  url: "link",
  archive: "file-archive",
  folder: "file-folder",
  foldergit: "file-folder-git",
  folders: "file-folders",
  file: "file",
  files: "files",
  image: "file-image",
  db: "file-db",
  diff: "file-diff",
  font: "file-font",
  music: "file-music",
  pdf: "file-pdf",
  svg: "file-svg",
  xls: "file-xls",
  secret: "lock",
  network: "file-network"
}

const ARCHIVE_EXTS = {
  zip: true, tar: true, gz: true, tgz: true, bz2: true,
  xz: true, "7z": true, rar: true, zst: true, lz: true, lzma: true
}

const IMAGE_EXTS = {
  png: true, jpg: true, jpeg: true, webp: true, gif: true,
  bmp: true, tiff: true, tif: true, svg: true, avif: true,
  heic: true, heif: true
}

// Extension -> MIME value for image previews and snapshots. Anything unknown
// falls back to image/png.
const IMAGE_MIMES = Object.assign(Object.create(null), {
  png: "image/png", jpg: "image/jpeg", jpeg: "image/jpeg",
  webp: "image/webp", gif: "image/gif", bmp: "image/bmp",
  tiff: "image/tiff", tif: "image/tiff", svg: "image/svg+xml",
  avif: "image/avif", heic: "image/heic", heif: "image/heif"
})

// Extension sets that steer preview rendering and row icons.
const VIDEO_EXTS = {
  mp4: true, mkv: true, webm: true, mov: true, avi: true, m4v: true
}

const PDF_EXTS = { pdf: true }
const SHEET_EXTS = { xls: true, xlsx: true, ods: true, csv: true, tsv: true }
const DB_EXTS = {
  db: true, sqlite: true, sqlite3: true, sql: true, mdb: true, accdb: true
}

const FONT_EXTS = {
  ttf: true, otf: true, woff: true, woff2: true, eot: true, fon: true, pfb: true
}
const MUSIC_EXTS = {
  mp3: true, flac: true, ogg: true, oga: true, opus: true, wav: true,
  m4a: true, aac: true, wma: true, mid: true, midi: true, it: true, xm: true
}
const CODE_EXTS = {
  rs: true, ts: true, tsx: true, js: true, jsx: true, mjs: true, cjs: true,
  py: true, c: true, h: true, cc: true, cpp: true, hh: true, hpp: true,
  go: true, rb: true, java: true, kt: true, kts: true, swift: true,
  lua: true, sh: true, bash: true, zsh: true, fish: true, nu: true,
  vim: true, el: true, nix: true, pl: true, pm: true, php: true, cs: true,
  dart: true, zig: true, hs: true, ml: true,
  clj: true, ex: true, exs: true, erl: true, gleam: true, rkt: true,
  vue: true, svelte: true, astro: true,
  html: true, htm: true, css: true, scss: true, sass: true, less: true,
  styl: true, xml: true, json: true, jsonc: true, json5: true, toml: true,
  yaml: true, yml: true, ini: true, cfg: true, conf: true,
  service: true, timer: true, socket: true, desktop: true,
  properties: true, env: true, gradle: true, cmake: true, mk: true,
  makefile: true, dockerfile: true, justfile: true,
  editorconfig: true, proto: true, graphql: true, gql: true,
  prisma: true, tf: true, tfvars: true, hcl: true, md: true, markdown: true,
  rst: true, adoc: true, org: true, tex: true, bib: true
}

// Regexes hoisted to module scope. QML's JS engine allocates a fresh
// RegExp object for every literal evaluated at runtime - a literal sitting
// inside a function body gets re-allocated on every single call. None of
// these are used with exec/test under the g flag across repeated calls
// (the one case where sharing an instance is unsafe due to lastIndex
// state), so one instance per pattern is behavior-identical.
const RE_ANY_WS = /\s/
const RE_WS_SPLIT = /\s+/
const RE_HTTP_WWW = /^(https?:\/\/|www\.)/i
const RE_SCHEME_STRIP = /^[a-z0-9+.-]+:\/\//i
// Scheme (+ optional host) matcher shared by isNetworkUri (scheme only)
// and buildSubLeft (scheme+host, for "PROTO - host" subtext). Host group
// is "*" not "+": a bare "proto://" with nothing after it still counts as
// network in isNetworkUri, and buildSubLeft now falls back to
// "PROTO location" instead of "Network storage" for that same edge case.
const RE_URI_SCHEME_HOST = /^([a-z0-9+.-]+):\/\/([^\/?#]*)/i
// Bare number: optional sign, digits with optional fraction, optional
// exponent ("42", "-3.14", "+.5", "1e6"). The launcher's calculator
// deliberately rejects lone numbers so they never hide apps - here they
// are exactly what gets the math icon, so they need their own check.
const RE_NUMBER_TEXT = /^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$/

// Icon basename for a concrete filesystem path, canonicalized in
// common/theme/FileIcons.js. Falls back to "" so callers decide their
// own generic.
function extIconName(path) {
  return FileIcons.extIconName(path)
}

function isVideo(path) {
  return extIn(path, VIDEO_EXTS)
}

const NETWORK_SCHEMES = {
  ftp: true, ftps: true, sftp: true, smb: true, cifs: true,
  nfs: true, ssh: true, scp: true, rsync: true, webdav: true,
  dav: true, davs: true, afp: true, s3: true, nmb: true
}

// Scheme -> display label for the subtext ("SMB • server"). Unknown
// schemes fall back to the uppercased scheme itself.
const NETWORK_PROTO_LABELS = {
  ftp: "FTP", ftps: "FTPS", sftp: "SFTP", smb: "SMB", cifs: "CIFS",
  nfs: "NFS", ssh: "SSH", scp: "SCP", rsync: "RSYNC", webdav: "WebDAV",
  dav: "WebDAV", davs: "WebDAVS", afp: "AFP", s3: "S3", nmb: "NMB"
}

// Membership in the share-scheme table, case-insensitively. The table is the
// single place the scheme list lives; isNetworkUri reads it too.
function isNetworkScheme(s) {
  if (typeof s !== "string") return false
  return NETWORK_SCHEMES[s.toLowerCase()] === true
}

function isNetworkUri(s) {
  const t = String(s).trim()
  const m = t.match(RE_URI_SCHEME_HOST)
  if (!m) return false
  return isNetworkScheme(m[1])
}

// "number" for a bare number ("42", "-3.14"), "expr" for a valid
// arithmetic expression under the launcher calculator's own definition
// ("2+2", "(1+2)*3"), "func" for a single correct function-of-x
// ("x^2", "y = sin(x)" - the static preview graph's gate), "" otherwise.
// Single-line only: multi-line pastes stay text, and over-long input is
// rejected before the evaluators ever see it. A lone variable ("x") is
// valid math but not a curve worth a viewport - it stays text.
function mathTextKind(s) {
  const t = String(s || "").trim()
  if (t === "" || t.length > 256) return ""
  if (t.indexOf("\n") >= 0 || t.indexOf("\r") >= 0) return ""
  if (RE_NUMBER_TEXT.test(t)) return "number"
  try {
    if (Calc.tryEvaluate(t) !== null) return "expr"
  } catch (e) {}
  try {
    const fr = Func.tryParseFunction(t)
    return (fr !== null && !Func.isBareVariable(fr.body)) ? "func" : ""
  } catch (e) {
    return ""
  }
}

// Plottable body for a text snippet, or "" when it is not a single
// correct function. The preview pane binds its static graph to this -
// same curve the launcher draws live.
function funcBodyFor(s) {
  try {
    const r = Func.tryParseFunction(String(s || ""))
    if (!r || Func.isBareVariable(r.body)) return ""
    return String(r.body)
  } catch (e) {
    return ""
  }
}

// A plain-text snippet that is really an absolute (or ~) path pointing
// at an image file. Promoted to a live image entry by the service.
// Rejects whitespace/newlines and everything without an image extension;
// `home` is injected so "~" forms resolve without touching the fs.
function textImagePath(text, home) {
  const t = String(text || "").trim()
  if (t.length < 6 || t.length > 4096) return ""
  if (RE_ANY_WS.test(t)) return ""
  if (!isImageExt(t)) return ""
  let p = t
  if (FileUri.isFileUri(p)) {
    const parsed = parseUriList(p)
    if (parsed.length !== 1) return ""
    p = parsed[0]
  }
  if (!isImageExt(p)) return ""
  p = SU.expandHome(p, home)
  if (p.charAt(0) !== "/") return ""
  return p
}


// $HOME is injected by the service at boot so titles read ~/x/y instead
// of /home/u/x/y. Pure-lib (and therefore unit-test friendly).
let HOME = ""
function setHome(h) { HOME = String(h || "") }

function isUrl(s) {
  const t = String(s).trim()
  if (t.length < 4) return false
  // ftp is in NETWORK_SCHEMES, so isNetworkUri already ate every ftp://
  // string above - no ftp:// branch needed in the regex below.
  if (isNetworkUri(t)) return false
  return RE_HTTP_WWW.test(t) && t.indexOf(" ") < 0
}

function extOf(path) {
  return SU.leafExt(path)
}

// Shared membership check - every isX(path) below is extOf(path) tested
// against one of the *_EXTS tables. One helper instead of N copies.
function extIn(path, extSet) {
  return extSet[extOf(path)] === true
}

function isArchive(path) {
  return extIn(path, ARCHIVE_EXTS)
}

function isImageExt(path) {
  return extIn(path, IMAGE_EXTS)
}

function isImageMime(mime) {
  return String(mime).toLowerCase().indexOf("image/") === 0
}

function mimeForExt(path) {
  const m = IMAGE_MIMES[extOf(path)]
  return m !== undefined ? m : "image/png"
}

// Copy time, canonicalized in common/text/Clock.js. Follows the shell's
// TimeFormat config (12/24-hour) instead of the OS locale. Same calendar
// day -> clock time, otherwise the day rides along. `use12h` is optional
// (defaults to 24-hour) so callers without a config still render.
// `now` is injectable so tests stay deterministic.
function formatTime(ts, now, use12h) {
  return ClockFmt.formatTime(ts, now, use12h === true)
}

function formatSize(bytes) {
  return Format.formatFileSize(bytes)
}

// Text titles collapse whitespace and cap length, canonicalized in
// common/text/StringUtils.js.
function truncateText(s, max) {
  return SU.truncateText(s, max)
}

// Path titles cut from the FRONT, canonicalized in
// common/text/StringUtils.js.
function truncatePath(path, max) {
  return SU.truncatePath(path, max)
}

// Display form: $HOME shrinks to "~" so more real path fits a title.
function homeTilde(path) {
  const p = String(path)
  if (HOME === "" || HOME === "/") return p
  if (p === HOME) return "~"
  if (p.indexOf(HOME + "/") === 0) return "~" + p.substring(HOME.length)
  return p
}

// Strip a leading "file://" so titles read as plain paths. Uri-list
// parsing already removes it; this covers raw/plain-text copies that
// still carry the scheme.
function stripFileScheme(s) {
  const t = String(s)
  // Seven characters decide this, and the test used to lowercase the WHOLE
  // path to ask - a copy of a multi-kilobyte URI per row per rebuild. The
  // prefix is lowercased instead; the verdict is the same.
  return FileUri.isFileUri(t) ? t.substring(7) : t
}

function countWords(s) {
  const t = String(s).trim()
  if (t === "") return 0
  return t.split(RE_WS_SPLIT).length
}

function countSymbols(s) {
  return String(s).length
}

// Search haystack: title + subtext + peeked preview + mime/type hints.
// Secrets contribute ONLY the generic hint - their payload never enters
// any searchable surface.
function hayFor(entry) {
  // The fields the hay is built from, captured before it is built so the
  // cache below can be validated against exactly what it read.
  const title = entry.title ? String(entry.title) : ""
  const subLeft = entry.subLeft ? String(entry.subLeft) : ""
  const preview = entry.preview ? String(entry.preview).substring(0, 200) : ""
  const mime = entry.mime ? String(entry.mime) : ""
  const type = String(entry.type || "")
  // Every rebuild re-derives every row it shows - a mode switch, a time-format
  // change, the panel re-deriving after a capture - and each derive asked for
  // the same hay over fields that had not moved. Building it is a join, a
  // toLowerCase, a split, a dedupe and a join again over ~250 characters, and
  // it measured as the single largest cost of a clipboard rebuild (27% of the
  // profile for the rows it was rebuilding).
  //
  // Stored on the row and stamped with the fields the hay was built from, not
  // keyed on identity alone: entries are mutated in place (deriveEntry writes
  // title and subLeft back onto them, a title decode replaces title/content
  // later), so identity does not say the hay still holds. The stamp is five
  // object reads and a string compare against a build that lowercases and
  // re-splits the whole text.
  //
  // The row owns its cache rather than a side table keyed by the row, because
  // every derive on a fresh copy (`_promote` and `_patch` both derive an
  // Object.assign clone) mints a key that dies with that call. A side table
  // whose keys are that short-lived hands its values back across a collection
  // boundary, and the strings in them are the row's own display text; the row
  // holding them keeps them alive exactly as long as the row itself does.
  // `hayCache` is cache-only: exportEntry and _projectEntry name their fields
  // explicitly, so it never reaches the persisted document or an IPC reply.
  const hit = entry.hayCache
  if (hit !== undefined && hit.title === title && hit.subLeft === subLeft
    && hit.preview === preview && hit.mime === mime && hit.type === type)
    return hit.hay
  const parts = []
  if (title !== "") parts.push(title)
  if (subLeft !== "") parts.push(subLeft)
  if (preview !== "") parts.push(preview)
  if (mime !== "") parts.push(mime)
  parts.push(type)
  if (type === "secret") parts.push("secret credentials password")
  if (type === "network") parts.push("network storage ftp sftp smb nfs ssh s3")
  // Lowercase once, dedupe via SearchLib (prototype-less, for the reason
  // stated there - a plain {} drops "constructor" / "__proto__" words).
  const raw = parts.join(" ").toLowerCase()
  const hay = SL.dedupeWords(raw.split(RE_WS_SPLIT)).join(" ")
  entry.hayCache = {
    title: title, subLeft: subLeft, preview: preview, mime: mime, type: type, hay: hay
  }
  return hay
}

function wordsFor(hay) {
  return String(hay).split(" ")
}

// Tokenized AND search with substring-beats-prefix scoring - light twin
// of LauncherLib.searchRecords, allocation-capped through `cap`.
function searchEntries(entries, query, cap) {
  const q = SL.normalizeQuery(query)
  if (q === "") return entries.slice(0, cap !== undefined ? cap : entries.length)
  const tokens = SL.splitTokens(q)
  // Parallel arrays, not one object per hit: a one-character query matches a
  // large share of the history, and minting a fresh {e, s} per hit is garbage
  // the next collection has to walk while the user is still typing. The scan
  // position is the push index, so no per-hit index field is needed either.
  const hitEntries = []
  const hitScores = []
  for (let i = 0; i < entries.length; i++) {
    const e = entries[i]
    const hay = e.hay || ""
    const words = e.words || hay.split(" ")
    // Whole-title exact match wins outright - typing a pinned app name
    // or a file basename lands on it before longer texts that merely
    // contain the same word.
    //
    // The lowercased title is kept on the entry, the way the caller already
    // keeps `hay` and `words` on it: a history of a thousand rows re-lowered
    // every title on every keystroke, and the title cannot change under a
    // scan.
    let baseScore = 0
    if (e.title !== undefined) {
      let lower = e.titleLower
      if (lower === undefined) {
        lower = String(e.title).toLowerCase()
        e.titleLower = lower
      }
      if (lower === q) baseScore = 600
    }
    let ok = true
    let total = baseScore
    for (let t = 0; t < tokens.length; t++) {
      const tok = tokens[t]
      if (SL.lengthReject(tok, hay)) { ok = false; break }
      let s = -1
      const idx = hay.indexOf(tok)
      if (idx >= 0) {
        const wordStart = idx === 0 || hay[idx - 1] === " "
        // Exact whole-word token beats a same-offset substring hit.
        const exact = words.indexOf(tok) >= 0 ? 250 : 0
        s = 2000 - idx * 10 - (wordStart ? 0 : 500) + exact
      } else {
        // word-prefix chain fallback
        let qi = 0
        for (let w = 0; w < words.length && qi < tok.length; w++) {
          const word = words[w]
          if (word.charCodeAt(0) === tok.charCodeAt(qi)) {
            let take = 1
            while (take < word.length && qi + take < tok.length
              && word.charCodeAt(take) === tok.charCodeAt(qi + take)) take++
            qi += take
          }
        }
        if (qi === tok.length) s = 10
      }
      if (s < 0) { ok = false; break }
      total += s
    }
    if (ok) {
      hitEntries.push(e)
      hitScores.push(total)
    }
  }
  // Rank an order array over the hits and materialize only the cap. The
  // explicit position tiebreak keeps equal scores in scan order instead of
  // relying on the engine's sort being stable.
  const m = hitEntries.length
  const order = new Array(m)
  for (let i = 0; i < m; i++) order[i] = i
  order.sort((a, b) => hitScores[b] - hitScores[a] || a - b)
  const n = Math.min(m, cap !== undefined ? cap : m)
  const out = new Array(n)
  for (let i = 0; i < n; i++) out[i] = hitEntries[order[i]]
  return out
}

// Credential hint mimes, as one predicate. The read path decides from this
// whether a paste is a credential at all, and detectType() below decides the
// same thing to type a row; two copies of the hint list would let them
// disagree about the same mime.
function isCredentialMimeTypes(types) {
  const seen = types || []
  for (let i = 0; i < seen.length; i++) {
    const m = String(seen[i]).toLowerCase()
    if (m.indexOf("password") >= 0 || m.indexOf("sensitive") >= 0
      || m.indexOf("x-kde-pass") >= 0 || m.indexOf("keepassxc") >= 0
      || m.indexOf("secret") >= 0 || m.indexOf("credential") >= 0
      || m.indexOf("keepass") >= 0 || m.indexOf("1password") >= 0
      || m.indexOf("bitwarden") >= 0 || m.indexOf("lastpass") >= 0)
      return true
  }
  return false
}

// Type decision order: credential hint mimes first (KeePassXC & friends),
// then embedded images, then URI lists, then plain-text classification.
function detectType(mimeTypes, content, filePaths) {
  const mimes = (mimeTypes || []).map(m => String(m).toLowerCase())
  const has = name => {
    for (let i = 0; i < mimes.length; i++)
      if (mimes[i].indexOf(name) >= 0) return true
    return false
  }
  if (isCredentialMimeTypes(mimes)) return "secret"
  for (let i = 0; i < mimes.length; i++)
    if (isImageMime(mimes[i])) return "image"
  if (has("text/uri-list") && filePaths && filePaths.length > 0) {
    if (filePaths.length === 1) {
      const p = filePaths[0]
      if (isImageExt(p)) return "image"
      if (isArchive(p)) return "archive"
      return "file" // folder-vs-file correction arrives with the stat probe
    }
    return "files"
  }
  const t = String(content || "").trim()
  if (t === "") return "text"
  // Single network URI (ftp, sftp, smb, etc.) - treat as network storage, not generic url
  if (isNetworkUri(t)) return "network"
  // List of network URIs (one per line)
  const nlIdx = t.indexOf("\n")
  if (nlIdx >= 0) {
    const lines = t.split("\n").map(s => s.trim()).filter(s => s !== "" && s.charAt(0) !== "#")
    let net = 0
    for (let i = 0; i < lines.length; i++) if (isNetworkUri(lines[i])) net++
    if (net > 0 && net === lines.length) return "network"
  }
  // text/uri-list that was actually network URIs dropped by parseUriList.
  // Grab line 0 via substring instead of a second split("\n") over the
  // whole string - the first split above already paid that cost once.
  if (has("text/uri-list")) {
    const firstLine = nlIdx >= 0 ? t.substring(0, nlIdx) : t
    if (isNetworkUri(firstLine.trim())) return "network"
  }
  if (isUrl(t)) return "url"
  return "text"
}

function iconForType(type) {
  const t = ICONS[String(type)]
  return t !== undefined ? t : ICONS.text
}

// The uri a network entry names: its filePaths when the copy carried them,
// otherwise the first non-comment line of the raw payload (a uri-list may
// lead with "#" headers). The title and the subtext both read this, so the
// two cannot name different locations for one row.
function firstNetworkUri(entry) {
  if (entry.filePaths && entry.filePaths.length > 0) return String(entry.filePaths[0])
  const lines = String(entry.raw || "").split("\n")
  for (let i = 0; i < lines.length; i++) {
    const l = lines[i].trim()
    if (l !== "" && l.charAt(0) !== "#") return l
  }
  return ""
}

// Every network uri the entry carries, filePaths when present and the raw
// non-comment lines otherwise.
function networkUris(entry) {
  if (entry.filePaths && entry.filePaths.length > 0) {
    return entry.filePaths.filter(isNetworkUri)
  }
  return String(entry.raw || "").split("\n")
    .map(s => s.trim())
    .filter(s => s !== "" && s.charAt(0) !== "#" && isNetworkUri(s))
}

// Title + icon. Mutates entry. Path-bearing rows keep the full tilde-folded
// path as the title and flag pathLike:true - the row Text then elides from
// the LEFT so a long location always ends in the visible file name. Only an
// extreme cap remains here as haystack/storage hygiene.
function buildTitleSub(entry) {
  const type = entry.type

  // A share's title: the first real URI, with the scheme stripped so the
  // row elides from the left toward the visible file name.
  function networkTitle() {
    const uri = firstNetworkUri(entry)
    const stripped = uri.replace(RE_SCHEME_STRIP, "")
    entry.title = safePath(stripped !== "" ? stripped : uri)
    if (entry.title.trim() === "" || entry.title === "...") entry.title = "Network storage"
    entry.icon = ICONS.network
    entry.pathLike = true
  }

  // A multi-selection row: the item count and the collection glyph.
  function collectionTitle() {
    const n = entry.filePaths ? entry.filePaths.length : 0
    if (entry.allFolders) entry.title = n > 0 ? n + " folders" : "Folders"
    else entry.title = n > 0 ? n + " files" : "Files"
    entry.icon = entry.allFolders ? ICONS.folders : ICONS.files
    entry.pathLike = false
  }

  // A path-bearing row: the tilde-folded path is the title, the type picks
  // the folder/archive/file glyph, and a git work tree keeps the folder shape
  // but rides the git glyph.
  function pathTitle() {
    const p = safePath(stripFileScheme(entry.filePaths && entry.filePaths.length === 1
      ? entry.filePaths[0] : String(entry.raw)))
    entry.title = homeTilde(p)
    if (type === "folder") {
      const g = entry.git
      const isGit = g && typeof g === "object"
        && (String(g.branch || "") !== "" || g.detached === true)
      entry.icon = isGit ? (ICONS.foldergit || "file-folder-git") : ICONS.folder
    }
    else if (type === "archive") entry.icon = ICONS.archive
    else entry.icon = extIconName(p) || ICONS.file
    entry.pathLike = true
  }
  if (type === "secret") {
    entry.title = "Sensitive content"
    entry.icon = ICONS.secret
    entry.pathLike = false
    return
  }
  if (type === "url") {
    entry.title = truncateText(entry.raw, 64)
    entry.icon = ICONS.url
    entry.pathLike = false
    return
  }
  if (type === "text") {
    entry.title = truncateText(stripFileScheme(entry.raw), 72)
    if (entry.title.trim() === "") entry.title = "Empty text"
    const mk = mathTextKind(entry.raw)
    entry.icon = mk === "number" ? ICONS.calculator : (mk === "expr" || mk === "func") ? ICONS.math : ICONS.text
    entry.pathLike = false
    return
  }
  if (type === "image") {
    if (entry.filePaths && entry.filePaths.length === 1) {
      // Copied file: full path title (left-elided), image-icon flavor.
      const p = safePath(stripFileScheme(entry.filePaths[0]))
      entry.title = homeTilde(p)
      entry.icon = extIconName(p) || ICONS.image
      entry.pathLike = true
      return
    }
    // Snapshot off the clipboard: the bytes live in a cache file, not at a
    // user-facing path, so the row is named for what it is.
    entry.title = "Image"
    entry.icon = String(entry.mime).indexOf("svg") >= 0 ? ICONS.svg : ICONS.image
    entry.pathLike = false
    return
  }
  if (type === "file" || type === "folder" || type === "archive") return pathTitle()
  if (type === "network") return networkTitle()
  if (type === "files" || type === "folders") return collectionTitle()
  entry.title = truncateText(entry.raw, 64)
  entry.icon = iconForType(type)
  entry.pathLike = false
}

// Hard sanity cap so a corrupted uri-list cannot balloon entry objects;
// normal paths never come close.
function safePath(p) {
  const s = String(p || "")
  return s.length > 240 ? truncatePath(s, 240) : s
}

function prettyImageName(entry) {
  const ext = entry.filePaths && entry.filePaths.length === 1
    ? extOf(entry.filePaths[0]).toUpperCase() : ""
  if (ext !== "") return ext
  const m = String(entry.mime || "")
  if (m.indexOf("png") >= 0) return "PNG"
  if (m.indexOf("jpeg") >= 0 || m.indexOf("jpg") >= 0) return "JPEG"
  if (m.indexOf("gif") >= 0) return "GIF"
  if (m.indexOf("webp") >= 0) return "WEBP"
  return "Image"
}

// Subtext: what the thing IS, quantified. Parts join with " • ".
// Optional detail (sizes, recursive folder walks) only appears once the
// async probe delivered it - absent means pending, never fake.
// A row flagged missing (its open-on-Enter existence probe found the
// path gone) shows the flag instead: the size/resolution metadata is
// stale the moment the file is gone.
function buildSubLeft(entry) {
  if (entry && entry.missing === true)
    return String(entry.missingText || "File not found")

  // Network rows: the count, then protocol and host of the single location.
  // Nested because the type arms below are the only callers.
  function networkSub() {
    // Same URI source as the title, so the count and the title agree.
    const nets = networkUris(entry)
    if (nets.length > 1) return nets.length + " network locations"
    const single = nets[0] || ""
    // Extract protocol and host without URL global (not available in QML JS)
    const m = String(single).match(RE_URI_SCHEME_HOST)
    if (m) {
      const proto = NETWORK_PROTO_LABELS[m[1].toLowerCase()] || m[1].toUpperCase()
      const host = m[2].split("@").pop().split(":")[0]
      if (host && proto) return proto + " \u2022 " + host
      if (host) return host
      if (proto) return proto + " location"
    }
    return "Network storage"
  }

  // Multi-selection rows: item count, the folder share of it, the recursive
  // file count and the total size, in that order.
  function collectionSub() {
    const n = entry.filePaths ? entry.filePaths.length : (entry.fileCount || 0)
    const folders = entry.foldersCount || 0
    const allFolders = entry.allFolders === true
    let first
    if (allFolders) first = n + (n === 1 ? " folder" : " folders")
    else if (folders > 0) first = n + (n === 1 ? " item" : " items")
    else first = n + (n === 1 ? " file" : " files")
    const parts = [first]
    if (!allFolders && folders > 0 && folders < n)
      parts.push(folders + (folders === 1 ? " folder" : " folders"))
    if (entry.folderCount !== undefined && entry.folderCount > 0)
      parts.push(entry.folderCount + " files")
    if (entry.totalSize !== undefined && entry.totalSize > 0)
      parts.push(formatSize(entry.totalSize))
    return parts.join(" \u2022 ")
  }

  switch (entry.type) {
    case "secret":
      return "Credentials • Hidden"
    case "url":
      return "Web URL"
    case "text": {
      const w = countWords(entry.raw)
      const c = countSymbols(entry.raw)
      return w + (w === 1 ? " word" : " words") + " • " + c + " chars"
    }
    case "image": {
      const parts = []
      // A snapshot has no filename to carry its format, so keep the subtype
      // in the subtext now that the title reads simply "Image".
      if (entry.imageDataFile && (entry.filePaths || []).length === 0) {
        const subtype = prettyImageName(entry)
        if (subtype !== "Image") parts.push(subtype)
      }
      if (entry.imageW > 0 && entry.imageH > 0)
        parts.push(entry.imageW + "x" + entry.imageH)
      if (entry.fileSize !== undefined && entry.fileSize > 0)
        parts.push(formatSize(entry.fileSize))
      return parts.length > 0 ? parts.join(" • ") : "Image"
    }
    case "archive":
      return entry.fileSize !== undefined && entry.fileSize > 0
        ? "Archive • " + formatSize(entry.fileSize) : "Archive"
    case "file":
      return entry.fileSize !== undefined && entry.fileSize > 0
        ? formatSize(entry.fileSize) : "File"
    case "network":
      return networkSub()
    case "folder": {
      const parts = []
      if (entry.folderCount !== undefined && entry.folderCount !== null)
        parts.push(entry.folderCount + " files")
      if (entry.fileSize !== undefined && entry.fileSize > 0)
        parts.push(formatSize(entry.fileSize))
      return parts.length > 0 ? parts.join(" • ") : "Folder"
    }
    case "files":
    case "folders":
      return collectionSub()
    default:
      return ""
  }
}

// text/uri-list -> local paths ([] when remote URLs ride along).
function parseUriList(text) {
  const lines = SU.uriLines(text)
  const out = []
  for (let i = 0; i < lines.length; i++) {
    let line = lines[i]
    if (FileUri.isFileUri(line)) line = FileUri.pathOf(line)
    if (line.indexOf("://") > 0) continue // ftp://... etc are not files (handled as network)
    if (line.charAt(0) !== "/") continue
    out.push(line)
  }
  return out
}

function extractNetworkUris(text) {
  const lines = SU.uriLines(text)
  const out = []
  for (let i = 0; i < lines.length; i++) {
    if (isNetworkUri(lines[i])) out.push(lines[i])
  }
  return out
}

// --- secret codec ---
// Round-trip codec for the per-install XOR cipher: each code point is XORed
// with a repeating key and encoded as four hex digits, which keeps it lossless
// for arbitrary unicode (it works on char codes, not re-encoded UTF-8 bytes).
// Decoding it is an import read. The key travels inside the same file as
// the ciphertext, so what comes out is held in memory for the session and
// never written back under any key.
function hex4(n) {
  return ("000" + n.toString(16)).slice(-4)
}

// The encode half of the codec. No key means no encryption at all, which is
// why the history writer always generates one; a nullish payload is the empty
// string rather than the word "null".
function encryptSecret(s, key) {
  const text = SU.textOf(s)
  const k = SU.textOf(key)
  if (text === "") return ""
  if (k === "") return text
  let out = ""
  for (let i = 0; i < text.length; i++) {
    out += hex4(text.charCodeAt(i) ^ k.charCodeAt(i % k.length))
  }
  return out
}

// 32 random bytes as lowercase hex. This is the library's only random draw:
// the key is generated once per install and every other value is derived.
function generateKey() {
  let out = ""
  for (let i = 0; i < 32; i++) {
    const b = Math.floor(Math.random() * 256)
    out += (b < 16 ? "0" : "") + b.toString(16)
  }
  return out
}

function decryptSecret(hex, key) {
  key = String(key || "")
  if (key === "") return String(hex)
  const kl = key.length
  let out = ""
  const pairs = String(hex).length / 4
  for (let i = 0; i < pairs; i++) {
    const v = parseInt(hex.substring(i * 4, i * 4 + 4), 16)
    out += String.fromCharCode(v ^ key.charCodeAt(i % kl))
  }
  // Integrity gate: a wrong key yields garbage that must not be stashed as
  // a credential. Correct decryptions of real credentials are text, so an
  // output carrying lone surrogates, non-characters or C1 controls is not
  // a credential at all - the caller marks the row unavailable instead.
  // The codec supports NUL and C0 controls (round-tripped above), so those
  // stay allowed here; only values no valid string from this codec produces
  // on a correct key are rejected.
  for (let i = 0; i < out.length; i++) {
    const c = out.charCodeAt(i)
    if (c >= 0xD800 && c <= 0xDBFF) {
      const n = out.charCodeAt(i + 1)
      if (n >= 0xDC00 && n <= 0xDFFF) { i++; continue }
      return ""
    }
    if (c >= 0xDC00 && c <= 0xDFFF) return ""
    if (c === 0xFFFE || c === 0xFFFF) return ""
    if (c >= 0xFDD0 && c <= 0xFDEF) return ""
    if (c === 0x7F || (c >= 0x80 && c <= 0x9F)) return ""
  }
  return out
}

// file path -> encoded file:// URI, one encodeURIComponent per segment so
// spaces, "#" and unicode survive the trip through any consumer.
// Root must serialize as the canonical triple-slash form.
function toFileUri(path) {
  return FileUri.toUri(path)
}

// --- shell quoting and native helpers (always in memory) ---
// Single-quote escaping, canonicalized in StringUtils.shellQuote.
function sq(s) {
  return SU.shellQuote(s)
}

// wl-copy helpers - keep construction in JS, QML just calls CL.build*
//
// The payload-carrying commands are stdin jobs: the argv holds flags and the
// mime type only, and the bytes go to the child over its write channel, where
// they never reach /proc/<pid>/cmdline or a shell source string. Taking the
// value as a parameter is what put it in argv, so no builder here accepts one
// - a caller cannot hand a credential to these functions even by mistake.
function buildCopyTextCmd() {
  return ["wl-copy", "-n"]
}
function buildCopySecretCmd() {
  return ["wl-copy", "-n", "--sensitive", "--type", "text/plain"]
}
function buildCopyUriListCmd() {
  return ["wl-copy", "-n", "--type", "text/uri-list"]
}
// A snapshot's own bytes are offered under their recorded media type, so a
// re-serve keeps the clipboard an image instead of turning it into a path.
// wl-copy buffers the file before it claims the selection.
function buildCopyImageDataCmd(mime, path) {
  return ["sh", "-c", "wl-copy --type " + sq(mime) + " < " + sq(path)]
}
// A URI list reaches wl-copy as one quoted word instead of a stdin write.
// The data is a file:// URI, not credential material, and sq() keeps a path
// with spaces or quotes from splitting the command.
function buildCopyUrisCmd(uris) {
  return ["sh", "-c", "printf %s " + sq(uris) + " | wl-copy -n --type text/uri-list"]
}
function buildCopyImageFileCmd(path) {
  return buildCopyUrisCmd(toFileUri(path))
}
// Empty the system clipboard (wl-copy keeps serving the last offer even
// after the history entry is deleted - a fresh boot would re-offer the
// old content and the manager would re-capture it).
function buildClearCmd() {
  return ["wl-copy", "--clear"]
}
function buildMkdirCmd(imgDir, cacheDir) {
  return ["mkdir", "-p", "--", String(imgDir), String(cacheDir)]
}
function buildWatchCmd() {
  // Direct exec (no sh wrapper): the Process child IS wl-paste, so
  // shell teardown kills the watcher instead of orphaning it behind
  // a dead sh. Protocol unchanged: one __vc__ line per clipboard write.
  return ["wl-paste", "--watch", "sh", "-c", "printf \"__vc__\\n\""]
}

// Controller-side argv: every other child the service spawns. The Process
// objects stay in Clipboard.qml (a .pragma library carries no Qt types), so
// what moves here is the command line alone - the reviewable statement of
// which binaries this feature can run. None of these carries a payload: they
// name directories this feature created, snapshot files it wrote, or the mime
// list a read returns.
//
// The one argv deliberately NOT here is the `install -m 0600 -- /dev/null
// <history>` that creates the history node at its final mode. Its literal has
// to stay spelled in the controller, where the create-before-write gate
// lives: the history node is created at 0600 and every write is held back
// until the mode has been confirmed. No case under tests/shell/suites/
// asserts that gate, so it is verified by reading Clipboard.qml.
function buildEnsurePrivateDirsCmd(cacheDir, imgDir) {
  return ["install", "-d", "-m", "0700", "--", String(cacheDir), String(imgDir)]
}
// Clamp the history file to owner-only access.
function buildHistoryModeCmd(historyPath) {
  return ["chmod", "0600", "--", String(historyPath)]
}
function buildRmPathCmd(path) {
  return ["rm", "-f", "--", String(path)]
}
function buildRmPathsCmd(paths) {
  const out = ["rm", "-f", "--"]
  for (let i = 0; i < (paths || []).length; i++) out.push(String(paths[i]))
  return out
}
// One-shot: kill watchers orphaned by pre-fix generations (bare kill/pkill
// leaves wl-paste reparented). Matches only our own __vc__ protocol string,
// never a generic wl-paste.
function buildOrphanReapCmd() {
  return ["sh", "-c", "pkill -f 'wl-paste --watch.*__vc__' 2>/dev/null || true; exit 0"]
}
function buildListTypesCmd() {
  return ["wl-paste", "--list-types"]
}
function buildPasteUriListCmd() {
  return ["wl-paste", "--no-newline", "--type", "text/uri-list"]
}
function buildPasteTextCmd() {
  return ["wl-paste", "--no-newline"]
}

// Mime subtype -> snapshot file extension. The subtype of image/svg+xml is
// "svg+xml", which no *_EXTS table holds, so it maps back to "svg" here;
// "jpg" normalizes to "jpeg" so snapshots and mimeForExt agree. Anything
// unknown falls through to the stripped subtype, then to png.
const MIME_EXT = {
  "svg+xml": "svg", svg: "svg", jpeg: "jpeg", jpg: "jpeg"
}

// Unique destination per capture: history previews never mutate under an
// existing entry, and the sequence keeps two snapshots inside the same
// millisecond apart.
function snapshotPath(imgDir, ts, seq, mime) {
  const raw = SU.lowerTrim((String(mime).split("/")[1] || "png").split(";")[0])
  const ext = MIME_EXT[raw] || raw.split("+")[0] || "png"
  return String(imgDir) + "/t" + ts + "-" + seq + "." + ext
}

// Image snapshot - wl-paste needs shell redirection; emit size + sha without wc/cut pipes
function buildImageSnapshotCmd(mime, path) {
  return ["sh", "-c",
    "p=" + sq(path) + "; "
    + "if wl-paste --type " + sq(mime) + " > \"$p\" 2>/dev/null; then "
    + "chmod 0600 -- \"$p\" 2>/dev/null; "
    + "stat -c %s \"$p\" 2>/dev/null; "
    + "sha1sum \"$p\" 2>/dev/null; "
    + "else rm -f -- \"$p\"; echo EMPTY; fi"]
}
function buildDimCmd(path) {
  // Use [0] for first frame (GIFs) and no head pipe - format already single line
  return ["sh", "-c", "identify -format '%w %h\\n' " + sq(path + "[0]") + " 2>/dev/null || true"]
}

// File info - shell emits sizes and generic stat metadata; JS aggregates.
// For a single path:
//   stat -> one META line: birth time, mtime
//   dir  -> timeout-bounded find, awk-summed to "<count> <bytes>"
//   file -> stat -c %s
// For multiple: loop, prefix each chunk with marker so JS can group. META is
// single-path only: a selection has no one creation date to show.
// The find stays on one filesystem (-xdev) and dies after 10s; walks past
// 20000 files print TOOBIG instead of a sum so a home-directory copy can
// never wedge the probe.
function buildFileInfoCmd(paths) {
  if (!paths || paths.length === 0)
    return ["sh", "-c", "true"]
  const awkSum = "awk 'BEGIN{c=0;s=0;big=0} {c++; s+=$1; if(c>20000){print \"TOOBIG\"; big=1; exit}} END{if(!big) print c\" \"s}'"
  // Fixed format, no payload interpolation. %W is 0 on a filesystem without
  // a birth timestamp; the row layer omits that field rather than printing
  // 1970.
  const statMeta = "stat -c 'META|%W|%Y' -- "
  if (paths.length === 1) {
    const q = sq(paths[0])
    return ["sh", "-c",
      statMeta + q + " 2>/dev/null || true; "
      + "if [ -d " + q + " ]; then "
      + "echo DIR; timeout 10 find " + q + " -xdev -type f -printf '%s\n' 2>/dev/null | " + awkSum + "; "
      + "elif [ -f " + q + " ]; then "
      + "echo FILE; stat -c %s " + q + " 2>/dev/null || echo 0; "
      + "else echo MISSING; fi"]
  }
  let list = ""
  for (let i = 0; i < paths.length; i++)
    list += (i ? " " : "") + sq(paths[i])
  return ["sh", "-c",
    "for p in " + list + "; do "
    + "if [ -d \"$p\" ]; then "
    + "echo \"DIR $p\"; timeout 10 find \"$p\" -xdev -type f -printf '%s\n' 2>/dev/null | " + awkSum + "; echo \"ENDDIR\"; "
    + "elif [ -f \"$p\" ]; then "
    + "echo \"FILE $p\"; stat -c %s \"$p\" 2>/dev/null || echo 0; echo \"ENDFILE\"; "
    + "else echo \"MISSING $p\"; echo \"ENDMISSING\"; fi; "
    + "done"]
}

// Text probe - shell emits mime and head, JS decides binary vs text.
function buildTextProbeCmd(path) {
  return ["sh", "-c",
    "if [ -r " + sq(path) + " ]; then "
    + "file -b --mime " + sq(path) + " 2>/dev/null; "
    + "printf \"__HEAD__\\n\"; "
    + "head -c 24576 -- " + sq(path) + " 2>/dev/null || true; "
    + "else "
    + "echo \"binary\"; printf \"__HEAD__\\n\"; "
    + "fi"]
}

// Media probe - shell gates, JS parses the default dump and decides.
// The path is lowercased before the case so .MP3 matches the same way
// extOf() (which lowercases) matches inside isMediaPath().
function buildMediaInfoCmd(path) {
  return ["sh", "-c",
    "command -v mediainfo >/dev/null 2>&1 || exit 1; "
    + "p=" + sq(path) + "; "
    + "p=$(printf '%s' \"$p\" | tr '[:upper:]' '[:lower:]'); "
    + "case $p in "
    + "*.mp3|*.flac|*.ogg|*.oga|*.opus|*.wav|*.m4a|*.aac|*.wma|*.mid|*.midi|*.it|*.xm|*.mp4|*.mkv|*.webm|*.mov|*.avi|*.m4v) ;; "
    + "*) exit 1;; esac; "
    + "exec mediainfo -- " + sq(path) + " 2>/dev/null"]
}

// Git probe for a singular folder: read-only, one cheap script. A missing
// git binary or a failed status (not a work tree at all) answers GIT MISS
// and the folder card renders as today.
//
// Fork budget, deliberately three: the `status -b` call folds the branch
// header, the upstream, the ahead/behind counts AND the file list into one
// repo discovery, the log block carries hash/author/time/subject in one
// read, and the remote URL has no cheaper source than its own read. Every
// git runs guarded so one failure cannot kill the rest. The locale is
// pinned so a non-English environment can never reshape a parsed line:
// porcelain is stable by contract and %ct is numeric, but the guarantee
// should not have to be re-derived per line. The status uses
// --untracked-files=no so even a huge checkout answers from the index
// alone, and --no-optional-locks so a stale lock can never hang the probe.
// The parser below owns the line protocol, so the shell never interprets
// a branch name, an author or a commit subject.
function buildGitInfoCmd(path) {
  const q = sq(String(path))
  return ["sh", "-c",
    "export LC_ALL=C; "
    + "command -v git >/dev/null 2>&1 || { echo \"GIT MISS\"; exit 0; }; "
    + "p=" + q + "; "
    + "st=$(git --no-optional-locks -C \"$p\" status --porcelain=v1 -b --untracked-files=no 2>/dev/null) || { echo \"GIT MISS\"; exit 0; }; "
    + "echo \"GIT OK\"; "
    + "echo \"head $(printf '%s\\n' \"$st\" | head -n 1)\"; "
    + "echo \"---STATUS---\"; "
    + "printf '%s\\n' \"$st\" | tail -n +2; "
    + "echo \"---END---\"; "
    + "echo \"---COMMIT---\"; "
    + "git -C \"$p\" log -1 --format='chash %h%nauthor %an%nemail %ae%nctime %ct%nsubject %s' 2>/dev/null; "
    + "echo \"---ENDCOMMIT---\"; "
    + "echo \"remote $(git -C \"$p\" config --get remote.origin.url 2>/dev/null)\""]
}

// Verdict for buildGitInfoCmd's stdout, or null when the directory is no
// repo (or git is absent): { branch, upstream, ahead, behind, gone,
// detached, staged, unstaged, chash, csubject, cauthor, cemail, ctime, remote }.
// Presence is the verdict - a non-repo answers null, never an object.
// Absent data omits rather than fakes - a detached HEAD names no branch, a
// missing upstream leaves no counts, and an empty commit block means no
// commit yet.
function parseGitInfoOutput(text) {
  // The raw `## ...` header of `git status -b`: branch, upstream and
  // ahead/behind in one line. Refnames cannot hold three dots in a row
  // (no component may start or end with one), so the first "..." is
  // always the branch/upstream separator, never part of a name.
  function parseHead(line) {
    const out = { branch: "", upstream: "", ahead: 0, behind: 0, gone: false, detached: false }
    let rest = String(line || "")
    if (rest.indexOf("## ") === 0) rest = rest.substring(3)
    else return out
    if (rest === "HEAD (no branch)") { out.detached = true; return out }
    const NONAME = "No commits yet on "
    if (rest.indexOf(NONAME) === 0) rest = rest.substring(NONAME.length)
    const cut = rest.indexOf("...")
    let tail = ""
    if (cut < 0) {
      out.branch = rest.trim()
      return out
    }
    out.branch = rest.substring(0, cut).trim()
    tail = rest.substring(cut + 3)
    let bracket = ""
    const bo = tail.lastIndexOf(" [")
    if (bo >= 0 && tail.charAt(tail.length - 1) === "]") {
      bracket = tail.substring(bo + 2, tail.length - 1)
      tail = tail.substring(0, bo)
    }
    out.upstream = tail.trim()
    const a = bracket.match(/ahead (\d+)/)
    const b = bracket.match(/behind (\d+)/)
    if (a) out.ahead = parseInt(a[1], 10)
    if (b) out.behind = parseInt(b[1], 10)
    if (/(^| )gone($| )/.test(bracket)) out.gone = true
    return out
  }
  const lines = String(text || "").split("\n")
  if (lines.length === 0 || lines[0].trim() !== "GIT OK") return null
  function emptyGitInfo() {
    return { branch: "", upstream: "", ahead: 0, behind: 0, gone: false, detached: false, staged: 0, unstaged: 0, chash: "", csubject: "", cauthor: "", cemail: "", ctime: "", remote: "" }
  }
  const g = emptyGitInfo()
  let inStatus = false
  let inCommit = false

  // One labeled commit field per line; anything else (a smuggled newline
  // inside a name, a truncated tail) matches no key and is dropped.
  function applyCommitLine(line) {
    if (line.indexOf("chash ") === 0) g.chash = line.substring(6).trim()
    else if (line.indexOf("author ") === 0) g.cauthor = line.substring(7).trim()
    else if (line.indexOf("email ") === 0) g.cemail = line.substring(6).trim()
    else if (line.indexOf("ctime ") === 0) g.ctime = line.substring(6).trim()
    else if (line.indexOf("subject ") === 0) g.csubject = line.substring(8).trim()
  }

  // Porcelain v1 XY columns: staged is X, unstaged is Y. Renames (R),
  // unmerged (UU/AA) and typechanges (T) all count on the side they appear,
  // which is exactly what "how much is uncommitted" asks.
  function applyStatusLine(line) {
    if (line.length < 2) return
    const x = line.charAt(0), y = line.charAt(1)
    if (x !== " " && x !== "?") g.staged++
    if (y !== " " && y !== "?") g.unstaged++
  }

  // The head and remote lines outside the two sections.
  function applyHeadLine(line) {
    const sp = line.indexOf(" ")
    const key = sp < 0 ? line : line.substring(0, sp)
    const val = sp < 0 ? "" : line.substring(sp + 1).trim()
    if (key === "head") {
      const h = parseHead(val)
      g.branch = h.branch
      g.upstream = h.upstream
      g.ahead = h.ahead
      g.behind = h.behind
      g.gone = h.gone
      g.detached = h.detached
    }
    else if (key === "remote") g.remote = cleanGitRemote(val)
  }
  for (let i = 1; i < lines.length; i++) {
    const line = lines[i]
    if (line === "---STATUS---") { inStatus = true; inCommit = false; continue }
    if (line === "---END---") { inStatus = false; continue }
    if (line === "---COMMIT---") { inCommit = true; inStatus = false; continue }
    if (line === "---ENDCOMMIT---") { inCommit = false; continue }
    if (inCommit) {
      applyCommitLine(line)
      continue
    }
    if (inStatus) {
      applyStatusLine(line)
      continue
    }
    applyHeadLine(line)
  }
  return g
}

// A remote URL reduced to host/path for the row: scp syntax
// ([user@]host:path), scheme URLs (with optional user@), and anything
// else (local paths, odd transports) passed through trimmed. Trailing
// .git and slashes go; the value stays recognizable.
function cleanGitRemote(url) {
  const u = String(url || "").trim().replace(/\.git$/, "")
  if (u === "") return ""
  if (u.indexOf("://") < 0) {
    const m = u.match(/^(?:[^@/]+@)?([^:/@]+):(.+)$/)
    if (m) return (m[1] + "/" + m[2]).replace(/\/+$/, "")
    return u
  }
  const m = u.match(/^[a-z][a-z0-9+.-]*:\/\/(?:[^@/]+@)?([^/]+)\/(.+)$/i)
  if (m) return (m[1] + "/" + m[2]).replace(/\/+$/, "")
  return u
}

// A unix timestamp (seconds) as local YYYY-MM-DD HH:MM. Used by the git
// commit date and the generic file metadata rows. Numeric fields only, so
// the output is identical under every locale - the whole reason the probes
// emit epochs instead of preformatted dates. Anything outside the valid
// range answers "" and the row is omitted.
function formatGitTime(ts) {
  const n = parseInt(String(ts === undefined || ts === null ? "" : ts).trim(), 10)
  if (isNaN(n) || n <= 0) return ""
  const d = new Date(n * 1000)
  if (isNaN(d.getTime())) return ""
  return d.getFullYear() + "-" + Format.pad2(d.getMonth() + 1) + "-" + Format.pad2(d.getDate())
    + " " + Format.pad2(d.getHours()) + ":" + Format.pad2(d.getMinutes())
}

// Folder-card git rows from a parseGitInfoOutput payload, in the same
// {icon, label, value} vocabulary as folderInfoRows/mediaInfoRows. A
// non-repo (or anything the probe could not answer) renders nothing, so
// the card reads exactly as it does today.
function gitInfoRows(g) {
  const rows = []
  // Presence is the verdict, so validity is grounded in content: a real
  // probe always names a branch or reports detached. Anything else (a
  // hand-shaped object, a future field set) renders nothing.
  if (!g || (String(g.branch || "") === "" && g.detached !== true)) return rows
  if (g.detached === true) {
    rows.push({ icon: "git", label: "Branch", value: "(detached)" })
  } else if (String(g.branch || "") !== "") {
    rows.push({
      icon: "git", label: "Branch",
      value: String(g.branch) + (g.upstream ? " \u2192 " + g.upstream : "")
    })
  }
  const dirty = []
  if (g.staged > 0) dirty.push(g.staged + " staged")
  if (g.unstaged > 0) dirty.push(g.unstaged + " unstaged")
  rows.push({ icon: "git", label: "Status", value: dirty.length > 0 ? dirty.join(", ") : "clean" })
  if (g.gone === true) {
    rows.push({ icon: "git", label: "Sync", value: "upstream gone" })
  } else if (g.upstream) {
    if (g.ahead > 0 || g.behind > 0) {
      const sync = []
      if (g.ahead > 0) sync.push("ahead " + g.ahead)
      if (g.behind > 0) sync.push("behind " + g.behind)
      rows.push({ icon: "git", label: "Sync", value: sync.join(", ") })
    } else {
      rows.push({ icon: "git", label: "Sync", value: "up to date" })
    }
  }
  if (g.chash) {
    // Subjects are free text of unbounded length; the row elides, but a
    // pathological one-liner still costs layout. Cap with an ellipsis.
    let subj = String(g.csubject || "")
    if (subj.length > 200) subj = subj.substring(0, 200) + "\u2026"
    rows.push({ icon: "git", label: "Commit", value: subj !== "" ? String(g.chash) + " - " + subj : String(g.chash) })
  }
  const when = formatGitTime(g.ctime)
  if (when !== "") rows.push({ icon: "git", label: "Date", value: when })
  // Author email rides along in parentheses when the probe answered one;
  // absent means the row reads exactly as before, never with empty parens.
  {
    const a = String(g.cauthor || "")
    const e = String(g.cemail || "").trim()
    if (a !== "" && e !== "") rows.push({ icon: "git", label: "Author", value: a + " (" + e + ")" })
    else if (a !== "") rows.push({ icon: "git", label: "Author", value: a })
    else if (e !== "") rows.push({ icon: "git", label: "Author", value: e })
  }
  if (g.remote) rows.push({ icon: "git", label: "Remote", value: String(g.remote) })
  return rows
}

// Existence probe for the open-on-Enter path: one line per path,
// "<index> ok" or "<index> missing". Indices (not paths) ride the
// protocol so a newline or quote inside a filename cannot forge a line.
// `[ -e ]` follows the launcher's stat probe (dir or file counts as
// present); the open below only runs for indices that answered "ok".
function buildExistenceProbeCmd(paths) {
  if (!paths || paths.length === 0)
    return ["sh", "-c", "true"]
  const parts = []
  for (let i = 0; i < paths.length; i++) {
    const q = sq(String(paths[i]))
    parts.push("if [ -e " + q + " ]; then echo \"" + i + " ok\"; else echo \"" + i + " missing\"; fi")
  }
  return ["sh", "-c", parts.join("; ") + "; true"]
}

// Verdicts for buildExistenceProbeCmd's stdout. Returns
// { existing: [...indices], missing: [...indices] }: every index in
// [0, count) appears exactly once, so a truncated or hostile output can
// never silently drop a path into the open set - an index with no "ok"
// line lands in missing and is never executed.
function parseExistenceProbe(text, count) {
  const n = Number(count)
  const total = isFinite(n) && n > 0 ? Math.floor(n) : 0
  const existing = []
  const missing = []
  const seen = {}
  const lines = String(text === undefined || text === null ? "" : text).split("\n")
  for (let i = 0; i < lines.length; i++) {
    const m = /^(\d+)\s+(ok|missing)$/.exec(lines[i].trim())
    if (m === null) continue
    const idx = Number(m[1])
    if (idx < 0 || idx >= total || seen[idx] === true) continue
    seen[idx] = true
    if (m[2] === "ok") existing.push(idx)
    else missing.push(idx)
  }
  for (let i = 0; i < total; i++) {
    if (seen[i] !== true) missing.push(i)
  }
  return { existing: existing, missing: missing }
}

// Verdicts for buildExistenceProbeCmd's stdout. Returns
// { existing: [...indices], missing: [...indices] }: every index in
// [0, count) appears exactly once, so a truncated or hostile output can
// never silently drop a path into the open set - an index with no "ok"
// line lands in missing and is never executed.
// Open a verified local path in its default app. Same launch discipline
// as the launcher (AppLauncherController._openPath): xdg-open inside
// app2unit's transient systemd scope so the process stays session-tracked;
// execDetached guarantees survival past panel close. Direct argv, no shell.
function buildOpenCmd(path) {
  return ["app2unit", "-S", "both", "-s", "app-graphical.slice", "--", "xdg-open", String(path)]
}

// Local paths Enter should open instead of re-copying. Single-path rows
// (file/folder/archive/image) yield at most one absolute path; multi-rows
// (files/folders) yield every absolute path. Everything else (text, url,
// network, secret) yields [] and keeps the copy behavior. Image rows
// prefer the concrete file, then the session snapshot, then the lone
// filePaths entry - all three are absolute local paths when present.
function openPathsFor(entry) {
  if (entry === null || typeof entry !== "object") return []
  const out = []
  const push = function (p) {
    const s = String(p === undefined || p === null ? "" : p)
    if (s.charAt(0) === "/") out.push(s)
  }
  const paths = StoreGuards.asList(entry.filePaths)
  if (entry.type === "image") {
    if (String(entry.imageFile || "") !== "") push(entry.imageFile)
    else if (String(entry.imageDataFile || "") !== "") push(entry.imageDataFile)
    else for (let i = 0; i < paths.length; i++) push(paths[i])
    return out
  }
  if (entry.type === "file" || entry.type === "folder" || entry.type === "archive") {
    if (paths.length > 0) push(paths[0])
    return out
  }
  if (entry.type === "files" || entry.type === "folders") {
    for (let i = 0; i < paths.length; i++) push(paths[i])
    return out
  }
  return out
}

// Notice copy for a failed open-on-Enter existence probe. A single-path
// row names no count; a multi-row names how many of its paths are gone.
// Empty when nothing is missing, so only a real verdict ever renders.
function openMissingText(missing, total) {
  const n = Number(missing)
  if (!isFinite(n) || n <= 0) return ""
  const t = Number(total)
  if (!isFinite(t) || t <= 1) return "File not found"
  return n + (n === 1 ? " file not found" : " files not found")
}
// Parse the plain `mediainfo` dump into a card payload. Format facts
// (verified on MediaInfoLib v26.05): section headers sit at column 0,
// kv lines are "Key<pad> : value" with the key ALSO at column 0, blank
// lines separate sections, and long values wrap onto space-indented
// continuation lines with no separator. Returns null when the dump
// carries no real media info (unparseable file: General section with
// only Complete name/File size, no Duration, no Audio/Video). Absent
// metadata simply produces absent fields - never fake copy.
function parseMediaInfo(text) {
  const lines = String(text).split("\n")
  const sections = []
  let cur = null
  let lastKey = ""
  for (let i = 0; i < lines.length; i++) {
    const l = lines[i].replace(/\s+$/, "")
    if (l === "") { cur = null; continue }
    const sep = l.indexOf(" : ")
    if (sep > 0) {
      if (cur === null) continue
      lastKey = l.substring(0, sep).trim()
      cur.kv[lastKey] = l.substring(sep + 3).trim()
      continue
    }
    if (l.charAt(0) === " ") {
      // Wrapped value continuation - rejoin onto the previous key.
      if (cur !== null && lastKey !== "" && cur.kv[lastKey] !== undefined)
        cur.kv[lastKey] += " " + l.trim()
      continue
    }
    cur = { name: l.trim(), kv: {} }
    lastKey = ""
    sections.push(cur)
  }
  let g = null, a = null, v = null
  for (let s = 0; s < sections.length; s++) {
    if (g === null && sections[s].name === "General") g = sections[s]
    else if (a === null && sections[s].name === "Audio") a = sections[s]
    else if (v === null && sections[s].name === "Video") v = sections[s]
  }
  // The one hard validity gate: a parsed media file always reports Duration.
  if (g === null || g.kv.Duration === undefined) return null
  const t = k => {
    const s = g.kv[k]
    return s === undefined ? "" : String(s).replace(/\s+/g, " ").trim()
  }
  const mi = {}
  const first = keys => {
    for (let i = 0; i < keys.length; i++) {
      const s = t(keys[i])
      if (s !== "") return s
    }
    return ""
  }
  const track = first(["Track name", "Title", "Movie", "Movie name"])
  if (track !== "") mi.track = track
  const artist = first(["Performer", "Artist"])
  if (artist !== "") mi.artist = artist
  const album = first(["Album"])
  if (album !== "") mi.album = album
  if (g.kv.Format !== undefined) mi.format = g.kv.Format
  if (g.kv.Duration !== undefined) mi.duration = g.kv.Duration
  if (a !== null) mi.audio = a.kv
  if (v !== null) mi.video = v.kv
  return mi
}

// "2 s 38 ms" -> "0:02.038", canonicalized in
// common/text/Duration.js. Sub-second precision only survives below 10 s;
// longer media round down.
function formatMediaDuration(s) {
  return DurationFmt.formatMediaDuration(s)
}

// No-mediainfo fallback: basename + extension class, same copy rules as
// every lib builder - descriptive, never tool- or error-flavored.
function buildMediaSummary(path) {
  const name = String(path).replace(/^.*\//, "")
  const e = extOf(name)
  if (isVideo(path)) return { title: name, icon: ICONS.file, video: true, ext: e }
  return { title: name, icon: ICONS.music, video: false, ext: e }
}

// Extension gate mirrored from MUSIC_EXTS/VIDEO_EXTS so the service can
// skip the mediainfo probe for non-media files without spawning a shell.
function isMediaPath(path) {
  return extIn(path, MUSIC_EXTS) || extIn(path, VIDEO_EXTS)
}

// Card header shows the basename; the list row already carries the full
// path. Lib owns every display string.
function mediaBaseName(path) {
  return String(path).replace(/^.*\//, "")
}

// Preview-card rows from a parseMediaInfo() payload. Everything
// user-readable comes from here; the QML side only maps icon -> glyph.
// Rows: Track / Artist / Album / Duration, then exactly one codec line -
// video (WxH + FPS) when a Video track exists, else audio (channels +
// rate). Absent metadata omits the row, never fakes it.
function mediaInfoRows(mi) {
  const rows = []
  const a = mi.audio || {}
  const v = mi.video || {}
  if (mi.track) rows.push({ icon: "music-track", label: "Track", value: mi.track })
  if (mi.artist) rows.push({ icon: "music-artist", label: "Artist", value: mi.artist })
  if (mi.album) rows.push({ icon: "music-album", label: "Album", value: mi.album })
  const dur = formatMediaDuration(mi.duration || "")
  if (dur !== "") rows.push({ icon: "hourglass", label: "Duration", value: dur })
  if (v["Width"] !== undefined) {
    const w = String(v["Width"]).replace(/\s*pixels$/, "").trim()
    const h = String(v["Height"]).replace(/\s*pixels$/, "").trim()
    const fps = String(v["Frame rate"] || "").replace(/\s*FPS$/, "").trim().replace(/(\.\d*?)0+$/, "$1").replace(/\.$/, "")
    const parts = [String(v["Format"] || "").trim()]
    if (w !== "" && h !== "") parts.push(w + "x" + h)
    if (fps !== "") parts.push(fps + " FPS")
    rows.push({ icon: "recording", label: "Video", value: parts.filter(s => s !== "").join(" - ") })
  } else if (a["Format"] !== undefined) {
    const parts = [String(a["Format"]).trim()]
    if (a["Channel(s)"]) parts.push(String(a["Channel(s)"]).trim())
    if (a["Sampling rate"]) parts.push(String(a["Sampling rate"]).trim())
    rows.push({ icon: "speaker", label: "Audio", value: parts.filter(s => s !== "").join(" - ") })
  }
  return rows
}

// Folder card rows from the entry's own probe fields - no spawn, no
// walk: the capture-time file-info report already counted the files
// inside and their bytes, so the card is free. A field the probe has
// not delivered yet omits its row instead of faking one. The size lives
// in fileInfoRows with the rest of the generic fields.
function folderInfoRows(entry) {
  const rows = []
  // Multiple folders (allFolders): reuse the card shape with an aggregate
  // count, file count and total size. The entry keeps its "files" type,
  // flagged allFolders so the shape is not confused with mixed selections.
  if (entry && entry.allFolders === true) {
    const paths = StoreGuards.asList(entry.filePaths)
    if (paths.length > 0)
      rows.push({ icon: "file-folders", label: "Folders",
        value: paths.length + (paths.length === 1 ? " folder" : " folders") })
    const fc = entry.folderCount
    if (typeof fc === "number" && fc >= 0)
      rows.push({ icon: "files", label: "Files", value: fc + (fc === 1 ? " file" : " files") })
    const b = entry.totalSize
    if (typeof b === "number" && b > 0)
      rows.push({ icon: "save", label: "Size", value: formatSize(b) })
    return rows
  }
  const p = entry && entry.filePaths && entry.filePaths.length === 1
    ? String(entry.filePaths[0]) : ""
  if (p !== "") {
    const base = mediaBaseName(p)
    rows.push({ icon: "file-folder", label: "Folder", value: base !== "" ? base : p })
  }
  const n = entry ? entry.folderCount : undefined
  if (typeof n === "number" && n >= 0)
    rows.push({ icon: "files", label: "Files", value: n + (n === 1 ? " file" : " files") })
  return rows
}

// Generic filesystem metadata shared by the single-path file and folder
// cards. `fileMeta` arrives from the capture-time stat line; `fileSize` from
// the same report's aggregate. Every field is optional, so a probe that has
// not answered yet leaves its row out rather than printing a placeholder.
// Size accepts 0 B here, unlike the row subtext: the card is where a
// zero-byte file's truth belongs.
function fileInfoRows(entry) {
  const rows = []
  if (!entry || entry.type === "secret") return rows
  const paths = StoreGuards.asList(entry.filePaths)
  if (paths.length !== 1) return rows
  const meta = (entry.fileMeta && typeof entry.fileMeta === "object"
    && !Array.isArray(entry.fileMeta)) ? entry.fileMeta : null
  if (meta !== null) {
    const created = formatGitTime(meta.created)
    if (created !== "") rows.push({ icon: "clock", label: "Created", value: created })
    const modified = formatGitTime(meta.modified)
    if (modified !== "") rows.push({ icon: "clock", label: "Modified", value: modified })
  }
  if (typeof entry.fileSize === "number" && entry.fileSize >= 0) {
    rows.push({ icon: "save", label: "Size",
      value: entry.fileSize === 0 ? "0 B" : formatSize(entry.fileSize) })
  }
  return rows
}

function isTextMime(mime) {
  const m = String(mime).toLowerCase()
  if (m.indexOf("charset=binary") >= 0) return false
  if (m.indexOf("application/x-executable") >= 0) return false
  if (m.indexOf("application/x-sharedlib") >= 0) return false
  if (m.indexOf("application/zip") >= 0) return false
  if (m.indexOf("application/gzip") >= 0) return false
  if (m.indexOf("application/x-7z") >= 0) return false
  if (m.indexOf("application/x-rar") >= 0) return false
  if (m.indexOf("application/zstd") >= 0) return false
  if (m.indexOf("application/pdf") >= 0) return false
  if (m.indexOf("application/vnd.") >= 0) return false
  return true
}

// JS-side parsers - keep shell minimal, do aggregation here.
// --- controller-side result parsing ---
//
// Each of these turns one child's stdout into a value the controller can
// branch on, or null when the output says the read produced nothing. They
// hold no Process and read no controller state, so the whole decision half of
// the read pipeline is unit-drivable from a recorded stdout - no compositor,
// no wl-paste, and no clipboard.

// `wl-paste --list-types`: which of the three read routes a paste takes.
// hasUri wins over an embedded image, exactly as the read path orders them.
function parseTypeList(text) {
  const raw = String(text || "").trim()
  const types = raw === "" ? [] : raw.split("\n").map(s => s.trim()).filter(s => s !== "")
  let hasUri = false
  let imageType = ""
  for (let i = 0; i < types.length; i++) {
    const t = types[i].toLowerCase()
    if (t.indexOf("text/uri-list") >= 0) hasUri = true
    if (imageType === "" && t.indexOf("image/") === 0) imageType = types[i]
  }
  return { types, hasUri, hasImage: imageType !== "", imageType }
}

// File managers mark a cut/copy on the selection with a dedicated mime type
// whose payload is the action ("cut" or "copy") followed by the URI list.
// wl-copy serves one payload under every mime it offers, so a re-serve as a
// plain URI list cannot carry that marker: the file manager drops the cut and
// stops recognising its own paste offer.
const FILE_COPY_MIMES = [
  "x-special/gnome-copied-files", // GTK: Nautilus, Thunar, Nemo
  "x-special/mate-copied-files", // Caja
  "application/x-kde-cutselection", // KDE: Dolphin
]

// Whether the offered mime list carries a file manager's cut/copy marker.
function hasFileCopyMime(types) {
  const list = types || []
  for (let i = 0; i < list.length; i++) {
    const t = String(list[i]).toLowerCase()
    for (let j = 0; j < FILE_COPY_MIMES.length; j++)
      if (t.indexOf(FILE_COPY_MIMES[j]) >= 0) return true
  }
  return false
}

// Image snapshot stdout: "<size>\n<sha>  <path>". The EMPTY marker and the
// child's own failure are the controller's to notice; a non-positive size or
// a missing digest means there is no snapshot to offer. A size that is not a
// number at all is not a non-positive one, so it passes here exactly as it
// did when the arithmetic was inline - the entry simply never matches an
// existing sha+size pair.
function parseSnapshotOutput(text) {
  const lines = String(text).trim().split("\n").map(s => s.trim()).filter(s => s !== "")
  const size = parseInt(lines[0] || "0", 10)
  const sha = (lines[1] || "").split(/\s+/)[0] || ""
  if (size <= 0 || sha === "") return null
  return { size, sha }
}

// `identify` stdout: "WxH". Anything else leaves the entry's dimensions alone
// rather than writing a zero.
function parseDimOutput(text) {
  const m = String(text).trim().split(/\s+/)
  const w = parseInt(m[0] || "0", 10)
  const h = parseInt(m[1] || "0", 10)
  if (w > 0 && h > 0) return { w, h }
  return null
}

// Text probe stdout: "<mime>\n__HEAD__\n<head>". A child that never reached
// the file emits the binary marker and an empty head, so a missing separator
// yields the whole output as the mime and an empty body.
function parseTextProbeOutput(text) {
  const raw = String(text)
  const sep = "__HEAD__\n"
  const idx = raw.indexOf(sep)
  if (idx >= 0)
    return { mime: raw.substring(0, idx).trim(), body: raw.substring(idx + sep.length) }
  return { mime: raw.trim(), body: "" }
}

// File info stdout, aggregated in JS so the shell only walks sizes.
// The DIR/FILE/MISSING chunks are the only protocol. `entryKnown` is the
// one piece of controller state the fallback branch reaches for: an
// unlabelled single-path dump is read as a directory only when the row it
// would patch is still in history. null means the report named nothing, so
// the entry keeps its pending shape.
function parseFileInfoReport(text, entryKnown) {
  const body = String(text).trim()
  if (body === "") return null
  const lines = body.split("\n").map(s => s.trim())
  let folders = 0, files = 0, innerFiles = 0, bytes = 0
  let mode = ""
  let meta = null
  let curCount = 0, curSum = 0
  const flush = () => {
    if (mode === "DIR") { folders++; innerFiles += curCount; bytes += curSum }
    else if (mode === "FILE") { files++; bytes += curSum }
    curCount = 0; curSum = 0; mode = ""
  }
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i]
    if (line === "") continue
    // Generic stat line, emitted before the DIR/FILE chunk for a single
    // path. A malformed line is ignored: the size report still stands.
    if (line.indexOf("META|") === 0) {
      const fields = line.split("|")
      if (fields.length >= 3) {
        const created = parseInt(fields[1], 10)
        const modified = parseInt(fields[2], 10)
        meta = {
          created: created > 0 ? created : undefined,
          modified: modified > 0 ? modified : undefined
        }
      }
      continue
    }
    if (line === "DIR" || line.startsWith("DIR ")) { flush(); mode = "DIR"; continue }
    if (line === "FILE" || line.startsWith("FILE ")) { flush(); mode = "FILE"; continue }
    if (line.startsWith("MISSING") || line === "ENDDIR" || line === "ENDFILE" || line === "ENDMISSING") {
      if (line.startsWith("END")) flush()
      continue
    }
    // Bounded-walk aggregate: "<count> <bytes>" from the awk sum. A capped
    // walk prints TOOBIG instead, which falls through as non-numeric and
    // leaves the chunk empty (a bounded undercount, never a wedge).
    const agg = line.match(/^(\d+)\s+(\d+)$/)
    if (agg !== null && mode === "DIR") {
      curCount += parseInt(agg[1], 10)
      curSum += parseInt(agg[2], 10)
      continue
    }
    const n = parseInt(line, 10)
    if (!isNaN(n)) { curCount++; curSum += n }
  }
  flush()
  // Unlabelled sizes: one path, no headers. A run of more than one size
  // came from find, so it is a directory - but only for a row that is still
  // in history to receive that verdict.
  if (folders === 0 && files === 0 && lines.length > 0
    && !body.includes("DIR") && !body.includes("FILE")) {
    let c = 0, s = 0
    for (let i = 0; i < lines.length; i++) {
      const n = parseInt(lines[i], 10)
      if (!isNaN(n)) { c++; s += n }
    }
    if (c > 0) {
      if (entryKnown === true && c > 1) { folders = 1; innerFiles = c; bytes = s }
      else { files = 1; bytes = s }
    }
  }
  if (folders === 0 && files === 0) return null
  const report = { folders, files, innerFiles, bytes }
  if (meta !== null) report.meta = meta
  return report
}

// The persisted history document. Accepted shapes: a bare array, an
// object keyed entries/history/data, and an object carrying its own `key`.
// Whether a persisted state document is JSON at all. Empty and blank
// documents answer true: there was nothing to misparse, and the caller's
// `present` flag already carries the "file existed" answer.
function stateParses(text) {
  const body = String(text === null || text === undefined ? "" : text).trim()
  if (body === "") return true
  try { JSON.parse(body); return true } catch (error) { return false }
}

function parseHistoryDocument(text) {
  const body = String(text)
  let obj = null
  try { obj = JSON.parse(body) } catch (e) { obj = null }
  let entries = []
  let key = ""
  if (Array.isArray(obj)) {
    entries = obj
  } else if (obj && typeof obj === "object") {
    if (typeof obj.key === "string" && obj.key !== "") key = String(obj.key)
    if (Array.isArray(obj.entries)) entries = obj.entries
    else if (Array.isArray(obj.history)) entries = obj.history
    else if (Array.isArray(obj.data)) entries = obj.data
    else entries = []
  }
  return { entries, key }
}

// --- model projections ---
//
// The derivations that turn a payload plus its metadata into the row the list
// renders, searches, and persists. `id` and `ts` are parameters rather than
// reads of a clock or a counter so a suite can pin a row's shape exactly.

// Every field a row may carry, so every creator shares identical hygiene and
// patch sites re-derive rather than hand-maintain.
function newEntry(id, ts, raw, mime, type, filePaths, preview) {
  return {
    id: id,
    ts: ts,
    raw: String(raw === undefined ? "" : raw),
    mime: String(mime || "text/plain"),
    type: type,
    icon: "",
    title: "",
    subLeft: "",
    hay: "",
    words: [],
    pinned: false,
    preview: preview === undefined ? "" : String(preview),
    filePaths: filePaths || [],
    fileSize: undefined,
    fileMeta: null,
    totalSize: undefined,
    folderCount: undefined,
    foldersCount: 0,
    allFolders: false,
    imageW: 0,
    imageH: 0,
    imageFile: "",
    imageDataFile: "",
    imageSha: "",
    // Lazily gathered folder payload (git verdict), persisted per entry and
    // revalidated in the background - never recomputed from the row itself.
    git: null,
    pathLike: false,
    secretHandle: "",
    unavailable: false,
    missing: false,
    missingText: ""
  }
}

// Recompute the display fields after any mutation. Never logs an entry
// payload: titles count words, they do not carry content.
function deriveEntry(e, use12h) {
  buildTitleSub(e)
  e.subLeft = buildSubLeft(e)
  e.timeStr = formatTime(e.ts, undefined, use12h === true)
  e.hay = hayFor(e)
  e.words = wordsFor(e.hay)
  return e
}

// One persisted row back into the in-memory shape. The secret payload is
// decoded once and returned as `plain` for the caller to hand to SecretStore;
// a row no key can open keeps its metadata with `unavailable` set and is
// counted as stranded. `decrypt` and `now` are passed in so this stays free of
// the clock and of SecretStore, which is what makes the migration unit-drivable.
function entryFromStored(o, id, fileKey, use12h, decrypt, now) {
  const src = (o !== null && typeof o === 'object') ? o : {}
  const isSecret = src.type === 'secret'
  const rowId = src.id || id
  let plain = ''
  let unavailable = false
  if (isSecret) {
    const held = src.raw
    const ciphered = held && typeof held === 'object' && typeof held.ciphered === 'string'
      ? held.ciphered : ''
    const clear = held === undefined || held === null || typeof held === 'object'
      ? '' : String(held)
    plain = ciphered !== ''
      ? (fileKey === '' ? '' : decrypt(ciphered, fileKey))
      : clear
    unavailable = plain === '' && (ciphered !== '' || clear !== '')
  }
  const raw = isSecret ? '' : String(src.raw == null ? '' : src.raw)
  const preview = isSecret ? '' : String(src.preview == null ? raw : src.preview)
  const e = newEntry(rowId, src.ts || now, raw, src.mime || 'text/plain',
    src.type || 'text', src.filePaths || [], preview)
  e.pinned = src.pinned === true
  e.imageFile = src.imageFile || ''
  e.imageDataFile = src.imageDataFile || ''
  e.imageSha = src.imageSha || ''
  e.fileSize = src.fileSize
  e.totalSize = src.totalSize
  e.folderCount = src.folderCount
  e.foldersCount = src.foldersCount || 0
  e.allFolders = src.allFolders === true
  e.imageW = src.imageW || 0
  e.imageH = src.imageH || 0
  e.folderItems = src.folderItems
  e.fileMeta = (src.fileMeta && typeof src.fileMeta === 'object' && !Array.isArray(src.fileMeta))
    ? src.fileMeta : null
  e.git = (src.git && typeof src.git === 'object' && !Array.isArray(src.git)) ? src.git : null
  e.missing = src.missing === true
  e.missingText = String(src.missingText == null ? '' : src.missingText)
  e.unavailable = unavailable
  deriveEntry(e, use12h === true)
  return { entry: e, stranded: unavailable ? 1 : 0, plain: plain }
}

// Every path this entry references, in the order the snapshot GC and the
// pending-copy matcher need them. A uri-list in any single slot is expanded
// to its local paths; a bare absolute path is taken as is.
function entryPaths(entry) {
  const paths = []
  const add = value => {
    const raw = String(value == null ? "" : value)
    if (raw === "") return
    if (FileUri.isFileUri(raw)) {
      const parsed = parseUriList(raw)
      for (let i = 0; i < parsed.length; i++) paths.push(parsed[i])
    } else if (raw.charAt(0) === "/") {
      paths.push(raw)
    }
  }
  if (entry === null || entry === undefined) return paths
  add(entry.imageDataFile)
  add(entry.imageFile)
  if (Array.isArray(entry.filePaths)) {
    for (let i = 0; i < entry.filePaths.length; i++) add(entry.filePaths[i])
  }
  return paths
}

// The mode filter and the search in one step, so the list a panel binds and
// the count it reports cannot come from two different passes.
function selectEntries(history, mode, query) {
  const src = String(mode) === "pinned"
    ? (history || []).filter(e => e.pinned)
    : (history || []).filter(e => !e.pinned)
  const q = String(query).trim()
  if (q === "") return src
  return searchEntries(src, q, 200)
}

// One persisted row. A credential is written only as a tombstone: a live one
// has a payload in memory that no key can protect on disk, and an
// unavailable one is kept so the row stays visible in the list.
function exportEntry(e) {
  if (e.type === "secret" && e.unavailable !== true) return null
  const o = {
    id: e.id, ts: e.ts, type: e.type, mime: e.mime, pinned: e.pinned,
    filePaths: e.filePaths || [], imageFile: e.imageFile || "",
    imageDataFile: e.imageDataFile || "", imageSha: e.imageSha || "",
    git: (e.git && typeof e.git === "object") ? e.git : null,
    fileSize: e.fileSize,
    fileMeta: (e.fileMeta && typeof e.fileMeta === "object" && !Array.isArray(e.fileMeta))
      ? e.fileMeta : null,
    totalSize: e.totalSize, folderCount: e.folderCount,
    foldersCount: e.foldersCount || 0, allFolders: e.allFolders === true,
    imageW: e.imageW || 0, imageH: e.imageH || 0, folderItems: e.folderItems,
    missing: e.missing === true,
    missingText: typeof e.missingText === "string" ? e.missingText : "",
    preview: e.type === "secret" ? "" : (typeof e.preview === "string" ? e.preview : ""),
    raw: e.type === "secret" ? "" : (typeof e.raw === "object" ? "" : (e.raw || ""))
  }
  if (e.unavailable === true) o.unavailable = true
  return o
}

// Lift an entry to the most-recent slot with a fresh timestamp. The row is
// copied rather than mutated and its display fields are recomputed for the new
// clock. A miss is null; an already-first row is refreshed in place.
function promoteEntry(history, id, now, use12h) {
  const h = (Array.isArray(history) ? history : []).slice()
  let idx = -1
  for (let i = 0; i < h.length; i++) {
    if (h[i] && h[i].id === id) {
      idx = i
      break
    }
  }
  if (idx < 0) return null
  if (idx === 0) {
    h[0] = deriveEntry(Object.assign({}, h[0], { ts: now }), use12h === true)
    return h
  }
  const e = deriveEntry(Object.assign({}, h[idx], { ts: now }), use12h === true)
  h.splice(idx, 1)
  h.unshift(e)
  return h
}

// Partition history for a bucket clear. `pinned` names the bucket being
// emptied: rows whose flag matches it are removed, the rest are kept. The
// strict `=== true` comparison treats an absent flag as unpinned, the same
// rule the pin toggle and the pinned count use.
function bucketEntries(history, pinned) {
  const rows = Array.isArray(history) ? history : []
  const removed = []
  const kept = []
  const target = pinned === true
  for (let i = 0; i < rows.length; i++) {
    const row = rows[i]
    if ((row.pinned === true) === target) removed.push(row)
    else kept.push(row)
  }
  return { removed: removed, kept: kept }
}

// The ledger a bulk clear owes: how many rows went, the type mix as one line,
// and how many credential store slots were released. Counts only - no field of
// any row's payload reaches this answer.
function clearTally(rows) {
  const list = Array.isArray(rows) ? rows : []
  const mix = {}
  let slots = 0
  for (let i = 0; i < list.length; i++) {
    const e = list[i] || {}
    const t = String(e.type)
    mix[t] = mix[t] === undefined ? 1 : mix[t] + 1
    if (String(e.secretHandle || "") !== "") slots++
  }
  const kinds = Object.keys(mix).sort()
  let shape = ""
  for (let i = 0; i < kinds.length; i++)
    shape += (i > 0 ? ", " : "") + kinds[i] + " " + mix[kinds[i]]
  return { count: list.length, shape: shape, slots: slots }
}

// One pin flip as data: the history array with one row's `pinned` flag
// inverted, plus the slot and the previous state so the facade can decide
// what to log and whether the pinned mode just emptied. A miss is null and
// persists nothing: the panel and the IPC verb can both name a row another
// path removed first.
// The slot `id` holds in `list`, or -1. The one lookup the facade uses for a
// pin flip and for a delete; the id is compared verbatim because it is derived
// from the payload and never coerced.
function indexOfId(list, id) {
  const rows = Array.isArray(list) ? list : []
  for (let i = 0; i < rows.length; i++) {
    if (rows[i] && rows[i].id === id) return i
  }
  return -1
}

// The row `id` names, or null.
function entryById(list, id) {
  const i = indexOfId(list, id)
  return i < 0 ? null : list[i]
}

function togglePinned(history, id) {
  const h = (Array.isArray(history) ? history : []).slice()
  for (let i = 0; i < h.length; i++) {
    if (h[i].id === id) {
      const wasPinned = h[i].pinned === true
      h[i] = Object.assign({}, h[i], { pinned: !wasPinned })
      return { history: h, slot: i, wasPinned: wasPinned }
    }
  }
  return null
}

function exportEntries(history) {
  const out = []
  for (let i = 0; i < (history || []).length; i++) {
    const o = exportEntry(history[i])
    if (o !== null) out.push(o)
  }
  return out
}

// The anatomy a file info report lands on. A single folder is the real
// verdict, so the plain-file guess the uri-list read made is corrected; a
// multi-selection keeps its shape and gains the counts.
function projectFileInfo(entry, report) {
  const n = entry.filePaths.length
  if (n === 1) {
    if (report.meta && typeof report.meta === "object") entry.fileMeta = report.meta
    if (report.folders === 1) {
      entry.type = "folder"
      entry.folderCount = report.innerFiles
      entry.fileSize = report.bytes > 0 ? report.bytes : undefined
      entry.folderItems = entry.folderItems || []
    } else {
      entry.fileSize = report.bytes
    }
    return entry
  }
  entry.foldersCount = report.folders
  entry.folderCount = report.innerFiles
  entry.totalSize = report.bytes
  entry.allFolders = report.folders === n
  if (entry.type !== "image" && entry.type !== "archive") entry.type = "files"
  return entry
}

// --- public IPC projection --------------------------------------------------
// The clipboard gateway publishes ONLY {index,content} rows. These helpers
// are pure so the no-leak rule is directly testable: no path, MIME, id,
// secret handle or raw payload is read or returned here.

// Strict, zero-based snapshot position. A nondecimal, negative or missing
// token is indistinguishable from an out-of-range index to the caller.
function ipcIndex(token) {
  const s = String(token === undefined || token === null ? "" : token)
  if (!/^[0-9]+$/.test(s)) return null
  const n = Number(s)
  if (!Number.isSafeInteger(n) || n < 0) return null
  return n
}

// A row the public surface must never name, in either format or a log line.
function isIpcProtected(entry) {
  if (!entry) return true
  if (entry.type === "secret") return true
  if (String(entry.secretHandle || "") !== "") return true
  return isCredentialMimeTypes([entry.mime]) === true
}

// Terminal-control characters have no place in a projected preview. Runs of
// whitespace fold to one space; the cap counts UNICODE CODE POINTS, with the
// final ellipsis included in the 80.
function safePreview(text, cap) {
  const limit = cap === undefined ? 80 : cap
  const folded = String(text === undefined || text === null ? "" : text)
    .replace(/[\u0000-\u001f\u007f-\u009f]/g, " ")
    .replace(/\s+/g, " ")
    .trim()
  const points = Array.from(folded)
  if (points.length <= limit) return points.join("")
  if (limit <= 1) return limit === 1 ? "." : ""
  return points.slice(0, limit - 1).join("") + "…"
}

// Non-text entries get a fixed marker from the shell's own classification,
// never a path or a MIME string. A network/URI row with no local file path is
// safe to preview as text; one that represents a local file is a <file>.
function ipcContent(entry) {
  if (!entry) return null
  const type = String(entry.type || "")
  const paths = Array.isArray(entry.filePaths) ? entry.filePaths : []
  const hasPath = paths.length > 0 || String(entry.imageFile || "") !== ""
    || String(entry.imageDataFile || "") !== ""
  switch (type) {
    case "image": return "<image>"
    case "file":
    case "files": return "<file>"
    case "folder":
    case "folders": return "<folder>"
    case "archive": return "<archive>"
    case "binary": return "<binary>"
    case "network":
    case "url":
      return hasPath ? "<file>" : safePreview(entry.preview !== undefined ? entry.preview : entry.raw)
    case "text":
      return safePreview(entry.preview !== undefined ? entry.preview : entry.raw)
    default:
      return hasPath ? "<file>" : safePreview(entry.preview !== undefined ? entry.preview : entry.raw)
  }
}

// Project one source bucket. Protected rows are skipped entirely: their
// positions still count so an index from a sibling row never shifts, but no
// field of the row is read into the reply.
function ipcProject(entries) {
  const out = []
  const src = Array.isArray(entries) ? entries : []
  for (let i = 0; i < src.length; i++) {
    const e = src[i]
    if (isIpcProtected(e)) continue
    const content = ipcContent(e)
    if (content === null) continue
    out.push({ index: i, content: content })
  }
  return out
}

