pragma Singleton
pragma ComponentBehavior: Bound

import QtQml
import QtQuick
import Quickshell
import qs.common
import "../../../common/text/FileUri.js" as FileUri

// The File Manager's resident facade. It owns visibility, the window request
// queue and the presentation preferences. The content component can compile
// in the background while the controller owns the lifetime of the window.
Singleton {
  id: root

  readonly property string tag: "fileManager"
  readonly property string stateSection: "fileManager"
  readonly property string sessionSection: "fileManagerSession"

  property bool visible: false
  property bool _prefsTouched: false
  property var _pending: null
  property int requestSerial: 0

  readonly property var controller: windowLoader.surface
  readonly property Component windowComponent: windowLoader.contentComponent
  readonly property bool facadeReady: true
  readonly property string currentPath: String(root.controller?.window?.currentPath ?? "")
  readonly property int selectedCount: Number(root.controller?.window?.selectedCount) || 0

  // ShellState loads shell.jsonc after this singleton is constructed. Until
  // a preference is changed in this session, follow a late load so hidden
  // devices and device order are not replaced by their defaults on the first
  // frame after boot.
  readonly property var _storedPrefs: ShellState.section(root.stateSection)
  on_StoredPrefsChanged: {
    if (root._prefsTouched) return
    root.prefs = root._normalizePrefs(root._storedPrefs)
  }

  property var prefs: ({
    view: "details",
    sortKey: "name",
    sortDescending: false,
    showHidden: false,
    splitShowHidden: false,
    hiddenLast: false,
    foldersFirst: true,
    preview: true,
    thumbnailImages: true,
    thumbnailVideos: true,
    thumbnailAudio: true,
    thumbnailIcons: true,
    thumbnailList: true,
    thumbnailDetails: true,
    sidebarOpen: true,
    sidebarPlaces: true,
    sidebarBookmarks: true,
    sidebarNetworks: true,
    sidebarDisks: true,
    startupMode: "last",
    startupPath: "",
    restoreTabs: true,
    thumbnailRemote: false,
    thumbnailRemoteMaxBytes: 8388608,
    thumbnailLocalMaxBytes: 26214400,
    sidebarWidth: 202,
    previewWidth: 256,
    showHiddenDevices: false,
    splitOpen: false,
    splitWidth: 0,
    splitView: "details",
    splitSortKey: "name",
    splitSortDescending: false,
    splitZoom: 0,
    hiddenDevices: [],
    deviceOrder: [],
    networks: [],
    columnOrder: ["size", "type", "path", "modified", "permissions",
      "octal", "owner", "group", "created"],
    zoom: 0,
    columns: ({ name: 120, size: 84, type: 140, path: 220, modified: 150,
      permissions: 110, octal: 74, owner: 110, group: 110, created: 150 }),
    columnVisible: ({ size: true, type: true, path: true, modified: true,
      permissions: false, octal: false, owner: false, group: false, created: false }),
    // The compress dialog resumes the format last picked and the level last
    // set for each format; an empty map means every format starts at its own
    // default.
    lastArchiveFormat: "",
    archiveLevels: ({}),
    recentOpenWith: ({}),
    // The last Print as... configuration per printer name. Kept apart from
    // every other preference: the plain Print action never reads it.
    printOptions: ({}),
    printPrinter: "",
    // The last Bulk Rename rule stack. Only rule parameters and their order
    // persist; candidates, exclusions and plans never leave the dialog.
    bulkRenameRules: []
  })

  // Remembered for this shell session only. Not persisted: a cold boot starts
  // at Home instead of reopening whichever folder was last visited.
  property string lastDir: ""

  readonly property var places: root._places ?? root._defaultPlaces
  readonly property var devices: root._devices
  readonly property bool placesLoading: root._locationsPending
  // The sidebar dims an empty Trash. It starts dimmed, which is what a new
  // session shows, and follows every inventory reply or trash mutation.
  property bool trashEmpty: true
  property var _places: null
  property var _devices: []
  property bool _locationsPending: false
  readonly property var _defaultPlaces: Paths.home
    ? [{ label: "Home", path: Paths.home, icon: "home" }] : []

  property IconWarmer _statusIcons: IconWarmer {
    side: 12
    fallbackDevicePixelRatio: WindowScreen.forScreen(Ui.primaryScreen)?.devicePixelRatio ?? 1
    Component.onCompleted: warm([{ name: "update", colorKey: "foreground_1" }])
  }

  Component.onCompleted: {
    root.prefs = root._normalizePrefs(ShellState.section(root.stateSection))
    Registry.register(root.tag, root)
  }

  Component.onDestruction: Registry.unregister(root.tag)

  function _rememberPlaces(places) {
    if (!Array.isArray(places)) return
    const previous = root.places
    if (places.length !== previous.length || places.some((place, i) =>
        place.path !== previous[i].path || place.label !== previous[i].label
        || place.icon !== previous[i].icon))
      root._places = places
    else if (root._places === null)
      root._places = previous
  }

  function _prefetchPlaces() {
    if (root._locationsPending || root._places !== null) return
    root._locationsPending = true
    FileManagerBackend.request("locations", {}, result => {
      root._locationsPending = false
      root.rememberInventory(result)
    }, () => { root._locationsPending = false })
  }

  function rememberInventory(result) {
    root._rememberPlaces(result.places)
    if (Array.isArray(result.devices)) root._devices = result.devices
    if (typeof result.trashEmpty === "boolean") root.trashEmpty = result.trashEmpty
  }

  // ---------------------------------------------------------------- prefs

  // Arrays written to the state store come back through Qt as list-like
  // wrappers, where Array.isArray() is false. Reading by length/index keeps
  // hiddenDevices and deviceOrder alive across a restart instead of silently
  // replacing them with [] on the first load.
  function _stringList(value) {
    if (value === null || value === undefined || typeof value !== "object")
      return []
    const count = Number(value.length)
    if (!Number.isFinite(count) || count < 0) return []
    const out = []
    for (let i = 0; i < count; i++) {
      const text = String(value[i] ?? "")
      if (text !== "") out.push(text)
    }
    return [...new Set(out)]
  }

  function _isListLike(value) {
    return value !== null && value !== undefined && typeof value === "object"
      && Number.isFinite(Number(value.length))
  }

  function _networkKey(uri) {
    return String(uri ?? "").trim().replace(/\/+$/, "")
  }

  // Saved network drives are deliberately credentials-free. The address names
  // the server; passwords and key passphrases live only in the connection
  // dialog and GVfs's session mount.
  function _networkList(value) {
    const out = []
    const seen = {}
    if (!root._isListLike(value)) return out
    for (let i = 0; i < Number(value.length); i++) {
      const raw = value[i]
      if (raw === null || raw === undefined || typeof raw !== "object") continue
      const uri = String(raw.uri ?? "").trim()
      if (!/^[A-Za-z][A-Za-z0-9+.-]*:\/\//.test(uri)) continue
      const key = root._networkKey(uri)
      if (key === "" || seen[key] === true) continue
      seen[key] = true
      const label = String(raw.label ?? "").trim()
      out.push({
        id: String(raw.id ?? key),
        label: label !== "" ? label : key,
        uri: uri,
        username: String(raw.username ?? "").trim()
      })
    }
    return out
  }

  // Recently used applications, keyed by MIME type. Each list is ordered most
  // recent first and capped at three; the map itself is capped so a long
  // session cannot grow the state file without bound. Keys are MIME types and
  // values are desktop ids, which stay stable across restarts.
  function _recentOpenWith(value) {
    const out = {}
    if (value === null || value === undefined || typeof value !== "object"
        || root._isListLike(value)) return out
    for (const mime of Object.keys(value)) {
      if (Object.keys(out).length >= 32) break
      if (!/^[A-Za-z0-9.+-]+\/[A-Za-z0-9.+-]+$/.test(String(mime))) continue
      const apps = root._stringList(value[mime]).slice(0, 3)
      if (apps.length > 0) out[String(mime)] = apps
    }
    return out
  }

  // Printer names are the stable identity CUPS exposes. Each stored option
  // is a scalar; job-specific values (copies and page ranges) are never
  // persisted and unknown keys are dropped so a removed capability cannot
  // come back.
  function _printOptions(value) {
    const allowed = ["collate", "media", "mediaType", "source",
      "orientation", "color", "sides", "quality", "resolution",
      "pagesPerSheet", "printScaling", "finishings"]
    const out = {}
    if (value === null || value === undefined || typeof value !== "object"
        || root._isListLike(value)) return out
    const names = Object.keys(value).slice(0, 16)
    for (const name of names) {
      const printer = String(name ?? "").trim()
      if (printer === "") continue
      const raw = value[name]
      if (raw === null || raw === undefined || typeof raw !== "object"
          || root._isListLike(raw)) continue
      const stored = {}
      for (const key of allowed) {
        const entry = raw[key]
        if (key === "collate") {
          if (typeof entry === "boolean") stored.collate = entry
        } else if (typeof entry === "string" && entry !== "" && entry.length <= 200) {
          stored[key] = entry
        }
      }
      if (Object.keys(stored).length > 0) out[printer] = stored
    }
    return out
  }

  function _normalizePrefs(raw) {
    const s = raw && typeof raw === "object" ? raw : {}
    const width = Number(s.sidebarWidth)
    const splitWidth = Number(s.splitWidth)
    const hiddenDevices = root._stringList(s.hiddenDevices)
    const deviceOrder = root._stringList(s.deviceOrder)
    const networks = root._networkList(s.networks)
    const allColumns = ["size", "type", "path", "modified", "permissions",
      "octal", "owner", "group", "created"]
    const columnOrder = []
    const storedOrder = root._stringList(s.columnOrder)
    for (let i = 0; i < storedOrder.length; i++) {
      if (allColumns.includes(storedOrder[i]) && !columnOrder.includes(storedOrder[i]))
        columnOrder.push(storedOrder[i])
    }
    for (let i = 0; i < allColumns.length; i++) {
      if (!columnOrder.includes(allColumns[i])) columnOrder.push(allColumns[i])
    }
    const zoom = Number(s.zoom)
    const storedPreviewWidth = Number(s.previewWidth)
    const view = ["icons", "list", "details"].includes(String(s.view))
      ? String(s.view) : "details"
    const sortKey = ["name", "size", "modified", "type"].includes(String(s.sortKey))
      ? String(s.sortKey) : "name"
    const sortDescending = s.sortDescending === true
    const splitView = ["icons", "list", "details"].includes(String(s.splitView))
      ? String(s.splitView) : view
    const splitSortKey = ["name", "size", "modified", "type"].includes(
      String(s.splitSortKey)) ? String(s.splitSortKey) : sortKey
    const splitSortDescending = s.splitSortKey === undefined
      ? sortDescending : s.splitSortDescending === true
    const splitShowHidden = s.splitShowHidden === undefined
      ? (s.showHidden === true) : s.splitShowHidden === true
    const splitZoom = Number(s.splitZoom)
    const startupMode = ["last", "home", "path"].includes(String(s.startupMode))
      ? String(s.startupMode) : "last"
    const startupPath = typeof s.startupPath === "string" ? s.startupPath : ""
    const remoteMax = root._normalizedRemoteMaxBytes(
      Number(s.thumbnailRemoteMaxBytes))
    const localMax = root._normalizedLocalMaxBytes(
      Number(s.thumbnailLocalMaxBytes))
    const rawColumns = s.columns && typeof s.columns === "object" ? s.columns : {}
    const rawVisible = s.columnVisible && typeof s.columnVisible === "object"
      ? s.columnVisible : {}
    const column = (key, fallback) => {
      const n = Number(rawColumns[key])
      return Number.isFinite(n) ? Math.max(64, Math.min(320, Math.round(n))) : fallback
    }
    const visible = (key, fallback) => rawVisible[key] === undefined
      ? fallback : rawVisible[key] !== false
    const lastArchiveFormat = typeof s.lastArchiveFormat === "string"
      ? s.lastArchiveFormat.trim() : ""
    const recentOpenWith = root._recentOpenWith(s.recentOpenWith)
    const printOptions = root._printOptions(s.printOptions)
    const printPrinter = typeof s.printPrinter === "string" ? s.printPrinter.trim() : ""
    const bulkRenameRules = root._bulkRenameRules(s.bulkRenameRules)
    const rawArchiveLevels = s.archiveLevels !== null && typeof s.archiveLevels === "object"
      && !Array.isArray(s.archiveLevels) ? s.archiveLevels : {}
    const archiveLevels = {}
    for (const id of Object.keys(rawArchiveLevels)) {
      const level = Number(rawArchiveLevels[id])
      if (!Number.isFinite(level)) continue
      archiveLevels[String(id)] = Math.max(0, Math.min(30, Math.round(level)))
    }
    return {
      view: view,
      sortKey: sortKey,
      sortDescending: sortDescending,
      showHidden: s.showHidden === true,
      splitShowHidden: splitShowHidden,
      hiddenLast: s.hiddenLast === true,
      foldersFirst: s.foldersFirst !== false,
      preview: s.preview !== false,
      thumbnailImages: s.thumbnailImages !== false,
      thumbnailVideos: s.thumbnailVideos !== false,
      thumbnailAudio: s.thumbnailAudio !== false,
      thumbnailIcons: s.thumbnailIcons !== false,
      thumbnailList: s.thumbnailList !== false,
      thumbnailDetails: s.thumbnailDetails !== false,
      sidebarOpen: s.sidebarOpen !== false,
      sidebarPlaces: s.sidebarPlaces !== false,
      sidebarBookmarks: s.sidebarBookmarks !== false,
      sidebarNetworks: s.sidebarNetworks !== false,
      sidebarDisks: s.sidebarDisks !== false,
      startupMode: startupMode,
      startupPath: startupPath,
      restoreTabs: s.restoreTabs !== false,
      thumbnailRemote: s.thumbnailRemote === true,
      // Zero is the explicit unlimited budget. Finite budgets are whole MiB
      // between 1 and 100; anything above the ceiling normalizes to unlimited
      // so an old or hand-edited value can never exceed the stated maximum.
      thumbnailRemoteMaxBytes: root._normalizedRemoteMaxBytes(remoteMax),
      thumbnailLocalMaxBytes: root._normalizedLocalMaxBytes(localMax),
      sidebarWidth: Number.isFinite(width) ? Math.max(140, Math.min(360, Math.round(width))) : 202,
      previewWidth: Number.isFinite(storedPreviewWidth)
        ? Math.max(180, Math.min(460, Math.round(storedPreviewWidth))) : 256,
      showHiddenDevices: s.showHiddenDevices === true,
      splitOpen: s.splitOpen === true,
      // 0 means "use half of the file view"; a user drag stores a real width.
      splitWidth: Number.isFinite(splitWidth) && splitWidth > 0
        ? Math.max(240, Math.min(1200, Math.round(splitWidth))) : 0,
      splitView: splitView,
      splitSortKey: splitSortKey,
      splitSortDescending: splitSortDescending,
      splitZoom: Number.isFinite(splitZoom)
        ? Math.max(-3, Math.min(6, Math.round(splitZoom)))
        : (Number.isFinite(zoom) ? Math.max(-3, Math.min(6, Math.round(zoom))) : 0),
      hiddenDevices: hiddenDevices,
      deviceOrder: deviceOrder,
      networks: networks,
      columnOrder: columnOrder,
      zoom: Number.isFinite(zoom) ? Math.max(-3, Math.min(6, Math.round(zoom))) : 0,
      columns: {
        name: column("name", 120),
        size: column("size", 84),
        type: column("type", 140),
        path: column("path", 220),
        modified: column("modified", 150),
        permissions: column("permissions", 110),
        octal: column("octal", 74),
        owner: column("owner", 110),
        group: column("group", 110),
        created: column("created", 150)
      },
      columnVisible: {
        size: visible("size", true),
        type: visible("type", true),
        path: visible("path", true),
        modified: visible("modified", true),
        permissions: visible("permissions", false),
        octal: visible("octal", false),
        owner: visible("owner", false),
        group: visible("group", false),
        created: visible("created", false)
      },
      lastArchiveFormat: lastArchiveFormat,
      archiveLevels: archiveLevels,
      recentOpenWith: recentOpenWith,
      printOptions: printOptions,
      printPrinter: printPrinter,
      bulkRenameRules: bulkRenameRules
    }
  }

  // Rule stacks are small and user-authored. Normalize their shape here so a
  // stale or hand-edited state file cannot reach the native rule parser as
  // anything but bounded primitive fields.
  function _bulkRenameRules(value) {
    if (!Array.isArray(value)) return []
    const types = ["replace", "prefix", "suffix", "insert", "remove",
      "numbering", "template", "case", "whitespace", "extension"]
    const out = []
    for (const raw of value.slice(0, 50)) {
      if (raw === null || typeof raw !== "object" || Array.isArray(raw)) continue
      if (!types.includes(String(raw.type))) continue
      out.push({
        type: String(raw.type),
        enabled: raw.enabled !== false,
        find: String(raw.find ?? ""),
        replace: String(raw.replace ?? ""),
        regex: raw.regex === true,
        caseSensitive: raw.caseSensitive !== false,
        all: raw.all !== false,
        text: String(raw.text ?? ""),
        position: Math.trunc(Number(raw.position) || 0),
        count: Math.trunc(Number(raw.count) || 0),
        start: Math.trunc(Number(raw.start) || 1),
        step: Math.trunc(Number(raw.step) || 1),
        padding: Math.trunc(Number(raw.padding) || 0),
        place: String(raw.place ?? "suffix"),
        pattern: String(raw.pattern ?? ""),
        mode: String(raw.mode ?? "lower")
      })
    }
    return out
  }

  function setPref(key, value) {
    const next = Object.assign({}, root.prefs)
    if (key === "view" || key === "splitView") {
      if (!["icons", "list", "details"].includes(String(value))) return false
      next[key] = String(value)
    } else if (key === "sortKey" || key === "splitSortKey") {
      if (!["name", "size", "modified", "type"].includes(String(value))) return false
      next[key] = String(value)
          } else if (key === "sortDescending" || key === "splitSortDescending"
      || key === "showHidden" || key === "splitShowHidden" || key === "preview"
      || key === "thumbnailImages" || key === "thumbnailVideos" || key === "thumbnailAudio"
      || key === "thumbnailIcons" || key === "thumbnailList" || key === "thumbnailDetails"
      || key === "thumbnailRemote" || key === "restoreTabs"
      || key === "sidebarOpen" || key === "sidebarPlaces" || key === "sidebarBookmarks"
      || key === "sidebarNetworks" || key === "sidebarDisks"
      || key === "hiddenLast" || key === "foldersFirst"
      || key === "showHiddenDevices" || key === "splitOpen") {
      next[key] = value === true
    } else if (key === "thumbnailRemoteMaxBytes") {
      const bytes = Number(value)
      if (!Number.isFinite(bytes)) return false
      next.thumbnailRemoteMaxBytes = root._normalizedRemoteMaxBytes(bytes)
    } else if (key === "thumbnailLocalMaxBytes") {
      const bytes = Number(value)
      if (!Number.isFinite(bytes)) return false
      next.thumbnailLocalMaxBytes = root._normalizedLocalMaxBytes(bytes)
    } else if (key === "sidebarWidth") {
      const width = Number(value)
      if (!Number.isFinite(width)) return false
      next.sidebarWidth = Math.max(140, Math.min(360, Math.round(width)))
    } else if (key === "previewWidth") {
      const width = Number(value)
      if (!Number.isFinite(width)) return false
      next.previewWidth = Math.max(180, Math.min(460, Math.round(width)))
    } else if (key === "splitWidth") {
      const width = Number(value)
      if (!Number.isFinite(width)) return false
      next.splitWidth = Math.max(240, Math.min(1200, Math.round(width)))
    } else if (key === "zoom" || key === "splitZoom") {
      const zoom = Number(value)
      if (!Number.isFinite(zoom)) return false
      next[key] = Math.max(-3, Math.min(6, Math.round(zoom)))
    } else if (key === "startupMode") {
      if (!["last", "home", "path"].includes(String(value))) return false
      next.startupMode = String(value)
    } else if (key === "startupPath") {
      next.startupPath = String(value ?? "").trim()
    } else if (key === "columns") {
      if (value === null || typeof value !== "object") return false
      const base = root.prefs.columns
      const read = (entry, fallback) => {
        const n = Number(entry)
        return Number.isFinite(n) ? Math.max(64, Math.min(320, Math.round(n))) : fallback
      }
      next.columns = {
        name: read(value.name, base.name),
        size: read(value.size, base.size),
        type: read(value.type, base.type),
        path: read(value.path, base.path),
        modified: read(value.modified, base.modified),
        permissions: read(value.permissions, base.permissions),
        octal: read(value.octal, base.octal),
        owner: read(value.owner, base.owner),
        group: read(value.group, base.group),
        created: read(value.created, base.created)
      }
    } else if (key === "columnVisible") {
      if (value === null || typeof value !== "object") return false
      const base = root.prefs.columnVisible
      const read = (entry, fallback) => entry === undefined ? fallback : entry !== false
      next.columnVisible = {
        size: read(value.size, base.size),
        type: read(value.type, base.type),
        path: read(value.path, base.path),
        modified: read(value.modified, base.modified),
        permissions: read(value.permissions, base.permissions),
        octal: read(value.octal, base.octal),
        owner: read(value.owner, base.owner),
        group: read(value.group, base.group),
        created: read(value.created, base.created)
      }
    } else if (key === "networks") {
      if (!root._isListLike(value)) return false
      next.networks = root._networkList(value)
    } else if (key === "hiddenDevices") {
      if (!root._isListLike(value)) return false
      next.hiddenDevices = root._stringList(value)
    } else if (key === "deviceOrder") {
      if (!root._isListLike(value)) return false
      next.deviceOrder = root._stringList(value)
    } else if (key === "columnOrder") {
      if (!root._isListLike(value)) return false
      next.columnOrder = root._stringList(value)
    } else if (key === "lastArchiveFormat") {
      next.lastArchiveFormat = String(value ?? "").trim()
    } else if (key === "archiveLevels") {
      if (value === null || typeof value !== "object" || Array.isArray(value)) return false
      const levels = {}
      for (const id of Object.keys(value)) {
        const level = Number(value[id])
        if (!Number.isFinite(level)) continue
        levels[String(id)] = Math.max(0, Math.min(30, Math.round(level)))
      }
      next.archiveLevels = levels
    } else if (key === "recentOpenWith") {
      if (value === null || typeof value !== "object" || Array.isArray(value)) return false
      next.recentOpenWith = root._recentOpenWith(value)
    } else if (key === "printOptions") {
      if (value === null || typeof value !== "object" || Array.isArray(value)) return false
      next.printOptions = root._printOptions(value)
    } else if (key === "printPrinter") {
      next.printPrinter = String(value ?? "").trim()
    } else if (key === "bulkRenameRules") {
      if (!Array.isArray(value)) return false
      next.bulkRenameRules = root._bulkRenameRules(value)
    } else return false
    root._prefsTouched = true
    root.prefs = next
    const patch = {}
    patch[key] = next[key]
    ShellState.updateSection(root.stateSection, patch)
    return true
  }

  // One normalization for reads and writes. The stored unit stays bytes so
  // existing state and the backend budget contract do not move; the settings
  // UI converts to MiB only at its own edge. Zero (or anything above the
  // section's ceiling) means unlimited. `fallback` is the section's default
  // for a missing or invalid value, so resetting one budget never moves the
  // other's default.
  function _normalizedMaxBytes(bytes, ceiling, fallback) {
    const value = Number(bytes)
    const dflt = Number.isFinite(Number(fallback))
      ? Number(fallback) : 8 * 1024 * 1024
    if (!Number.isFinite(value) || value <= 0 || value > ceiling)
      return value === 0 ? 0 : (value > ceiling ? 0 : dflt)
    return Math.max(1024 * 1024, Math.round(value / (1024 * 1024)) * 1024 * 1024)
  }

  // Remote sources are downloads, so their ceiling is the smaller one and
  // their own default stays at 8 MiB.
  function _normalizedRemoteMaxBytes(bytes) {
    return root._normalizedMaxBytes(bytes, 100 * 1024 * 1024, 8 * 1024 * 1024)
  }

  // Local thumbnails have their own ceiling: their sources are already on
  // disk, so the limit bounds decoder work rather than a download. Zero is
  // the unlimited choice, exactly like the remote budget. The default is
  // 25 MiB for both a missing stored value and an invalid one.
  function _normalizedLocalMaxBytes(bytes) {
    return root._normalizedMaxBytes(bytes, 250 * 1024 * 1024, 25 * 1024 * 1024)
  }

  // The backend re-checks this budget before it reads a byte of remote
  // content. Zero means remote thumbnails are off; a negative budget is the
  // user's unlimited choice and skips the size check entirely.
  function remoteThumbnailBudget() {
    if (root.prefs.thumbnailRemote !== true) return 0
    const limit = Number(root.prefs.thumbnailRemoteMaxBytes)
    return limit === 0 ? -1 : limit
  }

  // Negative is the backend's explicit "no finite limit" value; zero is the
  // user's unlimited choice in Settings. Local thumbnails have no off switch
  // here, so both spellings mean the same thing at the request edge.
  function localThumbnailBudget() {
    const limit = Number(root.prefs.thumbnailLocalMaxBytes)
    return limit === 0 ? -1 : limit
  }

  // A kind has to be enabled globally and in the view that would paint it.
  // The preview pane passes no view, so it follows only the kind switches.
  function thumbnailViewEnabled(view) {
    switch (String(view ?? "")) {
    case "icons": return root.prefs.thumbnailIcons !== false
    case "list": return root.prefs.thumbnailList !== false
    case "details": return root.prefs.thumbnailDetails !== false
    default: return true
    }
  }

  function thumbnailsEnabled(kind, view) {
    if (!root.thumbnailViewEnabled(view)) return false
    switch (kind) {
    case "image": return root.prefs.thumbnailImages
    case "video": return root.prefs.thumbnailVideos
    case "audio": return root.prefs.thumbnailAudio
    default: return false
    }
  }

  function noteDirectory(path) {
    const p = String(path ?? "")
    if (p !== "") root.lastDir = p
  }

  // --------------------------------------------------------------- session

  // The previous session's tabs, kept in their own state section so a large
  // tab set never rewrites the preference section every time a folder
  // changes. The window validates and adopts it; this facade only stores it.
  readonly property var session: ShellState.section(root.sessionSection)

  function saveSession(snapshot) {
    if (!snapshot || typeof snapshot !== "object") return false
    return ShellState.setSection(root.sessionSection, snapshot)
  }

  function clearSession() {
    return ShellState.setSection(root.sessionSection, {
      tabs: [], splitTabs: [], activeTabId: "", activeSplitTabId: "",
      splitDir: ""
    })
  }

  // ------------------------------------------------------------- lifecycle

  function show() {
    if (root.visible) return true
    // Map the loading surface before starting the child. The backend spawn is
    // small, but it must never be a reason the first frame waits: the window
    // shows its loading chrome while the backend and the listing catch up.
    root.visible = true
    FileManagerBackend.startSession()
    // Start the print read while the window is still building its content.
    // It runs on the backend's independent Print lane and is never awaited;
    // the first row menu then has a snapshot instead of growing one live.
    FileManagerBackend.refreshPrintStatus(true)
    root._prefetchPlaces()
    return root.visible
  }

  function hide() {
    return root.close()
  }

  function present() {
    if (root.visible) {
      root.controller?.focusWindow()
      return true
    }
    return root.show()
  }

  function close() {
    if (!root.visible) return true
    if (FileManagerBackend.busy) {
      root.controller?.window?._showClosePrompt()
      return false
    }
    return root._finishClose()
  }

  function _finishClose() {
    if (!root.visible || FileManagerBackend.busy) return false
    // The window is released with the surface, so the session is captured
    // while its live tab state still exists.
    root.controller?.window?.persistSession?.()
    root.visible = false
    root._pending = null
    FileManagerBackend.endSession()
    return true
  }

  function stopAndClose() {
    if (!root.visible || !FileManagerBackend.canCancel) return
    FileManagerBackend.closingAfterOperations = true
    FileManagerBackend.cancelOperations()
  }

  function _finishConfirmedClose() {
    if (FileManagerBackend.closingAfterOperations) root._finishClose()
  }

  property Connections _backendLifecycle: Connections {
    target: FileManagerBackend
    function onBusyChanged() {
      if (!FileManagerBackend.busy && FileManagerBackend.closingAfterOperations)
        Qt.callLater(root._finishConfirmedClose)
    }
  }

  function _isRemoteLocation(value) {
    const text = String(value ?? "").trim()
    if (!/^[A-Za-z][A-Za-z0-9+.-]*:\/\//.test(text)) return false
    return !/^(file|admin):\/\//i.test(text)
  }

  // An empty path means "just open". A concrete path is validated here, but
  // whether it names a file or a folder is decided by the backend when the
  // window adopts it: one stat answer covers both cases without guessing.
  function openPath(raw) {
    const asked = raw === undefined || raw === null ? "" : String(raw).trim()
    let clean = ""
    if (asked === "trash:") {
      // A pseudo-location, not a filesystem path: the window knows how to
      // resolve it and never hands it to the native backend as a folder.
      clean = "trash:"
    } else if (asked !== "") {
      if (root._isRemoteLocation(asked)) {
        clean = asked
      } else {
        clean = FileUri.localAbsolutePath(asked)
        if (clean === "") return { error: "invalid-argument" }
      }
    }
    root._pending = { path: clean }
    root.requestSerial += 1
    if (!root.show()) return { error: "unavailable" }
    root.controller?.adoptRequest()
    return { state: "accepted", path: clean }
  }

  function takeRequest() {
    if (!root.visible) return null
    const request = root._pending
    root._pending = null
    return request
  }

  function status() {
    return JSON.stringify({
      visible: root.visible,
      path: root.currentPath,
      trash: root.controller?.window?.trashOpen === true,
      selected: root.selectedCount,
      selectedPath: String(root.controller?.window?.selectedPath ?? ""),
      view: root.prefs.view,
      sort: root.prefs.sortKey,
      descending: root.prefs.sortDescending,
      hidden: root.prefs.showHidden,
      preview: root.prefs.preview,
      sidebar: root.prefs.sidebarOpen,
      controller: root.controller === null || root.controller === undefined
        ? "idle" : "ready"
    })
  }

  function windowFailed(message) {
    Log.warn("fileManager", message)
    root.hide()
  }

  property AppWindowLoader _windowLoader: AppWindowLoader {
    id: windowLoader

    presented: root.visible
    contentSource: Qt.resolvedUrl("FileManagerWindow.qml")
    surfaceComponent: FileManagerController {
      app: root
      contentComponent: windowLoader.contentComponent
    }
    onLoadFailed: (message) => root.windowFailed(message)
  }
}
