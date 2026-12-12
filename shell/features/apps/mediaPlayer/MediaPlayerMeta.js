.pragma library

.import "../../../common/text/StringUtils.js" as SU

// Metadata for the media player: which formats it opens, what color each
// format family gets, and the strings its status bar prints.
//
// This is a library rather than bindings inside the window for two reasons.
// The format tables have to agree - the folder listing, the status dot and the
// vector path all answer "what is this file" - and one table per question is
// how they stop agreeing. And the status line is string work: it is built and
// read many times per second while a pointer moves, so it belongs in plain
// functions that a binding can call, not in a tree of Text items each holding
// its own conditional expression.

// Extensions the viewer lists and opens. Mirrors the FolderListModel filter
// pairs (lower and upper case), kept as one case-insensitive list so the two
// spellings cannot drift apart.
const EXTENSIONS = ["png", "jpg", "jpeg", "jfif", "bmp", "gif", "webp",
                    "avif", "heic", "heif", "svg", "svgz", "ico", "tif", "tiff",
                    "fit", "fits", "fts"]
const VIDEO_EXTENSIONS = ["mp4", "m4v", "mov", "mkv", "webm", "avi", "mpeg", "mpg", "ogv"]
// Qt Multimedia plays these containers, and the media stage handles
// audio-only files as well as video. Keep the two lists separate: `isMedia`
// means "opens in the media stage", while `isAudio` is what the icon and
// artwork paths ask.
const AUDIO_EXTENSIONS = ["mp3", "flac", "wav", "ogg", "oga", "opus", "m4a",
                         "aac", "wma", "aif", "aiff", "alac"]
const MEDIA_EXTENSIONS = EXTENSIONS.concat(VIDEO_EXTENSIONS, AUDIO_EXTENSIONS)

function isAudio(fileName) {
  return AUDIO_EXTENSIONS.includes(SU.extname(fileName))
}

function isMedia(fileName) {
  return VIDEO_EXTENSIONS.includes(SU.extname(fileName)) || isAudio(fileName)
}

// One row per format, carrying its two facts: the status dot's palette key and
// the media type a clipboard offer advertises for it. They describe the same
// set of formats, so they are stated together rather than as two lists that
// could name different extensions.
//
// The hues are palette keys rather than fixed colors so the dot follows the
// active theme: teal/cyan for PNG, amber for JPEG, purple for GIF, blue for
// WebP, orange/yellow for SVG, neutral for BMP, green for ICO and pink for
// TIFF. The families match what file managers and editors use for the same
// formats; the exact tone is the theme's to decide.
const TYPES = {
  png:  { key: "cyan",   mime: "image/png" },
  jpg:  { key: "orange", mime: "image/jpeg" },
  jpeg: { key: "orange", mime: "image/jpeg" },
  jfif: { key: "orange", mime: "image/jpeg" },
  gif:  { key: "purple", mime: "image/gif" },
  webp: { key: "blue",   mime: "image/webp" },
  avif: { key: "blue",   mime: "image/avif" },
  heic: { key: "purple", mime: "image/heic" },
  heif: { key: "purple", mime: "image/heif" },
  svg:  { key: "yellow", mime: "image/svg+xml" },
  svgz: { key: "yellow", mime: "image/svg+xml" },
  bmp:  { key: "white",  mime: "image/bmp" },
  ico:  { key: "green",  mime: "image/vnd.microsoft.icon" },
  tif:  { key: "pink",   mime: "image/tiff" },
  tiff: { key: "pink",   mime: "image/tiff" },
  fit:  { key: "white",  mime: "image/fits" },
  fits: { key: "white",  mime: "image/fits" },
  fts:  { key: "white",  mime: "image/fits" },
  mp4:  { key: "blue",   mime: "video/mp4" },
  m4v:  { key: "blue",   mime: "video/x-m4v" },
  mov:  { key: "cyan",   mime: "video/quicktime" },
  mkv:  { key: "green",  mime: "video/x-matroska" },
  webm: { key: "purple", mime: "video/webm" },
  avi:  { key: "orange", mime: "video/x-msvideo" },
  mpeg: { key: "yellow", mime: "video/mpeg" },
  mpg:  { key: "yellow", mime: "video/mpeg" },
  ogv:  { key: "pink",   mime: "video/ogg" },
  mp3:  { key: "orange", mime: "audio/mpeg" },
  flac: { key: "cyan",   mime: "audio/flac" },
  wav:  { key: "white",  mime: "audio/wav" },
  ogg:  { key: "purple", mime: "audio/ogg" },
  oga:  { key: "purple", mime: "audio/ogg" },
  opus: { key: "green",  mime: "audio/opus" },
  m4a:  { key: "blue",   mime: "audio/mp4" },
  aac:  { key: "pink",   mime: "audio/aac" },
  wma:  { key: "green",  mime: "audio/x-ms-wma" },
  aif:  { key: "yellow", mime: "audio/aiff" },
  aiff: { key: "yellow", mime: "audio/aiff" },
  alac: { key: "cyan",   mime: "audio/x-alac" }
}

