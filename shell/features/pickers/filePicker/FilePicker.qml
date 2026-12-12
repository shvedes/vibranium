pragma Singleton
pragma ComponentBehavior: Bound

// Shared file picker. One resident service owns the request lifecycle, the
// persisted view preferences and the GTK bookmark list; the window is a
// separate holder loaded by FilePickerHost on first demand. Internal apps ask
// through `ask()` and listen to `accepted`/`dismissed`; scripts and any other
// process use the `filePicker` IPC target, whose `pick` verb keeps answering
// `{pending:true}` until the visit settles, exactly like the region picker's
// public slot. External applications arrive through the native portal
// backend (vb-file-picker-portal): it connects to this service over a
// private Unix socket and each presented request joins the same lifecycle.
//
// One request is presented at a time. A second `ask()` while the window is
// up gets id 0 instead of replacing a selection the user is making; portal
// requests queue FIFO behind the presented one and are never dropped by a
// newer arrival.
import QtQml
import QtCore
import Quickshell
import Quickshell.Io
import qs.common
import "FilePickerModel.js" as Model
import "../../../common/text/IpcCatalog.js" as Catalog
import "../../../common/text/IpcProtocol.js" as Protocol

Singleton {
  id: root

  readonly property string tag: "filePicker"

  // Section name in $VIBRANIUM_STATE/shell.json. The window only changes the
  // user-owned presentation fields; the service is the one writer.
  readonly property string stateSection: "filePicker"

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
    zoom: 0,
    // Details-view column widths, aligned with the File Manager's defaults.
    columns: ({ size: 84, type: 140, path: 220, modified: 150,
      permissions: 110, octal: 74, owner: 110, group: 110, created: 150 }),
    columnVisible: ({ size: true, type: true, path: true, modified: true,
      permissions: false, octal: false, owner: false, group: false, created: false }),
    lastDirs: ({})
  })

  // Request currently on screen: null when closed. The record is normalized
  // once here, so the window never re-parses raw caller input.
  property var current: null
  property bool visible: false
  readonly property bool isOpen: root.visible && root.current !== null
  readonly property bool busy: root.current !== null || root._portalQueue.length > 0

  // Portal bridge state. `_portalQueue` holds normalized portal records
  // waiting for presentation, in arrival order.
  property var _portalQueue: []
  property bool _portalConnected: false
  readonly property string portalSocketPath: {
    const override = String(Quickshell.env("VB_FILE_PICKER_PORTAL_SOCKET") ?? "")
    if (override !== "") return override
    if (Paths.vibraniumRuntime !== "") return Paths.vibraniumRuntime + "/file-picker-portal.sock"
    const runtime = String(StandardPaths.writableLocation(StandardPaths.RuntimeLocation)).replace(/^file:\/\//, "")
    return runtime + "/vibranium/file-picker-portal.sock"
  }

  // GTK bookmarks. GTK3 and GTK4 keep separate files on some systems, so the
  // sidebar merges both rather than showing an empty list when the desktop
  // writes only the newer one. Remote entries are preserved verbatim; local
  // entries are what the sidebar shows.
  readonly property string bookmarkPath: Paths.configHome + "/gtk-3.0/bookmarks"
  readonly property string bookmarkPath4: Paths.configHome + "/gtk-4.0/bookmarks"
  property var bookmarks: []
  property bool bookmarksReady: false
  property bool _bookmark3Done: false
  property bool _bookmark4Done: false
  property string _bookmark3Text: ""
  property string _bookmark4Text: ""

  property int _nextId: 0
  property var _ipcResult: null
  property bool _bookmarkDirReady: false
  property bool _bookmark4Exists: false
  // Empty text is a real write (removing the last bookmark). A separate flag
  // carries "pending" because the old empty-string sentinel silently skipped
  // that clear and the deleted entry reappeared on the next read.
  property bool _bookmarkPending: false
  property bool _pendingBookmark4: false
  property string _pendingBookmarkText: ""
  property string _pendingBookmark4Text: ""
  property string _lastSelection: ""

  // In-process consumers connect to these. `accepted` carries the settled
  // absolute paths; `dismissed` means the visit was cancelled, including a
  // window close and a session teardown.
  signal accepted(int id, var paths)
  signal dismissed(int id)

  Component.onCompleted: {
    const saved = ShellState.section(root.stateSection)
    root.prefs = root._normalizePrefs(saved)
    // With preload false, FileView.text() triggers the first read and also
    // reports a missing file through loadFailed; preload true would leave a
    // missing path pending forever. Seed both readers so either file can be
    // absent without stranding the bookmark list.
    bookmarkReader.path = root.bookmarkPath
    bookmarkReader.text()
    bookmarkReader4.path = root.bookmarkPath4
    bookmarkReader4.text()
    bookmarkWriter.path = root.bookmarkPath
    Registry.offer(root.tag, {
      title: "File picker",
      description: "Choose files, folders and save locations",
      verbNames: Catalog.topLevelVerbs(root.tag)
    })
    IpcRouter.register(root.tag, root, {
      "filePicker.open": function (a) { return root._ipcOpen(a.OPTIONS) },
      "filePicker.close": function () { return root._ipcClose() },
      "filePicker.toggle": function () { return root._ipcToggle() },
      "filePicker.pick": function (a) { return root._ipcPick(a.OPTIONS) },
      "filePicker.cancel": function () { return root._ipcCancel() },
      "filePicker.status": function () { return root._ipcStatus() },
      "filePicker.ping": function () { return Protocol.ok("pong") }
    })
  }

  Component.onDestruction: {
    root.current = null
    root.visible = false
    IpcRouter.unregister(root.tag, root)
    Registry.unregister(root.tag)
  }

  // ---------------------------------------------------------------- prefs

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
      // The Tree view mode was removed; a persisted `tree` preference from an
      // older shell simply falls back to the stored conventional view above.
      bookmarksOpen: s.bookmarksOpen !== false,
      sidebarWidth: Number.isFinite(width) ? Math.max(140, Math.min(360, Math.round(width))) : 202,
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
      || key === "foldersFirst") {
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
    } else return false
    root.prefs = next
    const patch = {}
    patch[key] = next[key]
    ShellState.updateSection(root.stateSection, patch)
    return true
  }

  // Navigation notes its directory, but only when it changes. One visit that
  // steps through ten folders writes ten small debounced state updates; a
  // re-click on the same place writes nothing.
  function noteDirectory(dir) {
    const req = root.current
    if (req === null || (req.source !== "internal" && req.source !== "portal")) return
    const caller = String(req.caller ?? "").trim().slice(0, 200)
    if (caller === "" || /[\u0000-\u001f\u007f]/.test(caller)) return
    const p = Model.normalizePath(dir)
    if (p === "" || p === root.prefs.lastDirs[caller]) return
    const next = Object.assign({}, root.prefs.lastDirs)
    next[caller] = p
    root.setPref("lastDirs", next)
  }

  // ---------------------------------------------------------------- requests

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

  function _begin(options, source, caller) {
    // A result nobody read belongs to the visit before this one. Starting a new
    // visit retires it, so a later `pick` cannot mistake it for this answer.
    root._ipcResult = null
    const normalized = Model.normalizeOptions(options)
    const key = source === "internal" ? String(caller ?? "internal") : ""
    const remembered = key !== "" ? root.prefs.lastDirs[key] : ""
    const fallback = remembered !== undefined && remembered !== "" ? remembered : Paths.home
    const start = Model.resolveStart(normalized, fallback, Paths.home)
    normalized.id = ++root._nextId
    normalized.source = source
    normalized.caller = key
    normalized.dir = start.dir
    normalized.name = start.name !== "" ? start.name
      : normalized.mode === "save" ? root._saveName(normalized.filters) : ""
    normalized.filterIndex = 0
    if (normalized.portalId === undefined) normalized.portalId = 0
    if (normalized.acceptLabel === undefined) normalized.acceptLabel = ""
    if (normalized.choices === undefined) normalized.choices = []
    if (normalized.portalFilters === undefined) normalized.portalFilters = null
    if (normalized.saveFiles === undefined) normalized.saveFiles = []
    if (normalized.modal === undefined) normalized.modal = true
    if (normalized.parentWindow === undefined) normalized.parentWindow = ""
    root.current = normalized
    root.visible = true
    return normalized.id
  }

  // In-process entry point. Returns 0 when a request is already up (or a
  // portal request is queued ahead of it), so a caller that ignores the
  // return value cannot silently replace the visit.
  function ask(options, caller) {
    if (root.busy) return 0
    return root._begin(options, "internal", String(caller ?? "internal"))
  }

  function close() {
    if (root.current !== null) return root.dismiss()
    root.visible = false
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
    if (req.source === "ipc") root._ipcResult = { ok: false, at: Date.now() }
    if (req.source === "portal") root._portalResult(req.portalId, 1, {})
    root.dismissed(req.id)
    root._presentPortalNext()
    return true
  }

  function _quotePath(path) {
    return "'" + String(path).replace(/'/g, "'\\''") + "'"
  }

  // `meta` is the window's settlement detail: parallel raw path keys for
  // non-UTF-8 names, the portal choice selections, the chosen filter index
  // and the writable flag. Internal callers that finish with plain paths
  // (and the test probes) keep working unchanged.
  function finish(paths, meta) {
    const req = root.current
    if (req === null) return false
    const list = Array.isArray(paths) ? paths : [paths]
    const clean = []
    const cleanKeys = []
    const keys = meta && Array.isArray(meta.pathKeys) ? meta.pathKeys : []
    for (let i = 0; i < list.length; i++) {
      const p = Model.normalizePath(list[i])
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
    root._lastSelection = clean[0] ?? ""
    if (req.source === "portal") {
      root._portalResult(req.portalId, 0, {
        uris: clean,
        pathKeys: cleanKeys,
        choices: meta?.choices ?? {},
        currentFilterIndex: meta?.filterIndex ?? -1,
        writable: meta?.writable !== false
      })
    }
    if (req.source === "ipc") {
      // The IPC surface is a shell-facing one: quote every path so a caller's
      // command substitution cannot word-split names with spaces.
      root._ipcResult = {
        ok: true,
        paths: clean.map(function(p) { return root._quotePath(p) }),
        at: Date.now()
      }
    }
    root.accepted(req.id, clean)
    root._presentPortalNext()
    return true
  }

  function pendingId() { return root.current === null ? 0 : root.current.id }

  // ---------------------------------------------------------------- portal bridge

  // The native backend presents one request at a time and queues the rest
  // itself; this queue covers the window being busy with an internal visit
  // when a portal request arrives, so neither side needs a retry rule.
  function _portalLine(line) {
    let msg = null
    try {
      msg = JSON.parse(String(line ?? ""))
    } catch (error) {
      return
    }
    if (msg === null || typeof msg !== "object") return
    if (msg.type === "cancel") {
      const req = root.current
      if (req !== null && req.source === "portal" && Number(req.portalId) === Number(msg.id))
        root.dismiss()
      return
    }
    if (msg.type === "sync") {
      const req = root.current
      if (req !== null && req.source === "portal"
          && Number(req.portalId) !== Number(msg.presented))
        root.dismiss()
      return
    }
    if (msg.type !== "request") return
    // A reconnecting backend re-presents the live request; the visit is
    // already on screen in this shell, so a duplicate delivery is a no-op.
    const live = root.current
    if (live !== null && live.source === "portal" && Number(live.portalId) === Number(msg.id))
      return
    const record = root._portalRecord(msg)
    if (record === null) {
      root._portalResult(msg.id, 2, {})
      return
    }
    if (root._portalQueue.length >= 8) {
      // Deterministic overload answer instead of an unbounded wait.
      root._portalResult(msg.id, 2, {})
      return
    }
    root._portalQueue = root._portalQueue.concat([record])
    root._presentPortalNext()
  }

  function _portalRecord(msg) {
    const method = String(msg.method ?? "")
    let mode = "open"
    if (method === "SaveFile") mode = "save"
    else if (method === "SaveFiles") mode = "savefiles"
    else if (method === "OpenFile") mode = msg.directory === true ? "folder" : "open"
    else return null
    const currentFile = Model.normalizePath(String(msg.currentFile ?? ""))
    let dir = Model.normalizePath(String(msg.currentFolder ?? ""))
    let name = Model.cleanName(String(msg.currentName ?? ""))
    if (dir === "" && currentFile !== "") {
      dir = Model.parentPath(currentFile)
      if (name === "") name = Model.basename(currentFile)
    }
    if (dir === "") {
      const remembered = root.prefs.lastDirs[String(msg.appId ?? "")]
      const rp = Model.normalizePath(String(remembered ?? ""))
      dir = rp !== "" ? rp : Paths.home
    }
    const filters = Array.isArray(msg.filters) ? msg.filters : []
    const portalFilters = filters.map(function(f) {
      return {
        name: String(f?.name ?? ""),
        patterns: (Array.isArray(f?.patterns) ? f.patterns : []).map(function(p) {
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
      choices: Array.isArray(msg.choices) ? msg.choices : [],
      saveFiles: Array.isArray(msg.files) ? msg.files.map(function(f) { return String(f ?? "") }) : [],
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

  function _presentPortalNext() {
    if (root.current !== null || root._portalQueue.length === 0) return
    const record = root._portalQueue[0]
    root._portalQueue = root._portalQueue.slice(1)
    // The record is already normalized for the window; adopt it through the
    // same start resolution internal requests use, keeping portal fields.
    const normalized = Model.normalizeOptions({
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
        : [Model.allFilesFilter()],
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
    root._ipcResult = null
    root.current = normalized
    root.visible = true
  }

  function _portalResult(id, response, extra) {
    if (!root._portalConnected) return
    const msg = Object.assign({ type: "result", id: Number(id), response: response }, extra ?? {})
    portalSocket.write(JSON.stringify(msg) + "\n")
    portalSocket.flush()
  }

  function _portalDisconnected() {
    root._portalConnected = false
    // Keep the presented visit and the queue alive across a reconnect:
    // the backend re-presents the live request (deduped above) or tells
    // us via sync that it already completed theirs while we were away.
    // Only the backend's handshake budget expiring retires the visit,
    // and that arrives as a sync on the next hello.
    portalRetryTimer.restart()
  }

  property Socket _portalSocket: Socket {
    id: portalSocket

    path: root.portalSocketPath
    connected: true
    parser: SplitParser {
      onRead: (line) => root._portalLine(line)
    }
    onConnectedChanged: {
      if (connected) {
        root._portalConnected = true
        root._portalRetryDelay = 1000
        portalRetryTimer.stop()
        write(JSON.stringify({ type: "hello", protocol: 1 }) + "\n")
        flush()
      } else if (root._portalConnected) {
        root._portalDisconnected()
      } else {
        portalRetryTimer.restart()
      }
    }
    onError: (error) => {
      if (!connected) portalRetryTimer.restart()
    }
  }

  // Reconnect pacing only: the backend process is D-Bus activated by the
  // next portal call, and this timer is how the shell notices it is back.
  // The delay backs off (1 s to a 2 s cap, reset on connect): a failed
  // connect to a nonexistent socket is effectively free, and a short cap
  // keeps first-use latency at ~1 s worst case instead of letting the
  // backoff itself become the portal's opening delay. Once connected the
  // backend stays resident while the shell is (see PortalService), so
  // this loop only ever runs before the first portal call of a session.
  property int _portalRetryDelay: 1000
  property Timer _portalRetryTimer: Timer {
    id: portalRetryTimer
    interval: root._portalRetryDelay
    repeat: true
    onTriggered: {
      if (portalSocket.connected) {
        stop()
        return
      }
      root._portalRetryDelay = Math.min(2000, root._portalRetryDelay * 2)
      portalSocket.connected = false
      Qt.callLater(function() { portalSocket.connected = true })
    }
  }

  // ---------------------------------------------------------------- IPC

  function _parse(raw) {
    return Model.requestFromJson(raw, Paths.home)
  }

  function _takeResult() {
    const result = root._ipcResult
    if (result === null) return null
    root._ipcResult = null
    if (Date.now() - Number(result.at ?? 0) > 300000) return null
    return result
  }

  function _ipcOpen(raw) {
    const parsed = root._parse(raw)
    if (parsed.error) return Protocol.error("invalid-argument", parsed.error)
    if (root.busy) return Protocol.error("busy", "the file picker is already open")
    const id = root._begin(parsed.options, "standalone")
    return Protocol.ok({ id: id, pending: true }, { kind: "record" })
  }

  function _ipcPick(raw) {
    const prior = root._takeResult()
    if (prior !== null) {
      if (prior.ok === true) return Protocol.ok(prior.paths, { kind: "lines" })
      return Protocol.error("cancelled", "the selection was discarded")
    }
    if (root.busy) {
      if (root.current !== null && root.current.source === "ipc") {
        return Protocol.ok({ id: root.current.id, pending: true }, { kind: "record" })
      }
      return Protocol.error("busy", "another picker request is open")
    }
    const parsed = root._parse(raw)
    if (parsed.error) return Protocol.error("invalid-argument", parsed.error)
    const id = root._begin(parsed.options, "ipc")
    return Protocol.ok({ id: id, pending: true }, { kind: "record" })
  }

  function _ipcClose() {
    root.close()
    return Protocol.ok(undefined)
  }

  function _ipcToggle() {
    if (root.visible || root.current !== null) {
      root.close()
      return Protocol.ok({ open: false }, { kind: "record" })
    }
    const parsed = root._parse("")
    root._begin(parsed.options, "standalone")
    return Protocol.ok({ open: true }, { kind: "record" })
  }

  function _ipcCancel() {
    const had = root.current !== null
    root.dismiss()
    // A cancelled visit must not leave an answer for the next pick to consume.
    root._ipcResult = null
    return Protocol.ok({ cancelled: had }, { kind: "record" })
  }

  function _ipcStatus() {
    const req = root.current
    return Protocol.ok({
      open: root.visible,
      pending: req !== null,
      id: req === null ? 0 : req.id,
      mode: req === null ? "" : req.mode,
      title: req === null ? "" : req.title,
      source: req === null ? "" : req.source,
      lastSelection: root._lastSelection
    }, { kind: "record" })
  }

  // ---------------------------------------------------------------- bookmarks

  property FileView _bookmarkReader: FileView {
    id: bookmarkReader
    printErrors: false
    preload: false
    watchChanges: true
    onLoaded: root._bookmarkSource("3", true)
    onLoadFailed: root._bookmarkSource("3", false)
    onFileChanged: {
      bookmarkReader.reload()
      bookmarkReader.text()
    }
  }

  property FileView _bookmarkReader4: FileView {
    id: bookmarkReader4
    printErrors: false
    preload: false
    watchChanges: true
    onLoaded: root._bookmarkSource("4", true)
    onLoadFailed: root._bookmarkSource("4", false)
    onFileChanged: {
      bookmarkReader4.reload()
      bookmarkReader4.text()
    }
  }

  property FileView _bookmarkWriter: FileView {
    id: bookmarkWriter
    printErrors: false
    preload: false
    atomicWrites: true
  }

  // GTK4 is optional, but when its file exists it must receive the same
  // removal: writing only GTK3 left the deleted entry in GTK4, where the next
  // merge (or restart) resurrected it.
  property FileView _bookmarkWriter4: FileView {
    id: bookmarkWriter4
    printErrors: false
    preload: false
    atomicWrites: true
  }

  property Process _bookmarkDir: Process {
    id: bookmarkDir
    command: ["mkdir", "-p", Paths.configHome + "/gtk-3.0"]
    onExited: {
      root._bookmarkDirReady = true
      if (root._bookmarkPending) root._flushBookmarks()
    }
  }

  function _bookmarkSource(which, ok) {
    const text = ok ? String(which === "4" ? bookmarkReader4.text() : bookmarkReader.text()) : ""
    if (which === "4") {
      root._bookmark4Text = text
      root._bookmark4Done = true
      root._bookmark4Exists = ok
    } else {
      root._bookmark3Text = text
      root._bookmark3Done = true
    }
    root._readBookmarks()
  }

  function _readBookmarks() {
    // text() makes even a missing file report completion, so both sources
    // always settle. Publishing after only one source lets an add/remove write
    // a merged list before the other file is read, dropping its entries.
    if (!root._bookmark3Done || !root._bookmark4Done) return
    const raw = (root._bookmark3Done ? root._bookmark3Text : "")
      + "\n" + (root._bookmark4Done ? root._bookmark4Text : "")
        root.bookmarks = Model.parseBookmarks(raw)
    root.bookmarksReady = true
  }

  function _writeBookmarks(text) {
    root._pendingBookmarkText = text
    // Snapshot the GTK4 decision at write time. If that file appears before
    // the queued flush, an empty snapshot must not overwrite it.
    root._pendingBookmark4 = root._bookmark4Exists
    root._pendingBookmark4Text = root._pendingBookmark4 ? text : ""
    root._bookmarkPending = true
    if (!root._bookmarkDirReady) {
      if (!bookmarkDir.running) bookmarkDir.running = true
      return
    }
    root._flushBookmarks()
  }

  function _flushBookmarks() {
    if (!root._bookmarkPending) return
    root._bookmarkPending = false
    const text = root._pendingBookmarkText
    const text4 = root._pendingBookmark4Text
    const write4 = root._pendingBookmark4
    root._pendingBookmarkText = ""
    root._pendingBookmark4Text = ""
    root._pendingBookmark4 = false
    bookmarkWriter.path = root.bookmarkPath
    bookmarkWriter.setText(text)
    if (write4) {
      bookmarkWriter4.path = root.bookmarkPath4
      bookmarkWriter4.setText(text4)
    }
  }

  function isBookmarked(path) {
    const p = Model.normalizePath(path)
    if (p === "") return false
    for (let i = 0; i < root.bookmarks.length; i++) {
      if (root.bookmarks[i].local === true && root.bookmarks[i].path === p) return true
    }
    return false
  }

  function addBookmark(path, label, insertAt) {
    if (!root.bookmarksReady) return false
    const entry = Model.bookmarkFor(path, label)
    if (entry === null || root.isBookmarked(entry.path)) return false
    const next = root.bookmarks.slice()
    const at = Number(insertAt)
    if (Number.isFinite(at) && at >= 0 && at < next.length)
      next.splice(Math.floor(at), 0, entry)
    else
      next.push(entry)
    root.bookmarks = next
    root._writeBookmarks(Model.serializeBookmarks(next))
    return true
  }

  // Rewrite one local bookmark in place. The path and its display name can
  // change together, but the edited row may not collide with another
  // bookmark. An empty label is filled with the new folder's name by
  // bookmarkFor, which is also what the sidebar shows for a label-less line.
  function updateBookmark(oldPath, path, label) {
    if (!root.bookmarksReady) return false
    const from = Model.normalizePath(oldPath)
    const entry = Model.bookmarkFor(path, label)
    if (from === "" || entry === null) return false
    let at = -1
    for (let i = 0; i < root.bookmarks.length; i++) {
      const row = root.bookmarks[i]
      if (row.local === true && row.path === from) {
        at = i
        break
      }
    }
    if (at < 0) return false
    for (let i = 0; i < root.bookmarks.length; i++) {
      const row = root.bookmarks[i]
      if (i !== at && row.local === true && row.path === entry.path) return false
    }
    const next = root.bookmarks.slice()
    next[at] = entry
    root.bookmarks = next
    root._writeBookmarks(Model.serializeBookmarks(next))
    return true
  }

  // Reorder inside the existing GTK bookmark list. Indexes are positions in
  // the full bookmark array; the file manager maps its visible folder-only
  // rows to them before calling this. The new order is written immediately
  // so a crash or restart does not restore the old one.
  function moveBookmark(from, to) {
    if (!root.bookmarksReady) return false
    const start = Math.floor(Number(from))
    const end = Math.floor(Number(to))
    if (!Number.isFinite(start) || !Number.isFinite(end)
        || start < 0 || end < 0
        || start >= root.bookmarks.length || end >= root.bookmarks.length
        || start === end)
      return false
    const next = root.bookmarks.slice()
    const moved = next.splice(start, 1)[0]
    next.splice(end, 0, moved)
    root.bookmarks = next
    root._writeBookmarks(Model.serializeBookmarks(next))
    return true
  }

  function removeBookmark(path) {
    if (!root.bookmarksReady) return false
    const p = Model.normalizePath(path)
    if (p === "") return false
    let found = false
    const next = []
    for (let i = 0; i < root.bookmarks.length; i++) {
      const row = root.bookmarks[i]
      if (row.local === true && row.path === p) {
        found = true
        continue
      }
      next.push(row)
    }
    if (!found) return false
    root.bookmarks = next
    root._writeBookmarks(Model.serializeBookmarks(next))
    return true
  }

}
