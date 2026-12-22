pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Host 1.0
import Vibranium.Common.Io 1.0

// The picker request lifecycle, split out of the shell's FilePicker
// singleton for the standalone portal binary. One request is
// presented at a time; further portal requests queue here in order
// (the C++ service queues ahead of this too - this queue covers the
// cancel race where the next request is presented before the window
// has dismissed the old visit). Settlement goes straight to the C++
// service through the typed PickerSession::settle result: success
// response 0, user cancel 1; a frontend Close completes 2 on the C++
// side and its late settle here is inert.
//
// Persisted view preferences live in $VIBRANIUM_STATE/file-picker.json
// (sole writer: this service), seeded once from the shell.jsonc
// filePicker section the shell picker used to own. Saved network
// drives are read-only here: the File Manager owns them in
// shell.jsonc's fileManager section, watched live below.
QtObject {
  id: root

  // Injected by PickerHost.qml (the pickerSession context object). Null
  // in probes that construct the service bare; host facts come from
  // VbPaths in every case.
  property var session: null

  readonly property string home: VbPaths.home
  readonly property string configHome: VbPaths.configHome
  readonly property string stateDir: VbPaths.vibraniumState
  readonly property string runtimeDir: VbPaths.vibraniumRuntime
  readonly property bool use12h: {
    const pattern = String(Qt.locale().timeFormat(Locale.ShortFormat))
    return pattern.indexOf("h") >= 0 && pattern.indexOf("H") < 0
  }

  property var prefs: ({
    view: "details",
    sortKey: "name",
    sortDescending: false,
    showHidden: false,
    hiddenLast: false,
    foldersFirst: true,
    preview: true,
    bookmarksOpen: true,
    sidebarWidth: 202,
    showHiddenDevices: false,
    deviceOrder: [],
    hiddenDevices: [],
    zoom: 0,
    columns: ({ size: 84, type: 140, path: 220, modified: 150,
      permissions: 110, octal: 74, owner: 110, group: 110, created: 150 }),
    columnVisible: ({ size: true, type: true, path: true, modified: true,
      permissions: false, octal: false, owner: false, group: false, created: false }),
    lastDirs: ({})
  })

  // Request currently on screen: null when closed. The record is
  // normalized once here, so the window never re-parses raw input.
  property var current: null
  property bool visible: false
  readonly property bool isOpen: root.visible && root.current !== null
  readonly property bool busy: root.current !== null || root._queue.length > 0
  property var _queue: []
  property int _nextId: 0
  property bool _prefsLoaded: false
  property bool _prefsMissing: false
  property bool _seedChecked: false

  // GTK bookmarks (shared store with the shell File Manager).
  property GtkBookmarkStore _bookmarkStore: GtkBookmarkStore {}
  readonly property var bookmarks: root._bookmarkStore.bookmarks
  readonly property bool bookmarksReady: root._bookmarkStore.bookmarksReady
  function isBookmarked(path) { return root._bookmarkStore.isBookmarked(path) }
  function addBookmark(path, label, insertAt) {
    return root._bookmarkStore.addBookmark(path, label, insertAt)
  }
  function updateBookmark(oldPath, path, label) {
    return root._bookmarkStore.updateBookmark(oldPath, path, label)
  }
  function moveBookmark(from, to) { return root._bookmarkStore.moveBookmark(from, to) }
  function removeBookmark(path) { return root._bookmarkStore.removeBookmark(path) }

  // Saved network drives, read-only (the File Manager owns the list).
  property var savedNetworks: []

  // In-process settlement: `settled` mirrors the session result contract
  // for probes; `accepted`/`dismissed` keep the shell service's signal
  // shapes for window/probe observers.
  signal settled(int id, int response, var uris, var pathKeys, var choices, int filterIndex, bool writable)
  signal accepted(int id, var paths)
  signal dismissed(int id)

  function setClipboard(text) {
    VbHost.setClipboardText(String(text ?? ""))
    return true
  }

  // Read-only by design: saved drives are managed in the File Manager.
  function saveNetworkDrive(entry) { void entry; return false }
  function removeNetworkDrive(uri) { void uri; return false }

  Component.onCompleted: {
    prefsFile.path = root.stateDir + "/file-picker.json"
    prefsFile.text()
    networksFile.path = root.stateDir + "/shell.jsonc"
    networksFile.text()
  }

  // ---------------------------------------------------------------- prefs

  function _isListLike(value) {
    return value !== null && value !== undefined && typeof value === "object"
      && Number.isFinite(Number(value.length))
  }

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

  function _normalizePrefs(raw) {
    const s = raw && typeof raw === "object" ? raw : {}
    // A stored null/boolean is corrupt, not a number: Number(null) is 0
    // and Number(true) is 1, which would clamp to a minimum instead of
    // falling back. Only real numbers (or numeric strings) normalize.
    const finiteNumber = (value) => {
      if (value === null || value === undefined || typeof value === "boolean")
        return NaN
      return Number(value)
    }
    const width = finiteNumber(s.sidebarWidth)
    const zoom = finiteNumber(s.zoom)
    const deviceOrder = root._stringList(s.deviceOrder)
    const hiddenDevices = root._stringList(s.hiddenDevices)
    const rawColumns = s.columns && typeof s.columns === "object" ? s.columns : {}
    const column = (key, fallback) => {
      const n = finiteNumber(rawColumns[key])
      return Number.isFinite(n) ? Math.max(64, Math.min(320, Math.round(n))) : fallback
    }
    const lastDirs = {}
    if (s.lastDirs && typeof s.lastDirs === "object") {
      for (const key of Object.keys(s.lastDirs)) {
        if (key === "__proto__" || key === "constructor" || key === "prototype") continue
        const value = s.lastDirs[key]
        if (typeof value === "string" && value !== "") lastDirs[key] = value
      }
    }
    return {
      view: ["icons", "list", "details"].includes(String(s.view)) ? String(s.view) : "details",
      sortKey: ["name", "size", "modified", "type"].includes(String(s.sortKey))
        ? String(s.sortKey) : "name",
      sortDescending: s.sortDescending === true,
      showHidden: s.showHidden === true,
      hiddenLast: s.hiddenLast === true,
      foldersFirst: s.foldersFirst !== false,
      preview: s.preview !== false,
      // The Tree view mode was removed; a persisted `tree` preference
      // from an older shell simply falls back to details above.
      bookmarksOpen: s.bookmarksOpen !== false,
      sidebarWidth: Number.isFinite(width) ? Math.max(140, Math.min(360, Math.round(width))) : 202,
      showHiddenDevices: s.showHiddenDevices === true,
      deviceOrder: deviceOrder,
      hiddenDevices: hiddenDevices,
      zoom: Number.isFinite(zoom) ? Math.max(-3, Math.min(6, Math.round(zoom))) : 0,
      columns: {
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
      columnVisible: root._normalizeColumnVisible(s.columnVisible),
      lastDirs: lastDirs
    }
  }

  function _normalizeColumnVisible(raw) {
    const defaults = { size: true, type: true, path: true, modified: true,
      permissions: false, octal: false, owner: false, group: false, created: false }
    const src = raw && typeof raw === "object" ? raw : {}
    const out = {}
    for (const key of Object.keys(defaults))
      out[key] = src[key] !== undefined ? src[key] === true : defaults[key]
    return out
  }

  function setPref(key, value) {
    const next = Object.assign({}, root.prefs)
    if (key === "view") {
      if (!["icons", "list", "details"].includes(String(value))) return false
      next.view = String(value)
    } else if (key === "sortKey") {
      if (!["name", "size", "modified", "type"].includes(String(value))) return false
      next.sortKey = String(value)
    } else if (key === "sortDescending" || key === "showHidden" || key === "preview"
      || key === "bookmarksOpen" || key === "hiddenLast"
      || key === "foldersFirst" || key === "showHiddenDevices") {
      next[key] = value === true
    } else if (key === "sidebarWidth") {
      if (value === null || value === undefined || typeof value === "boolean") return false
      const width = Number(value)
      if (!Number.isFinite(width)) return false
      next.sidebarWidth = Math.max(140, Math.min(360, Math.round(width)))
    } else if (key === "zoom") {
      if (value === null || value === undefined || typeof value === "boolean") return false
      const zoom = Number(value)
      if (!Number.isFinite(zoom)) return false
      next.zoom = Math.max(-3, Math.min(6, Math.round(zoom)))
    } else if (key === "columns") {
      if (value === null || typeof value !== "object") return false
      const base = root.prefs.columns
      const read = (entry, fallback) => {
        if (entry === null || entry === undefined || typeof entry === "boolean")
          return fallback
        const n = Number(entry)
        return Number.isFinite(n) ? Math.max(64, Math.min(320, Math.round(n))) : fallback
      }
      next.columns = {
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
      next.columnVisible = root._normalizeColumnVisible(value)
    } else if (key === "lastDirs") {
      if (value === null || typeof value !== "object") return false
      const dirs = {}
      for (const name of Object.keys(value)) {
        if (name === "__proto__" || name === "constructor" || name === "prototype") continue
        if (typeof value[name] === "string" && value[name] !== "") dirs[name] = value[name]
      }
      next.lastDirs = dirs
    } else if (key === "hiddenDevices") {
      if (!root._isListLike(value)) return false
      next.hiddenDevices = root._stringList(value)
    } else if (key === "deviceOrder") {
      if (!root._isListLike(value)) return false
      next.deviceOrder = root._stringList(value)
    } else return false
    root.prefs = next
    root._flushPrefs()
    return true
  }

  function _flushPrefs() {
    if (!root._prefsLoaded) return
    prefsFile.setText(JSON.stringify(root.prefs) + "\n")
  }

  property VbFileView _prefsFile: VbFileView {
    id: prefsFile
    printErrors: false
    preload: false
    atomicWrites: true
    onLoaded: {
      try {
        root.prefs = root._normalizePrefs(JSON.parse(String(prefsFile.text() ?? "")))
      } catch (e) {
        root.prefs = root._normalizePrefs(null)
      }
      root._prefsLoaded = true
      root._prefsMissing = false
    }
    onLoadFailed: {
      root._prefsMissing = true
      root._maybeSeedPrefs()
    }
  }

  // One-time seed from the shell picker section, only when this
  // service's own file does not exist yet and the shell file was read.
  function _maybeSeedPrefs() {
    if (root._seedChecked || !root._prefsMissing) return
    root._seedChecked = true
    root._prefsLoaded = true
    root._flushPrefs()
  }

  property VbFileView _networksFile: VbFileView {
    id: networksFile
    printErrors: false
    preload: false
    watchChanges: true
    onLoaded: root._networksLanded(true)
    onLoadFailed: root._networksLanded(false)
    onFileChanged: {
      networksFile.reload()
      networksFile.text()
    }
  }

  function _networksLanded(ok) {
    let doc = null
    if (ok) {
      try { doc = JSON.parse(String(networksFile.text() ?? "")) } catch (e) { doc = null }
    }
    const rootDoc = doc && typeof doc === "object" ? doc : {}
    const fm = rootDoc.fileManager && typeof rootDoc.fileManager === "object"
      ? rootDoc.fileManager : {}
    const networks = Array.isArray(fm.networks) ? fm.networks : []
    root.savedNetworks = networks
    // Seed prefs once from the shell section when our file is absent.
    if (root._prefsMissing && !root._seedChecked) {
      const seed = rootDoc.filePicker && typeof rootDoc.filePicker === "object"
        ? rootDoc.filePicker : null
      if (seed !== null) root.prefs = root._normalizePrefs(seed)
      root._maybeSeedPrefs()
    }
  }

  // Navigation notes its directory, but only when it changes.
  function noteDirectory(dir) {
    const req = root.current
    if (req === null || (req.source !== "internal" && req.source !== "portal")) return
    const caller = String(req.caller ?? "").trim().slice(0, 200)
    if (caller === "" || /[\u0000-\u001f\u007f]/.test(caller)) return
    const p = FilePickerModel.normalizePath(dir)
    if (p === "" || p === root.prefs.lastDirs[caller]) return
    const next = Object.assign({}, root.prefs.lastDirs)
    next[caller] = p
    root.setPref("lastDirs", next)
  }

  // ---------------------------------------------------------------- requests

  // QVariantList values crossing from C++ (the present bridge signal
  // and the test driver alike) arrive in QML as indexable sequences
  // with a length, not as JS arrays: Array.isArray rejects them and
  // String comma-joins them. Copy any such sequence into a real
  // array here, at the one seam every portal request and settlement
  // crosses; plain JS arrays (backend JSON, window-built lists) pass
  // through unchanged.
  function _asArray(value) {
    if (Array.isArray(value)) return value
    if (value === null || value === undefined || typeof value === "string"
        || typeof value.length !== "number") return []
    const out = []
    for (let i = 0; i < value.length; i++) out.push(value[i])
    return out
  }

  function _saveName(filters) {
    const list = Array.isArray(filters) ? filters : []
    for (let i = 0; i < list.length; i++) {
      const globs = Array.isArray(list[i]?.globs) ? list[i].globs : []
      for (let g = 0; g < globs.length; g++) {
        const match = /^\*\.([A-Za-z0-9]{1,8})$/.exec(String(globs[g]))
        if (match !== null) return "Untitled." + match[1]
      }
    }
    return "Untitled"
  }

  // Portal entry point called by the C++ service (in-process).
  // `msg` is the typed PickerRequest shape (or the probe's plain JS
  // object with the same fields). Returns false only for an unusable
  // method; queueing is internal and bounded.
  function present(msg) {
    const record = root._portalRecord(msg ?? {})
    if (record === null) {
      root._settleDirect(Number(msg?.id ?? 0), 2, [], [], {}, -1, true)
      return false
    }
    if (root._queue.length >= 32) {
      root._settleDirect(record.portalId, 2, [], [], {}, -1, true)
      return false
    }
    root._queue = root._queue.concat([record])
    root._presentNext()
    return true
  }

  function _portalRecord(msg) {
    const method = String(msg.method ?? "")
    let mode = "open"
    if (method === "SaveFile") mode = "save"
    else if (method === "SaveFiles") mode = "savefiles"
    else if (method === "OpenFile") mode = msg.directory === true ? "folder" : "open"
    else return null
    const currentFile = FilePickerModel.normalizePath(String(msg.currentFile ?? ""))
    let dir = FilePickerModel.normalizePath(String(msg.currentFolder ?? ""))
    let name = FilePickerModel.cleanName(String(msg.currentName ?? ""))
    if (dir === "" && currentFile !== "") {
      dir = FilePickerModel.parentPath(currentFile)
      if (name === "") name = FilePickerModel.basename(currentFile)
    }
    if (dir === "") {
      const remembered = root.prefs.lastDirs[String(msg.appId ?? "")]
      const rp = FilePickerModel.normalizePath(String(remembered ?? ""))
      dir = rp !== "" ? rp : root.home
    }
    const filters = root._asArray(msg.filters)
    const portalFilters = filters.map(function(f) {
      return {
        name: String(f?.name ?? ""),
        patterns: root._asArray(f?.patterns).map(function(p) {
          return { type: Number(p?.type) === 1 ? 1 : 0, pattern: String(p?.pattern ?? "") }
        })
      }
    })
    const filterIndex = Number(msg.currentFilterIndex)
    return {
      mode: mode,
      title: String(msg.title ?? "").trim().slice(0, 120)
        || (mode === "save" ? "Save File" : mode === "folder" || mode === "savefiles"
          ? "Select Folder" : "Open File"),
      acceptLabel: String(msg.acceptLabel ?? ""),
      multiple: mode === "open" && msg.multiple === true,
      filters: portalFilters,
      portalFilters: portalFilters,
      filterIndex: Number.isFinite(filterIndex) && filterIndex >= 0 ? filterIndex : 0,
      choices: root._asArray(msg.choices).map(function(c) {
        return {
          id: String(c?.id ?? ""),
          label: String(c?.label ?? ""),
          selected: String(c?.selected ?? ""),
          options: root._asArray(c?.options).map(function(o) {
            return { id: String(o?.id ?? ""), label: String(o?.label ?? "") }
          })
        }
      }),
      saveFiles: root._asArray(msg.files).map(function(f) { return String(f ?? "") }),
      modal: msg.modal !== false,
      parentWindow: String(msg.parentWindow ?? ""),
      appId: String(msg.appId ?? ""),
      path: dir,
      dir: dir,
      name: mode === "save" ? (name !== "" ? name : root._saveName(
        portalFilters.map(function(f) {
          return { globs: f.patterns.filter(function(p) { return p.type === 0 }).map(function(p) { return p.pattern }) }
        }))) : "",
      minSize: null,
      maxSize: null,
      source: "portal",
      caller: String(msg.appId ?? ""),
      portalId: Number(msg.id)
    }
  }

  function _presentNext() {
    if (root.current !== null || root._queue.length === 0) return
    const record = root._queue[0]
    root._queue = root._queue.slice(1)
    // The record is already normalized for the window; adopt it
    // through the same start resolution internal requests used,
    // keeping portal fields.
    const normalized = FilePickerModel.normalizeOptions({
      mode: record.mode === "savefiles" ? "folder" : record.mode,
      title: record.title,
      multiple: record.multiple,
      path: record.path,
      name: record.name
    })
    Object.assign(normalized, {
      mode: record.mode,
      acceptLabel: record.acceptLabel,
      portalFilters: record.portalFilters,
      filters: record.portalFilters.length > 0 ? record.portalFilters
        : [FilePickerModel.allFilesFilter()],
      choices: record.choices,
      saveFiles: record.saveFiles,
      modal: record.modal,
      parentWindow: record.parentWindow,
      appId: record.appId,
      portalId: record.portalId
    })
    normalized.filterIndex = Math.min(record.filterIndex,
      Math.max(0, normalized.filters.length - 1))
    normalized.id = ++root._nextId
    normalized.source = "portal"
    normalized.caller = record.caller
    normalized.dir = record.dir
    root.current = normalized
    root.visible = true
  }

  function _putChoiceMap(result, choices) {
    if (choices === null || choices === undefined || typeof choices !== "object") return
    for (const id of Object.keys(choices))
      result.addChoice(String(id), String(choices[id] ?? ""))
  }

  function _settleDirect(id, response, uris, pathKeys, choices, filterIndex, writable) {
    root.settled(id, response, uris, pathKeys, choices, filterIndex, writable)
    if (root.session === null) return
    const result = root.session.newResult()
    result.response = Number(response)
    result.uris = root._asArray(uris)
    result.pathKeys = root._asArray(pathKeys)
    root._putChoiceMap(result, choices)
    result.filterIndex = Number(filterIndex)
    result.writable = writable !== false
    root.session.settle(result)
  }

  // The window's settlement entry point. `meta` carries parallel raw
  // path keys for non-UTF-8 names, the portal choice selections, the
  // chosen filter index and the writable flag.
  function finish(paths, meta) {
    const req = root.current
    if (req === null) return false
    // A single path string keeps the old [paths] behaviour; a
    // sequence (C++ QVariantList) copies element-wise, never joins.
    const converted = root._asArray(paths)
    const list = converted.length > 0 ? converted
      : (paths !== null && typeof paths === "object" ? converted : [paths])
    const clean = []
    const cleanKeys = []
    const keys = root._asArray(meta?.pathKeys)
    for (let i = 0; i < list.length; i++) {
      const p = FilePickerModel.normalizePath(list[i])
      if (p === "" || p.includes("\0")) continue
      if (!clean.includes(p)) {
        clean.push(p)
        cleanKeys.push(String(keys[i] ?? ""))
      }
      if (req.multiple !== true) break
    }
    if (clean.length === 0) return false
    if (req.mode === "save" || req.mode === "folder" || req.mode === "savefiles") {
      clean.length = 1
      cleanKeys.length = Math.min(cleanKeys.length, 1)
    }
    root.current = null
    root.visible = false
    root.accepted(req.id, clean)
    root._settleDirect(req.portalId, 0, clean, cleanKeys,
      meta?.choices ?? {}, meta?.filterIndex ?? -1, meta?.writable !== false)
    root._presentNext()
    return true
  }

  function dismiss() {
    const req = root.current
    if (req === null) {
      root.visible = false
      return false
    }
    root.current = null
    root.visible = false
    root.dismissed(req.id)
    root._settleDirect(req.portalId, 1, [], [], {}, -1, true)
    root._presentNext()
    return true
  }

  // Window-close and stale-dismiss edge: dismissIf only settles the
  // visit it names, so a stale dismiss for a superseded request is inert.
  function dismissIf(portalId) {
    const req = root.current
    if (req === null || Number(req.portalId) !== Number(portalId)) return false
    return root.dismiss()
  }
}
