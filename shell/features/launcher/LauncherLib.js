// Pure-JS engine for the App Launcher: the index/usage/plugin model and the
// parsing and argv behind the filesystem work, plus desktop-entry indexing,
// fuzzy search, keyword-array parsing and shell helpers. Everything here is a
// deterministic transform of values it is handed - a FileView read, a Process
// line, a settings section - so a defect is drivable without a running shell.
// Shared helpers are delegated to common/text/Core.StringUtils.js - single source of
// truth.
//
// Deliberately NOT here: FileView, Process, Timer, plugin hosts and any QML
// singleton (Settings, DesktopEntries, Paths, Clipboard, AppLauncher). The
// controller owns those resources; this module owns what a verdict MEANS. The
// two seams are narrow and named: a `readMeta(dir)` callback for the plugin
// manifest, a `grantedFor(plugin)` callback for the capability posture, and
// argv builders whose result the controller hands to a Process.
// Everything here is deterministic and unit-drivable - no Qt imports.
.pragma library

.import Vibranium.Common.Core 1.0 as Core


// File-opener rows reuse the Clipboard component's extension -> icon
// mapping verbatim, so a pasted path shows the same glyph it would show
// as a clipboard entry.
.import "../clipboard/ClipboardLib.js" as CL

function stripJsonc(raw) { return Core.StringUtils.stripJsonc(raw) }
function shellQuote(s) { return Core.StringUtils.shellQuote(s) }
function styledMarkup(text) { return Core.StringUtils.styledMarkup(text) }

// --- desktop entry index ---

// Categories hidden from the launcher regardless of settings.
const BASE_EXCLUDED_CATEGORIES = ["Power"]

// Change-detector for an index build: the live entry count, the sort
// method, the usage signal the caller holds and the desktop ids whose
// TryExec is missing. The controller skips a rebuild when the string is
// unchanged, which is the warm-summon fast path, so it has to be a total
// function of exactly those four and nothing else - an input it ignores
// would read as "unchanged" and freeze a stale order.
//
// The usage term is a REVISION, a counter the caller moves whenever the
// usage map moves, and not the map itself. Fingerprinting the map answers
// a question this gate does not ask: the gate asks whether the map
// CHANGED, and a content fingerprint reaches that verdict only by
// serialising every key and count - kilobytes on a real druncache, on a
// path that runs on the first summon and again after every usage bump. A
// counter is O(1) in the map's size, and two different maps cannot land
// on the same revision.
//
// The TryExec term is the sorted id list the scan verdict produces, so its
// order is deterministic and an unchanged set cannot look like a move.
function indexFingerprint(entryCount, sortMethod, usageSignal, tryExecSignal) {
  return (entryCount || 0) + "|" + Core.StringUtils.textOf(sortMethod) + "|" + JSON.stringify(usageSignal)
    + "|" + JSON.stringify(tryExecSignal ?? [])
}

// Snapshot one DesktopEntry into a plain record. DesktopEntry objects are
// QML singletons - indexing reads every property once so per-keystroke
// search never touches QObject property lookups.
function appRecord(entry) {
  const cats = entry.categories ?? []
  // One walk of the category list answers everything the record's managed
  // and badge verdicts ask of it: excluded (this function's own filter) and
  // the names the badge families are built from. Each was a separate indexOf
  // scan of the same short array per entry before; the families below stay on
  // that walk, so a category list is read once, never once per question.
  //
  // Category names are case-sensitive in the freedesktop spec, so every test
  // is exact. Audio, video and image are separate flags rather than one
  // media flag because the glyph is chosen after the walk (video > audio >
  // image), which keeps the answer independent of the order the categories
  // happen to be listed in.
  let catsTUI = false
  let catsPWA = false
  let catsGame = false
  let catsChat = false
  let catsBrowser = false
  let catsDocument = false
  let catsVideo = false
  let catsAudio = false
  let catsImage = false
  let catsSystem = false
  for (let i = 0; i < cats.length; i++) {
    const cat = cats[i]
    if (BASE_EXCLUDED_CATEGORIES.indexOf(cat) >= 0) return null
    if (cat === "TUI") catsTUI = true
    else if (cat === "PWA") catsPWA = true
    else if (cat === "Game") catsGame = true
    else if (cat === "Chat" || cat === "InstantMessaging" || cat === "IRCClient"
      || cat === "Telephony" || cat === "VideoConference"
      || cat === "ContactManagement") catsChat = true
    else if (cat === "WebBrowser") catsBrowser = true
    else if (cat === "Office" || cat === "WordProcessor"
      || cat === "Spreadsheet" || cat === "Presentation"
      || cat === "TextEditor" || cat === "Document") catsDocument = true
    else if (cat === "Video" || cat === "AudioVideo"
      || cat === "AudioVideoEditing" || cat === "Player"
      || cat === "Recorder") catsVideo = true
    else if (cat === "Audio" || cat === "Music") catsAudio = true
    else if (cat === "Graphics" || cat === "Photography") catsImage = true
    else if (cat === "System" || cat === "Settings" || cat === "HardwareSettings"
      || cat === "DesktopSettings" || cat === "PackageManager"
      || cat === "Security" || cat === "Monitor" || cat === "FileTools"
      || cat === "FileManager" || cat === "TerminalEmulator"
      || cat === "Networking") catsSystem = true
  }
  const hasMedia = catsVideo || catsAudio || catsImage
  const mediaBadge = catsVideo ? "clapperboard" : catsAudio ? "headphones" : "image"
  // System tools are the settings/administration family. Plain `Network` is
  // deliberately absent: browsers, mail and chat clients declare it too, so it
  // only counts when paired with `System`, which matches on its own.
  const keywords = entry.keywords ?? []
  const hay = [
    entry.name,
    entry.genericName,
    entry.comment,
    entry.id,
    keywords.join(" "),
    cats.join(" ")
  ].join(" ").toLowerCase()
  // Launch handling: Terminal=true entries must open inside a terminal.
  // The launcher itself does not match windows or resolve focus - that is
  // vb-launch-*'s job (vb-launch-cmd handles focus-or-launch, and TUI/PWA
  // entries already carry their vb-launch-tui / vb-launch-webapp wrapper
  // in Exec). This flag routes terminal-bounded entries to vb-launch-tui.
  // Only launcher-owned desktop entries can be removed in-app.
  // Detection: PWA category or vb-launch-webapp / raw Chromium
  // --app=<url> / --app-id=<id> exec, TUI category or vb-launch-tui
  // exec. TUI wins over PWA: vb-launch-tui's own window-matching
  // --app-id=org.vb.term.float flag must never classify a TUI as a
  // webapp. `badge` drives the right-side icon indicator: webapp/tui for
  // launcher-owned entries, gamepad/chat/globe/file/settings and the media
  // glyphs for the category families.
  const _exec = String(entry.execString ?? entry.exec ?? "")
  const _isTUI = _exec.indexOf("vb-launch-tui") >= 0 || catsTUI
  const _isPWA = !_isTUI && (_exec.indexOf("vb-launch-webapp") >= 0
    || _exec.indexOf("--app=") >= 0
    || _exec.indexOf("--app-id=") >= 0
    || catsPWA)
  // Games are the freedesktop Game category and nothing else. Every storefront
  // (Steam, Heroic, PrismLauncher) and native game writes that category, so
  // Exec and Icon are not inspected for this verdict - a shortcut that names a
  // game without the category is not a game badge. The badge value is a
  // shipped icon stem, not a semantic id: the row hands it straight to Icon,
  // which resolves `badge + ".svg"` under assets/icons - `gamepad` here,
  // exactly like `webapp` and `tui`.
  // `removable` is isManagedEntry's verdict read off the split above instead
  // of asked for again: the two named flags ARE that function's test, and
  // calling it here re-scanned the exec string and the category list for an
  // answer this record had already produced. isManagedEntry stays the
  // definition for every other caller (and for the shapes the suite pins),
  // so the two move together or the suite says so.
  const _removable = _isTUI || _isPWA
  // Every family the entry matches, in badge precedence order. Launcher-owned
  // entries stay exclusive: a PWA/TUI badge describes the entry itself, while
  // the category families describe content, so mixing the two would say the
  // wrong thing about the row. `badge` remains the first stem for readers that
  // need one; `badges` is what the delegate cycles through.
  let badges
  if (_isPWA) badges = ["webapp"]
  else if (_isTUI) badges = ["tui"]
  else {
    badges = []
    if (catsGame) badges.push("gamepad")
    if (catsChat) badges.push("chat")
    if (catsBrowser) badges.push("globe")
    if (catsDocument) badges.push("file")
    if (catsSystem) badges.push("settings")
    if (hasMedia) badges.push(mediaBadge)
  }
  // Launch handling keeps the original entry: the controller reads its
  // id/exec for activation and usage bumps, and the snapshot stays
  // identity-stable with the DesktopEntries list it came from.
  return {
    kind: "app",
    uid: "app:" + entry.id,
    app: entry,
    label: Core.StringUtils.textOf(entry.name),
    sub: "",
    desc: Core.StringUtils.textOf(entry.comment),
    genericName: Core.StringUtils.textOf(entry.genericName),
    icon: Core.StringUtils.textOf(entry.icon),
    id: Core.StringUtils.textOf(entry.id),
    runInTerminal: entry.runInTerminal === true,
    hay: hay,
    words: hay.split(" "),
    removable: _removable,
    managed: _removable,
    badge: badges.length > 0 ? badges[0] : "",
    badges: badges
  }
}

// The badge cycle as a plain array, from either shape a record's `badges`
// takes. appRow builds a real JS array, but when that row crosses into a QML
// model role the engine hands the array back as a V4Sequence: array-like
// (length, index, join) yet `Array.isArray` false. A delegate guarding on
// Array.isArray there collapsed every cycle to the single `badge` - the
// one-static-glyph symptom this normalizer prevents. A malformed string is not
// a sequence; a legacy record with only `badge` is a one-item list.
function badgeList(rec) {
  if (!rec) return []
  const raw = rec.badges
  const out = []
  if (raw !== null && raw !== undefined && typeof raw === "object"
    && typeof raw.length === "number") {
    for (let i = 0; i < raw.length; i++) {
      const stem = Core.StringUtils.textOf(raw[i])
      if (stem !== "") out.push(stem)
    }
  }
  if (out.length > 0) return out
  const one = Core.StringUtils.textOf(rec.badge)
  return one !== "" ? [one] : []
}

// The row one app record renders as. One mapping for exact and rescued
// records alike: a typo hit IS the same desktop entry, so it renders, keys and
// activates identically. Description ownership follows the settings option -
// inline descriptions fill the sub line (with the caller's placeholder for a
// missing one) and leave nothing for ctrl-i; with the option off the sub stays
// empty and the description moves to the expandable slot. Icons and badges are
// gated by the same settings that fill them, so a disabled one ships empty.
function appRow(rec, options) {
  const opt = options || {}
  const showDesc = opt.showDescriptions === true
  const desc = Core.StringUtils.textOf(rec && rec.desc)
  // Every badge family owns its switch; there is no master. Filtering keeps
  // the record's precedence order, so `badges` is the exact cycle the delegate
  // runs and `badge` stays its first stem. The three media stems share one
  // toggle, and the legacy single-`badge` record shape is a one-element list.
  const src = badgeList(rec)
  const badges = []
  for (let i = 0; i < src.length; i++) {
    const stem = Core.StringUtils.textOf(src[i])
    if (stem === "") continue
    let on = true
    if (stem === "webapp" || stem === "tui") on = opt.showManagedBadge === true
    else if (stem === "gamepad") on = opt.showGameBadge === true
    else if (stem === "chat") on = opt.showChatBadge === true
    else if (stem === "globe") on = opt.showBrowserBadge === true
    else if (stem === "file") on = opt.showDocumentBadge === true
    else if (stem === "settings") on = opt.showSystemBadge === true
    else if (stem === "headphones" || stem === "clapperboard" || stem === "image")
      on = opt.showMediaBadge === true
    if (on) badges.push(stem)
  }
  return {
    kind: "app",
    uid: rec.uid,
    label: rec.label,
    sub: showDesc ? (desc !== "" ? desc : String(opt.noDescriptionText ?? "")) : "",
    desc: showDesc ? "" : desc,
    icon: opt.showIcons === true ? rec.icon : "",
    badge: badges.length > 0 ? badges[0] : "",
    badges: badges,
    app: rec.app,
    runInTerminal: rec.runInTerminal === true,
    removable: rec.removable === true
  }
}

