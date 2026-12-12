pragma Singleton
pragma ComponentBehavior: Bound

import QtQml
import QtQuick
import Quickshell
import qs.common
import "../../../common/text/FileUri.js" as FileUri

// The File Manager's resident facade. It owns the open-window list, the
// per-window request queue and the presentation preferences. Each window
// is an ordinary AppWindowLoader surface with its own controller and
// content instance; they share the one native backend process, whose
// requests are owner-tagged so closing one window never disturbs another.
Singleton {
  id: root

  readonly property string tag: "fileManager"
  readonly property string stateSection: "fileManager"
  readonly property string sessionSection: "fileManagerSession"

  // The facade is visible while at least one window lives. The window list
  // is the authority every lifecycle verb reads; there is no second bool.
  readonly property bool visible: root.windowIds.length > 0
  property var windowIds: []
  property int _windowSeq: 0
  property string _activeWindowId: ""
  property bool _prefsTouched: false
  property var _pendingByWindow: ({})
  property int requestSerial: 0

  // The first live window's controller, for status readers that only ever
  // had one window to ask. Null while no window lives.
  property var controller: null
  // The one compiled content component every window shares, owned by
  // the facade-side compiler loader so it outlives every window and a
  // reopen never recompiles the file manager graph.
  readonly property Component windowComponent: _compiler.contentComponent
  property AppWindowLoader _compiler: AppWindowLoader {
    contentSource: Qt.resolvedUrl("FileManagerWindow.qml")
    surfaceComponent: Component { QtObject {} }
    precompileAfterEntrance: true
    Component.onCompleted: prepare()
  }
  readonly property bool facadeReady: true
  readonly property int windowCount: root.windowIds.length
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
    // External launches (xdg-open, ShowFolders/ShowItems) open a new tab
    // in the active window instead of a new window. Explicit New Window
    // gestures (Ctrl+N) always open a window.
    openNewTabInstead: false,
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
      openNewTabInstead: s.openNewTabInstead === true,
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
      || key === "thumbnailRemote" || key === "restoreTabs" || key === "openNewTabInstead"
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

  // The previous session's windows, kept in their own state section so a
  // large tab set never rewrites the preference section every time a folder
  // changes. Each entry is {id, snapshot}; the snapshot shape is the
  // window's own (tabs, split state, selection). The pre-multi-window
  // single snapshot (top-level tabs) is still handed to the first window
  // that asks, so an upgrade restores exactly what the old build saved.
  readonly property var session: ShellState.section(root.sessionSection)
  property var _sessionTaken: ({})
  property bool _legacySessionTaken: false

  // Live snapshots updated synchronously on every save, so two windows
  // persisting in the same turn cannot read-modify-write past each
  // other through the state store binding. The section is the durable
  // copy; once any window saves, this map is authoritative in-session.
  property var _liveSessions: ({})

  function _storedSessions() {
    const liveIds = Object.keys(root._liveSessions)
    if (liveIds.length > 0)
      return liveIds.map(id => ({ id: id, snapshot: root._liveSessions[id] }))
    const stored = root.session
    if (!stored || typeof stored !== "object" || !root._isListLike(stored.windows))
      return []
    const out = []
    for (let i = 0; i < Number(stored.windows.length); i++) {
      const entry = stored.windows[i]
      if (entry === null || typeof entry !== "object") continue
      const id = String(entry.id ?? "")
      const snapshot = entry.snapshot
      if (id !== "" && snapshot !== null && typeof snapshot === "object")
        out.push({ id: id, snapshot: snapshot })
    }
    return out
  }

  function _markSessionTaken(id) {
    const next = Object.assign({}, root._sessionTaken)
    next[String(id)] = true
    root._sessionTaken = next
  }

  property bool _restoreClaimed: false

  function takeSession(windowId) {
    const key = String(windowId ?? "")
    if (root._sessionTaken[key] === true) return null
    const stored = root._storedSessions()
    let hit = null
    for (const entry of stored) {
      if (entry.id === key) { hit = entry; break }
    }
    // No exact match (window ids are session-local sequence numbers,
    // not identities): the first window to ask in this process claims
    // the most recently stored snapshot. Later windows start fresh —
    // a cold launch creates exactly one window, never one per entry.
    if (hit === null && stored.length > 0 && !root._restoreClaimed)
      hit = stored[stored.length - 1]
    if (hit !== null) {
      root._restoreClaimed = true
      root._markSessionTaken(key)
      root._markSessionTaken(hit.id)
      return hit.snapshot
    }
    const legacy = root.session
    if (!root._legacySessionTaken && legacy !== null && typeof legacy === "object"
        && root._isListLike(legacy.tabs) && Number(legacy.tabs.length) > 0) {
      root._legacySessionTaken = true
      root._restoreClaimed = true
      root._markSessionTaken(key)
      return legacy
    }
    return null
  }

  // Persist only snapshots that belong to live windows of this process
  // (or the just-saved last-closed window held in the live map).
  // Entries left in the section by earlier shell processes are pruned
  // on the first write instead of accumulating across restarts.
  function _writeStoredSessions(excludeId) {
    const excluded = String(excludeId ?? "")
    const windows = root._storedSessions().filter(entry =>
      entry.id !== excluded
      && (root.windowIds.indexOf(entry.id) !== -1
        || root._liveSessions[entry.id] !== undefined))
    return ShellState.setSection(root.sessionSection, { windows: windows })
  }

  function saveWindowSession(windowId, snapshot) {
    if (!snapshot || typeof snapshot !== "object") return false
    const id = String(windowId ?? "")
    const live = Object.assign({}, root._liveSessions)
    live[id] = snapshot
    root._liveSessions = live
    return root._writeStoredSessions("")
  }

  // Remove one window's stored snapshot. Used when a window closes while
  // others stay open: the closed window must not resurrect on the next
  // cold open, while the survivors' snapshots stay authoritative.
  function _dropWindowSession(windowId) {
    const id = String(windowId ?? "")
    const live = Object.assign({}, root._liveSessions)
    delete live[id]
    root._liveSessions = live
    root._writeStoredSessions(id)
  }

  function saveSession(snapshot) {
    // Legacy single-window spelling, kept for callers outside the window
    // list. Writes under the active window's id so takeSession finds it.
    return root.saveWindowSession(root._activeWindowId, snapshot)
  }

  function clearSession() {
    root._sessionTaken = ({})
    root._liveSessions = ({})
    root._restoreClaimed = false
    root._legacySessionTaken = false
    return ShellState.setSection(root.sessionSection, {
      windows: [], tabs: [], splitTabs: [], activeTabId: "", activeSplitTabId: "",
      splitDir: ""
    })
  }

  // ------------------------------------------------------------- lifecycle

  function show() {
    if (root.visible) {
      root._focusActive()
      return true
    }
    // A cold open creates exactly one window; it restores the most
    // recent stored snapshot through takeSession, and stale entries
    // from earlier shell processes are pruned on its first save.
    // Recreating every stored entry here turned one invocation into
    // a flood of windows after accumulated restarts.
    root._createWindow(null)
    return root.visible
  }

  // Create one window surface. The pending request is registered before
  // the model changes, so the new window's first adoptRequest finds it.
  // The first window starts the shared backend session; the last close
  // ends it. The backend spawn is small, but it must never be a reason
  // the first frame waits: the window shows its loading chrome while the
  // backend and the listing catch up.
  function _createWindow(request, preferredId) {
    const id = preferredId !== undefined && preferredId !== null && String(preferredId) !== ""
      ? String(preferredId) : "win-" + (++root._windowSeq)
    if (root.windowIds.indexOf(id) !== -1) return id
    if (request !== null && request !== undefined) {
      const pending = Object.assign({}, root._pendingByWindow)
      pending[id] = request
      root._pendingByWindow = pending
      root.requestSerial += 1
    }
    const wasEmpty = root.windowIds.length === 0
    root.windowIds = root.windowIds.concat([id])
    root._activeWindowId = id
    const loader = root._loaderComponent.createObject(root, { windowId: id })
    if (loader === null) {
      root.windowFailed("Could not create the window", id)
      return id
    }
    const loaders = Object.assign({}, root._loaders)
    loaders[id] = loader
    root._loaders = loaders
    Log.info("fileManager", "window created", id, "total", root.windowIds.length)
    if (wasEmpty) {
      FileManagerBackend.startSession()
      // Start the print read while the window is still building its
      // content. It runs on the backend's independent Print lane and is
      // never awaited; the first row menu then has a snapshot instead of
      // growing one live.
      FileManagerBackend.refreshPrintStatus(true)
      root._prefetchPlaces()
    }
    return id
  }

  // Loader delegates are QtObjects, so Repeater.itemAt cannot see them;
  // each delegate registers its surface here instead.
  property var _controllers: ({})

  function _registerController(id, surface) {
    const key = String(id ?? "")
    const next = Object.assign({}, root._controllers)
    if (surface !== null && surface !== undefined) next[key] = surface
    else delete next[key]
    root._controllers = next
    root._syncController()
  }

  function _controllerFor(id) {
    return root._controllers[String(id ?? "")] ?? null
  }

  function _windowFor(id) {
    return root._controllerFor(id)?.window ?? null
  }

  function _focusActive() {
    const target = root._controllerFor(root._activeWindowId) ?? root.controller
    if (target) target.focusWindow()
  }

  function _noteActiveWindow(id) {
    const key = String(id ?? "")
    if (key !== "" && root.windowIds.indexOf(key) !== -1 && root._activeWindowId !== key)
      root._activeWindowId = key
  }

  function _syncController() {
    let found = null
    for (const id of root.windowIds) {
      const surface = root._controllers[String(id)]
      if (surface !== null && surface !== undefined) { found = surface; break }
    }
    if (root.controller !== found) root.controller = found
  }

  function hide() {
    return root.close()
  }

  // The authoritative launch action behind every external invocation
  // (keybind app.open, launcher openPath, vb-shell app open): exactly
  // one more window, or one more tab in the active window under the
  // tabs-instead preference. The legacy present() focused-or-created,
  // which made repeated invocations alternate instead of accumulate.
  // Explicit New Window gestures bypass this via newWindow(path, true).
  function launch() {
    Log.info("fileManager", "launch, total", root.windowIds.length,
      "tabsInstead", root._tabsInsteadOfWindows)
    if (root._tabsInsteadOfWindows && root.visible) {
      const win = root._activeWindow()
      if (win !== null && win !== undefined) {
        win._newTab(win.trashOpen ? "trash:" : win.dir, true)
        root._focusActive()
        return true
      }
    }
    // A cold launch keeps session restoration; a warm launch always
    // adds exactly one window, even while others are still attaching.
    if (!root.visible) return root.show() === true
    root._createWindow(null)
    return true
  }

  function present() {
    return root.launch()
  }

  // Host-level close: every window that can close does; a busy window
  // prompts in place and stays. Returns true when nothing remains open.
  function close() {
    if (!root.visible) return true
    Log.info("fileManager", "close-all requested, total", root.windowIds.length)
    let pending = false
    for (const id of root.windowIds.slice())
      if (!root.requestCloseWindow(id, "close-all")) pending = true
    return !pending
  }

  // One window's close, guarded by that window's own operations only.
  function requestCloseWindow(id, reason) {
    const key = String(id ?? "")
    if (root.windowIds.indexOf(key) === -1) return true
    if (FileManagerBackend.busyFor(key)) {
      root._windowFor(key)?._showClosePrompt()
      return false
    }
    return root._finishCloseWindow(key, String(reason ?? "close-request"))
  }

  function _finishCloseWindow(id, reason) {
    const key = String(id ?? "")
    if (root.windowIds.indexOf(key) === -1) return true
    if (FileManagerBackend.busyFor(key)) return false
    // The window is released with the surface, so its session is captured
    // while its live tab state still exists. When other windows survive,
    // this window's snapshot leaves the stored set with it; when it was
    // the last window, the snapshot stays so a reopen restores the tabs.
    root._windowFor(key)?.persistSession?.()
    const wasLast = root.windowIds.length === 1
    if (!wasLast) root._dropWindowSession(key)
    const pending = Object.assign({}, root._pendingByWindow)
    delete pending[key]
    root._pendingByWindow = pending
    root.windowIds = root.windowIds.filter(wid => wid !== key)
    const loaders = Object.assign({}, root._loaders)
    const loader = loaders[key]
    delete loaders[key]
    root._loaders = loaders
    // Hide synchronously: destroy() is deferred, and a closing window
    // must leave the screen in the same turn the close was accepted.
    const surface = root._controllers[key]
    if (surface !== null && surface !== undefined) surface.presented = false
    if (loader !== null && loader !== undefined) loader.destroy()
    if (root._activeWindowId === key)
      root._activeWindowId = root.windowIds.length > 0
        ? root.windowIds[root.windowIds.length - 1] : ""
    if (root.windowIds.length === 0)
      FileManagerBackend.endSession()
    Log.info("fileManager", "window finished", key, String(reason ?? "close"),
      "total", root.windowIds.length)
    return root.windowIds.indexOf(key) === -1
  }

  function stopAndClose(windowId) {
    const key = String(windowId ?? root._activeWindowId)
    if (root.windowIds.indexOf(key) === -1 || !FileManagerBackend.canCancelFor(key)) return
    FileManagerBackend.beginCloseAfterOperations(key)
    FileManagerBackend.cancelOperationsFor(key)
  }

  function _settleClosingWindows() {
    for (const id of FileManagerBackend.closingWindowIds()) {
      if (!FileManagerBackend.busyFor(id)) {
        FileManagerBackend.endCloseAfterOperations(id)
        root._finishCloseWindow(id, "stop-and-close")
      }
    }
  }

  property Connections _backendLifecycle: Connections {
    target: FileManagerBackend
    function onBusyChanged() { root._settleClosingWindows() }
    function onOperationCountChanged() { root._settleClosingWindows() }
  }

  function _isRemoteLocation(value) {
    const text = String(value ?? "").trim()
    if (!/^[A-Za-z][A-Za-z0-9+.-]*:\/\//.test(text)) return false
    return !/^(file|admin):\/\//i.test(text)
  }

  function _cleanOpenTarget(raw) {
    const asked = raw === undefined || raw === null ? "" : String(raw).trim()
    if (asked === "trash:") {
      // A pseudo-location, not a filesystem path: the window knows how to
      // resolve it and never hands it to the native backend as a folder.
      return "trash:"
    }
    if (asked === "") return ""
    if (root._isRemoteLocation(asked)) return asked
    const local = FileUri.localAbsolutePath(asked)
    return local === "" ? null : local
  }

  readonly property bool _tabsInsteadOfWindows: root.prefs.openNewTabInstead === true

  function _activeWindow() {
    return root._windowFor(root._activeWindowId) ?? root.controller?.window ?? null
  }

  // The tabs-instead-of-windows route for an external launch: a new tab
  // in the active window. The tab starts at the parent guess and the
  // window's own stat then decides folder vs file, exactly as a window
  // adoption would. Returns false when no window can take the tab.
  function _openTabInstead(clean, selectPaths) {
    if (!root._tabsInsteadOfWindows || !root.visible) return false
    const win = root._activeWindow()
    if (win === null || win === undefined) return false
    const parent = clean === "trash:" ? "trash:"
      : root._isRemoteLocation(clean) ? root._parentUri(clean)
      : root._parentPathOf(clean)
    win._newTab(parent, true)
    if (Array.isArray(selectPaths) && selectPaths.length > 0)
      win._pendingSelectPaths = selectPaths.slice()
    else if (parent !== clean)
      win._openPath(clean)
    return true
  }

  // An empty path means "just open". A concrete path is validated here, but
  // whether it names a file or a folder is decided by the backend when the
  // window adopts it: one stat answer covers both cases without guessing.
  // With windows already open the active one adopts the path (or takes a
  // new tab under the tabs-instead preference); with none, a fresh
  // window carries it as its first request.
  function openPath(raw) {
    const clean = root._cleanOpenTarget(raw)
    if (clean === null) return { error: "invalid-argument" }
    if (clean !== "" && root._openTabInstead(clean, null))
      return { state: "accepted", path: clean }
    if (!root.visible) {
      root._createWindow({ path: clean })
      return { state: "accepted", path: clean }
    }
    const target = root.windowIds.indexOf(root._activeWindowId) !== -1
      ? root._activeWindowId : root.windowIds[0]
    const pending = Object.assign({}, root._pendingByWindow)
    pending[target] = { path: clean }
    root._pendingByWindow = pending
    root.requestSerial += 1
    root._controllerFor(target)?.adoptRequest()
    return { state: "accepted", path: clean }
  }

  // Always a fresh, independent window. Used by the New Window action,
  // multi-path external invocations and ShowFolders.
  function openPathInNewWindow(raw) {
    const clean = root._cleanOpenTarget(raw)
    if (clean === null) return { error: "invalid-argument" }
    if (clean !== "" && root._openTabInstead(clean, null))
      return { state: "accepted", path: clean }
    root._createWindow({ path: clean })
    return { state: "accepted", path: clean }
  }

  // `forceWindow` marks a deliberate in-app gesture (Ctrl+N, the toolbar
  // button): those always open a window, while external callers follow
  // the tabs-instead preference.
  function newWindow(raw, forceWindow) {
    if (raw === undefined || raw === null || String(raw).trim() === "") {
      if (forceWindow !== true && root._tabsInsteadOfWindows && root.visible) {
        const win = root._activeWindow()
        if (win !== null && win !== undefined) {
          win._newTab(win.trashOpen ? "trash:" : win.dir, true)
          return true
        }
      }
      root._createWindow(null)
      return true
    }
    const clean = root._cleanOpenTarget(raw)
    if (clean === null) return { error: "invalid-argument" }
    if (forceWindow !== true && root._openTabInstead(clean, null))
      return { state: "accepted", path: clean }
    root._createWindow({ path: clean })
    return { state: "accepted", path: clean }
  }

  // org.freedesktop.FileManager1 ShowItems: group the items by parent
  // folder and open each parent in its own window with its items
  // selected. A single item is the conventional "Show in Folder" case.
  function showItems(paths) {
    const list = Array.isArray(paths) ? paths : [paths]
    const byParent = new Map()
    for (const value of list) {
      const clean = root._cleanOpenTarget(value)
      if (clean === null || clean === "" || clean === "trash:") continue
      const parent = root._isRemoteLocation(clean)
        ? root._parentUri(clean) : root._parentPathOf(clean)
      if (parent === "") continue
      if (!byParent.has(parent)) byParent.set(parent, [])
      byParent.get(parent).push(clean)
    }
    if (byParent.size === 0) return { error: "invalid-argument" }
    for (const [parent, items] of byParent) {
      if (!root._openTabInstead(parent, items))
        root._createWindow({ path: parent, selectPaths: items })
    }
    return { state: "accepted", count: byParent.size }
  }

  function _parentPathOf(path) {
    const text = String(path ?? "")
    const slash = text.lastIndexOf("/")
    return slash > 0 ? text.slice(0, slash) : "/"
  }

  function _parentUri(uri) {
    const text = String(uri ?? "")
    const trimmed = text.replace(/\/+$/, "")
    const slash = trimmed.lastIndexOf("/")
    const schemeEnd = trimmed.indexOf("://")
    if (slash <= schemeEnd + 2) return trimmed.slice(0, schemeEnd + 3)
    return trimmed.slice(0, slash)
  }

  function takeRequestFor(windowId) {
    const key = String(windowId ?? "")
    const request = root._pendingByWindow[key] ?? null
    if (request === null) return null
    const pending = Object.assign({}, root._pendingByWindow)
    delete pending[key]
    root._pendingByWindow = pending
    return request
  }

  function takeRequest() {
    return root.takeRequestFor(root._activeWindowId)
  }

  function status() {
    return JSON.stringify({
      visible: root.visible,
      windows: root.windowIds.length,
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

  function windowFailed(message, windowId) {
    Log.warn("fileManager", message)
    // One window's load failure closes only that window; the host-level
    // hide remains for failures with no attributable window.
    const id = String(windowId ?? "")
    if (id !== "" && root.windowIds.indexOf(id) !== -1 && root.windowIds.length > 1) {
      root._finishCloseWindow(id, "load-failure")
      return
    }
    root.hide()
  }

  // One loader per open window, created imperatively: the facade is a
  // singleton (not an Item), and Repeater delegates that are plain
  // objects do not reliably finish incubation under a non-visual
  // parent. Every loader compiles the same content source; Qt's
  // component cache keeps that to one compilation in practice, and
  // each surface still owns an independent content tree.
  property var _loaders: ({})
  property Component _loaderComponent: Component {
    AppWindowLoader {
      id: loader

      required property string windowId

      presented: true
      contentSource: Qt.resolvedUrl("FileManagerWindow.qml")
      sharedContent: root._compiler.contentComponent
      surfaceComponent: FileManagerController {
        app: root
        windowId: loader.windowId
        contentComponent: loader.contentComponent
      }
      onSurfaceChanged: root._registerController(loader.windowId, loader.surface)
      onLoadFailed: (message) => root.windowFailed(message, loader.windowId)
      Component.onDestruction: root._registerController(loader.windowId, null)
    }
  }

  // org.freedesktop.FileManager1 is served natively by vb-file-manager
  // --filemanager1 (D-Bus activated, no resident helper here); its
  // ShowFolders/ShowItems calls arrive through the vb-shell verbs above.

  // Per-output click-through surfaces carrying the external drag preview
  // card once a native drag leaves the originating window. The host is
  // drag-scoped: layer surfaces exist only while a native drag runs.
  property Loader _dragPreviewHost: Loader {
    active: FileDragPreview.active
    source: Qt.resolvedUrl("FileManagerDragPreview.qml")
  }
}
