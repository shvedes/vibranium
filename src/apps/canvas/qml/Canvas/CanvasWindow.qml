pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Io 1.0
import Vibranium.Host 1.0
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri
import "CanvasModel.js" as Model
import "lib/CanvasTheme.js" as CanvasTheme
import "../Vibranium/Common/Core/theme/Appearance.js" as Appearance

// A Canvas window. Each tab is one plain Canvas file; the root is a holder
// rather than the window itself:
// a Window created inside a QQuickItem becomes a rendered surface inside that
// item instead of a native toplevel, so the Window is a property of this plain
// QtObject and the controller loads this file the same way the media player
// loads its window.
QtObject {
  id: root

  property Window window: win
  property var controller: null
  property bool _presented: false

  // Whether the controller currently presents this holder (a holder
  // built without a controller maps on its own, for probes).
  readonly property bool _appVisible: root.controller === null
    || (root.controller.appVisible === true && root.controller.window === root)

  // The Qt screen carrying a host screen's name, or null (the
  // compositor's own choice then stands).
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

  property list<DocumentTab> tabs: []
  property DocumentTab activeTab: emptyTab
  readonly property string activeTabId: activeTab.tabId
  readonly property var doc: activeTab.doc
  readonly property string currentPath: activeTab.path
  readonly property bool dirty: activeTab.dirty
  readonly property var selection: activeTab.selection
  readonly property string _savedText: activeTab.savedText
  readonly property var _undo: activeTab.undo
  readonly property var _redo: activeTab.redo
  readonly property var _editBase: activeTab.editBase
  property int revision: 0
  property string tool: "select"
  property string geo: "rectangle"
  property bool toolLocked: false
  property var defaults: ({
    color: "black", fill: "none", dash: "solid", size: "m",
    font: "draw", opacity: 1, textAlign: "start",
    align: "middle", valign: "middle"
  })
  property int styleRevision: 0

  property real camX: 0
  property real camY: 0
  property real zoom: 1
  property real viewWidth: 1
  property real viewHeight: 1
  readonly property real _zoomTarget: root._cameraMove?.z ?? root.zoom
  property bool _strokeActive: false
  // The first layout pass establishes the viewport from nothing; only later
  // changes are a real resize and may re-anchor the camera.
  property bool _viewSized: false

  property bool grid: true
  property string themeMode: "system"
  readonly property color systemBackground: VbContext.theme.color("background_0")
  readonly property bool systemDark: Appearance.systemDark(root.systemBackground)
  readonly property bool dark: Appearance.isDark(root.themeMode, root.systemBackground)
  property bool minimap: false

  property real _cameraProgress: 1
  property var _cameraMove: null

  property NumberAnimation cameraAnim: NumberAnimation {
    target: root
    property: "_cameraProgress"
    from: 0
    to: 1
    duration: root._cameraMove?.anchor ? Ui.fastMs : Ui.slowMs
    easing.type: root._cameraMove?.anchor ? Easing.OutCubic : Easing.InOutCubic
    onFinished: root._finishCameraMove()
  }

  on_CameraProgressChanged: root._applyCameraFrame()

  property Connections cameraMotion: Connections {
    target: MotionPolicy
    function onEnabledChanged() {
      if (!MotionPolicy.enabled) root._finishCameraMove()
    }
  }

  property bool focusMode: false
  readonly property int chromeHoverBand: 32
  property bool hoverNearTop: root.focusMode && chromeHover.hovered
    && chromeHover.point.position.y <= root.chromeHoverBand
  property bool hoverNearLeft: root.focusMode && chromeHover.hovered
    && chromeHover.point.position.x <= root.chromeHoverBand
  property bool hoverNearRight: root.focusMode && chromeHover.hovered
    && chromeHover.point.position.x >= content.width - root.chromeHoverBand
  readonly property bool topBarHovered: topBarHover.hovered
  readonly property bool toolbarHovered: toolbarHover.hovered
  readonly property bool styleDockHovered: styleHover.hovered
  readonly property bool toolbarPaletteOpen: toolbar.paletteOpen
  readonly property bool topBarShown: !root.focusMode || root.hoverNearTop
    || root.topBarHovered || root.menuOpen || root.helpOpen || root.promptOpen
  readonly property bool toolbarShown: !root.focusMode || root.hoverNearLeft
    || root.toolbarHovered || root.toolbarPaletteOpen
  readonly property bool styleDockShown: !root.focusMode || root.hoverNearRight
    || root.styleDockHovered || root.stylePickerOpen
  // Focus mode gives the viewport the full window. Chrome moves above
  // that viewport and never changes its geometry while hovering.
  readonly property real styleDockWidth: root.focusMode ? 0 : styleDock.width

  onFocusModeChanged: if (root.focusMode && root.stylePickerOpen) stylePanel.closeCustom()
  property bool menuOpen: false
  property bool helpOpen: false
  readonly property bool promptOpen: root.promptAction !== null
  property var promptAction: null
  property bool contextOpen: false
  property string cropShape: ""
  property real contextX: 0
  property real contextY: 0
  property var contextWorld: ({ x: 0, y: 0 })

  property bool recoveryAvailable: false
  // The tab that most recently wrote the untitled-document recovery copy.
  // Only that tab may consume or delete it; another tab's save or close must
  // not silently discard the only copy of someone else's work.
  property string _recoveryOwner: ""
  // Recovery persists the subset of private image copies it references.
  // Saving or publishing a copy retires its private ownership.
  property var _recoveryImages: []
  property var _provisionalImages: new Set()
  property string toast: ""
  property bool _spaceHeld: false
  property string _pendingImage: ""
  property string _pendingImageName: ""
  property string _pendingImageOrigin: ""
  // Identity of the one active image import. Every deferred stage (directory
  // create, scale, grab, probe) checks it before it commits.
  property int _imageSeq: 0
  property var _pendingImageWorld: null
  property string _pendingPasteSource: ""
  property var _clipboard: null
  property string exportKind: "png"
  // The page the running export was started on. A tab/page switch while the
  // picker or image preload is open must not retarget the file.
  property string exportPageId: ""
  property var exportIds: []
  property var exportView: ({ width: 1, height: 1, camX: 0, camY: 0, zoom: 1 })

  // The page id has to re-read when a switch mutates doc.currentPage; the
  // revision bump is the change signal for the plain JS document.
  readonly property string pageId: { void root.revision; return root.doc.currentPage }
  // Whether the file holds anything the top bar's Clear all can remove.
  readonly property bool hasContent: {
    void root.revision
    return root.visibleShapes().length > 0
  }
  readonly property string drawFamily: drawFont.name !== "" ? drawFont.name : "Patrick Hand"
  // Saved drawings reference the bounded raster copies in Canvas state.
  readonly property string _imageAssetDir: Paths.canvasImagesDir
  readonly property bool textEditing: surface.textEditing
  readonly property bool stylePickerOpen: stylePanel.customOpen
  // The shared picker is a modal part of this app even though its window lives
  // outside this scene: dim the whole Canvas surface and make the scene inert
  // until the visit settles.
  property int _pickerId: 0
  property string _pickerKind: ""
  property var _pickerAccept: null
  readonly property bool externalPickerOpen: root._pickerId !== 0
  // The geo the rail should draw as its shape key: the selected object's
  // geometry when one is selected, otherwise the armed tool geometry.
  readonly property string selectedGeo: {
    const s = root.primaryShape()
    return s !== null && s.type === "geo" ? String(s.geo || "rectangle") : ""
  }
  readonly property bool modalOpen: root.helpOpen || root.promptOpen
    || root.cropShape !== "" || root.stylePickerOpen || root.externalPickerOpen
  readonly property bool shortcutsEnabled: root.window?.visible === true && !root.modalOpen
  readonly property real canvasLeft: 0

  signal editingChanged(bool editing)

  component DocumentTab: QtObject {
    property string tabId: ""
    property string path: ""
    property string name: ""
    property bool dirty: false
    property string savedText: ""
    property var diskText: null
    property var doc: Model.newDrawing()
    property var selection: []
    property var undo: []
    property var redo: []
    property var editBase: null
  }

  property DocumentTab emptyTab: DocumentTab { id: emptyTab }
  property Component tabComponent: Component { DocumentTab {} }

  onActiveTabIdChanged: Qt.callLater(root._revealActiveTab)

  Component.onCompleted: {
    root._initTabs()
    root._loadPreferences()
    root._loadCamera()
    root._checkRecovery()
  }

  Component.onDestruction: {
    autosaveTimer.stop()
    root._cancelClipboardPaste()
    root._cancelImageRequest()
    // A dirty active document is exactly what recovery exists for; a clean
    // owner has nothing left to recover. An orphan copy from an earlier
    // session is left for the next launch to offer.
    if (!root.dirty && root._recoveryOwner !== "" && root._recoveryOwner === root.activeTabId)
      root._removeRecovery()
  }

  property FontLoader drawFont: FontLoader {
    source: Qt.resolvedUrl("assets/PatrickHand-Regular.ttf")
  }

  property VbFileView ioReader: VbFileView {
    id: ioReader
    printErrors: false
  }

  property VbFileView ioWriter: VbFileView {
    id: ioWriter
    atomicWrites: true
    blockWrites: true
    printErrors: false
    property bool writeOk: true
    onSaveFailed: ioWriter.writeOk = false
  }

  property VbFileView fileWatcher: VbFileView {
    id: fileWatcher
    path: root.currentPath
    watchChanges: true
    printErrors: false
    onFileChanged: {
      if (root.currentPath === "") return
      const text = root._readText(root.currentPath)
      if (text === root.activeTab.diskText) return
      if (root.dirty || root._editBase !== null) {
        root.notify("The file changed on disk; save or reopen it")
        return
      }
      root._reloadFromDisk(text)
    }
  }

  property Timer autosaveTimer: Timer {
    id: autosaveTimer
    interval: 1200
    repeat: false
    onTriggered: root.autosave()
  }

  property bool toastActive: false

  // One flat table keeps the shortcut popup's key column aligned. A heading
  // row is a section separator; every other row is a shortcut/description
  // pair, so wrapped prose can no longer drift out of alignment.
  readonly property var shortcutRows: [
    { heading: "Tools" },
    { key: "V", action: "Select tool" },
    { key: "H", action: "Hand tool" },
    { key: "D", action: "Draw" },
    { key: "E", action: "Eraser" },
    { key: "A", action: "Arrow" },
    { key: "T", action: "Text" },
    { key: "N", action: "Note" },
    { key: "I", action: "Image" },
    { key: "L", action: "Line" },
    { key: "K", action: "Highlighter" },
    { key: "X", action: "Laser" },
    { key: "F", action: "Frame" },
    { key: "G", action: "Shape" },
    { key: "Q", action: "Keep the current tool selected" },
    { heading: "Editing" },
    { key: "Ctrl+Z", action: "Undo" },
    { key: "Ctrl+Shift+Z", action: "Redo" },
    { key: "Ctrl+C", action: "Copy selection" },
    { key: "Ctrl+V", action: "Paste" },
    { key: "Ctrl+D", action: "Duplicate selection" },
    { key: "Delete", action: "Remove selection" },
    { key: "Ctrl+A", action: "Select all" },
    { key: "Ctrl+G", action: "Group" },
    { key: "Ctrl+Shift+G", action: "Ungroup" },
    { key: "Ctrl+]", action: "Bring to front" },
    { key: "Ctrl+[", action: "Send to back" },
    { heading: "View" },
    { key: "Wheel", action: "Zoom at the pointer" },
    { key: "Space + drag", action: "Pan" },
    { key: "Arrows", action: "Pan, or nudge the selection" },
    { key: "Ctrl+0", action: "100%" },
    { key: "Ctrl+1", action: "Fit drawing" },
    { key: "Ctrl+2", action: "Fit selection" },
    { heading: "Drawing" },
    { key: "Shift", action: "Constrain lines, squares and 45° arrows" },
    { key: "Shift + handle", action: "Resize while keeping the aspect ratio" },
    { key: "Alt + drag", action: "Duplicate while dragging" },
    { heading: "Files" },
    { key: "Ctrl+N", action: "New tab" },
    { key: "Ctrl+T", action: "New tab" },
    { key: "Ctrl+W", action: "Close tab" },
    { key: "Ctrl+O", action: "Open another file in a tab" },
    { key: "Ctrl+S", action: "Save the tab's file" },
    { key: "Ctrl+Shift+S", action: "Save as" },
    { key: "Ctrl+E", action: "Export PNG" },
    { heading: "Text" },
    { key: "Ctrl+B / I / U", action: "Bold, italic, underline" },
    { key: "Enter", action: "Edit the selected text or note" }
  ]

  property Timer toastTimer: Timer {
    id: toastTimer
    interval: 2400
    repeat: false
    onTriggered: {
      root.toastActive = false
    }
  }

  property int _exportSeq: 0
  property var _exportRequest: null
  property string _exportPhase: ""
  property int _exportPaintedSeq: 0

  // Canvas reports successful image loads only. A broken source must not
  // leave the export pending indefinitely.
  property Timer exportImageTimeout: Timer {
    id: exportImageTimeout
    interval: 3200
    onTriggered: root._waitForExportImages(true)
  }

  // The system clipboard is the transport between Canvas windows and other
  // apps. Shapes keep their native JSON geometry as text/plain; images are
  // read and written through VbHost's clipboard API.
  // Import-time downscale, using Qt's own image decoder. A photo straight
  // from a camera is many times the pixels the canvas can ever show, and
  // Qt's 2D canvas resamples the full source on every paint; a handful of
  // them dragged the camera to a crawl. The stored copy keeps the original
  // untouched and caps the pixels the renderer has to scale. The directory
  // is created first because grabToImage saves into it.
  property bool _clipboardPastePending: false
  property var _clipboardFallback: null
  property string _clipboardImagePath: ""
  // The tab that asked for the clipboard read. A read that outlives a tab
  // switch must not paste into whichever document replaced it.
  property string _clipboardTab: ""

  // The tab and document generation a save/export/image picker was opened
  // for. A result that arrives after a tab switch or a same-tab reload must
  // not write or insert into the replacement document.
  property string _pickerTab: ""
  property int _pickerDocEpoch: 0
  property int _docEpoch: 0

  // The portal chooser adapter: one live request, finished(result)
  // with response 0/1/2, local FileDialog fallback without a portal.
  property Chooser picker: Chooser {
    parentWindow: root.window
  }

  property Connections pickerLink: Connections {
    target: root.picker
    function onFinished(id, result) {
      if (id !== root._pickerId) return
      if (result?.response === 0)
        root._finishPicker(result.paths?.[0] ?? "")
      else
        root._clearPicker()
    }
  }

  // ---------------------------------------------------------------- requests

  function acceptPendingRequest() {
    const first = !root._presented
    root._presented = true
    if (!first) return
    const request = root.controller?.takeRequest() ?? null
    if (request === null || request === undefined) return
    if (request.kind === "open" && request.path) root.openPath(request.path)
    else if (request.kind === "new") root.newDocument()
    else if (request.kind === "restore") root.restoreSession(request.session)
  }

  // The accepted close path: the controller owns the process in
  // the standalone app, so an accepted close quits it.
  function _closeNow() {
    if (root.controller !== null && root.controller !== undefined
        && typeof root.controller.requestQuit === "function")
      root.controller.requestQuit()
  }

  // ---------------------------------------------------------------- session

  // The checkpoint the application runtime persists so a replacement runtime
  // can rebuild this window. `sessionKey` is cheap identity only: tab ids,
  // paths, names, dirty flags, selections, the active tab, the edit revision
  // and the camera settle sequence. The document is serialized only when the
  // checkpoint debounce fires `sessionSnapshot`, never per edit.
  property int _sessionSeq: 0
  readonly property int sessionTextLimit: 2 * 1024 * 1024
  readonly property var sessionKey: {
    const tabs = []
    for (let i = 0; i < root.tabs.length; i++) {
      const tab = root.tabs[i]
      tabs.push([tab.tabId, tab.path, tab.name, tab.dirty, tab.selection])
    }
    return [tabs, root.activeTabId, root.revision, root._sessionSeq]
  }

  function sessionSnapshot() {
    if (root.tabs.length === 0) return null
    let budget = root.sessionTextLimit
    const records = []
    let active = 0
    for (let i = 0; i < root.tabs.length; i++) {
      const tab = root.tabs[i]
      if (tab.tabId === root.activeTabId) active = i
      const record = {
        path: tab.path,
        name: tab.name,
        dirty: tab.dirty === true,
        savedText: tab.savedText,
        selection: tab.selection ? tab.selection.slice() : []
      }
      // documentObject syncs/normalizes exactly as a save does (page cameras
      // included) but never writes anything.
      record.doc = Model.documentObject(tab.doc, false)
      const size = JSON.stringify(record).length
      if (size <= budget) {
        budget -= size
        records.push(record)
      } else if (tab.path !== "") {
        // Over budget a named tab reopens from disk on restore; an untitled
        // tab has no disk copy, so only its loss is recorded.
        records.push({ path: tab.path, truncated: true })
      } else {
        records.push({ truncated: true })
      }
    }
    return { version: 1, active: active, tabs: records }
  }

  function restoreSession(state) {
    const records = (state !== null && typeof state === "object" && Array.isArray(state.tabs))
      ? state.tabs.filter(tab => tab !== null && typeof tab === "object") : []
    if (records.length === 0) return false
    surface.cancelGesture()
    if (root.textEditing) surface.cancelEditor()
    root._retireDocumentRequests()
    root._abortPicker()
    autosaveTimer.stop()
    // The checkpoint supersedes the autosave recovery copy: it already
    // carries the untitled work that copy holds, so the copy must not be
    // offered again after the restore.
    root._removeRecovery()
    const old = root.tabs.slice()
    root.activeTab = emptyTab
    root.tabs = []
    for (let i = 0; i < old.length; i++) {
      if (old[i] !== emptyTab) old[i].destroy()
    }
    const restored = []
    for (let i = 0; i < records.length; i++) {
      const tab = root._restoreTab(records[i])
      restored.push(tab)
      root.tabs = root.tabs.concat([tab])
    }
    let index = Math.floor(Number(state.active) || 0)
    if (index < 0 || index >= restored.length) index = 0
    root._activateTab(restored[index].tabId)
    root._collectDiscardedImages(root.tabs)
    return true
  }

  function _restoreTab(record) {
    const path = String(record.path ?? "")
    let doc = null
    let fromDisk = false
    if (record.doc !== null && record.doc !== undefined && typeof record.doc === "object") {
      try { doc = Model.parse(JSON.stringify(record.doc)) } catch (e) { doc = null }
    }
    let diskText = null
    if (doc === null && path !== "") {
      const text = root._readText(path)
      if (text !== "") {
        try {
          doc = Model.parse(text)
          diskText = text
          fromDisk = true
        } catch (e) { doc = null }
      }
    }
    if (doc === null) doc = Model.newDrawing()
    const tab = root._makeTab(doc, path, String(record.name ?? ""))
    if (fromDisk) {
      // A malformed or over-budget checkpointed document reopens clean
      // from what is on disk now.
      tab.diskText = diskText
      tab.dirty = false
    } else {
      if (typeof record.savedText === "string") tab.savedText = record.savedText
      tab.dirty = record.dirty === true
      // The autosave external-change guard compares against the file as it
      // is now; the checkpointed document is the newer work.
      if (path !== "") tab.diskText = root._readText(path) || null
    }
    if (record.truncated === true)
      root.notify("A document was too large to restore from the checkpoint")
    const shapes = doc.shapes || {}
    tab.selection = Array.isArray(record.selection)
      ? record.selection.filter(id => shapes[String(id)] !== undefined) : []
    if (path === "" && tab.name === "") tab.name = root._nextUntitledName()
    return tab
  }


  function requestClose() {
    if (root.promptOpen || root.externalPickerOpen) return false
    if (root.textEditing) surface.commitEditor()
    return root._confirmWindowClose([])
  }

  function _confirmWindowClose(discardedTabs) {
    const next = root.dirty && !discardedTabs.includes(root.activeTabId)
      ? root.activeTab
      : root.tabs.find(tab => tab.dirty && !discardedTabs.includes(tab.tabId))
    if (next === undefined) {
      autosaveTimer.stop()
      if (root._recoveryOwner !== "") root._removeRecovery()
      root._collectDiscardedImages([])
      root._closeNow()
      return true
    }
    root._activateTab(next.tabId)
    root._prompt("close", discardedTabs)
    return false
  }

  function newDocument() {
    if (root.textEditing) surface.commitEditor()
    if (root._activeTabIsPristine()) {
      root._loadActiveDoc(Model.newDrawing(), "")
      return true
    }
    return root.newTab()
  }

  function openPath(path) {
    const clean = String(path || "")
    if (clean === "") return root.newDocument()
    return root._openNow(clean)
  }

  function _openNow(path) {
    const clean = String(path || "")
    const existing = root.tabs.find(t => t.path === clean)
    if (existing !== undefined) {
      root._activateTab(existing.tabId)
      root.notify("Switched to " + root._filename(clean))
      return true
    }
    const text = root._readText(clean)
    if (text === "") {
      root.notify("Could not read " + clean)
      return false
    }
    let parsed = null
    try { parsed = Model.parse(text) } catch (e) {
      root.notify(String(e.message || "Not a Canvas document"))
      return false
    }
    if (root._activeTabIsPristine()) {
      root._loadActiveDoc(parsed, clean, text)
    } else {
      const tab = root._addTab(parsed, clean, "")
      tab.diskText = text
      root._activateTab(tab.tabId)
    }
    root.notify("Opened " + root._filename(clean))
    return true
  }

  function _reloadFromDisk(text) {
    if (text === "") return
    try {
      const parsed = Model.parse(text)
      root._loadActiveDoc(parsed, root.currentPath, text)
      root.notify("Reloaded changed file")
    } catch (e) {
      root.notify("Changed file is not a Canvas document")
    }
  }

  // Load a document into the active tab: a brand-new file or the file whose
  // change on disk was just picked up. Opening a different file uses a new
  // tab instead, so this never discards another file's work.
  function _retireDocumentRequests() {
    root._docEpoch++
    root.promptAction = null
    root.contextOpen = false
    root.cropShape = ""
    root._cancelClipboardPaste()
    root._cancelImageRequest()
    root._retireExport()
  }

  function _loadActiveDoc(next, path, diskText) {
    // Replacing the document retires both the inline editor and any image
    // import: neither may commit into the document that replaces their own.
    surface.cancelGesture()
    if (root.textEditing) surface.cancelEditor()
    root._retireDocumentRequests()
    autosaveTimer.stop()
    root._strokeActive = true
    root.activeTab.doc = next
    root.activeTab.savedText = next === null || next === undefined ? "" : Model.savedText(next)
    root.activeTab.diskText = diskText ?? null
    root.activeTab.path = String(path || "")
    root.activeTab.dirty = false
    root.activeTab.selection = []
    root.activeTab.undo = []
    root.activeTab.redo = []
    root.activeTab.editBase = null
    root.revision++
    root.styleRevision++
    root._loadCamera()
    root._strokeActive = false
    // Replacing the active document retires its recovery, but never a copy
    // that belongs to another untitled tab.
    if (root._recoveryOwner === root.activeTabId) root._removeRecovery()
    root._collectDiscardedImages(root.tabs)
    if (root.fileWatcher !== null) root.fileWatcher.reload()
  }

  // ---------------------------------------------------------------- preferences

  function _loadPreferences() {
    let state = null
    try { state = ShellState.section("canvas") } catch (e) { state = null }
    if (state === null || state === undefined) return
    const tools = ["select", "hand", "draw", "eraser", "arrow", "text", "note",
      "image", "line", "highlight", "laser", "frame", "geo"]
    if (tools.indexOf(String(state.tool)) !== -1) root.tool = String(state.tool)
    if (CanvasTheme.geos.indexOf(String(state.geo)) !== -1) root.geo = String(state.geo)
    root.grid = state.grid === undefined || state.grid === null
      ? true : state.grid === true
    root.themeMode = Appearance.MODES.indexOf(String(state.themeMode)) !== -1
      ? String(state.themeMode) : (state.dark === true ? "dark" : "system")
    root.minimap = state.minimap === true
    root.toolLocked = state.toolLocked === true
    const next = Object.assign({}, root.defaults)
    const style = state.style
    if (style !== null && style !== undefined && typeof style === "object") {
      const keys = ["color", "fill", "dash", "size", "font", "opacity", "textAlign", "align", "valign"]
      for (let i = 0; i < keys.length; i++) {
        const value = style[keys[i]]
        if (value !== undefined && value !== null) {
          // "fill" was an old duplicate of "solid"; keep old settings
          // readable, but never give the inspector a fifth fill chip.
          next[keys[i]] = keys[i] === "fill" && value === "fill" ? "solid"
            : keys[i] === "dash" && value === "draw" ? "solid" : value
        }
      }
      next.opacity = Math.max(0, Math.min(1, Number(next.opacity) || 0))
    }
    root.defaults = next
    root.styleRevision++
  }

  function _persistPreferences() {
    try {
      ShellState.updateSection("canvas", {
        tool: root.tool,
        geo: root.geo,
        grid: root.grid,
        themeMode: root.themeMode,
        dark: root.dark,
        minimap: root.minimap,
        toolLocked: root.toolLocked,
        style: Object.assign({}, root.defaults)
      })
    } catch (e) { }
  }

  function toggleGrid() {
    root.grid = !root.grid
    root._persistPreferences()
  }

  function setThemeMode(mode) {
    const next = String(mode)
    root.themeMode = Appearance.normalize(next)
    root._persistPreferences()
  }

  function cycleTheme() {
    root.setThemeMode(Appearance.next(root.themeMode))
  }

  function toggleDark() {
    root.setThemeMode(root.dark ? "light" : "dark")
  }

  // The shell palette is a live singleton, not a one-shot choice. A property
  // keeps this watcher valid on a plain QtObject root, which has no default
  // child list for inline objects.
  function toggleMinimap() {
    root.minimap = !root.minimap
    root._persistPreferences()
  }

  // ---------------------------------------------------------------- editing

  function beginEdit(label) {
    if (root._editBase === null) root.activeTab.editBase = Model.snapshot(root.doc)
  }

  function touch() {
    root.revision++
    root.activeTab.dirty = true
    root._scheduleAutosave()
  }

  function commitEdit() {
    if (root._editBase === null) return
    let stack = root._undo.slice()
    stack.push(root._editBase)
    if (stack.length > 80) stack = stack.slice(stack.length - 80)
    root.activeTab.undo = stack
    root.activeTab.redo = []
    root.activeTab.editBase = null
    root.styleRevision++
    root.touch()
  }

  function cancelEdit() {
    if (root._editBase === null) return
    root.activeTab.doc = Model.restore(root._editBase)
    root.activeTab.editBase = null
    root._resetSelection()
    root.revision++
    root.activeTab.dirty = Model.savedText(root.doc) !== root._savedText
    // Autosave may have skipped while the abandoned transaction was open;
    // write the restored document rather than leaving its transient state in
    // the recovery copy.
    if (root.dirty) root._scheduleAutosave()
  }

  function edit(label, fn) {
    root.beginEdit(label)
    fn()
    root.commitEdit()
  }

  function undo() {
    if (root._undo.length === 0) return
    const current = Model.snapshot(root.doc)
    const snapshot = root._undo[root._undo.length - 1]
    root.activeTab.undo = root._undo.slice(0, root._undo.length - 1)
    root.activeTab.redo = root._redo.concat([current])
    root.activeTab.doc = Model.restore(snapshot)
    root.activeTab.editBase = null
    root._resetSelection()
    root.activeTab.dirty = Model.savedText(root.doc) !== root._savedText
    root.revision++
    root.styleRevision++
    root._loadCamera()
    root._scheduleAutosave()
  }

  function redo() {
    if (root._redo.length === 0) return
    const current = Model.snapshot(root.doc)
    const snapshot = root._redo[root._redo.length - 1]
    root.activeTab.redo = root._redo.slice(0, root._redo.length - 1)
    root.activeTab.undo = root._undo.concat([current])
    root.activeTab.doc = Model.restore(snapshot)
    root.activeTab.editBase = null
    root._resetSelection()
    root.activeTab.dirty = Model.savedText(root.doc) !== root._savedText
    root.revision++
    root.styleRevision++
    root._loadCamera()
    root._scheduleAutosave()
  }

  function _resetSelection() {
    const next = []
    for (let i = 0; i < root.selection.length; i++) {
      const s = Model.shapeById(root.doc, root.selection[i])
      if (s !== null && s.page === root.doc.currentPage) next.push(s.id)
    }
    root.activeTab.selection = next
  }

  function select(ids, additive) {
    const next = []
    for (let i = 0; i < ids.length; i++) {
      const s = Model.shapeById(root.doc, ids[i])
      if (s !== null && s.page === root.pageId && s.locked !== true) next.push(s.id)
    }
    if (additive === true) {
      const base = root.selection.slice()
      for (let i = 0; i < next.length; i++)
        if (base.indexOf(next[i]) === -1) base.push(next[i])
      root.activeTab.selection = base
    } else root.activeTab.selection = next
    root.styleRevision++
  }

  function toggleSelection(id) {
    const next = root.selection.slice()
    const at = next.indexOf(id)
    if (at >= 0) next.splice(at, 1)
    else next.push(id)
    root.activeTab.selection = next
    root.styleRevision++
  }

  function primaryShape() {
    return root.selection.length > 0 ? Model.shapeById(root.doc, root.selection[0]) : null
  }

  function visibleShapes() {
    return Model.topLevelShapes(root.doc, root.pageId)
  }

  // Locked objects are deliberately absent from selection and hit testing, so
  // the context menu needs a page-wide unlock verb rather than a selected
  // object to toggle.
  function _lockedShapeCount() {
    let count = 0
    for (const id in root.doc.shapes) {
      const s = root.doc.shapes[id]
      if (s !== null && s !== undefined && s.page === root.pageId && s.locked === true) count++
    }
    return count
  }

  function copySelection() {
    if (root.selection.length === 0) return false
    const ids = []
    for (let i = 0; i < root.selection.length; i++) {
      const id = root.selection[i]
      if (ids.indexOf(id) === -1) ids.push(id)
      const kids = Model.descendants(root.doc, id)
      for (let k = 0; k < kids.length; k++)
        if (ids.indexOf(kids[k]) === -1) ids.push(kids[k])
    }
    const shapes = {}
    for (let i = 0; i < ids.length; i++) {
      const s = Model.shapeById(root.doc, ids[i])
      if (s !== null) shapes[ids[i]] = Model.clone(s)
    }
    const bindings = {}
    for (const bid in root.doc.bindings) {
      const b = root.doc.bindings[bid]
      if (shapes[b.from] !== undefined && shapes[b.to] !== undefined)
        bindings[bid] = Model.clone(b)
    }
    const assets = {}
    for (const id in shapes) {
      const assetId = shapes[id].assetId
      if (assetId && root.doc.assets[assetId]) assets[assetId] = Model.clone(root.doc.assets[assetId])
    }
    root._clipboard = { shapes: shapes, bindings: bindings, assets: assets, pastes: 0 }
    if (root._retainPublishedImages(assets)) {
      root._copyToSystemClipboard(Model.clipboardEnvelope(shapes, bindings, assets))
    } else {
      root.notify("Copied inside Canvas only")
      return true
    }
    root.notify("Copied " + ids.length + (ids.length === 1 ? " shape" : " shapes"))
    return true
  }

  function _copyToSystemClipboard(envelope) {
    VbHost.setClipboardText(JSON.stringify(envelope))
  }

  function _clipboardImageMime(types) {
    const have = String(types === undefined ? "" : types).split(/\s+/)
    const picks = ["image/png", "image/jpeg", "image/webp", "image/gif",
      "image/bmp", "image/svg+xml"]
    for (let i = 0; i < picks.length; i++) {
      if (have.indexOf(picks[i]) !== -1) return picks[i]
    }
    return ""
  }

  function _imageExtension(mime) {
    if (mime === "image/jpeg") return "jpg"
    if (mime === "image/svg+xml") return "svg"
    if (mime === "image/webp") return "webp"
    if (mime === "image/gif") return "gif"
    if (mime === "image/bmp") return "bmp"
    return "png"
  }

  // A clipboard read only lands in the document that asked for it. Switching
  // tabs retires the read, its temporary image, and the fallback envelope.
  function _cancelClipboardPaste() {
    root._clipboardTab = ""
    if (!root._clipboardPastePending) return
    root._clipboardPastePending = false
    if (root._clipboardImagePath !== "") {
      Exec.rm(root._clipboardImagePath)
      root._clipboardImagePath = ""
    }
    root._clipboardFallback = null
  }

  function _clipboardPasteActive() {
    return root._clipboardPastePending && root._clipboardTab === root.activeTabId
  }

  function _startClipboardText() {
    if (!root._clipboardPasteActive()) {
      root._cancelClipboardPaste()
      return
    }
    root._finishClipboardPaste(VbHost.clipboardText)
  }

  function _finishClipboardImage(path) {
    if (!root._clipboardPasteActive()) {
      root._cancelClipboardPaste()
      return
    }
    root._clipboardImagePath = ""
    if (path === "") {
      root._startClipboardText()
      return
    }
    // Keep the paste pending until the image probe has decoded the file, so a
    // second Ctrl+V cannot replace the pending insert mid-load. The queue also
    // bounds oversized rasters before the probe sees them.
    if (!root._queueImage(path, { x: root.camX, y: root.camY }, true)) {
      Exec.rm(path)
      root._cancelClipboardPaste()
    }
  }

  function pasteClipboard() {
    if (root._clipboardPastePending) return false
    if (root._pendingImage !== "") return false
    root._clipboardPastePending = true
    root._clipboardTab = root.activeTabId
    root._clipboardFallback = root._clipboard
    root._clipboardImagePath = ""
    const mime = root._clipboardImageMime(VbHost.clipboardMimeTypes().join(" "))
    if (mime === "") {
      root._startClipboardText()
      return true
    }
    const dir = root._imageAssetDir
    const made = VbHost.makeDirectory(dir)
    if (!made || made.ok !== true) {
      root._startClipboardText()
      return true
    }
    const path = dir + "/" + Model.randomId() + "." + root._imageExtension(mime)
    const saved = VbHost.saveClipboardData(mime, path)
    const info = saved && saved.ok === true ? VbHost.statPath(path) : null
    const ok = saved !== null && saved !== undefined && saved.ok === true
      && info !== null && info !== undefined && info.ok === true
      && info.isFile === true && Number(info.size) > 0
    if (!ok) {
      Exec.rm(path)
      root._startClipboardText()
      return true
    }
    root._clipboardImagePath = path
    root._finishClipboardImage(path)
    return true
  }

  function _finishClipboardPaste(text) {
    if (!root._clipboardPasteActive()) {
      root._cancelClipboardPaste()
      return
    }
    root._clipboardPastePending = false
    root._clipboardTab = ""
    const external = Model.parseClipboard(text ?? "")
    const clip = external !== null ? external : root._clipboardFallback
    root._clipboardFallback = null
    if (root._clipboardImagePath !== "") {
      Exec.rm(root._clipboardImagePath)
      root._clipboardImagePath = ""
    }
    if (clip === null) {
      root.notify("Clipboard has no drawing or image")
      return
    }
    root._pasteClip(clip)
  }

  function _pasteClip(clip) {
    if (clip === null || !clip.shapes || Object.keys(clip.shapes).length === 0) return false
    const count = (Number(clip.pastes) || 0) + 1
    const dx = 20 * count, dy = 20 * count
    const page = root.doc.currentPage
    const assetMap = {}
    const clipAssets = clip.assets || {}
    let created = []
    root.edit("Paste", () => {
      for (const id in clipAssets) {
        const asset = clipAssets[id]
        if (!asset) continue
        if (root.doc.assets[id] && root.doc.assets[id].src === asset.src) {
          assetMap[id] = id
          continue
        }
        const nextId = Model.uid("asset")
        const copy = Model.clone(asset)
        copy.id = nextId
        root.doc.assets[nextId] = copy
        assetMap[id] = nextId
      }
      const map = {}
      const ids = Object.keys(clip.shapes).sort((a, b) => Model.sortByIndex(clip.shapes[a], clip.shapes[b]))
      for (let i = 0; i < ids.length; i++) map[ids[i]] = Model.uid("shape")
      for (let i = 0; i < ids.length; i++) {
        const s = Model.clone(clip.shapes[ids[i]])
        s.id = map[ids[i]]
        s.page = page
        s.parent = map[s.parent] !== undefined ? map[s.parent] : page
        s.index = Model.nextIndex(root.doc, page, s.parent)
        if (s.assetId && assetMap[s.assetId] !== undefined) s.assetId = assetMap[s.assetId]
        Model.offsetShape(s, dx, dy)
        root.doc.shapes[s.id] = s
        created.push(s.id)
      }
      for (const bid in clip.bindings) {
        const old = clip.bindings[bid]
        if (map[old.from] === undefined || map[old.to] === undefined) continue
        const b = Model.clone(old)
        b.id = Model.uid("binding")
        b.from = map[old.from]
        b.to = map[old.to]
        root.doc.bindings[b.id] = b
      }
      Model.sync(root.doc)
      root.select(Model.rootShapeIds(root.doc, created))
      clip.pastes = count
    })
    root.styleRevision++
    return created.length > 0
  }

  function duplicateSelection() {
    if (root.selection.length === 0) return []
    let created = []
    root.edit("Duplicate", () => {
      created = Model.duplicateShapes(root.doc, root.selection, 18, 18)
      root.select(Model.rootShapeIds(root.doc, created))
    })
    return created
  }

  function removeSelection() {
    if (root.selection.length === 0) return
    root.edit("Delete", () => {
      Model.removeShapes(root.doc, root.selection)
      root.activeTab.selection = []
    })
  }

  // The top bar's one-shot reset: every top-level shape on the page in one
  // undo step. Children ride along with their parents, so the top-level list
  // is the whole page.
  function clearAll() {
    if (root.textEditing) surface.commitEditor()
    const ids = root.visibleShapes().map(s => s.id)
    if (ids.length === 0) return
    root.edit("Clear all", () => {
      Model.removeShapes(root.doc, ids)
      root.activeTab.selection = []
    })
    root.contextOpen = false
  }

  // The context menu's two "put it back" verbs. Reset rotation zeroes only
  // the angle; reset style returns the per-shape overrides to the inspector's
  // current defaults, leaving geometry and text alone.
  function resetRotation() {
    if (root.selection.length === 0) return
    root.edit("Reset rotation", () => {
      for (let i = 0; i < root.selection.length; i++) {
        const s = Model.shapeById(root.doc, root.selection[i])
        if (s !== null) s.rotation = 0
      }
    })
    root.styleRevision++
  }

  function resetStyle() {
    if (root.selection.length === 0) return
    root.edit("Reset style", () => {
      for (let i = 0; i < root.selection.length; i++) {
        const s = Model.shapeById(root.doc, root.selection[i])
        if (s === null) continue
        root.applyDefaultStyle(s)
        s.flipX = false
        s.flipY = false
        if (s.type === "text") surface.sizeText(s)
      }
    })
    root.styleRevision++
  }

  function nudge(dx, dy) {
    if (root.selection.length === 0) return
    root.edit("Move", () => Model.translateShapes(root.doc, root.selection, dx, dy))
  }

  function panBy(dx, dy) {
    root.setCamera(root.camX + dx, root.camY + dy, root.zoom)
  }

  function styleSnapshot() {
    const s = root.primaryShape()
    const d = root.defaults
    if (s === null) {
      return {
        color: d.color, fill: d.fill, dash: d.dash, size: d.size, font: d.font,
        opacity: d.opacity, textAlign: d.textAlign, align: d.align, valign: d.valign,
        kind: "arc", headStart: "none", headEnd: "arrow", spline: "line"
      }
    }
    return {
      color: s.color, fill: s.fill === "fill" ? "solid" : s.fill, dash: s.dash,
      size: s.size, font: s.font, opacity: s.opacity, textAlign: s.textAlign,
      align: s.align, valign: s.valign,
      kind: s.kind, headStart: s.headStart, headEnd: s.headEnd, spline: s.spline
    }
  }

  function applyStyle(key, value) {
    const styled = key === "opacity" ? Math.max(0, Math.min(1, Number(value))) : value
    const next = Object.assign({}, root.defaults)
    next[key] = styled
    root.defaults = next
    if (root.selection.length > 0) {
      const change = function() {
        for (let i = 0; i < root.selection.length; i++) {
          const s = Model.shapeById(root.doc, root.selection[i])
          if (s === null) continue
          s[key] = styled
          if (s.type === "text") surface.sizeText(s)
        }
      }
      // While the inline editor owns a transaction, a style chip is part of
      // that same edit: applying it directly keeps commit and cancel as one
      // undo step instead of committing the half-typed text under the caret.
      // touch still records it, so a style change on a clean document asks
      // to be saved even if no text was typed yet.
      if (root.textEditing) {
        change()
        root.touch()
      } else root.edit("Style", change)
    }
    root.styleRevision++
    root._persistPreferences()
  }

  function applyRichStyle(name) {
    if (root.textEditing) return surface.applyRichStyle(name)
    const token = name === "bold" ? "**" : name === "italic" ? "*" : "__"
    const targets = []
    for (let i = 0; i < root.selection.length; i++) {
      const s = Model.shapeById(root.doc, root.selection[i])
      if (s !== null && (s.type === "text" || s.type === "note")) targets.push(s)
    }
    if (targets.length === 0) return false
    root.edit("Format text", () => {
      for (let i = 0; i < targets.length; i++) {
        targets[i].text = Model.toggleRichMark(targets[i].text, token)
        if (targets[i].type === "text") surface.sizeText(targets[i])
      }
    })
    root.styleRevision++
    return true
  }

  function applyAction(name) {
    if (name === "copy") return root.copySelection()
    if (name === "paste") return root.pasteClipboard()
    if (name === "crop") return root.openCrop()
    if (name === "duplicate") return root.duplicateSelection()
    if (name === "delete") return root.removeSelection()
    if (name === "resetRotation") return root.resetRotation()
    if (name === "resetStyle") return root.resetStyle()
    if (name === "edit") {
      if (root.primaryShape() !== null) root.editText(root.primaryShape().id)
      return
    }
    if (name === "save") return root.save()
    if (name === "export") return root.beginExport("png", root.selection.length > 0)
    if (name === "lock") {
      if (root.selection.length === 0) return
      root.edit("Lock", () => {
        for (let i = 0; i < root.selection.length; i++) {
          const s = Model.shapeById(root.doc, root.selection[i])
          if (s !== null) s.locked = !s.locked
        }
      })
      root.activeTab.selection = []
      return
    }
    if (name === "unlockAll") {
      if (root._lockedShapeCount() === 0) return
      root.edit("Unlock all", () => {
        for (const id in root.doc.shapes) {
          const s = root.doc.shapes[id]
          if (s !== null && s !== undefined && s.page === root.pageId && s.locked === true)
            s.locked = false
        }
      })
      root.styleRevision++
      return
    }
    if (name === "flipX" || name === "flipY") {
      root._flipSelection(name === "flipX")
      return
    }
    if (name === "group") {
      if (root.selection.length < 2) return
      root.edit("Group", () => {
        const group = Model.groupShapes(root.doc, root.selection)
        if (group !== null) root.activeTab.selection = [group.id]
      })
      return
    }
    if (name === "ungroup") {
      const groups = root.selection.filter(id => {
        const s = Model.shapeById(root.doc, id)
        return s !== null && s.type === "group"
      })
      if (groups.length === 0) return
      root.edit("Ungroup", () => {
        let next = []
        for (let i = 0; i < groups.length; i++) next = next.concat(Model.ungroup(root.doc, groups[i]))
        root.activeTab.selection = next
      })
      return
    }
    if (name === "front" || name === "back") {
      if (root.selection.length === 0) return
      root.edit(name === "front" ? "Bring to front" : "Send to back",
        () => Model.reorderShapes(root.doc, root.selection, name === "front"))
      return
    }
    if (name.indexOf("align-") === 0) {
      const mode = name.substring(6)
      if (root.selection.length < 2) return
      root.edit("Align", () => Model.alignShapes(root.doc, root.selection, mode))
      return
    }
    if (name.indexOf("distribute-") === 0) {
      const axis = name.substring(11)
      if (root.selection.length < 3) return
      root.edit("Distribute", () => Model.distributeShapes(root.doc, root.selection, axis))
    }
  }

  function openCrop() {
    if (root.selection.length !== 1) {
      root.notify("Select one image to crop")
      return
    }
    const s = root.primaryShape()
    if (s === null || s.type !== "image") {
      root.notify("Select an image to crop")
      return
    }
    root.cropShape = s.id
  }

  function setImageCrop(id, crop) {
    const s = Model.shapeById(root.doc, id)
    if (s === null || s.type !== "image") return
    const full = crop.topLeft.x <= 0.0001 && crop.topLeft.y <= 0.0001
      && crop.bottomRight.x >= 0.9999 && crop.bottomRight.y >= 0.9999
    root.edit("Crop image", () => { s.crop = full ? null : crop })
  }

  function _flipSelection(horizontal) {
    if (root.selection.length === 0) return
    const roots = root.selection.slice()
    const bounds = Model.selectionBounds(root.doc, roots)
    if (bounds === null) return
    const anchor = { x: bounds.x + bounds.w / 2, y: bounds.y + bounds.h / 2 }
    const ids = roots.slice()
    for (let i = 0; i < roots.length; i++) {
      const kids = Model.descendants(root.doc, roots[i])
      for (let k = 0; k < kids.length; k++)
        if (ids.indexOf(kids[k]) === -1) ids.push(kids[k])
    }
    root.edit("Flip", () => {
      Model.scaleShapes(root.doc, roots, anchor, horizontal ? -1 : 1, horizontal ? 1 : -1)
      for (let i = 0; i < ids.length; i++) {
        const s = Model.shapeById(root.doc, ids[i])
        if (s === null || s.type === "draw" || s.type === "line"
            || s.type === "arrow" || s.type === "group") continue
        if (horizontal) s.flipX = !s.flipX
        else s.flipY = !s.flipY
      }
    })
  }

  function editText(id) {
    if (root.selection.length !== 1 || root.selection[0] !== id) root.select([id], false)
    const tab = root.activeTab
    const doc = root.doc
    Qt.callLater(function() {
      if (tab === root.activeTab && doc === root.doc && !root.modalOpen)
        surface.beginTextEdit(id)
    })
  }

  function setTool(next) {
    // Leaving the text tool closes its editor: otherwise an empty box would
    // sit behind the newly selected tool until the next canvas click.
    if (root.textEditing) surface.commitEditor()
    const id = String(next)
    root.tool = id
    // Arming any tool other than Select ends the object-editing session:
    // switching tools is an explicit request to leave the selected object
    // behind.
    if (id !== "select" && root.selection.length > 0) root.activeTab.selection = []
    root.styleRevision++
    root._persistPreferences()
  }

  // A one-shot creation tool hands the canvas back to Select when its gesture
  // ends, leaving the new object selected and its box ready to drag. Q keeps
  // the creation tool armed instead. Unlike setTool this must not close an
  // inline editor: text and note finish their tool while the editor is open.
  function finishTool() {
    if (root.toolLocked || root.tool === "select") return
    root.tool = "select"
    root.styleRevision++
    root._persistPreferences()
  }

  function setGeo(next) {
    root.geo = String(next)
    // Arming a geometry is a tool change. Route it through the one tool action
    // so an open editor, the selection, sticky state and the preference write
    // all follow the same path as every other tool entry point.
    root.setTool("geo")
  }

  function toggleSticky() {
    root.toolLocked = !root.toolLocked
    root._persistPreferences()
  }

  // ---------------------------------------------------------------- camera

  function _loadCamera() {
    root._stopCameraMove()
    // A tab switch is a read, not an edit: do not create a page.camera here.
    const page = Model.pageById(root.doc, root.pageId)
    if (page === null) return
    const camera = page.camera || { x: 0, y: 0, zoom: 1 }
    root.camX = Number.isFinite(Number(camera.x)) ? Number(camera.x) : 0
    root.camY = Number.isFinite(Number(camera.y)) ? Number(camera.y) : 0
    const z = Math.max(0.02, Math.min(64, Number(camera.zoom) || 1))
    root.zoom = z
  }

  function _saveCamera() {
    const camera = Model.cameraFor(root.doc, root.pageId)
    camera.x = root.camX
    camera.y = root.camY
    camera.zoom = root.zoom
    // A camera settle is a discrete edge: the checkpoint may now capture
    // the settled camera without tracking per-frame pan/zoom values.
    root._sessionSeq++
  }

  function _stopCameraMove() {
    cameraAnim.stop()
    root._cameraMove = null
  }

  function _applyCameraFrame() {
    const move = root._cameraMove
    if (move === null) return
    const t = root._cameraProgress
    root.zoom = move.fromZ + (move.z - move.fromZ) * t
    if (move.anchor !== null) {
      root.camX = move.anchor.worldX - (move.anchor.x - root.viewWidth / 2) / root.zoom
      root.camY = move.anchor.worldY - (move.anchor.y - root.viewHeight / 2) / root.zoom
    } else {
      root.camX = move.fromX + (move.x - move.fromX) * t
      root.camY = move.fromY + (move.y - move.fromY) * t
    }
  }

  function _finishCameraMove() {
    if (root._cameraMove === null) return
    cameraAnim.stop()
    root._cameraProgress = 1
    root._stopCameraMove()
    root._saveCamera()
  }

  function _moveCamera(x, y, z, anchor) {
    root._stopCameraMove()
    root._cameraMove = {
      fromX: root.camX, fromY: root.camY, fromZ: root.zoom,
      x: x, y: y, z: z, anchor: anchor
    }
    root._cameraProgress = 0
    if (MotionPolicy.enabled && !root._strokeActive) cameraAnim.start()
    else root._finishCameraMove()
  }

  function setCamera(x, y, z) {
    root._stopCameraMove()
    root.camX = Number(x) || 0
    root.camY = Number(y) || 0
    root.zoom = Math.max(0.02, Math.min(64, Number(z) || 1))
    root._saveCamera()
  }

  function beginStroke() {
    if (root._strokeActive) return
    // Drawing starts with a fixed transform. Wheel zoom lands at the
    // pointer; a Fit interrupted by a gesture keeps its current frame.
    if (root._cameraMove?.anchor) root._finishCameraMove()
    else if (root._cameraMove !== null) root.setCamera(root.camX, root.camY, root.zoom)
    root._strokeActive = true
  }

  function endStroke() { root._strokeActive = false }

  function setViewSize(w, h) {
    const nextW = Math.max(1, w)
    const nextH = Math.max(1, h)
    if (!root._viewSized) {
      root.viewWidth = nextW
      root.viewHeight = nextH
      // A zero/one-pixel first pass is a not-yet-laid-out surface, not a
      // viewport; anchoring from it would throw the loaded camera away.
      if (nextW > 1 && nextH > 1) root._viewSized = true
      return
    }
    if (nextW === root.viewWidth && nextH === root.viewHeight) return
    root._stopCameraMove()
    const oldW = root.viewWidth
    const oldH = root.viewHeight
    root.viewWidth = nextW
    root.viewHeight = nextH
    // Keep the world point under the viewport's top-left corner fixed, so a
    // window resize reveals or crops at the far edge instead of sliding the
    // drawing under a fixed centre. The zoom is deliberately untouched.
    const z = Math.max(0.001, root.zoom)
    root.camX += (nextW - oldW) / (2 * z)
    root.camY += (nextH - oldH) / (2 * z)
    root._saveCamera()
  }

  function zoomAt(screenX, screenY, factor) {
    const before = Model.screenToWorld({
      width: root.viewWidth, height: root.viewHeight,
      camX: root.camX, camY: root.camY, zoom: root.zoom
    }, screenX, screenY)
    const baseZoom = root._cameraMove?.anchor ? root._zoomTarget : root.zoom
    const next = Math.max(0.02, Math.min(64, baseZoom * factor))
    if (Math.abs(next - baseZoom) < 0.00001) return
    root._moveCamera(0, 0, next, { worldX: before.x, worldY: before.y, x: screenX, y: screenY })
  }

  function zoomBy(factor) { root.zoomAt(root.viewWidth / 2, root.viewHeight / 2, factor) }

  function resetZoom() {
    const baseZoom = root._cameraMove?.anchor ? root._zoomTarget : root.zoom
    root.zoomAt(root.viewWidth / 2, root.viewHeight / 2, 1 / baseZoom)
  }

  function fitTo(bounds) {
    if (bounds === null) return
    const w = Math.max(1, bounds.w + 80)
    const h = Math.max(1, bounds.h + 80)
    const next = Math.max(0.02, Math.min(4, Math.min(root.viewWidth / w, root.viewHeight / h)))
    root._moveCamera(bounds.x + bounds.w / 2, bounds.y + bounds.h / 2, next, null)
  }

  function zoomFit() {
    // Fit is about the page's visible content, so a frame's outside title is
    // included just as it is in an export; selection belongs to zoomSelection.
    const b = Model.exportBounds(root.doc, root.pageId, [])
    if (b === null) {
      root.setCamera(0, 0, 1)
      return
    }
    root.fitTo(b)
  }

  function zoomSelection() {
    if (root.selection.length === 0) return
    const b = Model.exportBounds(root.doc, root.pageId, root.selection)
    if (b !== null) root.fitTo(b)
  }

  // ---------------------------------------------------------------- tabs

  function _tabById(id) {
    for (let i = 0; i < root.tabs.length; i++)
      if (root.tabs[i].tabId === id) return root.tabs[i]
    return null
  }

  function _nextUntitledName() {
    const used = {}
    for (let i = 0; i < root.tabs.length; i++) {
      const tab = root.tabs[i]
      if (tab.path === "" && tab.name !== "") used[tab.name] = true
    }
    let n = 1
    while (used[n === 1 ? "Untitled" : "Untitled " + n] === true) n++
    return n === 1 ? "Untitled" : "Untitled " + n
  }

  function _makeTab(doc, path, name) {
    const cleanPath = String(path || "")
    const nextDoc = doc || Model.newDrawing()
    const tab = root.tabComponent.createObject(root, {
      tabId: Model.uid("tab"),
      path: cleanPath,
      name: name || "",
      savedText: Model.savedText(nextDoc)
    })
    tab.doc = nextDoc
    return tab
  }

  function _addTab(doc, path, name) {
    const tab = root._makeTab(doc, path, name)
    root.tabs = root.tabs.concat([tab])
    return tab
  }

  function _initTabs() {
    if (root.tabs.length > 0) return
    const tab = root._makeTab(null, "", "Untitled")
    root.tabs = [tab]
    root.activeTab = tab
  }

  function _activeTabIsPristine() {
    return root.activeTabId !== "" && root.currentPath === "" && !root.dirty
      && root.visibleShapes().length === 0
  }

  function _activeTabLabel() {
    const tab = root.activeTab
    if (tab === emptyTab) return "Untitled"
    return tab.path !== "" ? root._filename(tab.path) : tab.name
  }

  function _activateTab(id) {
    const tab = root._tabById(id)
    if (tab === null) return false
    if (id === root.activeTabId) return true
    surface.cancelGesture()
    if (root.textEditing) surface.commitEditor()
    if (root._cameraMove !== null) root.setCamera(root.camX, root.camY, root.zoom)
    const pendingAutosave = autosaveTimer.running
    autosaveTimer.stop()
    root._retireDocumentRequests()
    if (pendingAutosave && root.dirty) root.autosave()
    // Load the other document's camera without easing through the old scale.
    root._strokeActive = true
    root.activeTab = tab
    root.revision++
    root.styleRevision++
    root._loadCamera()
    root._strokeActive = false
    if (root.fileWatcher !== null) root.fileWatcher.reload()
    root.restoreFocus()
    return true
  }

  function newTab() {
    if (root.textEditing) surface.commitEditor()
    const next = Model.newDrawing()
    const tab = root._addTab(next, "", root._nextUntitledName())
    root._activateTab(tab.tabId)
    return true
  }

  function closeTab() {
    if (root.tabs.length === 0) return false
    if (root.textEditing) surface.commitEditor()
    if (root.dirty) {
      root._prompt("closeTab", [])
      return false
    }
    root._closeActiveTab()
    return true
  }

  // Middle-click, and the per-tab close button, can target a tab that is not
  // active. Activate it first so the ordinary dirty prompt and save path act
  // on the tab the pointer chose.
  function closeTabAt(id) {
    if (id === root.activeTabId) return root.closeTab()
    if (root._tabById(id) === null) return false
    root._activateTab(id)
    return root.closeTab()
  }

  function _closeActiveTab() {
    const index = root.tabs.findIndex(t => t.tabId === root.activeTabId)
    if (index < 0) return
    // A discarded tab must not leave its recovery copy behind, but a copy
    // owned by another tab must survive this close.
    if (root._recoveryOwner === root.activeTabId) root._removeRecovery()
    const closing = root.tabs[index]
    const next = root.tabs.slice()
    next.splice(index, 1)
    autosaveTimer.stop()
    root._retireDocumentRequests()
    root.activeTab = emptyTab
    root.tabs = next
    root._collectDiscardedImages(next)
    closing.destroy()
    if (next.length === 0) root._closeNow()
    else root._activateTab(next[Math.min(index, next.length - 1)].tabId)
  }

  // Keep the selected tab inside the scroll viewport after + or a switch.
  function _revealActiveTab() {
    try {
      if (tabsScroll === null || tabsScroll === undefined) return
      const kids = tabsRow.children
      for (let i = 0; i < kids.length; i++) {
        const chip = kids[i]
        if (chip === null || chip === undefined || chip.current !== true) continue
        const left = chip.x
        const right = left + chip.width
        if (left < tabsScroll.contentX) tabsScroll.contentX = left
        else if (right + 28 > tabsScroll.contentX + tabsScroll.width)
          tabsScroll.contentX = Math.max(0, Math.min(
            tabsScroll.contentWidth - tabsScroll.width,
            right + 28 - tabsScroll.width))
        return
      }
    } catch (e) { }
  }

  // ---------------------------------------------------------------- files

  function _filename(path) {
    const parts = String(path || "").split("/")
    return parts[parts.length - 1] || "Untitled"
  }

  function _readText(path) {
    if (String(path) === "") return ""
    ioReader.path = ""
    ioReader.path = String(path)
    if (!ioReader.waitForJob()) return ""
    return ioReader.text()
  }

  function _writeText(path, text) {
    if (String(path) === "" || String(text) === "") return false
    ioWriter.path = ""
    ioWriter.path = String(path)
    ioWriter.writeOk = true
    ioWriter.setText(String(text))
    return ioWriter.writeOk
  }

  function _defaultFileName(extension) {
    let name = root.currentPath !== ""
      ? root._filename(root.currentPath).replace(/\.[^.]*$/, "")
      : String(root._activeTabLabel())
    if (name === "") name = "Untitled"
    return Paths.home + "/" + name + "." + extension
  }

  function _pathParts(fullPath) {
    const target = String(fullPath ?? "")
    const cut = target.lastIndexOf("/")
    return {
      path: cut > 0 ? target.substring(0, cut) : Paths.home,
      name: cut >= 0 ? target.substring(cut + 1) : ""
    }
  }

  function _saveOptions(title, fullPath, filterName, globs) {
    const parts = root._pathParts(fullPath)
    return {
      mode: "save",
      title: title,
      path: parts.path,
      name: parts.name,
      filters: [{ name: filterName, globs: globs }]
    }
  }

  function _openPicker(kind, options, accept) {
    if (root.externalPickerOpen) return false
    root._pickerTab = root.activeTabId
    root._pickerDocEpoch = root._docEpoch
    root._pickerKind = kind
    root._pickerAccept = accept
    const id = root.picker.open({
      mode: String(options.mode ?? "open"),
      title: String(options.title ?? ""),
      currentFolder: String(options.path ?? ""),
      currentName: String(options.name ?? ""),
      filters: options.filters ?? []
    })
    if (id === 0) {
      root._clearPicker()
      return false
    }
    root._pickerId = id
    return true
  }

  function _clearPicker() {
    root._pickerId = 0
    root._pickerKind = ""
    root._pickerAccept = null
    root._pickerTab = ""
    root._pickerDocEpoch = 0
  }

  function _abortPicker() {
    if (root._pickerId !== 0) root.picker.cancel(root._pickerId)
    root._clearPicker()
  }

  function _finishPicker(chosen) {
    const kind = root._pickerKind
    const accept = root._pickerAccept
    const targetTab = root._pickerTab
    const targetEpoch = root._pickerDocEpoch
    root._clearPicker()
    if (typeof accept !== "function") return
    // Save/export/image pickers target the document they were opened for.
    // An open picker names a file, so switching tabs while browsing is fine.
    if (kind !== "open"
        && (targetTab !== root.activeTabId || targetEpoch !== root._docEpoch)) {
      root.notify("The document changed; request cancelled")
      return
    }
    accept(chosen)
  }

  function _openSavePicker(after) {
    return root._openPicker("save", root._saveOptions("Save Canvas",
      root._defaultFileName("canvas"), "Canvas", ["*.canvas"]),
      function(chosen) {
        let path = String(chosen)
        if (!/\.canvas$/i.test(path)) path += ".canvas"
        if (!root._saveTo(path, after) && root._promptCurrent(after)) root.promptAction = after
      })
  }

  function _openDrawingPicker() {
    root._openPicker("open", {
      mode: "open",
      title: "Open Canvas",
      path: Paths.home,
      filters: [
        { name: "Canvas", globs: ["*.canvas"] },
        { name: "Legacy Canvas JSON", globs: ["*.json"] }
      ]
    }, function(chosen) { root.openPath(String(chosen)) })
  }

  function save() {
    if (root.currentPath === "") {
      root._openSavePicker(null)
      return false
    }
    return root._saveTo(root.currentPath, null)
  }

  function saveAs() { root._openSavePicker(null) }

  function _imageRefs(assets) {
    return Object.values(assets).map(asset => asset.src)
  }

  function _managedImageUrl(src) {
    const path = FileUri.localAbsolutePath(src)
    const prefix = root._imageAssetDir + "/"
    if (!path.startsWith(prefix) || !/^[a-z0-9]{18}\.(png|jpg|webp|gif|bmp|svg)$/i.test(path.slice(prefix.length)))
      return ""
    return Paths.toFileUrl(path)
  }

  function _retainPublishedImages(assets) {
    if (root._provisionalImages.size === 0) return true
    const published = new Set(root._imageRefs(assets).map(root._managedImageUrl))
    const retained = root._recoveryImages.filter(src => !published.has(src))
    if (retained.length !== root._recoveryImages.length) {
      // Retire recovery ownership on disk before a path can reach a saved
      // drawing or the system clipboard.
      const recovery = root._readRecoveryRecord()
      if (recovery === null) return false
      recovery.recoveryImages = retained
      if (!root._writeText(root._recoveryPath(), JSON.stringify(recovery))) return false
      root._recoveryImages = retained
    }
    for (const src of published) root._provisionalImages.delete(src)
    return true
  }

  function _collectDiscardedImages(tabs) {
    if (root._provisionalImages.size === 0) return
    const inUse = new Set(root._recoveryImages)
    for (const tab of tabs) {
      for (const src of root._imageRefs(tab.doc.assets)) inUse.add(root._managedImageUrl(src))
      const snapshots = tab.undo.concat(tab.redo, tab.editBase ? [tab.editBase] : [])
      for (const snapshot of snapshots) {
        const document = JSON.parse(snapshot)
        for (const src of root._imageRefs(document.assets)) inUse.add(root._managedImageUrl(src))
      }
    }
    const paths = []
    for (const src of root._provisionalImages) {
      if (inUse.has(src)) continue
      paths.push(FileUri.localAbsolutePath(src))
      root._provisionalImages.delete(src)
    }
    if (paths.length > 0) Exec.rm(paths)
  }

  function _saveTo(path, after) {
    // Saving closes the text transaction first, so a blank spawn is rolled
    // back and an edit reaches the file through the normal commit edge.
    if (root.textEditing) surface.commitEditor()
    if (!root._retainPublishedImages(root.doc.assets)) {
      root.notify("Could not update Canvas recovery")
      return false
    }
    const previousName = root.doc.name
    root.doc.name = root._filename(path).replace(/\.[^.]*$/, "")
    const text = Model.stringify(root.doc, true)
    if (!root._writeText(path, text)) {
      root.doc.name = previousName
      root.notify("Save failed")
      return false
    }
    root.activeTab.diskText = text
    root.activeTab.path = String(path)
    root.activeTab.savedText = Model.savedText(root.doc)
    root.activeTab.dirty = false
    // Saving this tab retires the recovery it owned, not another tab's.
    if (root._recoveryOwner === root.activeTabId) root._removeRecovery()
    autosaveTimer.stop()
    root.notify("Saved " + root._filename(root.currentPath))
    if (after !== null && after !== undefined) root._performAction(after)
    return true
  }

  function _scheduleAutosave() { autosaveTimer.restart() }

  function autosave() {
    if (root.activeTabId === "") return
    // An open text edit is an uncommitted transaction. Never write it into the
    // document's own file; an untitled document's recovery copy may carry it,
    // and cancelEdit schedules a rewrite of the restored state.
    if (root._editBase !== null && root.currentPath !== "") return
    if (root.currentPath !== "") {
      const disk = root._readText(root.currentPath)
      if (root.activeTab.diskText !== null && disk !== root.activeTab.diskText) return
      if (!root._retainPublishedImages(root.doc.assets)) return
      const text = Model.stringify(root.doc, false)
      if (root._writeText(root.currentPath, text)) root.activeTab.diskText = text
      else root.notify("Autosave failed")
    } else {
      const supersedesRecovery = root._recoveryOwner === "" && root._recoveryImages.length > 0
      const recovery = Model.documentObject(root.doc, false)
      recovery.recoveryImages = root._imageRefs(root.doc.assets)
        .filter(src => root._provisionalImages.has(src))
      if (root._writeText(root._recoveryPath(), JSON.stringify(recovery))) {
        root._recoveryImages = recovery.recoveryImages
        root.recoveryAvailable = Object.keys(root.doc.shapes).length > 0
        root._recoveryOwner = root.activeTabId
        if (supersedesRecovery) root._collectDiscardedImages(root.tabs)
      }
    }
  }

  function _removeRecovery() {
    // Clearing synchronously keeps a replacement autosave from racing a
    // pending unlink and leaves no recovery reference when images are freed.
    if (!root._writeText(root._recoveryPath(), "{}")) return
    root.recoveryAvailable = false
    root._recoveryOwner = ""
    root._recoveryImages = []
  }

  function _recoveryPath() { return Paths.vibraniumState + "/canvas-recovery.json" }

  function _readRecoveryRecord() {
    try {
      return JSON.parse(root._readText(root._recoveryPath()))
    } catch (error) {
      return null
    }
  }

  function _checkRecovery() {
    const text = root._readText(root._recoveryPath())
    if (text === "" || text === "{}") return
    try {
      const doc = Model.parse(text)
      const owned = JSON.parse(text).recoveryImages
      const refs = new Set(root._imageRefs(doc.assets))
      root._recoveryImages = Array.isArray(owned)
        ? owned.map(root._managedImageUrl).filter(src => src !== "" && refs.has(src))
        : []
      for (const src of root._recoveryImages) root._provisionalImages.add(src)
      root.recoveryAvailable = Object.keys(doc.shapes).length > 0
    } catch (e) {
      root.recoveryAvailable = false
    }
  }

  function restoreRecovery() {
    const text = root._readText(root._recoveryPath())
    if (text === "" || text === "{}") {
      root.notify("No autosave to restore")
      return
    }
    try {
      const doc = Model.parse(text)
      if (root._activeTabIsPristine()) {
        root._loadActiveDoc(doc, "")
        // Recovered content has no save point; it stays dirty until saved.
        root.activeTab.savedText = ""
        root.activeTab.dirty = true
      } else {
        const tab = root._addTab(doc, "", root._nextUntitledName())
        tab.savedText = ""
        tab.dirty = true
        root._activateTab(tab.tabId)
      }
      // Restoring consumes the copy, whichever tab received it.
      root._removeRecovery()
      root.notify("Restored autosave")
    } catch (e) {
      root.notify("The autosave is not a Canvas document")
    }
  }

  // ---------------------------------------------------------------- prompt

  function _prompt(kind, discardedTabs) {
    root.promptAction = {
      kind: kind, tabId: root.activeTabId, epoch: root._docEpoch, discardedTabs: discardedTabs
    }
  }

  function _promptCurrent(action) {
    return action !== null && action !== undefined
      && action.tabId === root.activeTabId && action.epoch === root._docEpoch
  }

  function _performAction(action, discard) {
    if (!root._promptCurrent(action)) return
    if (action.kind === "closeTab") root._closeActiveTab()
    else if (action.kind === "close") {
      if (discard) autosaveTimer.stop()
      const discarded = discard ? action.discardedTabs.concat([action.tabId]) : action.discardedTabs
      root._confirmWindowClose(discarded)
    }
  }

  function resolvePrompt(choice) {
    const action = root.promptAction
    root.promptAction = null
    root.restoreFocus()
    if (!root._promptCurrent(action)) return
    if (choice === "discard") root._performAction(action, true)
    else if (choice === "save") {
      if (root.currentPath !== "") {
        if (!root._saveTo(root.currentPath, action)) root.promptAction = action
      } else if (!root._openSavePicker(action)) root.promptAction = action
    }
  }

  // ---------------------------------------------------------------- export

  // Whether an image lies inside the page/selection an export writes. An
  // image with no source still paints a placeholder, so it is still an image
  // an SVG cannot carry. ids is explicit so the menu can ask about a page
  // without inheriting a previous export's selection.
  function _inExportScope(id, ids) {
    const selected = ids || []
    if (selected.length === 0 || selected.indexOf(id) !== -1) return true
    for (let i = 0; i < selected.length; i++) {
      if (Model.descendants(root.doc, selected[i]).indexOf(id) !== -1) return true
    }
    return false
  }

  function _hasImages(ids, pageId) {
    void root.revision
    if (root.doc === null || root.doc.shapes === undefined) return false
    const page = pageId === undefined || pageId === "" ? root.pageId : pageId
    for (const id in root.doc.shapes) {
      const s = root.doc.shapes[id]
      if (s === null || s === undefined || s.type !== "image") continue
      if (s.page !== page) continue
      if (root._inExportScope(id, ids)) return true
    }
    return false
  }

  function beginExport(kind, selectionOnly) {
    // An SVG is geometry-only in this document format. A raster image cannot
    // be embedded without turning the file into something else, so refuse the
    // export instead of writing an SVG that silently drops the image.
    if (!root.hasContent) {
      root.notify("Nothing to export")
      return false
    }
    // The guard follows the same scope as the export: the selection when
    // selection-only export is requested, otherwise the current page. Nothing is committed
    // until the export is actually accepted.
    const ids = selectionOnly === true ? root.selection.slice() : []
    if (kind === "svg" && root._hasImages(ids, root.pageId)) {
      root.notify("SVG export can't include images")
      return false
    }
    const pageId = root.pageId
    const extension = kind === "svg" ? "svg" : "png"
    const label = kind === "svg" ? "SVG" : "PNG"
    return root._openPicker("export", root._saveOptions(
      kind === "svg" ? "Export SVG" : "Export PNG",
      root._defaultFileName(extension), label, ["*." + extension]),
      function(chosen) {
        let path = String(chosen)
        if (kind === "svg" && !/\.svg$/i.test(path)) path += ".svg"
        if (kind === "png" && !/\.png$/i.test(path)) path += ".png"
        root.exportKind = kind
        root.exportIds = ids
        root.exportPageId = pageId
        root._export(path)
      })
  }

  // A new export replaces any pending one: stop its timers, drop its path and
  // make its in-flight grab stale in one step.
  function _retireExport() {
    root._exportSeq++
    exportImageTimeout.stop()
    root._exportRequest = null
    root._exportPhase = ""
  }

  function _export(path) {
    root._retireExport()
    const ids = root.exportIds
    const pageId = root.exportPageId !== "" ? root.exportPageId : root.pageId
    if (root.exportKind === "svg") {
      const text = Model.toSvg(root.doc, pageId, ids, CanvasTheme.palette(root.dark), { padding: 28 })
      if (root._writeText(path, text)) root.notify("Exported SVG")
      else root.notify("SVG export failed")
      return
    }
    let b = Model.exportBounds(root.doc, pageId, ids)
    if (b === null) b = { x: -400, y: -300, w: 800, h: 600 }
    const pad = 28
    const box = { x: b.x - pad, y: b.y - pad, w: b.w + pad * 2, h: b.h + pad * 2 }
    const scale = Math.min(3, 4096 / Math.max(1, box.w, box.h))
    const width = Math.max(1, Math.round(box.w * scale))
    const height = Math.max(1, Math.round(box.h * scale))
    root.exportView = {
      width: width, height: height,
      camX: box.x + box.w / 2, camY: box.y + box.h / 2,
      zoom: width / box.w
    }
    const palette = CanvasTheme.palette(root.dark)
    root._exportRequest = {
      path: path, doc: Model.clone(root.doc), pageId: pageId, ids: ids.slice(),
      sources: root._exportImageSources(palette), palette: palette
    }
    root._exportPhase = "images"
    for (const source of root._exportRequest.sources) {
      if (!exportCanvas.isImageLoaded(source) && !exportCanvas.isImageLoading(source))
        exportCanvas.loadImage(source)
    }
    root._waitForExportImages(false)
  }

  function _exportImageSources(palette) {
    if (root.doc === null || root.doc.shapes === undefined) return []
    const sources = new Set()
    const page = root.exportPageId !== "" ? root.exportPageId : root.pageId
    for (const id in root.doc.shapes) {
      const shape = root.doc.shapes[id]
      if (!shape || shape.page !== page || !root._inExportScope(id, root.exportIds)) continue
      if (shape.type === "image") {
        const src = root.doc.assets[shape.assetId]?.src || shape.url || ""
        if (src !== "") sources.add(String(src))
      } else if (palette && shape.type === "geo" && shape.fill === "pattern") {
        sources.add(Model.patternUrl(Model.strokeColor(shape, palette), Model.patternTile(shape.w, shape.h)))
      }
    }
    return Array.from(sources)
  }

  function _waitForExportImages(timedOut) {
    const request = root._exportRequest
    if (request === null || root._exportPhase !== "images") return
    if (!timedOut && request.sources.some(source => !exportCanvas.isImageLoaded(source))) {
      if (!exportImageTimeout.running) exportImageTimeout.start()
      return
    }
    exportImageTimeout.stop()
    root._exportPhase = "paint"
    if (exportCanvas.available) exportCanvas.requestPaint()
  }

  function _grabExport() {
    const request = root._exportRequest
    if (request === null || root._exportPhase !== "paint" || root._exportPaintedSeq !== root._exportSeq) return
    const seq = root._exportSeq
    root._exportPhase = "grab"
    const started = exportCanvas.grabToImage(function(result) {
      if (seq !== root._exportSeq) return
      const saved = result?.saveToFile(request.path) === true
      root._retireExport()
      root.notify(saved ? "Exported PNG" : "PNG export failed")
    }, Qt.size(exportCanvas.width, exportCanvas.height))
    if (!started) {
      root._retireExport()
      root.notify("PNG export failed")
    }
  }

  function paintExport() {
    const request = root._exportRequest
    const ctx = exportCanvas.getContext("2d")
    if (request === null || ctx === null || root._exportPhase !== "paint") return
    Model.paint(ctx, request.doc, request.pageId, root.exportView, request.palette, {
      drawFamily: root.drawFamily,
      ids: request.ids,
      imageLoaded: src => exportCanvas.isImageLoaded(src),
      patternFor: (hex, tile) => {
        const url = Model.patternUrl(hex, tile)
        return exportCanvas.isImageLoaded(url) ? ctx.createPattern(url, "repeat") : null
      }
    })
    root._exportPaintedSeq = root._exportSeq
  }

  function _imageDropPath(url) {
    const path = FileUri.localAbsolutePath(url)
    if (!/\.(png|jpe?g|webp|bmp|gif|svg)$/i.test(path)) return ""
    return path
  }

  // The single import path for dropped, picked and pasted images. SVG keeps
  // its vector source; every raster is re-encoded by Qt at no more than 2048px
  // on its long edge, which is what the probe then measures. A failed scaling
  // still probes the original, and its true dimensions keep the crop box
  // honest.
  function _queueImage(path, world, pasted) {
    const source = String(path === undefined || path === null ? "" : path)
    if (source === "") return false
    if (root._pendingImage !== "") {
      root.notify("An image is already being added")
      return false
    }
    const seq = ++root._imageSeq
    root._pendingImage = source
    root._pendingImageName = root._filename(source)
    root._pendingImageOrigin = source
    root._pendingImageWorld = world
    root._pendingPasteSource = pasted ? source : ""
    if (/\.svg$/i.test(source)) {
      root._probeImage(source, seq)
      return true
    }
    const out = root._imageAssetDir + "/" + Model.randomId() + ".png"
    const made = VbHost.makeDirectory(root._imageAssetDir)
    if (!made || made.ok !== true) {
      root._probeImage(source, seq)
      return true
    }
    root._scaleImage(source, out, seq)
    return true
  }

  function _scaleImage(source, output, seq) {
    imageScaler.pendingSource = source
    imageScaler.pendingOutput = output
    imageScaler.pendingSeq = seq
    imageScaler.source = ""
    imageScaler.source = Paths.toFileUrl(source)
  }

  function _probeImage(source, seq) {
    root._pendingImage = String(source)
    imageProbe.requestSeq = seq
    imageProbe.source = ""
    imageProbe.source = Paths.toFileUrl(source)
  }

  // Replacing the active document (new tab, open, reload, close) retires an
  // import in flight. Without this, a scale or probe that finishes later
  // would drop the image into whichever document became active in the
  // meantime. The image sequence is the identity each deferred stage checks.
  function _cancelImageRequest() {
    if (root._pendingImage === "") return
    const storedCopy = root._pendingImage !== root._pendingImageOrigin ? root._pendingImage : ""
    root._imageSeq++
    root._pendingImage = ""
    root._pendingImageName = ""
    root._pendingImageOrigin = ""
    root._pendingImageWorld = null
    root._clipboardPastePending = false
    imageScaler.pendingSource = ""
    imageScaler.pendingOutput = ""
    imageScaler.pendingSeq = 0
    imageScaler.source = ""
    imageProbe.requestSeq = 0
    imageProbe.source = ""
    if (storedCopy !== "") Exec.rm(storedCopy)
    if (root._pendingPasteSource !== "" && root._pendingPasteSource !== storedCopy)
      Exec.rm(root._pendingPasteSource)
    root._pendingPasteSource = ""
  }

  function dropImage(path, world) {
    if (String(path) === "") return false
    if (root._pendingImage !== "") {
      root.notify("An image is already being added")
      return false
    }
    root._cancelClipboardPaste()
    return root._queueImage(path, world || { x: root.camX, y: root.camY }, false)
  }

  function pickImage(world) {
    if (root._pendingImage !== "") {
      root.notify("An image is already being added")
      return false
    }
    const at = { x: world.x, y: world.y }
    return root._openPicker("image", {
      mode: "open",
      title: "Insert Image",
      path: Paths.home,
      filters: [{ name: "Images", globs: ["*.png", "*.jpg", "*.jpeg", "*.webp",
        "*.bmp", "*.gif", "*.svg"] }]
    }, function(chosen) {
      root.dropImage(chosen, at)
    })
  }

  function _placeImage() {
    const world = root._pendingImageWorld || { x: root.camX, y: root.camY }
    const path = root._pendingImage
    const name = root._pendingImageName !== "" ? root._pendingImageName : root._filename(path)
    const pasteSource = root._pendingPasteSource
    const origin = pasteSource !== "" ? path : root._pendingImageOrigin || path
    if (pasteSource !== "" && pasteSource !== path) Exec.rm(pasteSource)
    root._pendingPasteSource = ""
    root._clipboardFallback = null
    imageProbe.requestSeq = 0
    root._pendingImage = ""
    root._pendingImageName = ""
    root._pendingImageOrigin = ""
    root._pendingImageWorld = null
    root._clipboardPastePending = false
    root._clipboardTab = ""
    if (path === "") return
    if (pasteSource !== "" || path !== origin) {
      const owned = root._managedImageUrl(path)
      if (owned !== "") root._provisionalImages.add(owned)
    }
    const w = Math.max(1, imageProbe.implicitWidth)
    const h = Math.max(1, imageProbe.implicitHeight)
    const max = 520
    const scale = Math.min(1, max / Math.max(w, h))
    const sw = Math.max(24, w * scale)
    const sh = Math.max(24, h * scale)
    const assetId = Model.uid("asset")
    root.edit("Insert image", () => {
      root.doc.assets[assetId] = {
        id: assetId, type: "image", name: name, mime: "",
        src: Paths.toFileUrl(path), w: w, h: h,
        origin: Paths.toFileUrl(origin)
      }
      const s = Model.addShape(root.doc, "image", {
        page: root.pageId, parent: root.pageId,
        x: world.x - sw / 2, y: world.y - sh / 2, w: sw, h: sh,
        assetId: assetId, altText: root._filename(path)
      })
      root.applyDefaultStyle(s)
      root.activeTab.selection = [s.id]
    })
  }

  function applyDefaultStyle(s) {
    const d = root.defaults
    s.color = d.color
    s.fill = d.fill
    s.dash = d.dash
    s.size = d.size
    s.font = d.font
    s.opacity = d.opacity
    s.textAlign = d.textAlign
    s.align = d.align
    s.valign = d.valign
  }

  // ---------------------------------------------------------------- ui helpers

  function notify(message) {
    root.toastActive = true
    root.toast = String(message)
    toastTimer.restart()
  }

  function restoreFocus() {
    Qt.callLater(root.focusCanvas)
  }

  // A press on the canvas reclaims the keyboard for the document. Without
  // this, a click on a control leaves focus on that control and bare keys
  // (Delete, tool letters) go to it instead of to the canvas key handler.
  function focusCanvas() {
    if (!win.visible || !win.active || root.textEditing || root.modalOpen) return
    content.forceActiveFocus()
  }

  // The file menu's rows, in the shared menu's record shape: the same
  // labels, shortcuts, icons and enablement the hand-drawn card carried,
  // read live so the grid row's label and the exports' enablement follow
  // the document. `runMenu` still dispatches on id, and the shortcuts
  // themselves stay app-level in keyPressed.
  readonly property var fileMenuEntries: [
    { id: "new", label: "New", shortcut: "Ctrl+N", icon: "file" },
    { id: "open", label: "Open", shortcut: "Ctrl+O", icon: "file-folder" },
    { id: "save", label: "Save", shortcut: "Ctrl+S", icon: "save" },
    { id: "saveAs", label: "Save as", shortcut: "Ctrl+Shift+S", icon: "save-all" },
    { id: "copy", label: "Copy", shortcut: "Ctrl+C", icon: "copy" },
    { id: "paste", label: "Paste", shortcut: "Ctrl+V", icon: "clipboard" },
    { separator: true },
    { id: "exportPng", label: "Export PNG", shortcut: "Ctrl+E", icon: "download", enabled: root.hasContent },
    { id: "exportSvg", label: "Export SVG", icon: "download", enabled: root.hasContent && !root._hasImages() },
    { id: "exportPngSelection", label: "Export selection PNG", icon: "crop", enabled: root.hasContent && root.selection.length > 0 },
    { separator: true },
    { id: "grid", label: root.grid ? "Hide grid" : "Show grid", icon: "grid" },
    { id: "restore", label: "Restore autosave", icon: "undo-2", enabled: root.recoveryAvailable },
    { id: "help", label: "Keyboard shortcuts", shortcut: "?", icon: "help" }
  ]

  function runMenu(id) {
    root.menuOpen = false
    if (id === "grid") root.restoreFocus()
    if (id === "new") root.newDocument()
    else if (id === "open") root._openDrawingPicker()
    else if (id === "save") root.save()
    else if (id === "saveAs") root.saveAs()
    else if (id === "exportPng") root.beginExport("png", false)
    else if (id === "exportSvg") root.beginExport("svg", false)
    else if (id === "exportPngSelection") root.beginExport("png", true)
    else if (id === "copy") root.copySelection()
    else if (id === "paste") root.pasteClipboard()
    else if (id === "grid") root.toggleGrid()
    else if (id === "restore") root.restoreRecovery()
    else if (id === "help") root.helpOpen = true
  }

  // Every context entry states whether the current selection can use it, so
  // the menu shows what applies instead of offering commands that quietly do
  // nothing.
  function contextActions() {
    const count = root.selection.length
    const s = root.primaryShape()
    const kind = s !== null ? s.type : ""
    const editable = kind === "text" || kind === "note" || kind === "geo"
      || kind === "arrow" || kind === "frame"
    let hasGroup = false
    let rotated = false
    for (let i = 0; i < root.selection.length; i++) {
      const shape = Model.shapeById(root.doc, root.selection[i])
      if (shape === null) continue
      if (shape.type === "group") hasGroup = true
      if (Math.abs(Number(shape.rotation) || 0) > 0.0001) rotated = true
    }
    return [
      { id: "edit", label: "Edit text", icon: "text", enabled: count === 1 && editable },
      { id: "duplicate", label: "Duplicate", icon: "copy", enabled: count > 0 },
      { id: "copy", label: "Copy", icon: "copy", enabled: count > 0 },
      { id: "paste", label: "Paste", icon: "clipboard", enabled: true },
      { id: "delete", label: "Delete", icon: "remove", enabled: count > 0 },
      { id: "group", label: "Group", icon: "group", enabled: count >= 2 },
      { id: "ungroup", label: "Ungroup", icon: "ungroup", enabled: hasGroup },
      { id: "crop", label: "Crop image", icon: "crop", enabled: count === 1 && kind === "image" },
      { id: "lock", label: "Lock / unlock", icon: "lock", enabled: count > 0 },
      { id: "unlockAll", label: "Unlock all", icon: "lock-keyhole-open", enabled: root._lockedShapeCount() > 0 },
      { id: "resetRotation", label: "Reset rotation", icon: "rotate-ccw", enabled: count > 0 && rotated },
      { id: "resetStyle", label: "Reset style", icon: "undo-2", enabled: count > 0 },
      { id: "front", label: "Bring to front", icon: "upload", enabled: count > 0 },
      { id: "back", label: "Send to back", icon: "download", enabled: count > 0 }
    ]
  }

  function requestContextMenu(x, y, world) {
    root.contextWorld = world
    const p = surface.mapToItem(content, x, y)
    root.contextX = p.x
    root.contextY = p.y
    if (root.selection.length === 0) {
      const hit = Model.hitTest(root.doc, root.pageId, world, Math.max(4, 8 / root.zoom))
      if (hit !== null) root.select([hit], false)
    }
    root.contextOpen = true
  }

  function runContext(id) {
    root.contextOpen = false
    root.restoreFocus()
    if (id === "edit") {
      if (root.primaryShape() !== null) root.editText(root.primaryShape().id)
    } else root.applyAction(id)
  }

  function keyPressed(event) {
    if (root.textEditing) return
    if (root.modalOpen) {
      if (root.stylePickerOpen) {
        if (event.key === Qt.Key_Escape) stylePanel.closeCustom()
        event.accepted = true
        return
      }
      if (event.key === Qt.Key_Escape) {
        if (root.cropShape !== "") root.cropShape = ""
        else {
          root.helpOpen = false
          root.resolvePrompt("cancel")
        }
        root.restoreFocus()
        event.accepted = true
      }
      return
    }
    if (event.key === Qt.Key_Space) {
      root._spaceHeld = true
      event.accepted = true
      return
    }
    if (event.key === Qt.Key_Escape) {
      if (root.menuOpen || root.contextOpen || root.helpOpen) {
        root.menuOpen = false
        root.contextOpen = false
        root.helpOpen = false
      } else root.select([], false)
      root.restoreFocus()
      event.accepted = true
      return
    }
    if (event.key === Qt.Key_Delete || event.key === Qt.Key_Backspace) {
      root.removeSelection()
      event.accepted = true
      return
    }
    if (event.key === Qt.Key_Left || event.key === Qt.Key_Right
        || event.key === Qt.Key_Up || event.key === Qt.Key_Down) {
      const shift = (event.modifiers & Qt.ShiftModifier) !== 0
      const step = shift ? 10 : 1
      const dx = event.key === Qt.Key_Left ? -step : event.key === Qt.Key_Right ? step : 0
      const dy = event.key === Qt.Key_Up ? -step : event.key === Qt.Key_Down ? step : 0
      if (root.selection.length > 0) root.nudge(dx, dy)
      else {
        // With nothing selected the arrows pan the camera; holding Shift
        // crosses the page faster. Moving the camera right makes the world
        // move left, which is what the arrow reads as.
        const pan = shift ? 96 : 24
        root.panBy(dx * pan, dy * pan)
      }
      event.accepted = true
      return
    }
    if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
      if (root.primaryShape() !== null) root.editText(root.primaryShape().id)
      event.accepted = true
      return
    }
    if ((event.modifiers & Qt.ControlModifier) !== 0 || (event.modifiers & Qt.AltModifier) !== 0)
      return
    const key = String(event.text || "").toLowerCase()
    if (key === "v") root.setTool("select")
    else if (key === "h") root.setTool("hand")
    else if (key === "d") root.setTool("draw")
    else if (key === "e") root.setTool("eraser")
    else if (key === "a") root.setTool("arrow")
    else if (key === "t") root.setTool("text")
    else if (key === "n") root.setTool("note")
    else if (key === "i") root.setTool("image")
    else if (key === "l") root.setTool("line")
    else if (key === "k") root.setTool("highlight")
    else if (key === "x") root.setTool("laser")
    else if (key === "f") root.setTool("frame")
    else if (key === "g") root.setTool("geo")
    else if (key === "q") root.toggleSticky()
    else if (key === "?") root.helpOpen = true
    else return
    event.accepted = true
  }

  function keyReleased(event) {
    if (event.key === Qt.Key_Space) {
      root._spaceHeld = false
      event.accepted = true
    }
  }

  // ---------------------------------------------------------------- window

  property Window win: Window {
    id: win

    visible: root._appVisible
    screen: root._screenFor(Ui.primaryScreen)
    color: Ui.solid("background_0")
    title: root.currentPath === "" ? "Canvas" : "Canvas — " + root._filename(root.currentPath)
    width: 1280
    height: 860
    minimumWidth: 760
    minimumHeight: 560

    onVisibleChanged: {
      if (!visible) {
        surface.cancelGesture()
        root._spaceHeld = false
        root._retireDocumentRequests()
        root._abortPicker()
        return
      }
      Qt.callLater(function() { if (win.visible) win.requestActivate() })
    }
    onActiveChanged: {
      if (active) root.restoreFocus()
      else root._spaceHeld = false
    }
    onClosing: close => {
      close.accepted = false
      root.requestClose()
    }

    Item {
      id: content

      anchors.fill: parent
      focus: true

      Keys.onPressed: event => root.keyPressed(event)
      Keys.onReleased: event => root.keyReleased(event)

      onActiveFocusChanged: {
        // Reclaim the canvas only when focus was genuinely dropped. A native
        // button or text field must be allowed to keep the focus it just took;
        // stealing it back between press and release is what made the top-bar
        // and prompt buttons feel dead.
        if (activeFocus || root.textEditing || !visible) return
        Qt.callLater(function() {
          if (root.window.activeFocusItem === null) root.focusCanvas()
        })
      }

      // The focus-mode reveal signal. A passive hover handler keeps every
      // press, drag and click on the canvas; only the pointer's edge proximity
      // decides whether a hidden pane slides back in.
      HoverHandler {
        id: chromeHover
        objectName: "canvasChromeHover"

      }

      Rectangle {
        id: topBar
        objectName: "canvasTopBar"

        anchors.left: parent.left
        anchors.right: parent.right
        y: root.topBarShown ? 0 : -height
        height: 48
        z: 200
        color: Ui.solid("background_1")
        border.width: 1
        // Opaque blend, not Ui.tint: Qt Quick paints a Rectangle's border
        // instead of the fill underneath it, so a translucent hairline over
        // the canvas exposes the page (and any image) in focus mode.
        border.color: Ui.mix("background_1", "foreground_1", 0.08)

        Behavior on y {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
        }

        HoverHandler {
          id: topBarHover
          objectName: "canvasTopBarHover"
        }

        // In focus mode the surface fills the window underneath the chrome.
        // Without a shield, a right-click on an empty part of the bar fell
        // through and opened the canvas context menu at the pointer.
        MouseArea {
          objectName: "canvasTopBarShield"

          anchors.fill: parent
          acceptedButtons: Qt.AllButtons
          onWheel: wheel => wheel.accepted = true
        }

        // Tabs are open files, not pages inside a shared document. They sit
        // centered in the bar, leaving the canvas edge itself uninterrupted.
        Item {
          id: tabsBar
          objectName: "canvasTabs"

          // The first tab starts flush at the window's left edge, so the
          // tabs read as built into the bar; the label keeps its own padding.
          anchors.left: parent.left
          anchors.right: rightGroup.left
          anchors.rightMargin: 12
          // The tabs span the whole bar, from its top edge to its bottom
          // edge, instead of floating as inset chips in the middle of it.
          anchors.top: parent.top
          anchors.bottom: parent.bottom

          Flickable {
            id: tabsScroll
            objectName: "canvasTabsScroll"

            anchors.fill: parent
            contentWidth: Math.max(width, tabsRow.width)
            contentHeight: height
            clip: true
            flickableDirection: Flickable.HorizontalFlick
            boundsBehavior: Flickable.StopAtBounds
            // The viewport width settles after the bar's right group lays
            // out; a reveal that ran with the wide provisional viewport must
            // be repeated once the final width is known.
            onWidthChanged: Qt.callLater(root._revealActiveTab)
            onContentWidthChanged: Qt.callLater(root._revealActiveTab)

            Row {
              id: tabsRow
              objectName: "canvasTabsRow"

              width: implicitWidth
              x: 0
              height: tabsScroll.height
              // Tabs touch, so the only lines in the strip are the separators
              // each tab draws on its right edge.
              spacing: 0

              // Delegate widths settle after the model grows; re-reveal when
              // the row has laid out so a new last tab is scrolled into view.
              onWidthChanged: Qt.callLater(root._revealActiveTab)

              Repeater {
                model: root.tabs

                delegate: Rectangle {
                  id: tabChip
                  objectName: "canvasTabChip"

                  required property var modelData
                  readonly property bool current: root.activeTabId === tabChip.modelData.tabId
                  // Reserve room for the in-tab close button in every tab, so
                  // revealing it on hover never moves the label.
                  // Horizontal padding inside a tab, from the spacing scale:
                  // the title sits Ui.l from the tab's left edge, and the
                  // close button's slot sits Ui.s from the separator on its
                  // right, with Ui.s between the title and the close slot.
                  readonly property int padTitle: Ui.l
                  readonly property int padEdge: Ui.s
                  readonly property int closeSlot: 18
                  width: Math.min(190, Math.max(96, tabLabel.implicitWidth + padTitle + padEdge + closeSlot + padEdge))
                  height: tabsRow.height
                  radius: 0
                  // No chip fill or outline: a tab is part of the bar's own
                  // surface. Only a faint wash on hover marks the pointer.
                  color: !tabChip.current && tabMouse.containsMouse
                    ? Ui.tint("foreground_1", 0.04) : "transparent"

                  Behavior on color { ColorAnim {} }

                  // Separator after every tab, inset from the edges, so the strip
                  // is divided by lines rather than by tile edges.
                  Rectangle {
                    objectName: "canvasTabSeparator"
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    // Inset from the bar's top and bottom edges (about 9px
                    // each), so it reads as a soft divider, not a cut.
                    height: Math.max(1, parent.height - 18)
                    width: 1
                    color: Ui.tint("foreground_1", 0.14)
                  }

                  Text {
                    id: tabLabel
                    objectName: "canvasTabLabel"
                    anchors.left: parent.left
                    anchors.leftMargin: tabChip.padTitle
                    anchors.right: parent.right
                    anchors.rightMargin: tabChip.padEdge + tabChip.closeSlot + tabChip.padEdge
                    anchors.verticalCenter: parent.verticalCenter
                    text: tabChip.modelData.path !== ""
                      ? root._filename(tabChip.modelData.path) : tabChip.modelData.name
                    // An unsaved tab is marked by its name, not by a dot
                    // crowding the title. Accent is the one state that cannot
                    // be mistaken for the ordinary active-tab foreground.
                    // With no box around it, the active tab is told apart by
                    // its label: bright and bold, where the others are dimmed.
                    color: tabChip.modelData.dirty ? Ui.solid("accent")
                      : tabChip.current ? Ui.solid("foreground_0")
                      : tabMouse.containsMouse ? Ui.tint("foreground_1", 0.9)
                      : Ui.tint("foreground_1", 0.6)
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontXs
                    font.bold: tabChip.current
                    horizontalAlignment: Text.AlignLeft
                    elide: Text.ElideRight

                    Behavior on color { ColorAnim {} }
                  }

                  MouseArea {
                    id: tabMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    acceptedButtons: Qt.LeftButton | Qt.MiddleButton
                    cursorShape: Qt.ArrowCursor
                    onClicked: function(mouse) {
                      if (mouse.button === Qt.MiddleButton) root.closeTabAt(tabChip.modelData.tabId)
                      else root._activateTab(tabChip.modelData.tabId)
                    }
                  }

                  // The close verb belongs to the tab it closes. It is always
                  // present on the active tab and fades in on hover elsewhere;
                  // middle-click works on the whole chip too.
                  IconButton {
                    id: closeTabButton
                    objectName: "canvasTabClose"

                    anchors.right: parent.right
                    anchors.rightMargin: tabChip.padEdge
                    anchors.verticalCenter: parent.verticalCenter
                    name: "xmark"
                    hoverColorKey: "red"
                    animationsEnabled: MotionPolicy.enabled
                    slotSize: 18
                    iconSize: 11
                    flat: true
                    takesFocus: false
                    visible: tabChip.current || tabMouse.containsMouse
                    onClicked: root.closeTabAt(tabChip.modelData.tabId)
                  }
                }
              }

              // New tab follows the last tab instead of living at the far edge
              // of the bar, so the whole strip (tabs + verb) stays one centred
              // group.
              // The row is now as tall as the bar; the wrapper keeps the
              // small "+" button centred in it instead of stuck to the top.
              Item {
                // Breathing room on both sides of the "+", so it neither
                // crowds the last tab's separator nor ends abruptly.
                width: canvasNewTab.slotSize + 2 * Ui.s
                height: tabsRow.height

                IconButton {
                  id: canvasNewTab
                  objectName: "canvasNewTab"
                  anchors.centerIn: parent
                  glyph: "+"
                  slotSize: 28
                  iconSize: 18
                  flat: true
                  takesFocus: false
                  onClicked: root.newTab()
                }
              }
            }
          }
        }

        Row {
          id: rightGroup
          anchors.right: parent.right
          anchors.rightMargin: 8
          anchors.verticalCenter: parent.verticalCenter
          spacing: 6

          IconButton {
            id: clearAllButton
            objectName: "canvasClearAll"
            anchors.verticalCenter: parent.verticalCenter
            name: "clear"
            slotSize: 30
            iconSize: 16
            flat: true
            takesFocus: false
            enabled: root.hasContent
            tipText: "Clear all"
            // A bare red glyph: Clear is destructive, but it does not need a
            // filled red button competing with the canvas actions.
            colorKey: root.hasContent ? "red" : "foreground_0"
            color: "transparent"
            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation {
                duration: MotionPolicy.scaled(Ui.fastMs)
                easing.type: Easing.OutCubic
              }
            }
            onClicked: root.clearAll()
          }

          IconButton {
            objectName: "canvasUndo"
            anchors.verticalCenter: parent.verticalCenter
            name: "undo-2"
            slotSize: 30
            iconSize: 16
            flat: true
            takesFocus: false
            enabled: root._undo.length > 0
            tipText: "Undo"
            onClicked: root.undo()
          }
          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            name: "redo-2"
            slotSize: 30
            iconSize: 16
            flat: true
            takesFocus: false
            enabled: root._redo.length > 0
            tipText: "Redo"
            onClicked: root.redo()
          }

          Rectangle {
            width: 1
            height: 20
            anchors.verticalCenter: parent.verticalCenter
            color: Ui.tint("foreground_1", 0.14)
          }

          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            name: "zoom-out"
            slotSize: 28
            iconSize: 15
            flat: true
            takesFocus: false
            tipText: "Zoom out"
            onClicked: root.zoomBy(0.85)
          }
          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            name: "zoom-in"
            slotSize: 28
            iconSize: 15
            flat: true
            takesFocus: false
            tipText: "Zoom in"
            onClicked: root.zoomBy(1.18)
          }
          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            glyph: "1:1"
            slotSize: 28
            flat: true
            tipText: "Reset zoom"
            onClicked: root.resetZoom()
          }
          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            glyph: "fit"
            slotSize: 28
            flat: true
            tipText: "Zoom to fit"
            onClicked: root.zoomFit()
          }

          Rectangle {
            width: 1
            height: 20
            anchors.verticalCenter: parent.verticalCenter
            color: Ui.tint("foreground_1", 0.14)
          }

          IconButton {
            objectName: "canvasThemeButton"
            anchors.verticalCenter: parent.verticalCenter
            // The icon names the canvas that is showing, not the one a click
            // would switch to: sun for light, moon for dark, monitor for the
            // live system theme. A click cycles through the three choices.
            name: root.themeMode === "system" ? "monitor" : (root.dark ? "moon" : "sun")
            slotSize: 28
            iconSize: 15
            flat: true
            takesFocus: false
            tipText: root.themeMode === "system" ? "System"
              : root.dark ? "Dark" : "Light"
            onClicked: root.cycleTheme()
          }
          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            name: "map"
            slotSize: 28
            iconSize: 15
            flat: true
            takesFocus: false
            bright: root.minimap
            tipText: "Toggle minimap"
            onClicked: root.toggleMinimap()
          }
          IconButton {
            anchors.verticalCenter: parent.verticalCenter
            name: "scan"
            slotSize: 28
            iconSize: 15
            flat: true
            takesFocus: false
            bright: root.focusMode
            tipText: "Focus mode"
            onClicked: root.focusMode = !root.focusMode
          }
          IconButton {
            id: menuButton
            anchors.verticalCenter: parent.verticalCenter
            name: "list"
            slotSize: 30
            iconSize: 16
            flat: true
            takesFocus: false
            tipText: "Menu"
            tipSuppressed: root.menuOpen
            onClicked: root.menuOpen = !root.menuOpen
          }
        }

      }

      Item {
        id: body

        // Focus mode turns the chrome into overlays, exactly as the media
        // viewer's bars do: the canvas keeps the whole window and the panes
        // slide in from the edge when the pointer reaches their band.
        anchors.top: root.focusMode ? parent.top : topBar.bottom
        anchors.bottom: parent.bottom
        anchors.left: parent.left
        anchors.right: parent.right

        CanvasToolbar {
          id: toolbar
          objectName: "canvasToolbar"

          x: root.toolbarShown ? 0 : -width
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          z: 20

          Behavior on x {
            enabled: MotionPolicy.enabled
            NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
          }


          HoverHandler {
            id: toolbarHover
            objectName: "canvasToolbarHover"
          }
          tool: root.tool
          geo: root.geo
          activeGeo: root.selectedGeo
          zoom: root.zoom
          sticky: root.toolLocked
          onToolPicked: id => root.setTool(id)
          onGeoPicked: id => root.setGeo(id)
          onStickyToggled: root.toggleSticky()
        }

        CanvasSurface {
          id: surface
          objectName: "canvasSurface"

          anchors.left: root.focusMode ? parent.left : toolbar.right
          anchors.right: parent.right
          anchors.rightMargin: root.styleDockWidth
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          host: root
          spaceHeld: root._spaceHeld
        }

        // A small dim under the shape palette gives the popup the same
        // foreground/background relationship as the menus and the picker.
        Rectangle {
          id: shapePaletteDim
          objectName: "canvasShapePaletteDim"

          anchors.fill: surface
          z: 19
          visible: toolbar.paletteOpen || shapePaletteDim.opacity > 0.001
          color: Ui.solid("background_0")
          opacity: toolbar.paletteOpen ? 0.22 : 0
          Behavior on opacity {
            enabled: MotionPolicy.enabled
            NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }
        }

        // Images dragged in from a file manager land at the pointer instead
        // of opening the picker.
        DropArea {
          id: imageDrop
          objectName: "canvasImageDrop"

          anchors.fill: surface
          z: 15

          onDropped: function(drop) {
            if (!drop.hasUrls || drop.urls.length === 0) return
            for (let i = 0; i < drop.urls.length; i++) {
              const path = root._imageDropPath(drop.urls[i])
              if (path === "") continue
              root.dropImage(path, surface.worldAt(drop.x, drop.y))
              return
            }
            root.notify("Drop an image file")
          }
        }

        Item {
          id: styleDock
          objectName: "canvasStyleDock"

          anchors.right: parent.right
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: 276
          clip: true
          z: 10
          transform: Translate {
            x: root.styleDockShown ? 0 : styleDock.width
            Behavior on x {
              enabled: MotionPolicy.enabled
              Glide { ms: Ui.normalMs }
            }
          }

          HoverHandler {
            id: styleHover
            objectName: "canvasStyleHover"
          }
          // Same shield for the inspector: its empty margins and the gaps
          // between chips must not read as canvas clicks.
          MouseArea {
            objectName: "canvasStyleDockShield"

            anchors.fill: parent
            acceptedButtons: Qt.AllButtons
            onWheel: wheel => wheel.accepted = true
          }
          CanvasStylePanel {
            id: stylePanel

            anchors.fill: parent
            host: root
            styleRevision: root.styleRevision
          }
        }

        // The inspector dims its own pane. The canvas and rail get the same
        // treatment, then a click-away shield so the picker behaves like a
        // modal overlay: one click outside the popup dismisses it instead of
        // drawing underneath.
        Rectangle {
          id: pickerCanvasDim
          objectName: "canvasPickerDim"

          anchors.left: parent.left
          anchors.right: parent.right
          anchors.rightMargin: styleDock.width
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          z: 39
          visible: root.stylePickerOpen || pickerCanvasDim.opacity > 0.001
          color: Ui.solid("background_0")
          opacity: root.stylePickerOpen ? 0.3 : 0
          Behavior on opacity {
            enabled: MotionPolicy.enabled
            NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }
        }

        MouseArea {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.rightMargin: styleDock.width
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          z: 40
          visible: root.stylePickerOpen
          onClicked: stylePanel.closeCustom()
          onWheel: wheel => wheel.accepted = true
        }

        CanvasMinimap {
          objectName: "canvasMinimap"

          visible: root.minimap
          anchors.right: parent.right
          anchors.rightMargin: root.styleDockWidth + 16
          anchors.top: parent.top
          anchors.topMargin: 16
          // Under the inspector (z 10): in focus mode the dock slides over
          // the minimap, not the other way round.
          z: 5
          host: root
          revision: root.revision
          pageId: root.pageId
          camX: root.camX
          camY: root.camY
          zoom: root.zoom
          viewW: root.viewWidth
          viewH: root.viewHeight
          dark: root.dark
        }
      }

      // The downscaler is an ordinary Image behind the opaque page: Qt decodes
      // it at the capped sourceSize, and grabToImage writes that scaled copy
      // to the asset directory. It must stay visible so the scene graph owns a texture;
      // the page above it means the user never sees the staging image.
      Image {
        id: imageScaler
        objectName: "canvasImageScaler"
        visible: true
        enabled: false
        z: -6
        asynchronous: true
        cache: false
        smooth: true
        sourceSize.width: 2048
        sourceSize.height: 2048
        width: implicitWidth
        height: implicitHeight

        property string pendingSource: ""
        property string pendingOutput: ""
        property int pendingSeq: 0

        onStatusChanged: {
          if (status === Image.Ready && pendingSource !== "") {
            const src = pendingSource
            const out = pendingOutput
            const seq = pendingSeq
            const dpr = root.window !== null && root.window.screen
              ? Math.max(0.001, Number(root.window.screen.devicePixelRatio) || 1) : 1
            const w = Math.max(1, Math.round(width / dpr))
            const h = Math.max(1, Math.round(height / dpr))
            grabToImage(function(result) {
              // A replaced or cancelled import must not clear the pending
              // fields of the request that replaced it.
              if (seq !== root._imageSeq) {
                if (out !== "") Exec.rm(out)
                return
              }
              const saved = result !== null && typeof result.saveToFile === "function"
                && result.saveToFile(out) !== false
              imageScaler.pendingSource = ""
              imageScaler.pendingOutput = ""
              imageScaler.pendingSeq = 0
              if (!saved && out !== "") Exec.rm(out)
              // A failed grab falls back to the original; the probe then
              // measures the real file, so the image is never cropped and the
              // document still opens without the stored copy.
              root._probeImage(saved ? out : src, seq)
            }, Qt.size(w, h))
          } else if (status === Image.Error && pendingSource !== "") {
            const src = pendingSource
            const out = pendingOutput
            const seq = pendingSeq
            if (seq !== root._imageSeq) {
              if (out !== "") Exec.rm(out)
              return
            }
            imageScaler.pendingSource = ""
            imageScaler.pendingOutput = ""
            imageScaler.pendingSeq = 0
            if (out !== "") Exec.rm(out)
            root._probeImage(src, seq)
          }
        }
      }

      Image {
        id: imageProbe
        visible: false
        asynchronous: true
        // No sourceSize here: the probe's implicit size is the real pixel
        // size of the source it will paint. Scaling the probe to 2048 while
        // the canvas still painted the full image made every large photo's
        // source rectangle cover only its top-left corner.
        property int requestSeq: 0

        onStatusChanged: {
          if (status === Image.Ready && root._pendingImage !== ""
              && requestSeq === root._imageSeq) root._placeImage()
          else if (status === Image.Error && root._pendingImage !== ""
              && requestSeq === root._imageSeq) {
            root._cancelClipboardPaste()
            root._cancelImageRequest()
            root.notify("That image could not be decoded")
          }
        }
      }

      // The export canvas sits behind the opaque app content; grabToImage
      // reads its own subtree, so being covered changes nothing about the file.
      Item {
        id: exportStage
        anchors.fill: parent
        z: -5

        Canvas {
          id: exportCanvas
          objectName: "canvasExportCanvas"
          width: root._exportRequest === null ? 1 : root.exportView.width
          height: root._exportRequest === null ? 1 : root.exportView.height
          contextType: "2d"
          renderStrategy: Canvas.Immediate
          readonly property string pendingPath: root._exportRequest?.path ?? ""
          onAvailableChanged: if (available && root._exportPhase === "paint") requestPaint()
          onPaint: root.paintExport()
          onPainted: root._grabExport()
          onImageLoaded: root._waitForExportImages(false)
        }
      }

      Rectangle {
        id: scrim
        objectName: "canvasScrim"

        anchors.fill: parent
        z: 230
        color: Ui.solid("background_0")
        visible: root.menuOpen || root.contextOpen || root.helpOpen || root.promptOpen
          || scrim.opacity > 0.001
        opacity: root.helpOpen || root.promptOpen ? 0.62
          : root.menuOpen || root.contextOpen ? 0.32 : 0
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
      }

      MouseArea {
        anchors.fill: parent
        visible: root.menuOpen || root.contextOpen || root.helpOpen || root.promptOpen
          || fileMenu.opacity > 0.001 || contextMenu.opacity > 0.001
          || helpCard.opacity > 0.001 || promptCard.opacity > 0.001
        z: 240
        onClicked: {
          root.menuOpen = false
          root.contextOpen = false
          if (!root.promptOpen) root.helpOpen = false
        }
        onWheel: wheel => wheel.accepted = true
      }

      ContextMenu {
        id: fileMenu
        objectName: "canvasFileMenu"

        // The window owns the open flag, so activation cannot break the
        // binding by closing the card itself; runMenu closes it instead.
        // Point placement clamps the card inside the window with its
        // right edge at the menu button's corner, as the hand-drawn card
        // aligned them.
        autoClose: false
        open: root.menuOpen
        entries: root.fileMenuEntries
        placement: "point"
        point: Qt.point(content.width - 8, topBar.height + 4)
        boundWidth: content.width
        boundHeight: content.height
        edge: 8
        // The width the hand-drawn card had; a wider entry still widens it.
        minWidth: 272
        z: 260
        onActivated: entry => root.runMenu(entry.id)
      }

      ContextMenu {
        id: contextMenu
        objectName: "canvasContextMenu"

        // The canvas owns the open flag and runContext closes it explicitly,
        // so activation must not break the `open` binding with its own close.
        autoClose: false
        open: root.contextOpen
        point: Qt.point(root.contextX, root.contextY)
        boundWidth: content.width
        boundHeight: content.height
        z: 270
        entries: root.contextActions()

        onActivated: entry => root.runContext(entry.id)
      }

      SoftShadow { host: helpCard; z: 299; opacity: helpCard.opacity }

      Card {
        id: helpCard
        objectName: "canvasHelpCard"

        visible: root.helpOpen || helpCard.opacity > 0.001
        opacity: root.helpOpen ? 1 : 0
        anchors.centerIn: parent
        z: 300
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        width: 620
        height: 520

        Item {
          anchors.fill: helpCard.contentArea

          Text {
            id: helpTitle
            anchors.left: parent.left
            anchors.top: parent.top
            text: "Keyboard shortcuts"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontL
            font.bold: true
          }

          Text {
            anchors.right: parent.right
            anchors.verticalCenter: helpTitle.verticalCenter
            text: "Esc to close"
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
          }

          Rectangle {
            id: helpTitleRule
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: helpTitle.bottom
            anchors.topMargin: 8
            height: 1
            color: Ui.tint("foreground_1", 0.12)
          }

          Row {
            id: helpHeader
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: helpTitleRule.bottom
            anchors.topMargin: 10
            height: 16

            Text {
              width: 176
              text: "Shortcut"
              color: Ui.tint("foreground_1", 0.55)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              font.bold: true
            }

            Text {
              text: "Action"
              color: Ui.tint("foreground_1", 0.55)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              font.bold: true
            }
          }

          Rectangle {
            id: helpHeaderRule
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: helpHeader.bottom
            anchors.topMargin: 4
            height: 1
            color: Ui.tint("foreground_1", 0.12)
          }

          Flickable {
            id: shortcutScroll
            objectName: "canvasShortcutTable"
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: helpHeaderRule.bottom
            anchors.bottom: parent.bottom
            anchors.topMargin: 6
            contentWidth: width
            contentHeight: shortcutColumn.implicitHeight
            clip: true
            boundsBehavior: Flickable.StopAtBounds

            Column {
              id: shortcutColumn
              width: shortcutScroll.width
              spacing: 0

              Repeater {
                model: root.shortcutRows

                delegate: Item {
                  required property var modelData
                  width: shortcutColumn.width
                  height: modelData.heading !== undefined ? 30 : 26

                  Text {
                    visible: modelData.heading !== undefined
                    anchors.left: parent.left
                    anchors.verticalCenter: parent.verticalCenter
                    text: modelData.heading || ""
                    color: Ui.tint("foreground_1", 0.55)
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontXs
                    font.bold: true
                  }

                  Text {
                    visible: modelData.heading === undefined
                    width: 176
                    anchors.left: parent.left
                    anchors.verticalCenter: parent.verticalCenter
                    text: modelData.key || ""
                    color: Ui.solid("foreground_0")
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontS
                    font.bold: true
                  }

                  Text {
                    visible: modelData.heading === undefined
                    anchors.left: parent.left
                    anchors.leftMargin: 176
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    text: modelData.action || ""
                    color: Ui.tint("foreground_0", 0.82)
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontS
                    elide: Text.ElideRight
                  }

                  Rectangle {
                    visible: modelData.heading === undefined
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.bottom: parent.bottom
                    height: 1
                    color: Ui.tint("foreground_1", 0.06)
                  }
                }
              }
            }
          }
        }
      }

      SoftShadow { host: promptCard; z: 309; opacity: promptCard.opacity }

      Card {
        id: promptCard
        objectName: "canvasPromptCard"

        visible: root.promptOpen || promptCard.opacity > 0.001
        opacity: root.promptOpen ? 1 : 0
        anchors.centerIn: parent
        z: 310
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        width: 420
        height: promptColumn.implicitHeight + 2 * Ui.outerPad

        WheelHandler { onWheel: wheel => wheel.accepted = true }

        Column {
          id: promptColumn

          anchors.fill: promptCard.contentArea
          spacing: 10

          Text {
            text: "Save changes?"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontL
            font.bold: true
          }
          Text {
            width: parent.width
            text: "The drawing has unsaved changes. Save them before closing?"
            color: Ui.tint("foreground_1", 0.75)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            wrapMode: Text.Wrap
          }
          Item { width: 1; height: 4 }
          Item {
            width: parent.width
            height: 34

            Row {
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              spacing: 8

              Button {
                objectName: "canvasPromptCancel"
                label: "Cancel"
                variant: "ghost"
                borderKey: "foreground_0"
                onClicked: root.resolvePrompt("cancel")
              }
              Button {
                objectName: "canvasPromptDiscard"
                label: "Discard"
                variant: "ghost"
                danger: true
                onClicked: root.resolvePrompt("discard")
              }
              Button {
                objectName: "canvasPromptSave"
                label: "Save"
                variant: "primary"
                onClicked: root.resolvePrompt("save")
              }
            }
          }
        }
      }

      CanvasCropDialog {
        anchors.fill: parent
        host: root
        shapeId: root.cropShape
        onClosed: {
          root.cropShape = ""
          root.restoreFocus()
        }
      }

      // The app-level modal veil for the shared picker. It sits above every
      // Canvas surface, including menus and the crop card, so a click cannot
      // reach the document while the picker owns the interaction.
      Rectangle {
        id: externalPickerShield
        objectName: "canvasExternalPickerShield"

        anchors.fill: parent
        z: 500
        visible: root.externalPickerOpen || externalPickerShield.opacity > 0.001
        color: Ui.solid("background_0")
        opacity: root.externalPickerOpen ? 0.55 : 0
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }

        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.AllButtons
          hoverEnabled: true
          onWheel: wheel => wheel.accepted = true
        }
      }

      SoftShadow { host: toast; z: 319; opacity: toast.opacity }

      Card {
        id: toast
        objectName: "canvasToast"

        property real progress: root.toastActive ? 1 : 0
        visible: progress > 0
        opacity: progress
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottom: parent.bottom
        anchors.bottomMargin: 16
        z: 320
        width: toastLabel.implicitWidth + 2 * Ui.outerPad
        height: toastLabel.implicitHeight + 2 * Ui.outerPad
        captureInput: false

        Behavior on progress {
          enabled: MotionPolicy.enabled
          Glide {}
        }

        transform: Translate { y: 12 * (1 - toast.progress) }

        Text {
          id: toastLabel
          objectName: "canvasToastLabel"
          anchors.centerIn: toast.contentArea
          text: root.toast
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontL
        }
      }

      // ------------------------------------------------------------ shortcuts

      Shortcut { sequence: "Ctrl+N"; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root.newDocument() }
      Shortcut { sequence: "Ctrl+T"; enabled: root.shortcutsEnabled; onActivated: root.newTab() }
      Shortcut { sequence: "Ctrl+W"; enabled: root.shortcutsEnabled; onActivated: root.closeTab() }
      Shortcut { sequence: "Ctrl+O"; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root._openDrawingPicker() }
      Shortcut { sequence: "Ctrl+S"; enabled: root.shortcutsEnabled; onActivated: root.save() }
      Shortcut { sequence: "Ctrl+Shift+S"; enabled: root.shortcutsEnabled; onActivated: root.saveAs() }
      Shortcut { sequence: "Ctrl+B"; enabled: root.shortcutsEnabled; onActivated: root.applyRichStyle("bold") }
      Shortcut { sequence: "Ctrl+I"; enabled: root.shortcutsEnabled; onActivated: root.applyRichStyle("italic") }
      Shortcut { sequence: "Ctrl+U"; enabled: root.shortcutsEnabled; onActivated: root.applyRichStyle("underline") }
      Shortcut { sequence: "Ctrl+E"; enabled: root.shortcutsEnabled; onActivated: root.beginExport("png", false) }
      Shortcut { sequence: "Ctrl+Z"; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root.undo() }
      Shortcut { sequence: "Ctrl+Shift+Z"; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root.redo() }
      Shortcut { sequence: "Ctrl+Y"; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root.redo() }
      Shortcut { sequence: "Ctrl+D"; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root.duplicateSelection() }
      Shortcut { sequence: "Ctrl+C"; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root.copySelection() }
      Shortcut { sequence: "Ctrl+V"; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root.pasteClipboard() }
      Shortcut { sequence: "Ctrl+A"; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root.select(root.visibleShapes().map(s => s.id), false) }
      Shortcut { sequence: "Ctrl+G"; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root.applyAction("group") }
      Shortcut { sequence: "Ctrl+Shift+G"; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root.applyAction("ungroup") }
      Shortcut { sequence: "Ctrl+]"; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root.applyAction("front") }
      Shortcut { sequence: "Ctrl+["; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root.applyAction("back") }
      Shortcut { sequence: "Ctrl+0"; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root.resetZoom() }
      Shortcut { sequence: "Ctrl+1"; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root.zoomFit() }
      Shortcut { sequence: "Ctrl+2"; enabled: root.shortcutsEnabled && !root.textEditing; onActivated: root.zoomSelection() }
      // A native control keeps keyboard focus after a click, so the canvas
      // key handler alone would not see Delete while the style or top bar
      // owns focus. The canvas MouseArea claims focus on a press and forwards
      // the key too; this window shortcut is the route for every other focus
      // owner. Text fields and the color picker keep their own Delete.
      Shortcut {
        sequence: "Delete"
        enabled: root.shortcutsEnabled && !root.textEditing && !root.stylePickerOpen
        onActivated: root.removeSelection()
      }
      Shortcut {
        sequence: "Backspace"
        enabled: root.shortcutsEnabled && !root.textEditing && !root.stylePickerOpen
        onActivated: root.removeSelection()
      }
    }
  }
}