// The synthetic row that opens a verified path or URI. The icon is gated by
// the same setting as every other row, and a URI takes the network glyph
// because there is no local file to classify.
function fileRow(target, isDir, showIcons) {
  const isUri = target.kind === "uri"
  const open = isUri ? target.uri : target.path
  let iconName = ""
  if (showIcons === true)
    iconName = isUri ? "network-storage" : pathIconName(isDir, target.path)
  return {
    kind: "file",
    uid: "file:" + open,
    path: open,
    label: "Open " + target.basename,
    sub: "Open in default system app",
    desc: "",
    icon: iconName
  }
}

// The clipboard suggestion's row. `kind` is the resolved target class:
// "url"/"uri" for a network target, "dir"/"file" for a local one. The sub
// line and the icon follow the launcher's settings, and a URL row marks
// clipUrl so activation can route it as a link.
function clipboardRow(target, kind, options) {
  const opt = options || {}
  const showDesc = opt.showDescriptions === true
  if (kind === "url" || kind === "uri") {
    return {
      kind: "file",
      uid: "clip:" + target.value,
      path: target.value,
      label: "Open URL from the clipboard",
      sub: showDesc ? target.value : "",
      desc: "",
      icon: opt.showIcons === true ? "clipboard" : "",
      clipUrl: true,
      clip: true
    }
  }
  const isDir = kind === "dir"
  return {
    kind: "file",
    uid: "clip:" + target.value,
    path: target.value,
    label: isDir ? "Open folder from the clipboard" : "Open file from the clipboard",
    sub: showDesc ? target.basename : "",
    desc: "",
    icon: opt.showIcons === true ? pathIconName(isDir, target.value) : "",
    clip: true
  }
}

function isManagedEntry(entry, cats) {
  const exec = String(entry.execString ?? entry.exec ?? "")
  const tui = exec.indexOf("vb-launch-tui") >= 0
    || cats.indexOf("TUI") >= 0
  const pwa = !tui && (exec.indexOf("vb-launch-webapp") >= 0
    || exec.indexOf("--app=") >= 0
    || exec.indexOf("--app-id=") >= 0
    || cats.indexOf("PWA") >= 0)
  return tui || pwa
}

// `missingTryExec` is the sorted id list tryExecVerdict produces: entries
// whose TryExec names an executable this system does not have. They are
// dropped before the record is built, so a stale desktop file is neither
// searchable nor counted in the "matched/total" counter.
function buildAppIndex(entries, sortMethod, usageMap, missingTryExec) {
  const hidden = Object.create(null)
  let hasHidden = false
  if (Array.isArray(missingTryExec)) {
    for (let i = 0; i < missingTryExec.length; i++) {
      hidden[String(missingTryExec[i])] = true
      hasHidden = true
    }
  }
  const out = []
  for (let i = 0; i < entries.length; i++) {
    const entry = entries[i]
    if (hasHidden && hidden[Core.StringUtils.textOf(entry.id)] === true) continue
    const rec = appRecord(entry)
    if (rec && rec.label !== "") out.push(rec)
  }
  // Base order for the idle view (no query). Filtered search follows it in
  // frequency mode: the druncache count is the primary key there, with
  // relevance separating equally-used apps. Alphabetical mode ranks filtered
  // search by fuzzy relevance alone, which is the strict matcher's order.
  // - alphabetical: classic A-Z (default)
  // - frequency: most-used first (cached across sessions),
  // tie -> alphabetical.
  //
  // The comparator runs O(n log n) times, so its inputs are computed once per
  // record instead of per comparison: a lowercase label and, on the frequency
  // path, a usage count. Both were the entire cost of a build over a real
  // entry set (toLowerCase and a map read were being repaid thousands of
  // times for ~400 rows). `order` is sorted rather than `out`, so the record
  // objects themselves are handed back untouched; the index term keeps ties
  // in input order the way a stable sort did.
  const n = out.length
  const order = new Array(n)
  const keys = new Array(n)
  for (let i = 0; i < n; i++) {
    order[i] = i
    keys[i] = out[i].label.toLowerCase()
  }
  if (sortMethod === "frequency" && usageMap && typeof usageMap === "object") {
    // Snapshot id first: records are snapshotted into plain records, so the
    // rank must survive the live DesktopEntry going away. A live read faults
    // to "" on a destroyed handle, which zeroes the count and pins frequency
    // sort to alphabetical. Live is only the fallback for a record minted
    // without one.
    const counts = new Array(n)
    for (let i = 0; i < n; i++) {
      const rec = out[i]
      counts[i] = usageCountFor(usageMap, String(rec.id ?? (rec.app ? rec.app.id ?? "" : "")))
    }
    order.sort((a, b) => counts[b] - counts[a]
      || (keys[a] < keys[b] ? -1 : keys[a] > keys[b] ? 1 : a - b))
  } else {
    order.sort((a, b) => keys[a] < keys[b] ? -1 : keys[a] > keys[b] ? 1 : a - b)
  }
  const sorted = new Array(n)
  for (let i = 0; i < n; i++) sorted[i] = out[order[i]]
  return sorted
}

// Numeric usage count for a desktop id in a druncache map. The map
// mixes shapes over time: plain numbers (current writer) and
// {count} objects (older rows). Anything else reads as unused.
function usageCountFor(usageMap, id) {
  if (!usageMap || typeof usageMap !== "object") return 0
  const u = usageMap[Core.StringUtils.textOf(id)]
  if (u && typeof u.count === "number") return u.count
  if (typeof u === "number") return u
  return 0
}

// --- usage persistence ---
//
// druncache.json is the launcher's only file it writes. Four pure steps own
// its whole contract - read, write, bump, emptiness - and the controller owns
// the four FileViews they land in. The two readers deliberately answer
// differently on a file they cannot read, and that difference is load
// bearing: the map read keeps whatever it already had (a launch bumped a
// counter the stale file does not know about yet), while the emptiness read
// reports "no history" so the settings menu hides its row.