// An extension's row, or undefined. A plain object inherits from
// Object.prototype, so a file named "shot.constructor" must not read the
// constructor function and then treat it as a format. Only own rows count.
function typeRow(extension) {
  const ext = String(extension ?? "").toLowerCase()
  return Object.prototype.hasOwnProperty.call(TYPES, ext) ? TYPES[ext] : undefined
}

// Clipboard image types in preference order. A clipboard that offers a PNG
// and a JPEG should give the viewer the lossless copy, not whichever type the
// compositor happened to list first.
const PASTE_MIMES = [
  "image/png", "image/jpeg", "image/webp", "image/gif",
  "image/bmp", "image/tiff", "image/avif", "image/heic", "image/heif",
  "image/svg+xml", "image/vnd.microsoft.icon", "image/fits"
]

// The FolderListModel name filter pairs for every extension above.
function nameFilters(includeVideo) {
  const out = []
  const extensions = includeVideo ? MEDIA_EXTENSIONS : EXTENSIONS
  for (const extension of extensions) {
    out.push("*." + extension)
    out.push("*." + extension.toUpperCase())
  }
  return out
}

// Zenity's file-filter grammar: a label, a pipe, then space-separated globs.
// The welcome screen's Open button and the folder model share nameFilters(),
// so a format the viewer can display is a format the picker offers.
function pickerFilter() {
  return "Images, video and audio | " + nameFilters(true).join(" ")
}

// The best image type among the newline-separated list `wl-paste
// --list-types` prints, "" when the clipboard has no image.
function pasteMime(types) {
  const have = String(types ?? "").split(/\s+/)
  for (let i = 0; i < PASTE_MIMES.length; i++) {
    if (have.indexOf(PASTE_MIMES[i]) !== -1) return PASTE_MIMES[i]
  }
  return ""
}

// The suffix for a pasted image. Falls back to png for a type this table does
// not name, because Qt's image loader can still sniff the bytes.
function extensionForMime(mime) {
  const wanted = String(mime ?? "")
  const exts = Object.keys(TYPES)
  for (let i = 0; i < exts.length; i++) {
    const ext = exts[i]
    if (TYPES[ext].mime === wanted) return ext === "jpeg" ? "jpg" : ext
  }
  return "png"
}

// A clipboard text value that names an existing-looking image path. URI-list
// entries arrive as file:// URLs; plain terminals paste the path itself. The
// caller checks existence; this only refuses values that are not local image
// paths at all.
function clipboardPath(value) {
  let raw = String(value ?? "").trim()
  if (raw === "") return ""
  // A uri-list can carry several selections; the viewer opens one picture.
  raw = raw.split(/\r?\n/)[0].trim()
  if (raw.startsWith("file://")) {
    const rest = raw.substring("file://".length)
    const slash = rest.indexOf("/")
    if (slash < 0) return ""
    raw = rest.substring(slash)
    try {
      raw = decodeURIComponent(raw)
    } catch (err) {
      return ""
    }
  } else if (!raw.startsWith("/")) {
    return ""
  }
  // Any format the player opens can arrive as a path; the binary branch
  // above is the one that is image-MIME only. The caller checks existence.
  const ext = SU.extname(raw)
  return ext !== "" && MEDIA_EXTENSIONS.includes(ext) ? raw : ""
}

