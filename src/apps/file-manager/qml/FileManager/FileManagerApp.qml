pragma ComponentBehavior: Bound

import QtQml
import QtQuick
import Vibranium.Common.Context 1.0
import Vibranium.Common.Io 1.0
import Vibranium.Common.Ui 1.0
import Vibranium.Host 1.0
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri
import "FileManagerGrouping.js" as Grouping

// The File Manager's resident facade. It owns the open-window list, the
// per-window request queue and the presentation preferences. Each window
// is an ordinary AppWindowLoader surface with its own controller and
// content instance; they share the one native backend process, whose
// requests are owner-tagged so closing one window never disturbs another.
QtObject {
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
    groupKey: "none",
    splitGroupKey: "none",
    showHidden: false,
    splitShowHidden: false,
    gitSigns: false,
    hiddenLast: false,
    foldersFirst: true,
    tree: false,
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
    emptyDoubleClick: "selectAll",
    executableWarning: true,
    thumbnailRemote: false,
    thumbnailRemoteMaxBytes: 8388608,
    thumbnailLocalMaxBytes: 26214400,
    sidebarWidth: 202,
    previewWidth: 256,
    showHiddenDevices: false,
    splitOpen: false,
    splitWidth: 0,
    splitView: "details",
    // Per-folder view memory. When enabled, each local folder's view is
    // read from and written to its `.directory` file, the same metadata
    // KDE Dolphin uses (`[Dolphin] ViewMode`); see FileManagerWindow.
    rememberIconViewPerFolder: false,
    splitSortKey: "name",
    splitSortDescending: false,
    splitZoom: 0,
    hiddenDevices: [],
    deviceOrder: [],
    networks: [],
    columnOrder: ["size", "type", "path", "modified", "git", "permissions",
      "octal", "owner", "group", "created"],
    zoom: 0,
    columns: ({ name: 120, size: 84, type: 140, path: 220, modified: 150,
      git: 132, permissions: 110, octal: 74, owner: 110, group: 110, created: 150 }),
    columnVisible: ({ size: true, type: true, path: true, modified: true,
      git: true, permissions: false, octal: false, owner: false, group: false,
      created: false }),
    // The compress dialog resumes the format last picked and the level last
    // set for each format; an empty map means every format starts at its own
    // default.
    lastArchiveFormat: "",
    archiveLevels: ({}),
    // The Shred dialog resumes the options from the last submitted job.
    shredOptions: ({ iterations: 3, size: "", randomSource: "",
      remove: true, removeMode: "wipesync", zero: false, force: false,
      exact: false }),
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
    fallbackDevicePixelRatio: root._screenFor(Ui.primaryScreen)?.devicePixelRatio ?? 1
    Component.onCompleted: warm([{ name: "update", colorKey: "foreground_1" }])
  }

  // --- context binding (the other apps' pattern) -------------------------
  // Without this the Common.Ui tier reads the VbContext stubs: fallback
  // palette, "Sans" font and empty icons. FM's own Paths/Exec modules
  // and per-window Chooser instances cover the remaining surface.
  readonly property QtObject themeAdapter: QtObject {
    id: themeAdapter

    readonly property var _fallbacks: ({
        background_0: "#141414",
        background_1: "#242424",
        background_2: "#393939",
        background_3: "#434343",
        foreground_0: "#dfdfdf",
        foreground_1: "#d5d5d5",
        accent: "#8a8a8a",
        red: "#877070",
        green: "#728872",
        yellow: "#8d8872",
        blue: "#728391",
        cyan: "#728b8d",
        orange: "#8f7d70",
        purple: "#7d7691",
        pink: "#c46e8f",
        white: "#e1cdb7"
    })
    property var colors: _fallbacks

    function color(key) {
      const v = colors[key]
      if (v !== undefined)
        return v
      return _fallbacks[key] !== undefined ? _fallbacks[key] : "#000000"
    }

    function publishPalette() {
      let doc = null
      try { doc = JSON.parse(root.paletteView.text()) } catch (e) { return }
      if (doc === null || typeof doc !== "object")
        return
      const next = {}
      let changed = false
      for (const key of Object.keys(_fallbacks)) {
        next[key] = doc[key] !== undefined ? doc[key] : _fallbacks[key]
        if (next[key] !== colors[key])
          changed = true
      }
      if (changed)
        colors = next
    }
  }

  // Property-declared, not a bare child: this root is a QtObject,
  // which has no default property for declarative children.
  readonly property VbFileView paletteView: VbFileView {
    path: VbPaths.vibraniumState + "/theme/qs.json"
    watchChanges: true
    printErrors: false
    onFileChanged: paletteView.reload()
    onLoaded: themeAdapter.publishPalette()
  }

  readonly property QtObject hostAdapter: QtObject {
    property var screens: VbHost.screens
    property string fontFamily: VbHost.fontFamily !== "" ? VbHost.fontFamily : "Sans"
    function env(name) {
      const v = VbHost.env(name)
      return v === undefined || v === null ? "" : String(v)
    }
  }

  readonly property QtObject pathsAdapter: QtObject {
    property string home: VbPaths.home
    property string config: VbPaths.configHome
    property string state: VbPaths.vibraniumState
    property string cache: VbPaths.cacheHome
    property string runtime: VbPaths.vibraniumRuntime
    function toFileUrl(path) {
      return FileUri.toUri(path, { blankNull: true, bareRoot: true })
    }
    function normalizeFileUrl(url) {
      return toFileUrl(FileUri.fromUri(url))
    }
  }

  function bindContext() {
    VbContext.theme = themeAdapter
    VbContext.icons = Icons
    VbContext.appIcons = AppIcons
    VbContext.host = hostAdapter
    VbContext.paths = pathsAdapter
  }

  Component.onCompleted: {
    bindContext()
    root.prefs = root._normalizePrefs(ShellState.section(root.stateSection))
    // Standalone first process: present like every other app root
    // (--toggle loads hidden), honouring --new/--new-window by
    // creating the window explicitly once visible.
    if (!vbFileManager.startHidden) {
      if (vbFileManager.startNew || vbFileManager.startNewWindow)
        root.launch()
      else
        root.show()
    }
  }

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
  // wrappers, where Array.isArray is false. Reading by length/index keeps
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
    const allColumns = ["size", "type", "path", "modified", "git", "permissions",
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
    const sortKey = ["name", "size", "modified", "type", "created", "git"].includes(
      String(s.sortKey)) ? String(s.sortKey) : "name"
    const sortDescending = s.sortDescending === true
    const groupKey = Grouping.normalizeGroupKey(s.groupKey)
    const splitGroupKey = Grouping.KEYS.includes(String(s.splitGroupKey))
      ? String(s.splitGroupKey) : groupKey
    const splitView = ["icons", "list", "details"].includes(String(s.splitView))
      ? String(s.splitView) : view
    const splitSortKey = ["name", "size", "modified", "type", "created", "git"].includes(
      String(s.splitSortKey)) ? String(s.splitSortKey) : sortKey
    const splitSortDescending = s.splitSortKey === undefined
      ? sortDescending : s.splitSortDescending === true
    const splitShowHidden = s.splitShowHidden === undefined
      ? (s.showHidden === true) : s.splitShowHidden === true
    const splitZoom = Number(s.splitZoom)
    const startupMode = ["last", "home", "path"].includes(String(s.startupMode))
      ? String(s.startupMode) : "last"
    const startupPath = typeof s.startupPath === "string" ? s.startupPath : ""
    const emptyDoubleClick = ["selectAll", "toggleHidden", "openTerminal"].includes(
      String(s.emptyDoubleClick)) ? String(s.emptyDoubleClick) : "selectAll"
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
    const shredOptions = root._shredOptions(s.shredOptions)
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
      groupKey: groupKey,
      splitGroupKey: splitGroupKey,
      showHidden: s.showHidden === true,
      splitShowHidden: splitShowHidden,
      gitSigns: s.gitSigns === true,
      hiddenLast: s.hiddenLast === true,
      foldersFirst: s.foldersFirst !== false,
      tree: s.tree === true || s.treeMode === true,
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
      rememberIconViewPerFolder: s.rememberIconViewPerFolder === true,
      emptyDoubleClick: emptyDoubleClick,
      executableWarning: s.executableWarning !== false,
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
        git: column("git", 132),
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
        git: visible("git", true),
        permissions: visible("permissions", false),
        octal: visible("octal", false),
        owner: visible("owner", false),
        group: visible("group", false),
        created: visible("created", false)
      },
      lastArchiveFormat: lastArchiveFormat,
      archiveLevels: archiveLevels,
      shredOptions: shredOptions,
      recentOpenWith: recentOpenWith,
      printOptions: printOptions,
      printPrinter: printPrinter,
      bulkRenameRules: bulkRenameRules
    }
  }

  // The Shred dialog remembers its last submitted options. Normalize the
  // object here so a hand-edited state file cannot reach the dialog with an
  // out-of-range pass count, an unknown removal method or an unusable size or
  // random-source string.
  function _shredOptions(value) {
    const raw = value !== null && typeof value === "object" && !Array.isArray(value)
      ? value : {}
    const iterations = Number(raw.iterations)
    const removeMode = ["wipesync", "wipe", "unlink"].includes(String(raw.removeMode))
      ? String(raw.removeMode) : "wipesync"
    const size = typeof raw.size === "string" ? raw.size.trim() : ""
    const randomSource = typeof raw.randomSource === "string"
      ? raw.randomSource.trim() : ""
    return {
      iterations: Number.isFinite(iterations)
        ? Math.max(0, Math.min(100, Math.round(iterations))) : 3,
      size: /^\d+(?:[KMGTPEkmgtpe](?:i?B)?|[bB])?$/.test(size) ? size : "",
      randomSource: randomSource.startsWith("/") && !randomSource.includes("\u0000")
        ? randomSource : "",
      remove: raw.remove !== false,
      removeMode: removeMode,
      zero: raw.zero === true,
      force: raw.force === true,
      exact: raw.exact === true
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
    if (key === "treeMode") key = "tree"
    const next = Object.assign({}, root.prefs)
    if (key === "view" || key === "splitView") {
      if (!["icons", "list", "details"].includes(String(value))) return false
      next[key] = String(value)
    } else if (key === "sortKey" || key === "splitSortKey") {
      if (!["name", "size", "modified", "type", "created", "git"].includes(String(value)))
        return false
      next[key] = String(value)
    } else if (key === "groupKey" || key === "splitGroupKey") {
      if (!Grouping.KEYS.includes(String(value))) return false
      next[key] = String(value)
    } else if (key === "sortDescending" || key === "splitSortDescending"
      || key === "showHidden" || key === "splitShowHidden" || key === "preview"
      || key === "thumbnailImages" || key === "thumbnailVideos" || key === "thumbnailAudio"
      || key === "thumbnailIcons" || key === "thumbnailList" || key === "thumbnailDetails"
      || key === "thumbnailRemote" || key === "restoreTabs" || key === "openNewTabInstead"
      || key === "rememberIconViewPerFolder"
      || key === "executableWarning"
      || key === "sidebarOpen" || key === "sidebarPlaces" || key === "sidebarBookmarks"
      || key === "sidebarNetworks" || key === "sidebarDisks"
      || key === "hiddenLast" || key === "foldersFirst" || key === "tree"
      || key === "gitSigns"
      || key === "showHiddenDevices" || key === "splitOpen") {
      next[key] = value === true
    } else if (key === "emptyDoubleClick") {
      if (!["selectAll", "toggleHidden", "openTerminal"].includes(String(value)))
        return false
      next.emptyDoubleClick = String(value)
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
        git: read(value.git, base.git),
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
        git: read(value.git, base.git),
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
    } else if (key === "shredOptions") {
      if (value === null || typeof value !== "object" || Array.isArray(value)) return false
      next.shredOptions = root._shredOptions(value)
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
    if (key !== "" && root.windowIds.indexOf(key) !== -1 && root._activeWindowId !== key) {
      root._activeWindowId = key
      root._syncController()
    }
  }

  function _syncController() {
    let found = root._controllerFor(root._activeWindowId)
    if (found === null || found === undefined) {
      for (const id of root.windowIds) {
        const surface = root._controllers[String(id)]
        if (surface !== null && surface !== undefined) { found = surface; break }
      }
    }
    if (root.controller !== found) root.controller = found
  }

  function hide() {
    return root.close()
  }

  // The authoritative launch action behind every external invocation
  // (keybind app.open, launcher openPath, vb-shell app open): exactly
  // one more window, or one more tab in the active window under the
  // tabs-instead preference. The legacy present focused-or-created,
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
      // The active window is still loading its content. Keep the tab count
      // on that window's pending request; its first adoptRequest adds the
      // tabs once the startup folder is known.
      const id = root._activeWindowId
      if (id !== "" && root.windowIds.indexOf(id) !== -1) {
        const pending = Object.assign({}, root._pendingByWindow)
        const existing = pending[id] ?? {}
        pending[id] = Object.assign({}, existing, {
          newTabs: Math.max(0, Number(existing.newTabs ?? 0)) + 1
        })
        root._pendingByWindow = pending
        root.requestSerial += 1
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
    // Hide synchronously: destroy is deferred, and a closing window
    // must leave the screen in the same turn the close was accepted.
    const surface = root._controllers[key]
    if (surface !== null && surface !== undefined) surface.presented = false
    if (loader !== null && loader !== undefined) loader.destroy()
    if (root._activeWindowId === key)
      root._activeWindowId = root.windowIds.length > 0
        ? root.windowIds[root.windowIds.length - 1] : ""
    if (root.windowIds.length === 0) {
      FileManagerBackend.endSession()
      vbFileManager.quitNow()
    }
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
      view: root.controller?.window?.mainViewMode ?? root.prefs.view,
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

  // org.freedesktop.FileManager1 is served natively by the GUI process,
  // which forwards ShowFolders/ShowItems/ShowItemProperties into the
  // functions below.

  function _screenFor(info) {
    if (info === null || info === undefined) return null
    // qmllint disable missing-property
    const list = Qt.application.screens
    // qmllint enable missing-property
    if (list === null || list === undefined) return null
    for (let i = 0; i < list.length; i++) {
      if (String(list[i].name) === String(info.name)) return list[i]
    }
    return null
  }

  // ------------------------------------------------------------- standalone
  // The verbs the C++ entry invokes (AppControl1, activation,
  // FileManager1) on this root object, plus the session contract
  // the bridge checkpoints. Window sessions already persist via
  // ShellState (takeSession on cold open); the bridge record only
  // adds the clean/dirty flag and interrupted-operation losses.

  readonly property var sessionKey: [root.windowIds, root.requestSerial,
                                     root._liveSessions]

  function sessionSnapshot() {
    const operations = []
    const tasks = FileManagerBackend._operations ?? []
    for (let i = 0; i < tasks.length; i++) {
      const task = tasks[i]
      operations.push(String(task?.label ?? task?.kind ?? "operation"))
    }
    return { version: 1, windows: root._storedSessions().length,
             operations: operations }
  }

  function restoreSession(sessionJson) {
    let session = null
    try { session = JSON.parse(String(sessionJson ?? "")) } catch (e) { session = null }
    if (session !== null && typeof session === "object")
      root.showSessionLosses(Array.isArray(session.losses) ? session.losses : [])
    if (root.windowIds.length === 0 && !vbFileManager.startHidden)
      root.show()
    return true
  }

  function showSessionLosses(losses) {
    if (!Array.isArray(losses) || losses.length === 0) return
    const names = losses.map(loss => String(loss).replace(/^operation:/, ""))
    Exec.notify("File Manager",
                "Interrupted operations were not resumed: " + names.join("; "),
                { app: "File Manager" })
  }

  function fmShowFolders(folders) {
    const list = Array.isArray(folders) ? folders : [folders]
    let index = 0
    for (const folder of list) {
      if (index === 0) root.openPath(folder)
      else root.openPathInNewWindow(folder)
      index++
    }
    if (index === 0) root.presentWindow()
    return true
  }

  function fmNewWindows(uris) {
    const list = Array.isArray(uris) ? uris : [uris]
    for (const uri of list)
      root.openPathInNewWindow(uri)
    return true
  }

  function fmShowItems(items) {
    return root.showItems(items).state === "accepted"
  }

  function fmShowItemProperties(items) {
    const list = Array.isArray(items) ? items : [items]
    if (root.showItems(list).state !== "accepted") return false
    const target = root._cleanOpenTarget(list[0] ?? "")
    Qt.callLater(() => {
      const win = root._activeWindow()
      if (win !== null && win !== undefined && target !== null
          && target !== "" && target !== "trash:")
        win._showPropertiesFor(target, "", "main")
    })
    return true
  }

  // The C++ entry's verb names (activation Open/argv), delegating
  // to fmOpenUris below.
  function mpOpenUri(uri) {
    return root.fmOpenUris([uri])
  }

  function mpOpenUris(uris) {
    // File Manager opens one window per Open request: each URI gets its own
    // window, also while the app is still loading.
    const list = Array.isArray(uris) ? uris : [uris]
    for (const uri of list)
      root.openPathInNewWindow(uri)
    if (list.length === 0)
      root.presentWindow()
    return true
  }

  function mpNew() {
    return root.launch()
  }

  function fmOpenUris(uris) {
    const list = Array.isArray(uris) ? uris : [uris]
    let first = true
    for (const uri of list) {
      if (first) root.openPath(uri)
      else root.openPathInNewWindow(uri)
      first = false
    }
    if (first) root.presentWindow()
    return true
  }

  function mpStatus() {
    return {
      windows: root.windowIds.length,
      visible: root.visible,
      busy: FileManagerBackend.busy === true,
      dirty: false,
      path: root.currentPath
    }
  }

  function mpToggle() {
    // ToggleLaunches (AppHost): every invocation creates a window
    // (or a tab under the preference), never closes — the outcome
    // is always "created" while running.
    if (!root.visible) {
      root.launch()
      return "created"
    }
    root.launch()
    return "created"
  }

  function mpGracefulClose() {
    let anyBusy = false
    for (const id of root.windowIds.slice())
      if (FileManagerBackend.busyFor(id)) anyBusy = true
    if (root.close()) {
      root.requestQuit()
      return "closed"
    }
    return anyBusy ? "refused-busy" : "prompted"
  }

  function presentWindow() {
    if (root.visible) {
      root._focusActive()
      return true
    }
    return root.show()
  }

  function hideWindow() {
    return root.mpGracefulClose() === "closed"
  }

  function requestQuit() {
    vbFileManager.quitNow()
  }

  // --- probes (test seams) ---------------------------------------------------
  //
  // --probe-open <path>: open the folder, print KV lines, then quit.
  // --probe-drive <file>: JSON steps ({do:"open",path},
  // {do:"newWindow"}, {do:"waitBackend"}, {do:"wait",ms},
  // {do:"kvStatus"}, {do:"present"}, {do:"hide"}, {do:"quit"}).

  readonly property bool _probeOpen: vbFileManager.probeMode === "open"
  readonly property bool _probeDrive: vbFileManager.probeMode === "drive"
  property int _probeElapsed: 0
  property bool _probeOpened: false
  property bool _probeReported: false
  property var _driveSteps: []
  property int _driveIndex: 0
  property bool _driveWaiting: false
  property int _driveWaitUntil: 0
  property string _driveAwait: ""

  property VbFileView driveView: VbFileView {
    id: driveView

    path: vbFileManager.driveFile || ""
    printErrors: false
    onLoaded: root._readDriveFile()
  }

  function _readDriveFile() {
    if (!vbFileManager.driveFile)
      return
    if (!driveView.loaded || driveView.text() === "")
      return
    let doc = null
    try { doc = JSON.parse(driveView.text()) } catch (e) { doc = null }
    if (Array.isArray(doc)) {
      root._driveSteps = doc
      console.log("KV drive_steps=" + doc.length)
    } else {
      console.log("KV drive_error=actions-file-unparseable")
    }
  }

  function _probeKvStatus(tag) {
    const st = root.mpStatus()
    console.log("KV " + tag + " " + JSON.stringify({
      backend_ready: FileManagerBackend.ready === true,
      visible: root.visible,
      icons: Icons.indexedCount,
      windows: st.windows,
      busy: st.busy,
      dirty: st.dirty,
      path: st.path,
      view: root.controller?.window?.mainViewMode ?? ""
    }))
  }

  property Timer probeTimer: Timer {
    id: probeTimer

    interval: 100
    repeat: true
    running: root._probeOpen || root._probeDrive
    onTriggered: {
      root._probeElapsed += interval
      if (root._probeOpen)
        root._probeOpenTick()
      else
        root._probeDriveTick()
    }
  }

  function _probeOpenTick() {
    if (!root._probeOpened) {
      root._probeOpened = true
      const target = vbFileManager.probeOpenPath || ""
      if (target !== "")
        root.fmOpenUris([target])
      return
    }
    if (root._probeReported)
      return
    if (FileManagerBackend.ready !== true || root.currentPath === "")
      return
    if (!Icons.ready)
      return
    root._probeReported = true
    root._probeKvStatus("open")
    console.log("KV DONE=open")
    probeTimer.stop()
    vbFileManager.quitNow()
  }

  function _probeFindItem(item, name) {
    if (!item || !item.children)
      return null
    for (let i = 0; i < item.children.length; i++) {
      const child = item.children[i]
      if (!child)
        continue
      if (child.objectName === name)
        return child
      const nested = root._probeFindItem(child, name)
      if (nested)
        return nested
    }
    return null
  }

  function _probeCountItems(item, name) {
    if (!item || !item.children)
      return 0
    let count = 0
    for (let i = 0; i < item.children.length; i++) {
      const child = item.children[i]
      if (!child)
        continue
      if (child.objectName === name)
        count += 1
      count += root._probeCountItems(child, name)
    }
    return count
  }

  function _probeItemRect(item, content) {
    if (!item || !content || typeof item.mapToItem !== "function")
      return null
    const point = item.mapToItem(content, 0, 0)
    return { x: point.x, y: point.y, width: item.width, height: item.height,
      visible: item.visible === true }
  }

  function _probeDeviceSnapshot(tag) {
    const win = root._activeWindow()
    if (!win) {
      console.log("KV " + tag + " " + JSON.stringify({ available: false }))
      return
    }
    const surface = win.window
    const content = surface ? surface.contentItem : null
    const find = name => content ? root._probeFindItem(content, name) : null
    const page = find("fileManagerDevicePropertiesPage")
    const titleItem = find("fileManagerDevicePropertiesTitle")
    const popupName = find("fileManagerDevicePropertiesName")
    const popupSeparator = find("fileManagerDevicePropertiesSeparator")
    const close = find("fileManagerDevicePropertiesClose")
    const status = find("fileManagerDeviceHealthStatus")
    const statusTip = find("fileManagerDeviceHealthStatusTip")
    const refresh = find("fileManagerDeviceHealthRefresh")
    const attrHeader = find("fileManagerDeviceHealthAttributesHeader")
    const attrTitle = find("fileManagerDeviceHealthAttributesTitle")
    const attrRule = find("fileManagerDeviceHealthAttributesRule")
    const attrList = find("fileManagerDeviceHealthAttributesList")
    const attributes = find("fileManagerDeviceHealthAttributes")
    const pageRect = root._probeItemRect(page, content)
    const closeRect = root._probeItemRect(close, content)
    const refreshRect = root._probeItemRect(refresh, content)
    const attrHeaderRect = root._probeItemRect(attrHeader, content)
    const attrTitleRect = root._probeItemRect(attrTitle, content)
    const attrRuleRect = root._probeItemRect(attrRule, content)
    const attributesValue = Array.isArray(win._deviceHealthAttributes)
      ? win._deviceHealthAttributes : []
    const metrics = Array.isArray(win._deviceHealth?.metrics)
      ? win._deviceHealth.metrics : []
    const info = {
      available: true,
      promptOpen: win.promptOpen === true,
      kind: String(win.prompt?.kind ?? ""),
      title: String(win.prompt?.title ?? ""),
      titleText: titleItem ? String(titleItem.text ?? "") : "",
      titleAccent: !!(titleItem && String(titleItem.text ?? "").indexOf(
        '<font color="' + String(Ui.solid("accent")) + '">') === 0),
      name: String(win.prompt?.message ?? ""),
      hasPopupName: !!popupName,
      hasPopupSeparator: !!popupSeparator,
      healthState: String(win._deviceHealth?.state ?? ""),
      healthStatus: String(win._deviceHealth?.status ?? ""),
      statusText: status ? String(status.text ?? "") : "",
      statusMessage: String(win._deviceHealthStatusMessage()),
      tooltipText: statusTip ? String(statusTip.text ?? "") : "",
      hasMessageText: !!find("fileManagerDeviceHealthMessage"),
      hasTimestamp: !!find("fileManagerDeviceHealthTimestamp"),
      hasSampleControl: !!(find("fileManagerDeviceHealthSample")
        || find("fileManagerDeviceHealthSampleRow")),
      hasAttributesToggle: !!find("fileManagerDeviceHealthAttributesToggle"),
      factCount: content ? root._probeCountItems(content, "fileManagerDevicePropertyValue") : 0,
      detailsLoaded: win._deviceHealthDetailsLoaded === true,
      detailError: String(win._deviceHealthDetailError ?? ""),
      attributesCount: attributesValue.length,
      attributesVisible: attributes ? attributes.visible === true : false,
      attributesHeight: attributes ? attributes.height : -1,
      busy: win._deviceHealthBusy === true,
      refreshEnabled: refresh ? refresh.enabled === true : false,
      refreshLabel: refresh ? String(refresh.label ?? "") : "",
      refresh: refreshRect,
      closeVariant: close ? String(close.variant ?? "") : "",
      refreshSmallerThanClose: !!(refreshRect && closeRect
        && refreshRect.height < closeRect.height),
      attributesHeaderTitle: attrTitle ? String(attrTitle.text ?? "") : "",
      attributesHeaderVisible: attrHeader ? attrHeader.visible === true : false,
      attributesHeader: attrHeaderRect,
      attributesTitle: attrTitleRect,
      attributesRule: attrRuleRect,
      attributesRuleInHeader: !!(attrRuleRect && attrTitleRect && refreshRect
        && attrRuleRect.x >= attrTitleRect.x + attrTitleRect.width - 1
        && attrRuleRect.x + attrRuleRect.width <= refreshRect.x + 1),
      attributesSeparatorVisible: attrRule
        ? attrRule.visible === true && attrRule.width > 0 : false,
      attributesColumns: attrList ? Number(attrList.columns ?? -1) : -1,
      attributesListVisible: attrList ? attrList.visible === true : false,
      refreshInTitle: !!(refreshRect && attrHeaderRect && attrTitleRect
        && refreshRect.x >= attrTitleRect.x + attrTitleRect.width
        && Math.abs((refreshRect.x + refreshRect.width)
          - (attrHeaderRect.x + attrHeaderRect.width)) <= 1
        && refreshRect.y >= attrHeaderRect.y - 0.5
        && refreshRect.y + refreshRect.height
          <= attrHeaderRect.y + attrHeaderRect.height + 0.5),
      refreshInsideWindow: !!(refreshRect && surface
        && refreshRect.x >= -0.5 && refreshRect.y >= -0.5
        && refreshRect.x + refreshRect.width <= surface.width + 0.5
        && refreshRect.y + refreshRect.height <= surface.height + 0.5),
      metrics: metrics.map(metric => String(metric.id ?? "") + "=" + String(metric.value ?? ""))
        .join("; "),
      attributes: attributesValue.slice(0, 3).map(attribute => ({
        title: win._deviceHealthAttributeTitle(attribute),
        primary: win._deviceHealthAttributePrimary(attribute)
      })),
      windowWidth: surface ? surface.width : -1,
      windowHeight: surface ? surface.height : -1,
      page: pageRect,
      pageContentHeight: page ? page.contentHeight : -1,
      pageContentWidth: page ? page.contentWidth : -1,
      pageScrollY: page ? page.contentY : -1,
      pageScrollable: page ? page.contentHeight > page.height + 0.5 : false,
      close: closeRect,
      closeBelowPage: !!(pageRect && closeRect
        && closeRect.y + 0.5 >= pageRect.y + pageRect.height),
      closeInsideWindow: !!(closeRect && surface
        && closeRect.x >= -0.5 && closeRect.y >= -0.5
        && closeRect.x + closeRect.width <= surface.width + 0.5
        && closeRect.y + closeRect.height <= surface.height + 0.5),
      pageInsideWindow: !!(pageRect && surface
        && pageRect.x >= -0.5 && pageRect.y >= -0.5
        && pageRect.x + pageRect.width <= surface.width + 0.5
        && pageRect.y + pageRect.height <= surface.height + 0.5)
    }
    console.log("KV " + tag + " " + JSON.stringify(info))
  }

  function _probeMountPointDevice(step) {
    return {
      device: String(step.device ?? "/dev/fake0"),
      path: String(step.path ?? ""),
      fstype: String(step.fstype ?? "ext4"),
      label: String(step.label ?? "Backup"),
      uuid: String(step.uuid ?? "uuid-backup"),
      mounted: step.mounted !== false,
      locked: step.locked === true,
      system: step.system === true,
      removable: step.removable === true
    }
  }

  function _probeMountPointDialog() {
    const win = root._activeWindow()
    const surface = win ? win.window : null
    const content = surface ? surface.contentItem : null
    if (!win || !content)
      return null
    return root._probeFindItem(content, "fileManagerMountPointDialog")
  }

  function _probeMountPointSnapshot(tag) {
    const win = root._activeWindow()
    if (!win) {
      console.log("KV " + tag + " " + JSON.stringify({ available: false }))
      return
    }
    const surface = win.window
    const content = surface ? surface.contentItem : null
    const find = name => content ? root._probeFindItem(content, name) : null
    const dlg = find("fileManagerMountPointDialog")
    const frame = find("fileManagerMountPointFrame")
    const pathField = find("fileManagerMountPointPath")
    const optionsField = find("fileManagerMountPointOptions")
    const optionsError = find("fileManagerMountPointOptionsError")
    const errorLabel = find("fileManagerMountPointError")
    const save = find("fileManagerMountPointSave")
    const cancel = find("fileManagerMountPointCancel")
    const settings = find("fileManagerMountPointSettings")
    const title = find("fileManagerMountPointTitle")
    const location = find("fileManagerMountPointSectionLocation")
    const filesystem = find("fileManagerMountPointSectionFilesystem")
    const filesystemRule = find("fileManagerMountPointSectionFilesystemRule")
    const startupRow = find("fileManagerMountPointStartupRow")
    const allowUserRow = find("fileManagerMountPointAllowUserMount")
    const readOnlyRow = find("fileManagerMountPointReadOnly")
    const executableRow = find("fileManagerMountPointExecutable")
    const suidRow = find("fileManagerMountPointSuid")
    const deviceNodesRow = find("fileManagerMountPointDeviceNodes")
    const rect = item => root._probeItemRect(item, content)
    const inside = itemRect => !!(itemRect && surface
      && itemRect.x >= -0.5 && itemRect.y >= -0.5
      && itemRect.x + itemRect.width <= surface.width + 0.5
      && itemRect.y + itemRect.height <= surface.height + 0.5)
    const dialogRect = rect(frame)
    const saveRect = rect(save)
    const cancelRect = rect(cancel)
    const pathRect = rect(pathField)
    const readOnlyRect = rect(readOnlyRow)
    const executableRect = rect(executableRow)
    const suidRect = rect(suidRow)
    const deviceNodesRect = rect(deviceNodesRow)
    const allowUserRect = rect(allowUserRow)
    const startupRect = rect(startupRow)
    const sameOptionRow = (left, right) => !!(left && right
      && Math.abs(left.y - right.y) <= 0.5 && left.x + left.width < right.x + 0.5)
    const optionsTwoColumns = sameOptionRow(readOnlyRect, executableRect)
      && sameOptionRow(suidRect, deviceNodesRect)
      && sameOptionRow(allowUserRect, startupRect)
      && !!(readOnlyRect && suidRect && allowUserRect
        && readOnlyRect.y < suidRect.y && suidRect.y < allowUserRect.y)
    const entries = Array.isArray(win._menuEntries) ? win._menuEntries : []
    const info = {
      available: true,
      opened: dlg ? dlg.opened === true : false,
      busy: dlg ? dlg.busy === true : false,
      cancelling: dlg ? dlg.cancelling === true : false,
      error: dlg ? String(dlg.error ?? "") : "",
      targetPath: dlg ? String(dlg.targetPath ?? "") : "",
      destination: dlg ? String(dlg.destination ?? "") : "",
      readOnly: dlg ? dlg.readOnly === true : false,
      executable: dlg ? dlg.executable === true : false,
      suid: dlg ? dlg.suid === true : false,
      deviceNodes: dlg ? dlg.deviceNodes === true : false,
      startup: dlg ? dlg.startup === true : false,
      allowUserMount: dlg ? dlg.allowUserMount === true : false,
      allowUserRowChecked: allowUserRow ? allowUserRow.checked === true : false,
      optionsTwoColumns: optionsTwoColumns,
      titleText: dlg ? String(dlg.titleText ?? "") : "",
      titleRendered: title ? String(title.text ?? "") : "",
      filesystemColorKey: dlg ? String(dlg.filesystemColorKey ?? "") : "",
      options: dlg ? String(dlg.options ?? "") : "",
      optionsValid: dlg ? dlg.optionsValid === true : false,
      validPath: dlg ? dlg.validPath === true : false,
      saveEnabled: save ? save.enabled === true : false,
      saveLabel: save ? String(save.label ?? "") : "",
      pathValue: pathField ? String(pathField.value ?? "") : "",
      pathInvalid: pathField ? pathField.invalid === true : false,
      pathEnabled: pathField ? pathField.enabled === true : false,
      optionsVisible: optionsField ? optionsField.visible === true : false,
      optionsPlaceholder: optionsField ? String(optionsField.placeholder ?? "") : "",
      optionsValue: optionsField ? String(optionsField.value ?? "") : "",
      optionsInvalid: optionsField ? optionsField.invalid === true : false,
      optionsErrorPresent: optionsError !== null,
      optionsErrorVisible: optionsError ? optionsError.visible === true : false,
      optionsErrorText: optionsError ? String(optionsError.text ?? "") : "",
      errorVisible: errorLabel ? errorLabel.visible === true : false,
      errorText: errorLabel ? String(errorLabel.text ?? "") : "",
      settingsVisible: settings ? settings.visible === true : false,
      settingsHeight: settings ? Number(settings.height ?? -1) : -1,
      settingsContentHeight: settings ? Number(settings.contentHeight ?? -1) : -1,
      settingsScrollable: settings
        ? settings.contentHeight > settings.height + 0.5 : false,
      settingsContentY: settings ? Number(settings.contentY ?? -1) : -1,
      locationVisible: location ? location.visible === true : false,
      filesystemVisible: filesystem ? filesystem.visible === true : false,
      filesystemRuleVisible: filesystemRule ? filesystemRule.visible === true : false,
      startupRowVisible: startupRow ? startupRow.visible === true : false,
      pathY: pathRect ? pathRect.y : -1,
      filesystemY: filesystem ? (rect(filesystem)?.y ?? -1) : -1,
      startupY: startupRow ? (rect(startupRow)?.y ?? -1) : -1,
      dialogInsideWindow: inside(dialogRect),
      saveInsideWindow: inside(saveRect),
      cancelInsideWindow: inside(cancelRect),
      pathInsideWindow: inside(pathRect),
      dialogHeight: dialogRect ? dialogRect.height : -1,
      dialogWidth: dialogRect ? dialogRect.width : -1,
      promptOpen: win.promptOpen === true,
      promptKind: String(win.prompt?.kind ?? ""),
      promptTitle: String(win.prompt?.title ?? ""),
      promptMessage: String(win.prompt?.message ?? ""),
      promptAccept: String(win.prompt?.accept ?? ""),
      promptCancel: String(win.prompt?.cancel ?? ""),
      notice: String(win.notice ?? ""),
      noticeError: win.noticeError === true,
      menuOpen: win.menuOpen === true,
      menuEntries: entries.map(entry => ({
        label: String(entry.label ?? ""),
        payload: String(entry.payload ?? ""),
        separator: entry.separator === true,
        enabled: entry.enabled !== false
      })),
      windowWidth: surface ? surface.width : -1,
      windowHeight: surface ? surface.height : -1
    }
    console.log("KV " + tag + " " + JSON.stringify(info))
  }

  function _probeAwaitDone() {
    const win = root._activeWindow()
    if (!win)
      return false
    if (root._driveAwait === "openSettled")
      return String(win.currentPath ?? "") !== ""
    if (root._driveAwait === "promptOpen")
      return win.promptOpen === true
        && String(win._deviceHealth?.state ?? "") !== "loading"
    if (root._driveAwait === "mountDialogOpen") {
      const dlg = root._probeMountPointDialog()
      return !!(dlg && dlg.opened === true)
    }
    return true
  }

  function _probeDriveTick() {
    if (root._driveWaiting) {
      if (root._probeElapsed < root._driveWaitUntil)
        return
      if (root._driveAwait !== "" && !root._probeAwaitDone())
        return
      root._driveWaiting = false
      root._driveAwait = ""
      root._driveIndex++
      if (root._driveIndex >= root._driveSteps.length) {
        console.log("KV DONE=drive")
        probeTimer.stop()
        vbFileManager.quitNow()
      }
      return
    }
    if (root._driveIndex >= root._driveSteps.length) {
      if (root._driveSteps.length === 0 && vbFileManager.driveFile && driveView.loaded)
        root._readDriveFile()
      return
    }
    const step = root._driveSteps[root._driveIndex] || {}
    const doWhat = String(step.do ?? "")
    // Window-backed actions must wait for the active window to finish its
    // asynchronous component load; otherwise a resize/menu/dialog step is
    // silently skipped and the probe observes a half-built window.
    const windowlessSteps = ["open", "newWindow", "waitBackend", "wait",
      "kvStatus", "present", "hide", "quit"]
    if (!windowlessSteps.includes(doWhat) && !root._activeWindow())
      return
    let wait = false
    if (doWhat === "open") {
      console.log("KV step" + root._driveIndex + "_open="
        + String(root.fmOpenUris([String(step.path ?? "")])))
      root._driveAwait = "openSettled"
      wait = true
    } else if (doWhat === "newWindow") {
      root._createWindow(null)
      console.log("KV step" + root._driveIndex + "_new_window=true")
      wait = true
    } else if (doWhat === "waitBackend") {
      if (FileManagerBackend.ready !== true)
        return
      console.log("KV step" + root._driveIndex + "_backend_ready=true")
    } else if (doWhat === "wait") {
      root._driveWaiting = true
      root._driveWaitUntil = root._probeElapsed + Number(step.ms || 0)
      return
    } else if (doWhat === "kvStatus") {
      root._probeKvStatus("step" + root._driveIndex)
    } else if (doWhat === "present") {
      console.log("KV step" + root._driveIndex + "_present="
        + String(root.presentWindow()))
    } else if (doWhat === "hide") {
      console.log("KV step" + root._driveIndex + "_hide="
        + String(root.hideWindow()))
    } else if (doWhat === "deviceProperties") {
      const win = root._activeWindow()
      if (!win || typeof win._showDeviceProperties !== "function")
        return
      win._showDeviceProperties({ device: String(step.device ?? ""),
        label: String(step.label ?? "") })
      console.log("KV step" + root._driveIndex + "_device_properties=true")
      root._driveAwait = "promptOpen"
      wait = true
    } else if (doWhat === "deviceState") {
      root._probeDeviceSnapshot(String(step.tag ?? ("step" + root._driveIndex)))
    } else if (doWhat === "deviceRefresh") {
      const win = root._activeWindow()
      if (win && typeof win._refreshDeviceHealth === "function")
        win._refreshDeviceHealth()
      wait = true
    } else if (doWhat === "deviceClose") {
      const win = root._activeWindow()
      if (win && typeof win._dismissPrompt === "function")
        win._dismissPrompt()
      wait = true
    } else if (doWhat === "unlock") {
      const win = root._activeWindow()
      if (win && typeof win._unlockVolume === "function")
        win._unlockVolume({ device: String(step.device ?? "") },
          String(step.secret ?? ""))
      wait = true
    } else if (doWhat === "mountPointMenu") {
      const win = root._activeWindow()
      if (win && typeof win._openDeviceMenu === "function")
        win._openDeviceMenu(root._probeMountPointDevice(step),
          { x: Number(step.x ?? 20), y: Number(step.y ?? 20) })
      console.log("KV step" + root._driveIndex + "_mount_menu=true")
      wait = true
    } else if (doWhat === "mountPointCloseMenu") {
      const win = root._activeWindow()
      if (win && typeof win._closeMenus === "function")
        win._closeMenus()
      wait = true
    } else if (doWhat === "mountPointMenuActivate") {
      const win = root._activeWindow()
      if (win && typeof win._menuActivated === "function")
        win._menuActivated({ payload: "deviceSetMountPoint" })
      console.log("KV step" + root._driveIndex + "_mount_activate=true")
      root._driveAwait = "mountDialogOpen"
      wait = true
    } else if (doWhat === "mountPointOpen") {
      const win = root._activeWindow()
      if (win && typeof win._openMountPoint === "function")
        win._openMountPoint(root._probeMountPointDevice(step))
      console.log("KV step" + root._driveIndex + "_mount_open=true")
      root._driveAwait = "mountDialogOpen"
      wait = true
    } else if (doWhat === "mountPointFill") {
      const dlg = root._probeMountPointDialog()
      if (dlg) {
        if (step.targetPath !== undefined) dlg.targetPath = String(step.targetPath)
        if (step.target !== undefined) dlg.targetPath = String(step.target)
        if (step.options !== undefined) dlg.options = String(step.options)
        for (const key of ["readOnly", "executable", "suid", "deviceNodes", "startup", "allowUserMount"])
          if (step[key] !== undefined) dlg[key] = step[key] === true
      }
      console.log("KV step" + root._driveIndex + "_mount_fill=" + String(!!dlg))
    } else if (doWhat === "mountPointScroll") {
      const settings = root._probeFindItem(
        root._activeWindow()?.window?.contentItem, "fileManagerMountPointSettings")
      if (settings)
        settings.contentY = Number(step.y ?? 100)
      wait = true
    } else if (doWhat === "mountPointSave") {
      const dlg = root._probeMountPointDialog()
      const content = root._activeWindow()?.window?.contentItem
      const save = content ? root._probeFindItem(content, "fileManagerMountPointSave") : null
      console.log("KV step" + root._driveIndex + "_mount_save_enabled="
        + String(!!(save && save.enabled === true)))
      if (dlg)
        dlg.submit()
      wait = true
    } else if (doWhat === "mountPointCancel") {
      const dlg = root._probeMountPointDialog()
      console.log("KV step" + root._driveIndex + "_mount_cancel="
        + String(!!(dlg && dlg.busy === true)))
      if (dlg)
        dlg.close()
      wait = true
    } else if (doWhat === "mountPointPromptAccept") {
      const win = root._activeWindow()
      console.log("KV step" + root._driveIndex + "_mount_accept="
        + String(!!(win && win.prompt?.kind === "moveMountPoint")))
      if (win && typeof win._promptAccept === "function")
        win._promptAccept()
      wait = true
    } else if (doWhat === "mountPointPromptDecline") {
      const win = root._activeWindow()
      console.log("KV step" + root._driveIndex + "_mount_decline="
        + String(!!(win && win.prompt?.kind === "moveMountPoint")))
      if (win && typeof win._dismissPrompt === "function")
        win._dismissPrompt()
      wait = true
    } else if (doWhat === "mountPointState") {
      root._probeMountPointSnapshot(String(step.tag ?? ("step" + root._driveIndex)))
    } else if (doWhat === "grabWindow") {
      const win = root._activeWindow()
      const surface = win?.window ?? null
      const content = surface?.contentItem ?? null
      if (content) {
        const path = String(step.path ?? "")
        const width = Number(step.width ?? surface.width ?? 0)
        const height = Number(step.height ?? surface.height ?? 0)
        content.grabToImage(function(result) {
          const saved = path !== "" && result.saveToFile(path)
          console.log("KV step" + root._driveIndex + "_grab=" + JSON.stringify({
            saved: saved === true, path: path, width: width, height: height }))
        }, Qt.size(width, height))
        wait = true
      } else {
        console.log("KV step" + root._driveIndex + "_grab=no-window")
      }
    } else if (doWhat === "settingsOpen") {
      const win = root._activeWindow()
      if (win && typeof win._openSettings === "function")
        win._openSettings()
      console.log("KV step" + root._driveIndex + "_settings_open="
        + String(!!(win && win.settingsOpen === true)))
      wait = true
    } else if (doWhat === "settingsChoose") {
      const content = root._activeWindow()?.window?.contentItem
      const mode = String(step.mode ?? "")
      const item = content ? root._probeFindItem(content,
        "fileManagerStartupChoice_" + mode) : null
      if (item && typeof item.activate === "function") item.activate()
      console.log("KV step" + root._driveIndex + "_settings_choice="
        + String(!!item))
      wait = true
    } else if (doWhat === "settingsToggle") {
      const content = root._activeWindow()?.window?.contentItem
      const pref = String(step.preference ?? "")
      const toggle = content ? root._probeFindItem(content,
        "fileManagerSettingsToggle_" + pref) : null
      const wanted = step.checked === true
      if (toggle && typeof toggle.toggled === "function") toggle.toggled(wanted)
      console.log("KV step" + root._driveIndex + "_settings_toggle="
        + String(!!toggle))
      wait = true
    } else if (doWhat === "settingsState") {
      const win = root._activeWindow()
      const content = win?.window?.contentItem
      const mode = String(step.mode ?? "")
      const pref = String(step.preference ?? "")
      const choice = content ? root._probeFindItem(content,
        "fileManagerStartupChoice_" + mode) : null
      const toggle = content ? root._probeFindItem(content,
        "fileManagerSettingsToggle_" + pref) : null
      console.log("KV step" + root._driveIndex + "_settings_state="
        + JSON.stringify({
          open: win?.settingsOpen === true,
          startupMode: String(win?.prefs?.startupMode ?? ""),
          thumbnailImages: win?.prefs?.thumbnailImages === true,
          choiceSelected: choice?.selected === true,
          toggleChecked: toggle?.checked === true
        }))
      wait = true
    } else if (doWhat === "gitUi") {
      const win = root._activeWindow()
      if (win) {
        const columns = (win.visibleDetailColumns ?? []).map(column => String(column.key))
        console.log("KV step" + root._driveIndex + "_git_ui=" + JSON.stringify({
          signs: win.prefs?.gitSigns === true,
          in_repo: win.dirInGitRepo === true,
          allowed: win.gitColumnAllowed === true,
          column_visible: win.gitColumnVisible === true,
          columns: columns,
          sort: String(win.prefs?.sortKey ?? ""),
          row_count: (win._viewModelRows ?? win.rows ?? []).length
        }))
      } else {
        console.log("KV step" + root._driveIndex + "_git_ui=no-window")
      }
    } else if (doWhat === "gitEmptyMenu") {
      const win = root._activeWindow()
      if (win && typeof win._openEmptyMenu === "function") {
        win._openEmptyMenu({ x: Number(step.x ?? 200), y: Number(step.y ?? 200) })
        const describe = list => (list ?? []).map(entry => entry.separator === true
          ? { separator: true }
          : { label: String(entry.label ?? ""), payload: String(entry.payload ?? ""),
              enabled: entry.enabled !== false,
              children: entry.cascade ? describe(entry.cascade) : undefined })
        console.log("KV step" + root._driveIndex + "_git_empty_menu="
          + JSON.stringify(describe(win._menuEntries)))
      }
      wait = true
    } else if (doWhat === "gitMenu") {
      const win = root._activeWindow()
      if (win) {
        const name = String(step.name ?? "")
        const rows = win._viewModelRows ?? win.rows ?? []
        const row = rows.find(item => String(item?.name ?? "") === name) ?? null
        if (row) {
          win._openRowMenu(row, { x: Number(step.x ?? 200), y: Number(step.y ?? 200) })
          const describe = list => (list ?? []).map(entry => entry.separator === true
            ? { separator: true }
            : { label: String(entry.label ?? ""), payload: String(entry.payload ?? ""),
                children: entry.cascade ? describe(entry.cascade) : undefined })
          console.log("KV step" + root._driveIndex + "_git_menu="
            + JSON.stringify(describe(win._menuEntries)))
        } else {
          console.log("KV step" + root._driveIndex + "_git_menu=row-not-found")
        }
      }
      wait = true
    } else if (doWhat === "gitMenuActivate") {
      const win = root._activeWindow()
      if (win) {
        win._menuActivated({ payload: String(step.payload ?? "") })
        console.log("KV step" + root._driveIndex + "_git_activate="
          + String(win.prompt?.kind ?? ""))
      }
      wait = true
    } else if (doWhat === "gitNotice") {
      const win = root._activeWindow()
      if (win) {
        console.log("KV step" + root._driveIndex + "_git_notice=" + JSON.stringify({
          text: String(win.notice ?? ""),
          error: win.noticeError === true
        }))
      }
      wait = true
    } else if (doWhat === "gitPrompt") {
      const win = root._activeWindow()
      if (win) {
        const prompt = win.prompt ?? {}
        console.log("KV step" + root._driveIndex + "_git_prompt=" + JSON.stringify({
          open: win.promptOpen === true,
          kind: String(prompt.kind ?? ""),
          title: String(prompt.title ?? ""),
          message: String(prompt.message ?? ""),
          lines: prompt.lines ?? [],
          danger: prompt.danger === true,
          accept: String(prompt.accept ?? "")
        }))
      }
      wait = true
    } else if (doWhat === "gitPromptAccept") {
      const win = root._activeWindow()
      if (win && typeof win._promptAccept === "function")
        win._promptAccept()
      wait = true
    } else if (doWhat === "gitSnapshot") {
      const win = root._activeWindow()
      if (win) {
        const rows = (win._viewModelRows ?? win.rows ?? []).map(row => ({
          name: String(row?.name ?? ""),
          isDir: row?.isDir === true,
          status: Number(row?.gitStatus ?? 0),
          staged: Number(row?.gitStaged ?? 0),
          unstaged: Number(row?.gitUnstaged ?? 0),
          staged_counts: String(row?.gitStagedCounts ?? ""),
          unstaged_counts: String(row?.gitUnstagedCounts ?? "")
        }))
        console.log("KV step" + root._driveIndex + "_git_rows=" + JSON.stringify(rows))
      }
      wait = true
    } else if (doWhat === "gitCloseMenu") {
      const win = root._activeWindow()
      if (win && typeof win._closeMenus === "function")
        win._closeMenus()
      wait = true
    } else if (doWhat === "resize") {
      const win = root._activeWindow()
      const surface = win ? win.window : null
      if (surface) {
        surface.width = Number(step.width ?? surface.width)
        surface.height = Number(step.height ?? surface.height)
      }
      wait = true
    } else if (doWhat === "quit") {
      console.log("KV DONE=drive-quit")
      probeTimer.stop()
      vbFileManager.quitNow()
      return
    } else {
      console.log("KV step" + root._driveIndex + "_unknown=" + doWhat)
    }
    root._driveWaiting = true
    root._driveWaitUntil = root._probeElapsed + (wait ? 300 : 0)
  }

  // Per-output click-through surfaces carrying the external drag preview
  // card once a native drag leaves the originating window. The host is
  // drag-scoped: layer surfaces exist only while a native drag runs.
  property Loader _dragPreviewHost: Loader {
    active: FileDragPreview.active
    source: Qt.resolvedUrl("FileManagerDragPreview.qml")
  }
}