// Parse one druncache file into { map, hasHistory }. null means the text is
// blank or unparsable - the caller keeps its own state, which is not the
// same verdict as an empty object. hasHistory is "the file holds at least one
// key", so a cache that exists but is `{}` reads as no history.
function parseUsageText(text) {
  const txt = Core.StringUtils.textOf(text)
  if (txt.trim() === "") return null
  let parsed
  try {
    parsed = JSON.parse(txt)
  } catch (e) {
    return null
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return null
  return { map: parsed, hasHistory: Object.keys(parsed).length > 0 }
}

// The exact bytes druncache.json is written with. Indented and newline
// terminated because the file is a user's own state, readable and
// hand-editable, and an atomic write replaces it wholesale.
function serializeUsage(map) {
  return JSON.stringify(map, null, 2) + "\n"
}

// The next map after one launch of `id`. Both stored shapes bump, and a
// count that is not a number starts from zero. null for an empty id: there
// is no counter to write, and the caller must not report an increment that
// did not happen.
function bumpUsage(usageMap, id) {
  const key = Core.StringUtils.textOf(id).trim()
  if (key === "") return null
  const next = Object.assign({}, usageMap)
  const cur = next[key]
  const curCount = cur && typeof cur.count === "number" ? cur.count : (typeof cur === "number" ? cur : 0)
  next[key] = curCount + 1
  return next
}

// The clear-history refusal: nothing to clear, so the write is refused
// instead of removing a file that is already gone and reporting success.
function usageHistoryEmpty(hasHistory, map) {
  if (hasHistory === true) return false
  return !map || typeof map !== "object" || Object.keys(map).length === 0
}

// --- plugin registry model ---
//
// A plugin is a directory: plugin.json (manifest) plus main.js. Everything
// below is the model half of discovery - what a directory MEANS - while the
// controller owns the directory scan, the manifest read and the host
// evaluation. `readMeta(dir)` is the one filesystem seam, and it is a
// callback so this stays a pure transform of the manifests it is handed.

const PLUGIN_TYPES = ["websearch", "binary", "engine"]

// The type vocabulary discovery admits, as a probe the node harness (which
// collects functions, not module consts) can still read.
function pluginTypes() { return PLUGIN_TYPES }

// One discovered plugin's config, or null when the manifest is not usable.
// A broken manifest skips its directory and can never take the launcher
// down, so every field it must carry is checked here rather than trusted at
// the call site. `direct` selects a row as an immediate action instead of
// arming the plugin as a prefix. Capabilities are the manifest's REQUEST: a
// root's grant table is authoritative and intersects this, it can never be
// widened by a manifest. `_impl`/`_host`/`_view`/`_denied`/`_implLoadTried`
// are filled in by the controller and never leave it. `_implLoadTried` is
// declared here beside the rest so "has this implementation been attempted
// yet" is a stated field of the record rather than one the controller
// invents on its first write, and so the two points that clear it are the
// two the record already has: a rescan mints fresh configs, and a disable
// empties the runtime.
function pluginConfigFromMeta(id, dir, meta, persisted) {
  if (meta === null || meta === undefined) return null
  // The keyword condition and the type vocabulary are two statements of one
  // rule - only an engine, a websearch or a binary plugin is admitted, and
  // only one of those three may be keywordless - and the second settles every
  // case the first names. Both are kept because the rejection is a contract,
  // not an implementation detail; a future edit that drops either one still
  // admits exactly the same manifests.
  //
  // "Keywordless" IS the silent-plugin rule rather than an exemption from it:
  // a keyword is the only way a mode can be entered (see pluginByPrefix), so
  // an empty one is what makes a plugin reachable solely by what it claims.
  if (typeof meta.name !== "string" || meta.name === ""
    || typeof meta.description !== "string" || meta.description === ""
    || typeof meta.keyword !== "string"
    || (meta.type !== "engine" && meta.type !== "websearch" && meta.type !== "binary" && meta.keyword === "")
    || PLUGIN_TYPES.indexOf(meta.type) < 0) {
    return null
  }
  const cfg = {
    id: id,
    name: meta.name,
    description: meta.description,
    keyword: meta.keyword,
    type: meta.type,
    direct: meta.direct === true,
    dir: dir,
    caps: meta.capabilities,
    // Persisted enablement wins over the default; absent means enabled.
    enabled: true,
    broken: false,
    _impl: null,
    _implLoadTried: false,
    _host: null,
    _view: null,
    _denied: [],
    // Incremented at load and at teardown: a host callback bound to an older
    // generation can no longer publish results into a replacement runtime.
    _generation: 0
  }
  for (let i = 0; i < persisted.length; i++) {
    if (persisted[i].id === id) {
      cfg.enabled = persisted[i].enabled !== false
      break
    }
  }
  return cfg
}

// The whole registry from a scan result: the directory NAME is the plugin
// id, and a duplicate id resolves in favor of the earlier root (the built-in
// root is scanned first, so a user folder named `calc` cannot shadow the
// shipped one). `readMeta(dir)` returns the parsed manifest or null, and its
// own I/O failure is a skip, not a throw - discovery must survive a
// directory it cannot read.
function buildPluginConfigs(dirs, persisted, readMeta) {
  const seen = Object.create(null)
  const list = []
  for (let i = 0; i < dirs.length; i++) {
    const dir = dirs[i]
    const id = Core.StringUtils.basename(dir)
    if (seen[id] !== undefined) continue
    seen[id] = true
    const cfg = pluginConfigFromMeta(id, dir, readMeta(dir), persisted)
    if (cfg === null) continue
    list.push(cfg)
  }
  return list
}

// The persisted plugin section reduced to the list this module needs: the
// entries that name an id, in file order. Settings is the controller's to
// read; what a section MEANS is here.
function persistedPluginList(section) {
  const list = Core.StoreGuards.asList(section && section.plugins)
  return list.filter(p => p && typeof p.id === "string")
}

// What settings.json should hold after a toggle: the full merged configs, so
// the file documents itself, with entries for plugins this scan did not
// discover left exactly as they were.
function pluginConfigsForPersist(persisted, plugins) {
  const known = persisted.filter(p => {
    return plugins.findIndex(k => k.id === p.id) < 0
  })
  for (let i = 0; i < plugins.length; i++) {
    const p = plugins[i]
    known.push({
      id: p.id,
      name: p.name,
      description: p.description,
      keyword: p.keyword,
      type: p.type,
      enabled: p.enabled === true
    })
  }
  return known
}

// The persisted list with one entry's enablement replaced, in file order: an
// id the file already names keeps its slot and every other field it carries,
// an id it has never mentioned is appended so a discovery overlay picks it
// up. This is what a write against a registry that has not been discovered
// yet persists. Durable first is the point - the demand that raced the scan
// is transient and its tree can be torn down before the scan lands, so a
// request held only in that tree would go with it.
function persistedPluginWithState(persisted, id, enabled) {
  const key = Core.StringUtils.textOf(id)
  if (key === "") return persisted
  const out = persisted.slice()
  for (let i = 0; i < out.length; i++) {
    if (out[i].id !== key) continue
    // Copied, not written through: Settings hands out the live object.
    out[i] = Object.assign({}, out[i], { enabled: enabled === true })
    return out
  }
  out.push({ id: key, enabled: enabled === true })
  return out
}

// Apply a hand edit to the live registry. The configs are mutated in place
// (the controller republishes the list to force its own bindings, because a
// per-config field write is invisible to change detection), and `changed`
// tells the caller whether anything moved at all - a settings engine bump
// arrives on every write to the file, not only on a real change.
function mergePersistedEnabled(plugins, persisted) {
  let changed = false
  for (let i = 0; i < plugins.length; i++) {
    const cfg = plugins[i]
    let next = true
    for (let j = 0; j < persisted.length; j++) {
      if (persisted[j].id === cfg.id) {
        next = persisted[j].enabled !== false
        break
      }
    }
    if (next !== cfg.enabled) {
      cfg.enabled = next
      changed = true
    }
  }
  return changed
}

// Prefixes a query may be dispatched on: enabled, not broken, and claiming
// one. No `_impl` here, and that is load-bearing rather than incidental:
// implementations are loaded when a claim reaches them, so a rule that
// required one would publish an empty prefix list on the first open and a
// mode could not be entered at all. The keyword and the type are what make
// a plugin reachable by a prefix, and both come from the manifest.
function enabledPrefixes(plugins) {
  const out = []
  for (let i = 0; i < plugins.length; i++) {
    const p = plugins[i]
    if (p.enabled && !p.broken && p.keyword !== "") out.push(p.keyword)
  }
  return out
}

// A live plugin by id, whatever its state: the mode owner, the settings
// writer and the enablement read all need to find a config that is disabled
// as much as one that is loaded.
function pluginById(plugins, id) {
  const key = Core.StringUtils.textOf(id)
  if (key === "") return null
  for (let i = 0; i < plugins.length; i++) {
    if (plugins[i].id === key) return plugins[i]
  }
  return null
}

// A live plugin by the exact prefix a query starts with, which is also the
// set of prefixes a mode may be entered for.
function pluginByPrefix(plugins, prefix) {
  if (prefix === "") return null
  for (let i = 0; i < plugins.length; i++) {
    const p = plugins[i]
    if (p.enabled && !p.broken && p.keyword !== "" && p.keyword === prefix) return p
  }
  return null
}

// The first live plugin of a type, in discovery order.
function pluginByType(plugins, type) {
  for (let i = 0; i < plugins.length; i++) {
    const p = plugins[i]
    if (p.enabled && !p.broken && p.type === type) return p
  }
  return null
}

// The only shape that leaves this module for a view: id, keyword and type.
// A view may read the descriptor's keyword and may not reach the impl, the
// host or the policy view through it.
function pluginDescriptor(cfg) {
  if (!cfg || cfg.broken || cfg.enabled !== true) return null
  return { id: cfg.id, keyword: cfg.keyword, type: cfg.type }
}

// Whether a plugin is usable, from the registry: discovered, enabled, not
// broken. An id nothing knows reads off, which is what an undiscovered
// plugin directory is.
function pluginEnabledFlag(plugins, id) {
  const cfg = pluginById(plugins, id)
  return cfg !== null && cfg.enabled === true && cfg.broken !== true
}

// The only plugin-specific commands the launcher publishes. Each entry is a
// shipped built-in id and its fixed verb names; an id or verb outside this
// table is not dispatchable even if an implementation happens to export a
// matching member. No plugin code or arbitrary export is reflected over.
var BUILTIN_IPC_VERBS = ({
  calc: ["eval"],
  unit: ["convert"],
  constants: ["lookup"],
  color: ["parse"],
  time: ["lookup", "convert"],
  fx: ["convert"],
  websearch: ["url"],
  binary: []
})

function builtinIpcVerbs(id) {
  if (typeof id !== "string" || !Object.prototype.hasOwnProperty.call(BUILTIN_IPC_VERBS, id)) return []
  return BUILTIN_IPC_VERBS[id].slice()
}

// Presentation-only help for the eight shipped plugin ids. This table is the
// single source for `appLauncher plugin command <ID> help`: a known disabled or broken
// plugin still has a page, an unknown id has none, and answering never loads
// plugin code, demands a controller or reads a user's registry.
var BUILTIN_PLUGIN_HELP = ({
  calc: {
    summary: "Evaluate one arithmetic expression without copying the result",
    notes: ["`eval <EXPR>` takes one arithmetic expression as a single quoted argv word",
      "No result is copied to the clipboard and no launcher row is activated"],
    examples: ["vb-shell appLauncher plugin command calc eval '5+5'"],
    commands: [{
      id: "appLauncher.plugin.command.calc.eval",
      usage: "eval <EXPR>",
      summary: "Evaluate <EXPR>, one arithmetic expression",
      arguments: [{ name: "EXPR", type: "ref", summary: "Arithmetic expression, e.g. `5+5`" }],
      examples: ["vb-shell appLauncher plugin command calc eval '5+5'"]
    }]
  },
  unit: {
    summary: "Convert one quantity between units without picking a result",
    notes: ["`convert <QUERY>` takes one quantity query as a single quoted argv word",
      "Successful conversions are returned in order; a query with no valid result is refused"],
    examples: ["vb-shell appLauncher plugin command unit convert '1 light years'"],
    commands: [{
      id: "appLauncher.plugin.command.unit.convert",
      usage: "convert <QUERY>",
      summary: "Convert <QUERY>, a value with source and target units",
      arguments: [{ name: "QUERY", type: "ref", summary: "Quantity query, e.g. `1 light years`" }],
      examples: ["vb-shell appLauncher plugin command unit convert '1 light years'"]
    }]
  },
  constants: {
    summary: "Look up named constants without copying a result",
    notes: ["`lookup <QUERY>` takes a constant name or keyword as one quoted argv word",
      "Successful readings are returned in order; no reading is a refusal"],
    examples: ["vb-shell appLauncher plugin command constants lookup 'speed of light'"],
    commands: [{
      id: "appLauncher.plugin.command.constants.lookup",
      usage: "lookup <QUERY>",
      summary: "Look up <QUERY>, a constant name or keyword",
      arguments: [{ name: "QUERY", type: "ref", summary: "Constant name or keyword, e.g. `speed of light`" }],
      examples: ["vb-shell appLauncher plugin command constants lookup 'speed of light'"]
    }]
  },
  color: {
    summary: "Parse one color expression into its known formats",
    notes: ["`parse <COLOR>` takes one color expression as a single quoted argv word",
      "A partial color is not a result and is refused"],
    examples: ["vb-shell appLauncher plugin command color parse '#ff8800'"],
    commands: [{
      id: "appLauncher.plugin.command.color.parse",
      usage: "parse <COLOR>",
      summary: "Parse <COLOR>, one color expression",
      arguments: [{ name: "COLOR", type: "ref", summary: "Color expression, e.g. `#ff8800`" }],
      examples: ["vb-shell appLauncher plugin command color parse '#ff8800'"]
    }]
  },
  time: {
    summary: "Look up a zone's time or convert a typed time",
    notes: ["`lookup <ZONE_OR_CITY>` takes one city or zone name as a quoted argv word",
      "`convert <QUERY>` takes one typed time query; a cache miss is accepted and the read can be repeated"],
    examples: ["vb-shell appLauncher plugin command time lookup 'Berlin'",
      "vb-shell appLauncher plugin command time convert '7:55pm cst'"],
    commands: [{
      id: "appLauncher.plugin.command.time.lookup",
      usage: "lookup <ZONE_OR_CITY>",
      summary: "Read the time in <ZONE_OR_CITY>, a city or zone name",
      arguments: [{ name: "ZONE_OR_CITY", type: "ref", summary: "City or zone name, e.g. `Berlin`" }],
      examples: ["vb-shell appLauncher plugin command time lookup 'Berlin'"]
    }, {
      id: "appLauncher.plugin.command.time.convert",
      usage: "convert <QUERY>",
      summary: "Convert <QUERY>, one typed time between zones",
      arguments: [{ name: "QUERY", type: "ref", summary: "Typed time query, e.g. `7:55pm cst`" }],
      examples: ["vb-shell appLauncher plugin command time convert '7:55pm cst'"]
    }]
  },
  fx: {
    summary: "Convert one amount between currencies without picking a result",
    notes: ["`convert <QUERY>` takes one currency query as a single quoted argv word",
      "A pending provider fetch is accepted; repeat the read after it settles. No pick is recorded"],
    examples: ["vb-shell appLauncher plugin command fx convert '1 USD to EUR'"],
    commands: [{
      id: "appLauncher.plugin.command.fx.convert",
      usage: "convert <QUERY>",
      summary: "Convert <QUERY>, one amount between currencies",
      arguments: [{ name: "QUERY", type: "ref", summary: "Currency query, e.g. `1 USD to EUR`" }],
      examples: ["vb-shell appLauncher plugin command fx convert '1 USD to EUR'"]
    }]
  },
  websearch: {
    summary: "Build a configured search engine URL without opening a browser",
    notes: ["`url <QUERY>` takes one search phrase as a single quoted argv word",
      "The command returns the configured engine URL only; browser execution stays in the UI activation path"],
    examples: ["vb-shell appLauncher plugin command websearch url 'shell ipc'"],
    commands: [{
      id: "appLauncher.plugin.command.websearch.url",
      usage: "url <QUERY>",
      summary: "Build the URL for <QUERY>, one search phrase",
      arguments: [{ name: "QUERY", type: "ref", summary: "Search phrase, e.g. `shell ipc`" }],
      examples: ["vb-shell appLauncher plugin command websearch url 'shell ipc'"]
    }]
  },
  binary: {
    summary: "Launch programs by name; it has no plugin feature commands",
    notes: ["`binary` keeps ordinary launcher behavior and plugin lifecycle controls only",
      "There is no `plugin binary exec` command"],
    examples: ["vb-shell appLauncher plugin binary status"],
    commands: []
  }
})

// The descriptor for `appLauncher plugin command <ID> help`. Every page points at
// `plugin list` so an id can be discovered without reading a user's folders.
function pluginHelpPage(id) {
  if (typeof id !== "string") return null
  if (!Object.prototype.hasOwnProperty.call(BUILTIN_PLUGIN_HELP, id)) return null
  const p = BUILTIN_PLUGIN_HELP[id]
  const discover = "vb-shell appLauncher plugin list"
  const notes = ["Discover plugin ids with '" + discover + "'"]
  for (let i = 0; i < p.notes.length; i++) notes.push(p.notes[i])
  const examples = p.examples.slice()
  if (examples.indexOf(discover) < 0) examples.push(discover)
  const commands = []
  for (let i = 0; i < p.commands.length; i++) {
    const c = p.commands[i]
    commands.push({
      id: c.id,
      usage: c.usage,
      summary: c.summary,
      arguments: c.arguments ? c.arguments.slice() : [],
      examples: c.examples ? c.examples.slice() : []
    })
  }
  return {
    usage: "vb-shell appLauncher plugin command " + id,
    summary: p.summary,
    notes: notes,
    examples: examples,
    commands: commands
  }
}

// The need-to-know projection for `appLauncher plugin list`.
function pluginListRow(p) {
  return {
    id: p.id,
    name: p.name,
    description: p.description,
    type: p.type,
    keyword: p.keyword,
    enabled: p.enabled === true
  }
}

// The public record set, in one place: everything a status read may show and
// nothing that is an engine object. `grantedFor(plugin)` is the capability
// read, injected because it is a live call into a policy view the module
// must not own; a plugin that was never granted answers an empty list.
function pluginSummary(plugins, grantedFor) {
  const out = []
  for (let i = 0; i < plugins.length; i++) {
    const p = plugins[i]
    out.push({
      id: p.id,
      name: p.name,
      description: p.description,
      keyword: p.keyword,
      type: p.type,
      enabled: p.enabled === true,
      broken: p.broken === true,
      granted: grantedFor(p),
      denied: p._denied ?? []
    })
  }
  return out
}

// The same registry as a plain { id: enabled } map - the shape the menu
// toggles read, and the same answer pluginEnabledFlag gives for every id it
// knows.
function pluginToggles(plugins) {
  const out = {}
  for (let i = 0; i < plugins.length; i++) {
    const id = plugins[i].id
    out[id] = pluginEnabledFlag(plugins, id)
  }
  return out
}

// Engine plugin priority: first enabled engine claiming the query wins.
// Registration order is discovery order; the builtin root scans before the
// user root and folder names sort calc < color < fx < time < unit on
// disk, so ship the priority explicitly rather than inferring it. Declared
// ahead of its readers because a module-scope const is not hoisted in a QML
// library: the engine reports a use before its declaration, and the order is
// the only thing that makes the list mean anything. The isEngineKind
// predicate below is what the counter and the panel read.
//
// color leads because a color query is the narrowest of the five: it must be
// spelled with a `#` or a css function name, so nothing else can be reading it
// as arithmetic, a quantity or a currency pair. fx comes next because a
// currency query is the next narrowest - it needs an amount AND a currency on
// the source side, and a currency behind a keyword on the other. The
// calculator takes any arithmetic - "100*2" is its - and the unit converter
// takes a bare "<value><unit>", so anything that reads as a currency pair
// reaches fx before either can claim it.
// `constants` sits behind `unit` because a quantity with a unit is the more
// specific reading: "5 m" is a conversion, while the rows there answer a NAME
// ("starship", "burj khalifa") and decline every number that a unit already
// explains. Both are above calc, which takes anything with an operator in it.
const ENGINE_ORDER = ["color", "fx", "time", "unit", "constants", "calc"]

// `itemsFor(plugin)` is the plugin's own items call, injected so a throwing
// implementation can be caught by the controller rather than here.
//
// The claim is the plugin's WHOLE list, not its first row: an engine may
// answer with several rows of one kind (a bare "5 mb" is six conversions, a
// bare "100 usd" is six rates), and the card renders every row it gets. An
// engine that answers with one row still answers with one row here.
//
// There is no `loadFor` here, and the omission is deliberate: the engine set
// is loaded by the controller BEFORE this call, in one pre-pass over every
// `type === "engine"` config. That is a superset of what the loop below can
// reach (it only ever considers `p.type === "engine"`), so by the time the
// `_impl` guard runs, every candidate is either loaded or already `broken`,
// and the guard can never skip a plugin that could have answered.
//
// A `loadFor` on this loop would be the obvious way to express "ask, don't
// skip", and it would be wrong: the loop asks on EVERY query including a
// blank one, so it would load the whole engine set on an idle open - the
// exact cost this exists to remove. The pre-pass can decline to load for a
// blank query; a per-candidate hook cannot.
function firstEngineClaiming(plugins, query, itemsFor) {
  const order = ENGINE_ORDER
  for (let o = 0; o < order.length; o++) {
    for (let i = 0; i < plugins.length; i++) {
      const p = plugins[i]
      if (!p || p.id !== order[o] || p.type !== "engine") continue
      if (!p.enabled || p.broken || !p._impl) continue
      const rows = itemsFor(p)
      if (rows && rows.length > 0) return { plugin: p, rows: rows }
    }
  }
  return null
}

// Fallback-slot priority: the one synthetic row the launcher shows when
// nothing local claimed the query. An engine takes the whole list by claiming,
// but the fallback is a CHAIN rather than a single owner - the slot
// holds one answer and the types below are the order they get asked in, so a
// plugin that declines the query hands the slot to the next type instead of
// erasing it. `websearch` is last because it answers every non-blank query:
// anything above it that declines has changed the row, not removed it.
//
// The order is by TYPE, not by id, which is what lets a user plugin join the
// chain - an id-keyed order would be a closed list of folder names, and the
// engine path is id-keyed precisely because its six entries are semantic
// identities whose UX ranking cannot be inferred. Discovery order breaks
// ties within a type, so the first live plugin of a type is the one asked.
const FALLBACK_ORDER = ["binary", "websearch"]

// The order a FORCED query ("!name") is asked in, which is `binary` alone.
// The "!" is the user asserting that the query IS a program name, so the
// question it asks is "run this", never "search for it": a name nothing
// provides has to leave the slot empty rather than answer a web search the
// user did not ask for and cannot have meant. An unforced query gets the
// whole chain, because there the web search is the right answer to "I typed
// something and nothing here matches".
const FORCED_ORDER = ["binary"]

// The fallback orders, as probes the node harness (which collects functions,
// not module consts) can still read.
function fallbackOrder() { return FALLBACK_ORDER }

function forcedOrder() { return FORCED_ORDER }

// The first live plugin in `order` whose items claims the query, with every
// row it answered - the slot renders the plugin's own list, so unlike the
// engine path the claim is not narrowed to its first row. `itemsFor` is the
// plugin's own items call, injected for the same reason as above.
//
// `order` narrows WHICH types may fill the slot, and defaults to the whole
// chain. A non-array is no narrowing, the same reading intersect gives a
// manifest's request; an array is taken as given, so an empty one means
// nothing can claim and the caller gets null.
//
// `loadFor` is the controller's on-demand load, asked on a candidate BEFORE
// the `_impl` guard: the guard alone would skip a deferred plugin, and the
// fallback row this chain exists to fill would then never appear. Optional,
// and a caller whose registry is already loaded passes nothing, which leaves
// the pre-existing skip untouched. The engine path reaches the same
// guarantee from OUTSIDE its loop instead (see firstEngineClaiming), because
// this chain is only entered for a query that has already fallen through to
// the fallback slot, while the engine loop is asked on every query.
function firstFallbackClaiming(plugins, query, itemsFor, order, loadFor) {
  const seq = Array.isArray(order) ? order : FALLBACK_ORDER
  for (let o = 0; o < seq.length; o++) {
    for (let i = 0; i < plugins.length; i++) {
      const p = plugins[i]
      if (!p || p.type !== seq[o]) continue
      if (!p.enabled || p.broken) continue
      if (typeof loadFor === "function" && !p._impl) loadFor(p)
      if (!p._impl) continue
      const rows = itemsFor(p)
      if (rows && rows.length > 0) return { plugin: p, rows: rows }
    }
  }
  return null
}

// Shared search plumbing, re-exported for the menu. The implementations
// live in SearchLib (single source); this alias is the path MenuLib calls
// them by. One `var`, not per-function wrappers: the launcher suite asserts
// every exported FUNCTION was called during its run, and a single object
// stays off that surface - while the menu suite's private re-evaluation of
// MenuLib (which re-supplies its import aliases by hand) already carries
// this LauncherLib alias and so resolves SearchLib underneath, where a new
//.import in MenuLib would dangle.
// -> Behavioral delegation, the same shape as the StringUtils re-exports
// -> at the top of this file.
var SearchPlumbing = Core.SearchLib

// Score ONE query token against a record's pre-split words. The bands and
// the first-hit-wins loop live in SearchLib so the menu's filterCounter and
// this launcher share one matcher; this name stays for LauncherLib's callers
// and its suite, and typoTokenScore below reads the same bands inline.
function tokenScore(words, t) {
  return Core.SearchLib.tokenScore(words, t)
}

// Damerau optimal-string-alignment distance capped at two: 0 for identical
// strings, 1-2 for one or two substitutions, insertions, deletions or
// adjacent transpositions, and 3 for anything further. The cap is the
// contract - callers only ask "within budget" - and words are short, so the
// table answers it with no early-exit state to prove correct. A single
// rolling row cannot serve the transposition cell, which reads two rows
// back: that is why this keeps the whole table.
//
// One transposition counts as one, which is what separates this from a
// plain Levenshtein cap: "fireofx" is two substitutions apart and one swap,
// and a swap is the typo a fast typist actually makes.
// The table is module state: it is (la + 1) x (lb + 1), and the typo pass
// calls this once per candidate word, so a fresh table per call is thousands
// of short-lived arrays on the GUI thread per dead-end keystroke. Flat and
// grown in place rather than nested rows, which is what makes the reuse
// cheap. It is non-reentrant by construction - nothing in this file calls
// back into typoDistance while a table is in use.
var _typoDistanceTable = new Int32Array(64)

function typoDistance(a, b) {
  const x = Core.StringUtils.textOf(a)
  const y = Core.StringUtils.textOf(b)
  if (x === y) return 0
  const la = x.length
  const lb = y.length
  if (Math.abs(la - lb) > 2) return 3
  const w = lb + 1
  const need = (la + 1) * w
  if (need > _typoDistanceTable.length) _typoDistanceTable = new Int32Array(need * 2)
  const d = _typoDistanceTable
  for (let i = 0; i <= la; i++) d[i * w] = i
  for (let j = 0; j <= lb; j++) d[j] = j
  for (let i = 1; i <= la; i++) {
    const row = i * w
    const prev = row - w
    const xi = x.charCodeAt(i - 1)
    for (let j = 1; j <= lb; j++) {
      const cost = xi === y.charCodeAt(j - 1) ? 0 : 1
      let v = d[prev + j] + 1
      const left = d[row + j - 1] + 1
      if (left < v) v = left
      const diag = d[prev + j - 1] + cost
      if (diag < v) v = diag
      if (i > 1 && j > 1 && xi === y.charCodeAt(j - 2)
        && x.charCodeAt(i - 2) === y.charCodeAt(j - 1)) {
        const swap = d[prev - w + j - 2] + 1
        if (swap < v) v = swap
      }
      d[row + j] = v
    }
  }
  const dist = d[la * w + lb]
  return dist <= 2 ? dist : 3
}

// Edit budget for one token, by its length: short tokens stay strict.
// Two edits on a two- or three-letter token match a large share of every
// word that short ("zz" meets all 139 desktop entries), so tokens under
// five characters allow a single edit and longer ones two. Measured, not
// guessed: the flat cap rescues nothing extra on short tokens that the
// strict one misses for a reason.
function typoBudget(t) {
  return Core.StringUtils.textOf(t).length < 5 ? 1 : 2
}

// One token's typo verdict against pre-split words: the best within-budget
// match, or -1. Exact, prefix and substring matches are NOT typo matches -
// tokenScore owns those - so this answers only what that scorer cannot.
// Scored in its own bands under every exact band (500s for one edit, 400s
// for two), with the same earlier-words-first tiebreak, so within the typo
// pass a name hit still outranks a comment hit and the bands can never
// outrank an exact hit they are never compared against.
//
// Single-character tokens never reach the typo pass: any letter is one edit
// away from any other, so a one-letter query would rescue nearly every word
// that short and turn an unknown filter into a wall of false hits sharing
// one band - the entries that then fight for a single slot.
function typoTokenScore(words, t) {
  const token = Core.StringUtils.textOf(t)
  if (token.length < 2) return tokenScore(words, token)
  const budget = typoBudget(token)
  let best = -1
  // One walk, not two. tokenScore answers with the FIRST word that matches at
  // all - exact, then prefix, then substring within that word - so testing the
  // three bands here in the same order at the same position returns its answer
  // the moment it is reached, and the words skipped on the way are exactly the
  // ones the typo loop below has to visit anyway. Running tokenScore first paid
  // for the whole word list twice on a dead-end query, which is the only query
  // that reaches this function.
  for (let w = 0; w < words.length; w++) {
    const word = words[w]
    if (word === token) return 3000 - w
    if (word.startsWith(token)) return 2000 - w * 10
    const idx = word.indexOf(token)
    if (idx > 0) return 1000 - idx * 10
    if (Math.abs(word.length - token.length) > budget) continue
    const dist = typoDistance(token, word)
    if (dist < 1 || dist > budget) continue
    const s = (dist === 1 ? 500 : 400) - w
    if (s > best) best = s
  }
  return best
}

// Tokenized AND-search over a records array (app index or keyword list):
// every space-separated token must hit its own best word; totals decide
// ranking. Returns { rows, count }: `rows` is the scored-sorted top
// `cap` (the display cap), `count` the full hit total for the
// matched/total counter. The whole hit set is never copied per
// keystroke - `cap` bounds both work and allocation.
//
// `tiebreak` is an optional rec -> number key (higher wins), and
// `tiebreakFirst` makes that key the primary order instead of the score.
// The launcher passes its druncache counts when the sort method is
// "frequency", so filtering follows the idle view's order; relevance then
// separates equally-used apps. Records still tied after both keep input
// order (source index), which keeps results deterministic even on engines
// without a stable sort.
//
// Tokenized AND-search over a records array. The implementation, its
// incremental cache and the scan-order hit store live in SearchLib, because
// the menu's filterCounter reads the same matcher and used to pull this whole
// library - and ClipboardLib underneath it - into its load graph for it.
function searchRecords(records, query, cap, tiebreak, tiebreakFirst) {
  return Core.SearchLib.searchRecords(records, query, cap, tiebreak, tiebreakFirst)
}

// Typo rescue over a records array: the AND-search shape of searchRecords
// with typoTokenScore in place of tokenScore, and deliberately WITHOUT the
// incremental cache. A longer query can newly match under tolerance (the
// subset the cache assumes fails), so a cached subset scan would silently
// drop rows - every call scans the pool. Called only when the exact search
// reports zero, so the full scan lands on dead-end keystrokes alone, and
// the counter reads the true hit total the same way.
function searchTypo(records, query, cap, tiebreak, tiebreakFirst) {
  const q = Core.SearchLib.normalizeQuery(query)
  if (q === "" || !Array.isArray(records)) return { rows: [], count: 0 }
  const tokens = Core.SearchLib.splitTokens(q)
  // Parallel arrays and an order index, like searchRecords: the scan position
  // is the push index, so no per-hit {rec, score, idx} object is needed, and
  // only the returned cap is materialized.
  const hitRecs = []
  const hitScores = []
  for (let i = 0; i < records.length; i++) {
    const rec = records[i]
    let total = 0
    let ok = true
    for (let t = 0; t < tokens.length && ok; t++) {
      const s = typoTokenScore(rec.words, tokens[t])
      if (s < 0) ok = false
      else total += s
    }
    if (ok) {
      hitRecs.push(rec)
      hitScores.push(total)
    }
  }
  const m = hitRecs.length
  const order = Core.SearchLib.orderHits(hitRecs, hitScores, tiebreak, tiebreakFirst)
  const n = Math.min(m, cap)
  const out = new Array(n)
  for (let i = 0; i < n; i++) out[i] = hitRecs[order[i]]
  return { rows: out, count: m }
}

// Filter counter over a FULL pool so `matched` reflects the true hit
// count (never the display cap), `total` is the pool size, and `rows`
// are the top `cap` matches for rendering. Blank queries match the
// whole pool sliced to `cap`. The {total, matched, rows} shell lives in
// SearchLib; the scorer stays this library's own searchRecords - the menu
// side forwards here for the same reason, and through the same shell.
// The optional `tiebreak` (rec -> number, higher wins) breaks equal
// relevance scores, and `tiebreakFirst` makes it the primary order.
function filterCounter(pool, query, cap, tiebreak, tiebreakFirst) {
  return Core.SearchLib.filterCounter(pool, query, cap, searchRecords, tiebreak, tiebreakFirst)
}

// Kinds rendered as a synthetic row by design (never a filterable pool).
// Single source for the counter gate, single-row patching and swap-fade
// regime checks across the service and the panel.
function isEngineKind(kind) {
  return ENGINE_ORDER.indexOf(Core.StringUtils.textOf(kind)) >= 0
}

function isSynthKind(kind) {
  const k = Core.StringUtils.textOf(kind)
  return k === "web" || isEngineKind(k)
}

// Whether EVERY row in a set is synthetic, which is what the counter gate
// reads. It has to be every row rather than the first one: an engine can
// answer with several rows of its own kind now, and "one synthetic row hides
// the counter" would otherwise start reporting "6/214 apps" over a list of six
// conversions. Dividers between answer rows are ignored; a set of dividers
// alone is not an answer. An empty set is not an all-synthetic set - a
// fruitless search still shows "0/214".
function allSynthKinds(rows) {
  if (!Array.isArray(rows) || rows.length === 0) return false
  let seen = false
  for (let i = 0; i < rows.length; i++) {
    const r = rows[i]
    // A divider between answer rows is part of the answer, not an app pool:
    // the calc row above a size's conversions uses one, as do sticky answers.
    if (r && r.kind === "separator") continue
    if (!r || !isSynthKind(r.kind)) return false
    seen = true
  }
  return seen
}

// --- sticky answers -------------------------------------------------------
//
// The launcher recomputes on every keystroke, and a query that names an engine
// answer stops naming it the moment the next letter lands: "raptor 3" answers
// with Raptor 3's thrust, "raptor 3 th" answers nothing at all. Without memory
// the card flips to the web search there and flips back two keystrokes later,
// which reads as the answer being taken away and handed over again. So the last
// engine answer is remembered and put back UNDER the fallback slot while the
// query is still being typed from it - the web search keeps the top seat, the
// answer stays where it was.
//
// An extension is the same intention continued: the query starts with the
// remembered one and adds at most one word. "raptor 3 th" and "raptor 3 thrust"
// extend "raptor 3"; "raptor 3 th x" is a second word, and "falcon 9 th" is a
// different name, so neither carries anything.
function stickyExtends(prevQuery, query) {
  const p = Core.StringUtils.textOf(prevQuery).trim()
  const q = Core.StringUtils.textOf(query)
  if (p === "" || q.length <= p.length) return false
  if (q.substring(0, p.length).toLowerCase() !== p.toLowerCase()) return false
  const extra = q.substring(p.length).trim()
  return extra !== "" && extra.indexOf(" ") < 0
}

// The memory after one recompute: { query, rows } while an answer is worth
// carrying, null once the query has moved somewhere else. Only a real engine
// answer is ever remembered - an app list is a pool the filter narrows by
// itself, and a fallback row is not an answer.
// The same intention from either side, which is what a keystroke that DELETES
// needs: "raptor 3 thr" trimmed back to "raptor 3 th" is still the answer's own
// query being typed, and the card must not drop the answer just because the
// text got shorter. One word is the bound in both directions, and the same
// query relates to itself - an engine that stops claiming its own query (a
// guess that became ambiguous) still has its rows to show.
function stickyRelated(prevQuery, query) {
  const p = Core.StringUtils.textOf(prevQuery).trim()
  if (p === "") return false
  if (Core.StringUtils.textOf(query).trim() === p) return true
  return stickyExtends(p, query) || stickyExtends(query, p)
}

function stickyKeep(prev, query, rows) {
  if (Array.isArray(rows) && rows.length > 0) return { query: Core.StringUtils.textOf(query), rows: rows }
  if (prev && prev.rows && stickyExtends(prev.query, query)) return prev
  return null
}

// The rows for a query that claimed nothing locally: the fallback slot exactly
// as it was built, then the remembered answer under a divider, every carried
// row marked `sticky` so a consumer can tell it belongs to the previous
// keystroke rather than to this query. The rows are copied, never mutated - the
// remembered set is read again on the next keystroke.
function stickyAttach(prev, query, rows) {
  const out = Array.isArray(rows) ? rows.slice() : []
  if (!prev || !prev.rows || !stickyRelated(prev.query, query)) return out
  if (out.length > 0) out.push({ kind: "separator" })
  for (let i = 0; i < prev.rows.length; i++) {
    const row = prev.rows[i]
    if (!row) continue
    const copy = {}
    for (const k in row) copy[k] = row[k]
    copy.sticky = true
    out.push(copy)
  }
  return out
}

// Whether a set carries any carried-over row. The filter counter reads this:
// "0/214 apps" printed over a constants answer that is not about apps is a
// lie, so the counter steps aside while a sticky answer sits on the card.
function anySticky(rows) {
  if (!Array.isArray(rows)) return false
  for (let i = 0; i < rows.length; i++) {
    if (rows[i] && rows[i].sticky === true) return true
  }
  return false
}

// What the granted `cachedNet` operation hands a plugin: the fetched BODY, or
// one of the two answers that are not a body. The three are distinct and the
// difference is load-bearing, so this is one function rather than a `?? null`
// at the call site:
//
// null never asked, or a request is in flight
// "" the fetch settled and produced nothing usable
// text the body
//
// The controller stores a record ({ body, at }) so it can carry the TTL; this
// projects the body out of it. Handing the record over instead is the bug
// this function exists to make impossible: a plugin handed an object gets
// "[object Object]" out of String, which parses as no rates, so the row
// reads "rate table unavailable" no matter how good the fetch was. And a
// missing entry must be null rather than "", because "" means SETTLED.
function netBody(record) {
  if (record === null || record === undefined) return null
  const body = record.body
  if (body === null || body === undefined) return ""
  return String(body)
}

// Row-identity (uid) contract. The panel keys delegates, the height
// table and the no-rebuild epoch gate on uid alone (see LauncherPanel
// installRows/keyedRows), so the SHAPE of a uid decides whether typing
// updates a row in place or recreates it:
//
// - Multi-row engines (fx, unit, color): uid names the READING
// ("fx:<pair>", "unit:<target>", "color:<format>"), never the query.
// A reading that survives the keystroke keeps its delegate; a new
// reading set advances the epoch and prunes the rest.
// - Single-mirror engines (calc, time, web): ONE constant uid for
// the engine's row ("calc", mirrorUid("time"),
// controller-stamped "web:<id>:<i>); the query and its resolution
// travel in the payload (label/sub/item) only. Minting the uid from
// the resolution ("time:<tz>") makes every keystroke a new identity
// while typing, so the entry repaints per press instead of mirroring
// the query. The incomplete-hint state shares the mirror uid.
// - Plugin main.js sources run in an eval scope with no imports, so
// engines spell the literal and this file is the contract's home;
// mirrorUid below exists so controller-side stamping and future
// engines share the one shape instead of re-deriving it.
// Rendered-content equality between two row records: every field the
// delegate paints. Identity-adjacent fields (uid, clip, plugin owner, item payload) are
// the caller's job - see rowsEqual. When ignoreSub is true the sub line
// is skipped (web rows echo the live query; the patch path owns those).
function rowContentEqual(a, b, ignoreSub) {
  if (!a || !b) return false
  if (Core.StringUtils.textOf(a.label) !== Core.StringUtils.textOf(b.label)) return false
  if (!ignoreSub && Core.StringUtils.textOf(a.sub) !== Core.StringUtils.textOf(b.sub)) return false
  if (Core.StringUtils.textOf(a.desc) !== Core.StringUtils.textOf(b.desc)) return false
  if (Core.StringUtils.textOf(a.icon) !== Core.StringUtils.textOf(b.icon)) return false
  if (Core.StringUtils.textOf(a.badge) !== Core.StringUtils.textOf(b.badge)) return false
  // The delegate cycles every gated stem, so a changed secondary badge (one
  // toggle hiding a single family) has to repaint the row even when the first
  // stem is unchanged.
  const ab = Array.isArray(a.badges) ? a.badges.join(",") : ""
  const bb = Array.isArray(b.badges) ? b.badges.join(",") : ""
  if (ab !== bb) return false
  if (Core.StringUtils.textOf(a.command) !== Core.StringUtils.textOf(b.command)) return false
  // The fabricated dot of a color row. It is painted instead of an icon rather
  // than beside one, so a swatch that changed under an unchanged label would
  // repaint a row this comparison had called equal.
  if (Core.StringUtils.textOf(a.swatch) !== Core.StringUtils.textOf(b.swatch)) return false
  if (Core.StringUtils.textOf(a.swatchEdge) !== Core.StringUtils.textOf(b.swatchEdge)) return false
  return true
}

// Row-set equality for change-aware assignment: same length plus
// per-position identity (uid), flags (clip), owners (plugin by id, so
// rescans minting fresh cfg objects still compare) and payloads (item
// copy/data), with rendered content via rowContentEqual. ignoreWebSub
// reproduces the panel's web exemption (query echo churns per keypress
// while the uid stays put).
function rowsEqual(a, b, ignoreWebSub) {
  if (a === b) return true
  if (!a || !b || a.length !== b.length) return false
  for (let i = 0; i < a.length; i++) {
    const x = a[i]
    const y = b[i]
    if (!x || !y) return false
    if ((x.uid ?? x.kind) !== (y.uid ?? y.kind)) return false
    if ((x.clip ?? false) !== (y.clip ?? false)) return false
    const xp = x.plugin
    const yp = y.plugin
    if ((xp ? 1 : 0) !== (yp ? 1 : 0)) return false
    if (xp && yp && Core.StringUtils.textOf(xp.id) !== Core.StringUtils.textOf(yp.id)) return false
    const xi = x.item
    const yi = y.item
    if ((xi ? 1 : 0) !== (yi ? 1 : 0)) return false
    if (xi && yi) {
      if (Core.StringUtils.textOf(xi.copyValue) !== Core.StringUtils.textOf(yi.copyValue)) return false
      const xd = xi.data
      const yd = yi.data
      if ((xd ? 1 : 0) !== (yd ? 1 : 0)) return false
      if (xd && yd) {
        if (Core.StringUtils.textOf(xd.action) !== Core.StringUtils.textOf(yd.action)) return false
        if (Core.StringUtils.textOf(xd.exec) !== Core.StringUtils.textOf(yd.exec)) return false
        if (Core.StringUtils.textOf(xd.id) !== Core.StringUtils.textOf(yd.id)) return false
      }
    }
    const webPair = ignoreWebSub && Core.StringUtils.textOf(x.kind) === "web"
      && Core.StringUtils.textOf(y.kind) === "web"
    if (!rowContentEqual(x, y, webPair)) return false
  }
  return true
}

// --- process adapters: argv and verdicts ---
//
// The three probes below are the launcher's whole filesystem surface: a
// plugin directory scan, a path's existence and a timezone's clock. Each is
// an argv builder plus a verdict parser here, and a Process plus a cache
// there. The line formats are the contract between the two halves, so they
// are stated once and parsed once.

// Plugin directory scan, one absolute directory per line. The `${d%/}` in the
// loop strips a trailing slash so a root written with one still yields the
// same ids a root written without it does.
function pluginScanArgv(builtinRoot, userRoot) {
  return ["/bin/bash", "-c",
    "for r in " + shellQuote(builtinRoot) + " " + shellQuote(userRoot) + "; do\n"
    + "  [[ -d \"$r\" ]] || continue\n"
    + "  for d in \"$r\"/*; do [[ -d \"$d\" ]] && echo \"${d%/}\"; done\n"
 + "done"]
}

// The applications directories the desktop-entry scanner reads, in the
// precedence order Quickshell's DesktopEntryManager applies: XDG_DATA_HOME
// first, then each XDG_DATA_DIRS entry (default
// /usr/local/share:/usr/share), with /applications appended. Empty segments
// are skipped. The first root that holds a desktop id is the entry the live
// list uses, which is why the TryExec scan walks the same order.
function desktopEntryRoots(dataHome, dataDirs, home) {
 const out = []
 const dh = Core.StringUtils.textOf(dataHome)
 if (dh !== "") out.push(dh + "/applications")
 else if (Core.StringUtils.textOf(home) !== "") out.push(String(home) + "/.local/share/applications")
 const dirs = Core.StringUtils.textOf(dataDirs) !== "" ? String(dataDirs): "/usr/local/share:/usr/share"
 const parts = dirs.split(":")
 for (let i = 0; i < parts.length; i++) {
 if (parts[i] !== "") out.push(parts[i] + "/applications")
 }
 return out
}

// TryExec scan: one desktop id per line for entries whose TryExec names an
// executable that is not installed. Roots arrive in precedence order and the
// first file for an id wins, matching the live list; subdirectory files get
// the same hyphen-joined id the scanner mints. A value that is not an
// absolute path is resolved through PATH and then $VIBRANIUM/bin, which is
// the same pair the installer and migrations use. The `TryExec=` line is
// read from the [Desktop Entry] group only, so an action's own key cannot
// hide the application.
//
// The walk is two passes because most entries carry no TryExec at all:
// `find` hands each batch to one awk process, awk emits only the files whose
// [Desktop Entry] group names a TryExec, and the bash loop reads just those
// candidates. Reading every file line-by-line in bash was the boot cost -
// 117 desktop files took ~90ms here, 27 of them with a TryExec, against
// ~11ms for the filtered form with byte-identical output.
function tryExecScanArgv(roots, binDir) {
 const script = [
 "bin=\"$1\"; shift",
 "declare -A seen",
 "for root in \"$@\"; do",
 " [[ -d \"$root\" ]] || continue",
 " while IFS=$'\\t' read -r -d '' file try; do",
 " rel=\"${file#\"$root\"/}\"",
 " id=\"${rel%.desktop}\"",
 " id=\"${id//\\//-}\"",
 " [[ -z \"${seen[$id]}\" ]] || continue",
 " seen[$id]=1",
 " if [[ \"$try\" == /* ]]; then",
 " [[ -f \"$try\" && -x \"$try\" ]] && continue",
 " else",
 " command -v \"$try\" > /dev/null 2>&1 && continue",
 " [[ -n \"$bin\" && -f \"$bin/$try\" && -x \"$bin/$try\" ]] && continue",
 " fi",
 " printf '%s\\n' \"$id\"",
 " done < <(find \"$root\" \\( -type f -o -type l \\) -name '*.desktop' -exec awk '",
 " FNR == 1 {",
 " if (NR > 1) emit()",
 " prev = FILENAME",
 " group = \"\"",
 " try = \"\"",
 " }",
 " {",
 " line = $0",
 " sub(/\\r$/, \"\", line)",
 " sub(/^[ \\t]+/, \"\", line)",
 " if (line ~ /^\\[/) { group = substr(line, 2, length(line) - 2); next }",
 " if (group == \"Desktop Entry\" && line ~ /^TryExec=/) try = substr(line, 9)",
 " }",
 " function emit() { if (try != \"\") printf \"%s\\t%s%c\", prev, try, 0 }",
 " END { emit() }",
 " ' {} +)",
 "done",
 "exit 0"
 ].join("\n")
 const argv = ["/bin/bash", "-c", script, "tryexec", Core.StringUtils.textOf(binDir)]
 const list = Core.StoreGuards.asList(roots)
 for (let i = 0; i < list.length; i++) argv.push(String(list[i]))
 return argv
}

// The ids a finished TryExec scan printed, deduped and sorted. The sort is
// what makes the index fingerprint stable across directory-walk order; an
// empty list means every entry either has no TryExec or has one that is
// installed.
function tryExecVerdict(out) {
 const text = Core.StringUtils.textOf(out)
 if (text === "") return []
 const seen = Object.create(null)
 const ids = []
 const lines = text.split("\n")
 for (let i = 0; i < lines.length; i++) {
 const id = lines[i].trim()
 if (id === "" || seen[id] === true) continue
 seen[id] = true
 ids.push(id)
 }
 ids.sort()
 return ids
}

// The PATH scan behind the binary-launch fallback: one executable basename per
// line, in PATH order, for every regular executable in every PATH directory.
// argv only; the Process, the TTL and the cache are the controller's.
//
// PATH order is the answer's order on purpose. A name that appears in two
// directories belongs to the first, which is what a shell and `command -v`
// resolve it to, so the verdict parser's first-wins dedup reproduces the
// resolution the launch will actually perform. The explicit `exit 0` is there
// because the last `[[ ]]` in the loop is what the shell would otherwise
// report as the exit status, and a directory with no executables in it would
// read as a failed probe.
function binariesArgv() {
 return ["/bin/bash", "-c",
 "IFS=: read -ra dirs <<< \"$PATH\"\n"
 + "for d in \"${dirs[@]}\"; do\n"
 + " [[ -d \"$d\" ]] || continue\n"
 + " for f in \"$d\"/*; do\n"
 + " [[ -f \"$f\" && -x \"$f\" ]] || continue\n"
 + " printf '%s\\n' \"${f##*/}\"\n"
    + "  done\n"
    + "done\n"
    + "exit 0"]
}

// The verdict a finished scan printed: the distinct basenames, or null when
// the run produced nothing usable. Null is the honest answer for an empty
// PATH and for a shell that could not read a directory, and it is kept
// distinct from an empty list so a caller can tell "no scan has landed" from
// "the scan found nothing". Duplicates collapse to their first spelling
// because the argv prints in PATH order (see binariesArgv), which is the
// resolution a launch would pick. The `at` stamp is the caller's: it owns the
// cache, exactly as it does for timeVerdict.
function binariesVerdict(out) {
  const text = Core.StringUtils.textOf(out)
  if (text === "") return null
  const seen = Object.create(null)
  const names = []
  const lines = text.split("\n")
  for (let i = 0; i < lines.length; i++) {
    const n = lines[i].trim()
    if (n === "" || seen[n] === true) continue
    seen[n] = true
    names.push(n)
  }
  if (names.length === 0) return null
  return { names: names }
}

// Whether two PATH scans hold the same names in the same order. The verdict
// cache is compared by CONTENT rather than by identity, because a rescan that
// found nothing new must not republish the row: the `at` stamp differs on
// every run by construction, so comparing records would always report a change
// and the fallback row would repaint every TTL. Order-sensitive on purpose -
// PATH order is deterministic, so two scans of the same PATH print the same
// sequence, and an index-wise comparison is the honest shape of that.
function sameNameSet(a, b) {
  const x = Core.StoreGuards.asList(a)
  const y = Core.StoreGuards.asList(b)
  if (x.length !== y.length) return false
  for (let i = 0; i < x.length; i++) {
    if (x[i] !== y[i]) return false
  }
  return true
}

// Existence probe for one path: prints "<seq> dir|file|missing". The
// generation number is echoed back with the verdict so a run the caller
// aborted cannot come back later and overwrite a verdict about a path it
// never probed. argv only; the Process and its cancellation are the
// controller's.
function statProbeArgv(path, seq) {
  const q = shellQuote(path)
  return ["/bin/bash", "-c",
    "if [ -d " + q + " ]; then k=dir"
    + "; elif [ -f " + q + " ]; then k=file"
    + "; else k=missing; fi; echo " + seq + " $k"]
}

// The verdict a finished probe printed, or null when the line is not this
// run's answer. The null is the aborted-run guard: a stale exit is dropped,
// not stored, because the cache is keyed by the path the newer run is
// probing and a late answer would describe a path nobody asked about. A line
// with no separator, or a generation that is not a number, is never current.
function statVerdict(out, seq) {
  const line = Core.StringUtils.textOf(out)
  const sp = line.indexOf(" ")
  const seen = sp < 0 ? -1 : parseInt(line.substring(0, sp), 10)
  if (seen !== seq) return null
  const kind = line.substring(sp + 1)
  return { current: true, verdict: kind === "dir" ? "dir" : kind === "file" ? "file" : "missing" }
}

// Zones that read the clock on a 12-hour dial, as IANA names. An entry
// matches the zone itself and every zone under it, so "America/Argentina"
// also covers Buenos_Aires and "America/Indiana" all seven of its cities.
// Everything else reads 24-hour: the majority of tzdata, and the answer that
// stays correct for a zone a later tzdata release adds.//
// The convention is a country's, not a city's (CLDR's timeData), so a place
// that writes the time both ways keeps the majority form. That is why
// America/Santiago, the Brazilian zones and Danish Greenland are absent from
// an otherwise 12-hour neighbourhood, and why the Brazilian states and
// Chile's Magallanes region that kept a 12-hour dial are named on their own.
// `var` rather than `const` because a module-scope `const` is a lexical
// binding that never becomes a property of this library's namespace - so
// nothing outside this file, the launcher suite included, could read the table.
var H12_ZONES = [
  // Americas: North and Central America, the Caribbean, and the half of
  // South America that writes 12 hours.
  "America/Adak", "America/Anchorage", "America/Antigua", "America/Anguilla",
  "America/Argentina", "America/Aruba", "America/Asuncion", "America/Atikokan",
  "America/Barbados", "America/Belize", "America/Blanc-Sablon", "America/Boise",
  "America/Buenos_Aires", "America/Cambridge_Bay", "America/Cancun",
  "America/Caracas", "America/Catamarca", "America/Cayenne", "America/Cayman",
  "America/Chicago", "America/Chihuahua", "America/Ciudad_Juarez",
  "America/Coral_Harbour", "America/Cordoba", "America/Costa_Rica",
  "America/Creston", "America/Dawson", "America/Dawson_Creek", "America/Detroit",
  "America/Dominica", "America/Edmonton", "America/El_Salvador",
  "America/Ensenada", "America/Fort_Nelson", "America/Glace_Bay",
  "America/Goose_Bay", "America/Grand_Turk", "America/Grenada",
  "America/Guadeloupe", "America/Guatemala", "America/Guayaquil",
  "America/Guyana", "America/Halifax", "America/Havana", "America/Indiana",
  "America/Jamaica", "America/Jujuy", "America/Kentucky", "America/Knox_IN",
  "America/Kralendijk", "America/La_Paz", "America/Lima",
  "America/Los_Angeles", "America/Louisville", "America/Lower_Princes",
  "America/Managua", "America/Marigot", "America/Martinique",
  "America/Matamoros", "America/Mazatlan", "America/Mendoza",
  "America/Menominee", "America/Merida", "America/Mexico_City",
  "America/Miquelon", "America/Moncton", "America/Monterrey",
  "America/Montevideo", "America/Montreal", "America/Montserrat",
  "America/Nassau", "America/New_York", "America/Nipigon", "America/Nome",
  "America/North_Dakota", "America/Ojinaga", "America/Pangnirtung",
  "America/Panama", "America/Paramaribo", "America/Phoenix",
  "America/Port-au-Prince", "America/Port_of_Spain", "America/Puerto_Rico",
  "America/Punta_Arenas", "America/Rankin_Inlet", "America/Regina",
  "America/Resolute", "America/Rosario", "America/Santa_Isabel",
  "America/Santo_Domingo", "America/Shiprock", "America/Sitka",
  "America/St_Barthelemy", "America/St_Johns", "America/St_Kitts",
  "America/St_Lucia", "America/St_Thomas", "America/St_Vincent",
  "America/Swift_Current", "America/Tegucigalpa", "America/Thunder_Bay",
  "America/Tijuana", "America/Toronto", "America/Tortola", "America/Vancouver",
  "America/Virgin", "America/Whitehorse", "America/Winnipeg", "America/Yakutat",
  "America/Yellowknife",
  // Brazil, minus the states that moved to 24 hours (Acre, Para, Bahia, the
  // coast) and the Fernando de Noronha link.
  "America/Boa_Vista", "America/Campo_Grande", "America/Cuiaba",
  "America/Manaus", "America/Porto_Velho",
  // Africa: the western, eastern and central zones whose countries keep the
  // dial; the Maghreb, the Gulf states' neighbours and the Atlantic islands
  // read 24.
  "Africa/Accra", "Africa/Addis_Ababa", "Africa/Asmara", "Africa/Asmera",
  "Africa/Brazzaville", "Africa/Bujumbura", "Africa/Cairo",
  "Africa/Dar_es_Salaam", "Africa/Djibouti", "Africa/Douala",
  "Africa/Freetown", "Africa/Kampala", "Africa/Kigali", "Africa/Kinshasa",
  "Africa/Lagos", "Africa/Libreville", "Africa/Luanda", "Africa/Lubumbashi",
  "Africa/Mogadishu", "Africa/Monrovia", "Africa/Nairobi",
  // Asia: the Near East, the Indian subcontinent and the Pacific rim, plus
  // Mongolia and the two Chinese zones that keep a local dial. Russia,
  // Central Asia, the Caucasus, Turkey and Cyprus read 24.
  "Asia/Aden", "Asia/Amman", "Asia/Baghdad", "Asia/Bahrain", "Asia/Beirut",
  "Asia/Brunei", "Asia/Calcutta", "Asia/Choibalsan", "Asia/Chongqing",
  "Asia/Chungking", "Asia/Colombo", "Asia/Dacca", "Asia/Damascus",
  "Asia/Dhaka", "Asia/Dili", "Asia/Dubai", "Asia/Gaza", "Asia/Harbin",
  "Asia/Hebron", "Asia/Ho_Chi_Minh", "Asia/Hong_Kong", "Asia/Hovd",
  "Asia/Jakarta", "Asia/Jayapura", "Asia/Jerusalem", "Asia/Kabul",
  "Asia/Karachi", "Asia/Kashgar", "Asia/Kathmandu", "Asia/Katmandu",
  "Asia/Kolkata", "Asia/Kuala_Lumpur", "Asia/Kuching", "Asia/Kuwait",
  "Asia/Macao", "Asia/Macau", "Asia/Makassar", "Asia/Manila",
  "Asia/Muscat", "Asia/Phnom_Penh", "Asia/Pontianak", "Asia/Pyongyang",
  "Asia/Qatar", "Asia/Rangoon", "Asia/Riyadh", "Asia/Saigon", "Asia/Seoul",
  "Asia/Shanghai", "Asia/Singapore", "Asia/Taipei", "Asia/Tehran",
  "Asia/Tel_Aviv", "Asia/Thimbu", "Asia/Thimphu", "Asia/Tokyo",
  "Asia/Ujung_Pandang", "Asia/Ulaanbaatar", "Asia/Ulan_Bator", "Asia/Yangon",
  // Indian Ocean, the one zone that keeps a 12-hour dial.
  "Indian/Maldives",
  // Australia: one entry, because the country is uniform - every state,
  // territory and the offshore islands write 12 hours, and a later tzdata
  // release that adds another Australian zone should not have to come back
  // here to be right.
  "Australia",
  // Pacific: the oceanic states, Micronesia, French Polynesia, New Zealand
  // and the US territories. Hawaii is here, Chile's Easter Island is not.
  "Pacific/Apia", "Pacific/Auckland", "Pacific/Chatham", "Pacific/Chuuk",
  "Pacific/Efate", "Pacific/Enderbury", "Pacific/Fakaofo", "Pacific/Fiji",
  "Pacific/Funafuti", "Pacific/Gambier", "Pacific/Guam", "Pacific/Honolulu",
  "Pacific/Kanton", "Pacific/Kiritimati", "Pacific/Kosrae",
  "Pacific/Kwajalein", "Pacific/Majuro", "Pacific/Marquesas",
  "Pacific/Midway", "Pacific/Nauru", "Pacific/Niue", "Pacific/Pago_Pago",
  "Pacific/Palau", "Pacific/Ponape", "Pacific/Pohnpei",
  "Pacific/Port_Moresby", "Pacific/Rarotonga", "Pacific/Saipan",
  "Pacific/Tahiti", "Pacific/Tarawa", "Pacific/Tongatapu", "Pacific/Wake",
  "Pacific/Wallis", "Pacific/Yap"
]

// The `date` format for the time field of a zone's clock probe. A zone is
// read on its own dial, never on the OS's, so "time in Chicago" prints
// "01:00 PM" on a machine set to 24 hours and "time in Madrid" prints
// "13:00" on one set to 12. The dial is a pure function of the zone, so a
// reading in the cache is already on the right one and a format change never
// has to re-probe.
function timeProbeFormat(tz) {
  const z = Core.StringUtils.textOf(tz)
  for (let i = 0; i < H12_ZONES.length; i++) {
    const r = H12_ZONES[i]
    if (Core.StringUtils.isAtOrUnder(z, r)) return "%I:%M %p"
  }
  return "%H:%M"
}

// The clock probe prints "HH:MM|CODE|OFFSET|DATE" (e.g.
// "14:32|CEST|+0200|Fri 11 Sep"), or the 12-hour "01:00 PM" in the zones that
// keep that dial (see timeProbeFormat); a DATE carrying a pipe keeps the tail
// intact. null when the line is too short to be an answer. `changed` is
// false for an identical verdict, which is what lets a minute-boundary
// probe that read the same time rest instead of repainting the row.
function timeVerdict(line, previous) {
  const parts = Core.StringUtils.textOf(line).trim() === "" ? [] : String(line).trim().split("|")
  if (parts.length < 4) return null
  const reading = {
    time: parts[0],
    code: parts[1],
    offset: parts[2],
    date: parts.slice(3).join("|")
  }
  const cur = previous
  const changed = !cur || cur.time !== reading.time || cur.code !== reading.code
    || cur.offset !== reading.offset || cur.date !== reading.date
  return { changed: changed, reading: reading }
}

// --- Exec parsing and launch routing ---

// The app's Exec parsed into an argv array. Prefers DesktopEntries' parsed
// command array; otherwise whitespace-splits the raw Exec string. %-fields
// (e.g. %U, %f) are dropped because the launcher passes no URL/file
// selection, and a dropped field leaves a now-meaningless trailing separator
// (`--` / `--url`, e.g. `discord --url -- %u`) which is peeled so the shim
// never receives it. Parsing only: handing the result to a process is the
// controller's.
//
// The command is a sequence detected by shape, not with Array.isArray:
// Quickshell's DesktopEntry.command is a QStringList that QML converts into an
// array object its engine's Array.isArray still answers false for (measured in
// Quickshell 0.3.2: `Array.isArray(command)` is false while
// `command instanceof Array` is true). Rejecting it silently forced the
// raw-Exec fallback for every entry, and that fallback only splits on
// whitespace - so `Exec="/opt/My App/app" --flag %U` reached the launch shim
// as the literal quoted words instead of the parsed argv, and the shim
// reported the quote-wrapped executable as a missing command. A string is
// deliberately not a sequence: it falls through to the raw Exec below.
function execArgs(entry) {
  const parsed = entry ? entry.command : null
  const hasCommand = parsed !== null && typeof parsed === "object" && typeof parsed.length === "number"
  let parts = hasCommand ? parsed : []
  if (parts.length === 0) {
    const raw = entry ? Core.StringUtils.textOf(entry.execString).trim() : ""
    if (raw === "") return []
    parts = raw.split(/\s+/)
  }
  const args = []
  let droppedField = false
  for (let i = 0; i < parts.length; i++) {
    const t = String(parts[i] ?? "")
    if (t === "") continue
    if (t.charAt(0) === "%") {
      droppedField = true
      continue
    }
    args.push(t)
  }
  if (droppedField) {
    while (args.length > 0 && (args[args.length - 1] === "--" || args[args.length - 1] === "--url")) args.pop()
  }
  return args
}

// The bash vb-launch-* shims own focus-or-launch (they match an existing
// window and focus it, or start the app), so selecting an entry delegates to
// them rather than matching windows in JS:
// - Terminal=true entries (yazi) open inside a terminal via
// vb-launch-tui (Quickshell's DesktopEntry.execute ignores
// runInTerminal, which is why the launcher wraps them).
// - Entries whose Exec already is a vb-launch-* wrapper (TUI / PWA
// entries use vb-launch-tui / vb-launch-webapp) run as-is.
// - Everything else goes through vb-launch-cmd -- <command>.
// argv only; the detached exec is the facade's, so a command outlives the
// launcher.
function launchArgv(args, runInTerminal) {
  if (runInTerminal) return ["vb-launch-tui", "--"].concat(args)
  const first = args.length > 0 ? String(args[0]) : ""
  if (first === "vb-launch-cmd" || first === "vb-launch-tui" || first === "vb-launch-webapp") {
    return args
  }
  return ["vb-launch-cmd", "--"].concat(args)
}

// --- local path detection (file-opener row) ---

// A query that is really a single local path: rooted at "/" or "~"
// (optionally tilde-expanded via `home`), one path segment chain only.
// Internal spaces are allowed - pasted paths regularly contain them -
// because a meaningful search query never starts with "/" or "~".
// Returns the expanded, trailing-slash-stripped path or "" when the
// input is not a path candidate. The caller decides existence via a
// filesystem probe; this stays pure so it is unit-drivable.
function localPathCandidate(text, home) {
  const t = Core.StringUtils.textOf(text).trim()
  if (t === "" || t.length > 4096) return ""
  if (t.indexOf("\n") >= 0) return ""
  let p = Core.StringUtils.expandHome(t, home)
  if (p.charAt(0) !== "/") return ""
  while (p.length > 1 && p.charAt(p.length - 1) === "/") p = p.substring(0, p.length - 1)
  return p
}

// Last path segment for the "Open <basename>" row title. Trailing
// slashes are stripped here too so untrimmed input still reads right;
// the filesystem root names itself.
function pathBasename(path) {
  let p = Core.StringUtils.textOf(path)
  while (p.length > 1 && p.charAt(p.length - 1) === "/") p = p.substring(0, p.length - 1)
  if (p === "" || p === "/") return p
  return Core.StringUtils.basename(p) || p
}

// Icon basename for the file-opener row, routed through ClipboardLib's
// exact extension mapping (image, archive, pdf, code,...). Directories
// use the clipboard folder glyph; unknown extensions fall back to the
// generic file glyph - the same fallback ClipboardEntry applies.
function pathIconName(isDir, path) {
  if (isDir) return "file-folder"
  return CL.extIconName(path) || "file"
}

// --- URI handling (file-opener row) ---

const RE_FILE_URI = /^file:\/\//i
const RE_URI_TAIL = /^([a-z][a-z0-9+.-]*):\/\/([^\/?#]*)(\/[^?#]*)?/i

// %XX decoder for URI path segments; malformed sequences keep the raw
// text (decodeURIComponent throws on them).
function percentDecode(s) {
  const t = Core.StringUtils.textOf(s)
  if (t.indexOf("%") < 0) return t
  try { return decodeURIComponent(t) } catch (e) { return t }
}

// file://host/path - only an empty or localhost authority maps to the
// local filesystem, anything else is not a local file. Returns the
// decoded, trailing-slash-stripped path or "".
function fileUriPath(text) {
  const t = Core.StringUtils.textOf(text).trim()
  if (!RE_FILE_URI.test(t)) return ""
  let rest = t.substring(7)
  if (rest.indexOf("localhost") === 0) rest = rest.substring(9)
  let p = percentDecode(rest)
  if (p.charAt(0) !== "/") return ""
  while (p.length > 1 && p.charAt(p.length - 1) === "/") p = p.substring(0, p.length - 1)
  return p
}

// Human-facing tail of a remote URI for the row title: the last path
// segment when one exists, else the host. Percent-decoded for display.
function uriBasename(u) {
  const m = Core.StringUtils.textOf(u).match(RE_URI_TAIL)
  if (!m) return Core.StringUtils.textOf(u)
  const host = m[2]
  const path = m[3] ? percentDecode(m[3]) : ""
  if (path !== "" && path !== "/") return pathBasename(path)
  return host
}

// Full opener-target resolution for a query. Returns null when the query
// is not openable, otherwise:
// { kind: "local", path, basename } - probe the fs, then open
// { kind: "uri", uri, basename } - open directly, nothing to probe
// file:// URIs unwrap into local paths and follow the local flow (so a
// dead file:// link falls back to web search); network schemes (ftp,
// sftp, smb, ssh,...) and http(s) open as-is via xdg-open.
function openTarget(text, home) {
  const t = Core.StringUtils.textOf(text).trim()
  if (t === "" || t.length > 4096) return null
  if (t.indexOf("\n") >= 0) return null
  const fp = fileUriPath(t)
  if (fp !== "") return { kind: "local", path: fp, basename: pathBasename(fp) }
  const head = t.match(RE_URI_TAIL)
  if (head) {
    const s = head[1].toLowerCase()
    if (s === "http" || s === "https" || CL.isNetworkUri(t))
      return { kind: "uri", uri: t, basename: uriBasename(t) }
  }
  const p = localPathCandidate(t, home)
  if (p === "") return null
  return { kind: "local", path: p, basename: pathBasename(p) }
}

// The openable target the newest clipboard entry names, or null.
// Any entry that names exactly one destination file participates -
// uri-list copies (file managers, screenshot tools) land here whatever
// their content type says (image, folder, archive,...) - plus URL,
// network and path-shaped text entries. Secrets and raw binary
// payloads never suggest anything. Returns
// { kind: "url" | "uri" | "local", value, basename }.
function clipTargetFor(entry, home) {
  if (!entry) return null
  const secretType = Core.StringUtils.textOf(entry.type)
  if (secretType === "secret" || secretType === "credential"
    || secretType === "credentials") return null
  const paths = entry.filePaths
  if (paths && paths.length === 1) {
    let p = String(paths[0]).trim()
    while (p.length > 1 && p.charAt(p.length - 1) === "/") p = p.substring(0, p.length - 1)
    if (p.charAt(0) === "/")
      return { kind: "local", value: p, basename: pathBasename(p) }
  }
  const type = String(entry.type ?? "text")
  if (type === "url") {
    const u = Core.StringUtils.textOf(entry.raw).trim()
    return u === "" ? null : { kind: "url", value: u }
  }
  if (type === "network") {
    const t = openTarget(Core.StringUtils.textOf(entry.raw), home)
    return t && t.kind === "uri"
      ? { kind: "uri", value: t.uri, basename: t.basename } : null
  }
  if (type === "text") {
    // Text that is really a path or protocol URI (terminal copies).
    const t = openTarget(Core.StringUtils.textOf(entry.raw), home)
    if (!t) return null
    return t.kind === "local"
      ? { kind: "local", value: t.path, basename: t.basename }
      : { kind: "uri", value: t.uri, basename: t.basename }
  }
  return null
}

// The folder/file verdict the entry settled for itself at capture time, or
// "" when it settled none. A uri-list copy names one real destination and
// the clipboard service resolves folder-vs-file for it with a find pass as
// the entry is built (ClipboardLib.projectFileInfo), so the launcher can
// render the suggestion in that shape on the first frame instead of holding
// the row back for a stat probe it does not need. The same check
// clipTargetFor makes - exactly one absolute path - gates it, so a hint can
// never exist for an entry that resolves to no local target at all.
// A path-shaped text entry was never probed, and answers "".
function clipEntryKind(entry) {
  if (!entry) return ""
  const secretType = Core.StringUtils.textOf(entry.type)
  if (secretType === "secret" || secretType === "credential"
    || secretType === "credentials") return ""
  const paths = entry.filePaths
  if (!paths || paths.length !== 1) return ""
  if (String(paths[0]).trim().charAt(0) !== "/") return ""
  return Core.StringUtils.textOf(entry.type) === "folder" ? "dir" : "file"
}