// One row per family, in table order: the dot legend's source. Extensions that
// share a family (jpg/jpeg/jfif, heic/heif, svg/svgz, tif/tiff) collapse to
// one row, so the legend cannot name one format twice. Two families may share
// a palette key (WebP and AVIF are both blue); grouping by key would merge
// them into a single mislabelled row, so the label is the identity here. Only
// the dot and its name cross the legend boundary; the extension spellings are
// an implementation detail of TYPES, not a second list for the UI to render.
const TYPE_LABELS = {
  png: "PNG", jpg: "JPEG", jpeg: "JPEG", jfif: "JPEG", gif: "GIF",
  webp: "WebP", avif: "AVIF", heic: "HEIC", heif: "HEIF",
  svg: "SVG", svgz: "SVG", bmp: "BMP", ico: "ICO",
  tif: "TIFF", tiff: "TIFF",
  fit: "FITS", fits: "FITS", fts: "FITS",
  mp4: "MP4", m4v: "M4V", mov: "MOV", mkv: "MKV", webm: "WebM",
  avi: "AVI", mpeg: "MPEG", mpg: "MPEG", ogv: "OGV",
  mp3: "MP3", flac: "FLAC", wav: "WAV", ogg: "OGG", oga: "OGG",
  opus: "Opus", m4a: "M4A", aac: "AAC", wma: "WMA",
  aif: "AIFF", aiff: "AIFF", alac: "ALAC"
}

function typeLegend() {
  const out = []
  const seen = {}
  const exts = Object.keys(TYPES)
  for (let i = 0; i < exts.length; i++) {
    const ext = exts[i]
    const key = TYPES[ext].key
    const label = Object.prototype.hasOwnProperty.call(TYPE_LABELS, ext)
      ? TYPE_LABELS[ext] : ext.toUpperCase()
    if (seen[label] === true) continue
    seen[label] = true
    out.push({ key: key, label: label })
  }
  return out
}

// The palette key for a file's format family, "" for a format with no family
// entry (the status dot then falls back to a neutral tone).
function typeKey(fileName) {
  const type = typeRow(SU.extname(fileName))
  return type === undefined ? "" : type.key
}

// The header glyph for the media stage. Audio is checked first because
// `isMedia` deliberately includes it; a music file must not borrow the film
// icon just because both open in the same player.
function iconFor(fileName) {
  if (isAudio(fileName)) return "file-music"
  if (VIDEO_EXTENSIONS.includes(SU.extname(fileName))) return "file-video"
  return "file-image"
}

// The media type the file's own bytes are offered under, "" for a format the
// table does not name.
function mimeType(fileName) {
  const type = typeRow(SU.extname(fileName))
  return type === undefined ? "" : type.mime
}

// "3 / 12": the open file's place in its folder, "" when the listing has not
// produced a row for it yet.
function position(index, count) {
  const i = Number(index)
  const n = Number(count)
  if (!(n > 0) || !(i >= 0) || !(i < n)) return ""
  return (i + 1) + "/" + n
}

// "1920 x 1080", "" while the source has not reported its extent.
function dimensions(width, height) {
  const w = Number(width)
  const h = Number(height)
  if (!(w > 0) || !(h > 0)) return ""
  return Math.round(w) + "x" + Math.round(h)
}

// Decode-size buckets for vector rasters: the long side snaps to one of these,
// so a live viewport/zoom binding decodes once per bucket instead of per pixel.
// Capped at 4096 a side to bound the texture (4096x4096 RGBA is ~67MB).
function bucketLong(n) {
  const v = Math.ceil(Number(n) || 0)
  if (v <= 256) return 256
  if (v <= 512) return 512
  if (v <= 1024) return 1024
  if (v <= 2048) return 2048
  return 4096
}
