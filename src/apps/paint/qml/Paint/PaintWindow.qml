pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Io 1.0
import Vibranium.Host 1.0
import "lib/CanvasTheme.js" as CanvasTheme
import "../Vibranium/Common/Core/math/Color.js" as Color
import "../Vibranium/Common/Core/theme/Appearance.js" as Appearance
import "PaintModel.js" as Model
import "PaintTools.js" as Tools

// A Paint window. The holder is a plain QtObject, like Canvas and the media
// player: a Window declared inside a QQuickItem becomes a rendered surface
// inside that item instead of a native toplevel, so the window is a property
// of this object and the controller loads the file the same way.
QtObject {
  id: root

  property Window window: nativeWindow
  property var controller: null

  // Whether the controller currently presents this holder (a holder
  // built without a controller maps on its own, for probes).
  readonly property bool _appVisible: root.controller === null
    || (root.controller.appVisible === true && root.controller.window === root)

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

  // Document
  property int docWidth: 1920
  property int docHeight: 1080
  property string currentPath: ""
  property bool dirty: false
  property int _savedStateId: 0
  property bool _presented: false
  // The last session temp artwork this window wrote (or restored from).
  // A checkpoint taken mid-stroke or mid-load references it instead of
  // ending the gesture to capture the in-flight pixels.
  property string _sessionImagePath: ""
  property bool _restoreImagePending: false
  readonly property string _sessionTempPath: Paths.vibraniumState === ""
    ? "" : Paths.vibraniumState + "/apps/org.vibranium.Paint/session.png"
  readonly property int sessionImageLimit: 8 * 1024 * 1024
  // Cheap identity only: no hover, cursor or zoom state.
  readonly property var sessionKey: [root.dirty, root.currentPath, root.docWidth,
    root.docHeight, surface.stateId, root._savedStateId]

  // Tools and ink
  property string tool: "brush"
  property string ink: "#1d1d1d"
  property real brushSize: 6

  // Appearance
  property string themeMode: "system"
  readonly property color systemBackground: VbContext.theme.color("background_0")
  readonly property bool dark: Appearance.isDark(root.themeMode, root.systemBackground)
  readonly property string paper: CanvasTheme.palette(root.dark).background
  readonly property var palette: CanvasTheme.palette(root.dark)
  readonly property var paletteColors: CanvasTheme.colors.concat(["white"])
  // One optical tile size for the palette grid and the width lane beside it.
  readonly property int inkTileSize: 22

  // Saving
  property string saveFormat: "png"

  // Chrome
  property string toast: ""
  property bool toastActive: false
  property bool pickerOpen: false
  property bool menuOpen: false
  property bool closePromptOpen: false
  property string pendingAction: ""
  property bool spaceHeld: false
  property bool focusMode: false
  // Chrome spawns with the window in its resting place. The bars animate for
  // focus mode and edge reveals, not for the first layout of a new window.
  property bool chromeReady: false
  readonly property int chromeHoverBand: 32
  readonly property bool hoverNearTop: root.focusMode && chromeHover.hovered
    && chromeHover.point.position.y <= root.chromeHoverBand
  readonly property bool hoverNearLeft: root.focusMode && chromeHover.hovered
    && chromeHover.point.position.x <= root.chromeHoverBand
  readonly property bool hoverNearBottom: root.focusMode && chromeHover.hovered
    && chromeHover.point.position.y >= content.height - root.chromeHoverBand
  readonly property bool topBarHovered: topBarHover.hovered
  readonly property bool toolRailHovered: toolRailHover.hovered
  readonly property bool bottomBarHovered: bottomBarHover.hovered
  readonly property bool topBarShown: !root.focusMode || root.hoverNearTop
    || root.topBarHovered || root.menuOpen || root.closePromptOpen
  readonly property bool toolRailShown: !root.focusMode || root.hoverNearLeft
    || root.toolRailHovered
  readonly property bool bottomBarShown: !root.focusMode || root.hoverNearBottom
    || root.bottomBarHovered || root.pickerOpen
  property var _pickerAccept: null
  property int _pickerId: 0
  property string _lastPaper: ""
  property bool _lastDark: false

  readonly property bool externalPickerOpen: root._pickerId !== 0
  readonly property bool modalOpen: root.closePromptOpen
    || root.pickerOpen || root.menuOpen || root.externalPickerOpen
  readonly property bool shortcutsEnabled: root.window?.visible === true && !root.modalOpen
  readonly property bool canSave: root.currentPath !== "" && root.dirty
    && !root.externalPickerOpen
  readonly property string toolLabel: Tools.meta(root.tool).label
  readonly property string title: root.currentPath === ""
    ? "Paint" : "Paint — " + Model.titleForPath(root.currentPath)

  // The app menu mirrors Canvas: file commands and one row per export format.
  readonly property var menuEntries: [
    { id: "new", label: "New canvas", icon: "brush" },
    { id: "open", label: "Open drawing…", icon: "file-folder" },
    { id: "save", label: "Save", icon: "save", enabled: root.canSave },
    { id: "saveAs", label: "Save as…", icon: "save-all" },
    { id: "saveJson", label: "Save drawing JSON…", icon: "save" },
    { separator: true },
    { id: "exportPng", label: "Export PNG", icon: "download", enabled: root.dirty },
    { id: "exportJpg", label: "Export JPG", icon: "download", enabled: root.dirty },
    { id: "exportWebp", label: "Export WebP", icon: "download", enabled: root.dirty },
    { id: "exportPpm", label: "Export PPM", icon: "download", enabled: root.dirty }
  ]

  // The drawing area starts at the largest connected output.
  readonly property var defaultSize: Model.largestMonitorSize(
    VbHost.screens ?? [],
    Ui.primaryScreen !== null ? Ui.primaryScreen.width : 1920,
    Ui.primaryScreen !== null ? Ui.primaryScreen.height : 1080)

  Component.onCompleted: {
    root._lastPaper = root.paper
    root._lastDark = root.dark
    root.docWidth = Model.clampDimension(root.defaultSize.width)
    root.docHeight = Model.clampDimension(root.defaultSize.height)
    root._loadPreferences()
    // The surface was built with the 1920x1080 placeholder. Fit the camera
    // once the monitor-sized document has replaced it.
    surface.zoomFit()
  }

  // Paper changes for two reasons: the user picked an appearance, or the host
  // switched between light and dark while System is active. Both must remap
  // the sheet and keep a palette ink readable, not just the chrome.
  onFocusModeChanged: if (root.focusMode && root.pickerOpen) root.pickerOpen = false

  onPaperChanged: {
    if (root._lastPaper === "" || root._lastPaper === root.paper) {
      root._lastPaper = root.paper
      root._lastDark = root.dark
      return
    }
    const previousDark = root._lastDark
    root._lastPaper = root.paper
    root._lastDark = root.dark
    root.ink = root._remapInk(root.ink, previousDark, root.dark)
    // The remapped palette ink is the value that must survive a restart. A
    // theme change persists immediately, before this derived update runs, so
    // write the corrected ink on its own debounce as well.
    root._persistPreferences()
  }

  Component.onDestruction: {
    toastClock.stop()
    prefsClock.stop()
    root._writePreferences()
    root._cancelPicker()
  }

  // The portal chooser adapter: one live request, finished(result)
  // with response 0/1/2, local FileDialog fallback without a portal.
  property Chooser picker: Chooser {
    parentWindow: root.window
  }

  property Connections pickerLink: Connections {
    target: root.picker
    function onFinished(id, result) {
      if (id !== root._pickerId) return
      const accept = root._pickerAccept
      root._pickerId = 0
      root._pickerAccept = null
      if (result?.response === 0) {
        if (typeof accept === "function" && root.window?.visible === true)
          accept(result.paths?.[0] ?? "")
      } else if (root.window?.visible === true) {
        root._focusCanvas()
      }
    }
  }

  function _cancelPicker() {
    if (root._pickerId !== 0) root.picker.cancel(root._pickerId)
    root._pickerId = 0
    root._pickerAccept = null
  }

  // ---------------------------------------------------------------- lifecycle

  function _focusCanvas() {
    if (content) content.forceActiveFocus()
  }

  function acceptPendingRequest() {
    const first = !root._presented
    root._presented = true
    if (!first) return
    const request = root.controller?.takeRequest() ?? null
    if (request !== null && request !== undefined && request.kind === "new")
      root.newDocument(request.width, request.height, false)
    else if (request !== null && request !== undefined && request.kind === "open" && request.path)
      root.openStandalonePath(request.path)
    else if (request !== null && request !== undefined && request.kind === "restore")
      root.restoreSession(request.session)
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
  // can rebuild this window. Pixels live in the surface's retained artwork,
  // so the checkpoint is a tiny record plus a transparent PNG temp file in
  // the state directory (size-bounded), never a data URL in the session.
  function sessionSnapshot() {
    const record = {
      version: 1,
      path: root.currentPath,
      width: root.docWidth,
      height: root.docHeight,
      dirty: root.dirty
    }
    const tempPath = root._sessionTempPath
    const busy = surface._drawing || surface._pendingImageUrl !== ""
    if (tempPath !== "" && !busy && surface.flushArt()
        && surface._pendingImageUrl === "") {
      const dataUrl = surface.dataUrl()
      if (dataUrl !== "") {
        if (root._pngBytes(dataUrl) <= root.sessionImageLimit) {
          if (surface.saveTransparentArtwork(tempPath)) {
            record.imagePath = tempPath
            root._sessionImagePath = tempPath
            return record
          }
        } else {
          // Over budget the temp artwork is dropped rather than kept
          // pointing at a stale or oversized file.
          record.truncated = true
          root._sessionImagePath = ""
          Exec.rm([tempPath])
          return record
        }
      }
    }
    // Mid-stroke or mid-load: capture the previous committed artwork, or
    // say so. The debounce never ends the user's gesture.
    if (root._sessionImagePath !== "")
      record.imagePath = root._sessionImagePath
    else
      record.truncated = true
    return record
  }

  function _pngBytes(dataUrl) {
    const comma = dataUrl.indexOf(",")
    const payload = comma >= 0 ? dataUrl.slice(comma + 1) : dataUrl
    let padding = 0
    if (payload.endsWith("==")) padding = 2
    else if (payload.endsWith("=")) padding = 1
    return Math.floor(payload.length * 3 / 4) - padding
  }

  function restoreSession(state) {
    if (state === null || typeof state !== "object") return false
    // Dimensions first: the surface sizes its artwork canvas from them, and
    // the image adoption below must land at the checkpointed size.
    root.docWidth = Model.clampDimension(Number(state.width) || 0)
    root.docHeight = Model.clampDimension(Number(state.height) || 0)
    root.currentPath = String(state.path ?? "")
    const dirty = state.dirty === true
    const imagePath = String(state.imagePath ?? "")
    let imageUrl = ""
    let missing = false
    if (imagePath !== "") {
      if (root._readText(imagePath) !== "") {
        imageUrl = Paths.toFileUrl(imagePath)
        root._sessionImagePath = imagePath
      } else {
        missing = true
      }
    }
    root._restoreImagePending = imageUrl !== ""
    surface.loadArtwork(imageUrl)
    root._savedStateId = dirty ? -1 : surface.stateId
    root.dirty = dirty
    if (state.truncated === true) {
      root._savedStateId = -1
      root.dirty = true
      root.notify("The artwork was too large to restore from the checkpoint")
    } else if (missing) {
      root._savedStateId = -1
      root.dirty = true
      root.notify("The checkpoint artwork is missing; the canvas is unsaved")
    }
    root._focusCanvas()
    return true
  }

  // The standalone Open dispatch: project JSON loads as a drawing,
  // anything else is an image opened onto a fresh sheet.
  function openStandalonePath(path) {
    if (/\.json$/i.test(String(path)))
      return root.loadProjectFrom(path) === true
    return root.openImageFile(path) === true
  }

  // Open a plain image file as a fresh document (the Open verb for
  // non-project files): the image lands on a monitor-sized sheet,
  // clean, at its path.
  function openImageFile(path) {
    root.newDocument(0, 0, false)
    root.currentPath = String(path)
    surface.loadArtwork(Paths.toFileUrl(String(path)))
    root._savedStateId = surface.stateId
    root.dirty = false
    root.menuOpen = false
    root._focusCanvas()
    return true
  }


  function requestClose() {
    surface.finishGesture()
    // A fill or picker click can still be queued for the next Canvas paint.
    // Commit it before deciding whether the document is clean.
    surface.flushArt()
    if (root.modalOpen) return false
    if (!root.dirty) {
      root._closeNow()
      return true
    }
    root.pendingAction = "close"
    root.closePromptOpen = true
    return false
  }

  function newDocument(width, height, announce) {
    if (root.pickerOpen) root.pickerOpen = false
    root.menuOpen = false
    root.closePromptOpen = false
    root.pendingAction = ""
    surface.cancelGesture()
    const w = Model.clampDimension(width || root.defaultSize.width)
    const h = Model.clampDimension(height || root.defaultSize.height)
    root.docWidth = w
    root.docHeight = h
    root.currentPath = ""
    surface.resetDocument()
    root._savedStateId = surface.stateId
    root.dirty = false
    root._persistPreferences(true)
    // The first canvas is part of opening the app, not an action the user
    // needs a toast for; explicit New commands still announce their size.
    if (announce !== false) root.notify("New canvas " + w + " × " + h)
    root._focusCanvas()
    return true
  }

  function confirmDiscard() {
    root.closePromptOpen = false
    root.pendingAction = ""
    root._closeNow()
  }

  function confirmSave() {
    // A save with no path opens the picker; saveTo finishes the close once the
    // file is actually written. Closing here would discard the prompt while
    // the chooser is still up.
    root.save()
  }

  function cancelPrompt() {
    root.pendingAction = ""
    root.closePromptOpen = false
    root._focusCanvas()
  }

  // ---------------------------------------------------------------- tools

  function setTool(id) {
    const next = Tools.resolve(id)
    if (next === root.tool) return
    // A shortcut can land while the pointer still owns a stroke. Finish that
    // stroke against its own tool before the next gesture starts.
    surface.finishGesture()
    root.tool = next
    root._persistPreferences()
  }

  function setInk(value, persist) {
    const c = Color.parse(String(value ?? ""))
    if (c === null) return
    root.ink = Color.hex6(c)
    if (persist === true) root._persistPreferences()
  }

  function customizeInk() {
    root.pickerOpen = !root.pickerOpen
  }

  function stepBrush(direction) {
    root.brushSize = Tools.stepSize(root.brushSize, direction)
    root._persistPreferences()
  }

  function undo() {
    surface.finishGesture()
    surface.undo()
  }

  function redo() {
    surface.finishGesture()
    surface.redo()
  }

  function clearCanvas() {
    surface.finishGesture()
    // A blank sheet has no clearable pixels; do not dirty it or announce a
    // clear that would be a no-op.
    if (!surface.canClear) return false
    const undoable = surface.clearCanvas()
    // A large clear drops history and starts the same state id as a fresh
    // sheet. Keep the saved baseline unreachable so it still reads dirty.
    if (!undoable) root._savedStateId = -1
    root.dirty = true
    root.notify(undoable ? "Canvas cleared" : "Canvas cleared · undo history reset")
  }

  // ---------------------------------------------------------------- appearance

  function setThemeMode(mode) {
    const next = Appearance.normalize(mode)
    if (next === root.themeMode) return
    // onPaperChanged owns the recolor and ink remap, so a host-driven System
    // switch and an explicit pick take the same path.
    root.themeMode = next
    root._persistPreferences(true)
  }

  function cycleTheme() {
    root.setThemeMode(Appearance.next(root.themeMode))
  }

  // A palette color follows its name into the other appearance; a custom hex
  // is the user's own choice and is left alone.
  function _remapInk(value, oldDark, newDark) {
    const wanted = String(value).toLowerCase()
    const names = CanvasTheme.colors.concat(["white"])
    for (let i = 0; i < names.length; i++) {
      const before = CanvasTheme.swatch(CanvasTheme.palette(oldDark), names[i]).solid
      if (String(before).toLowerCase() !== wanted) continue
      return CanvasTheme.swatch(CanvasTheme.palette(newDark), names[i]).solid
    }
    return value
  }

  // ---------------------------------------------------------------- saving

  function save() {
    surface.finishGesture()
    if (root.externalPickerOpen) return false
    if (root.currentPath === "") return root.openSavePicker()
    return root.saveTo(root.currentPath)
  }

  function saveAs() {
    surface.finishGesture()
    if (root.externalPickerOpen) return false
    return root.openSavePicker()
  }

  function _defaultSavePath() {
    if (root.currentPath !== "") return root.currentPath
    return Paths.home + "/" + Model.fileNameFor("Untitled", root.saveFormat)
  }

  function _startPicker(title, filters, filename, save, accept) {
    if (root.externalPickerOpen) return false
    const target = String(filename ?? "")
    const cut = target.lastIndexOf("/")
    const dir = cut > 0 ? target.substring(0, cut) : Paths.home
    const name = cut >= 0 ? target.substring(cut + 1) : ""
    root._pickerAccept = accept
    const id = root.picker.open({
      mode: save !== false ? "save" : "open",
      title: title,
      filters: filters,
      currentFolder: dir,
      currentName: name
    })
    if (id === 0) {
      root._pickerAccept = null
      return false
    }
    root._pickerId = id
    return true
  }

  function openSavePicker() {
    return root._startPicker("Save Painting", [
      { name: "PNG", globs: ["*.png"] },
      { name: "JPEG", globs: ["*.jpg", "*.jpeg"] },
      { name: "WebP", globs: ["*.webp"] },
      { name: "PPM", globs: ["*.ppm"] },
      { name: "Paint JSON", globs: ["*.json"] }
    ], root._defaultSavePath(), true, function(chosen) { root.saveTo(chosen) })
  }

  function openProjectPicker() {
    return root._startPicker("Open painting", [
      { name: "Paint JSON", globs: ["*.json"] }
    ], Paths.home + "/", false, function(chosen) { root.loadProjectFrom(chosen) })
  }

  function _defaultProjectPath() {
    const base = root.currentPath !== ""
      ? Model.titleForPath(root.currentPath).replace(/\.[^.]*$/, "") : "Untitled"
    return Paths.home + "/" + (base === "" ? "Untitled" : base) + ".json"
  }

  function _writeText(path, text) {
    if (String(path) === "" || String(text) === "") return false
    projectWriter.path = ""
    projectWriter.path = String(path)
    projectWriter.writeOk = true
    projectWriter.setText(String(text))
    return projectWriter.writeOk
  }

  function _readText(path) {
    if (String(path) === "") return ""
    projectReader.path = ""
    projectReader.path = String(path)
    if (!projectReader.waitForJob()) return ""
    return projectReader.text()
  }

  function saveProjectTo(path) {
    surface.finishGesture()
    const chosen = String(path === undefined || path === null ? "" : path)
    if (chosen === "") return false
    const target = Model.isProjectPath(chosen) ? chosen : chosen + ".json"
    const image = surface.dataUrl()
    if (image === "") {
      root.notify("Could not read the drawing")
      return false
    }
    const text = JSON.stringify(Model.projectObject(root.docWidth, root.docHeight,
      image, root.tool, root.ink, root.brushSize), null, 2)
    if (!root._writeText(target, text)) {
      root.notify("Could not write " + Model.titleForPath(target))
      return false
    }
    root.currentPath = target
    root._savedStateId = surface.stateId
    root.dirty = false
    root._persistPreferences(true)
    root.notify("Saved " + Model.titleForPath(target))
    if (root.pendingAction === "close" && root.closePromptOpen) {
      root.closePromptOpen = false
      root.pendingAction = ""
      root._closeNow()
    } else {
      root._focusCanvas()
    }
    return true
  }

  function loadProjectFrom(path) {
    const text = root._readText(path)
    let raw = null
    try { raw = JSON.parse(text) } catch (e) { raw = null }
    const project = Model.normalizeProject(raw)
    if (project === null) {
      root.notify("That is not a Paint drawing")
      return false
    }
    root.docWidth = project.width
    root.docHeight = project.height
    root.currentPath = String(path)
    root.dirty = false
    if (Tools.has(project.tool)) root.tool = project.tool
    if (/^#[0-9a-f]{6}$/i.test(project.ink)) root.ink = project.ink
    root.brushSize = Tools.clampSize(project.brushSize)
    surface.loadArtwork(project.image)
    root._savedStateId = surface.stateId
    root.menuOpen = false
    root.notify("Opened " + Model.titleForPath(path))
    root._focusCanvas()
    return true
  }

  function _startJsonSave() {
    return root._startPicker("Save painting JSON", [
      { name: "Paint JSON", globs: ["*.json"] }
    ], root._defaultProjectPath(), true, function(chosen) { root.saveProjectTo(chosen) })
  }

  function _formatFilter(id) {
    const format = Model.normalizeFormat(id)
    const globs = format === "jpg" ? ["*.jpg", "*.jpeg"] : ["*." + Model.extension(format)]
    return { name: Model.label(format), globs: globs }
  }

  function _defaultExportPath(id) {
    const format = Model.normalizeFormat(id)
    if (root.currentPath !== "") {
      // Exporting a project copies its artwork, not its.json envelope.
      const base = Model.isProjectPath(root.currentPath)
        ? root.currentPath.replace(/\.json$/i, "") : root.currentPath
      const target = Model.withExtension(base, format)
      if (target !== "") return target
    }
    return Paths.home + "/" + Model.fileNameFor("Untitled", format)
  }

  // Exporting writes a copy and leaves the document's own path and dirty bit
  // alone, matching Canvas. The picker is narrowed to the chosen format so a
  // typo in the name cannot silently produce a different file.
  function exportFormat(id) {
    if (!root.dirty) return false
    const format = Model.normalizeFormat(id)
    return root._startPicker("Export " + Model.label(format),
      [root._formatFilter(format)], root._defaultExportPath(format), true,
      function(chosen) { root.exportTo(chosen, format) })
  }

  function exportTo(path, id) {
    surface.finishGesture()
    const chosen = String(path === undefined || path === null ? "" : path)
    if (chosen === "") return false
    const format = Model.normalizeFormat(id)
    const target = Model.withExtension(chosen, format)
    if (!surface.saveTo(target)) {
      root.notify("Could not write " + Model.titleForPath(target))
      return false
    }
    root.notify("Exported " + Model.titleForPath(target))
    root._focusCanvas()
    return true
  }

  function runMenu(id) {
    root.menuOpen = false
    if (id === "new") root.newDocument()
    else if (id === "open") root.openProjectPicker()
    else if (id === "save") root.save()
    else if (id === "saveAs") root.saveAs()
    else if (id === "saveJson") root._startJsonSave()
    else if (id === "exportPng") root.exportFormat("png")
    else if (id === "exportJpg") root.exportFormat("jpg")
    else if (id === "exportWebp") root.exportFormat("webp")
    else if (id === "exportPpm") root.exportFormat("ppm")
  }

  function saveTo(path) {
    surface.finishGesture()
    const chosen = String(path === undefined || path === null ? "" : path)
    if (chosen === "") return false
    if (Model.isProjectPath(chosen)) return root.saveProjectTo(chosen)
    const format = Model.formatForPath(chosen) || Model.normalizeFormat(root.saveFormat)
    const target = Model.withExtension(chosen, format)
    if (!surface.saveTo(target)) {
      root.notify("Could not write " + Model.titleForPath(target))
      return false
    }
    root.currentPath = target
    root.saveFormat = format
    root._savedStateId = surface.stateId
    root.dirty = false
    root._persistPreferences(true)
    root.notify("Saved " + Model.titleForPath(target))
    if (!(root.pendingAction === "close" && root.closePromptOpen)) root._focusCanvas()
    if (root.pendingAction === "close" && root.closePromptOpen) {
      root.closePromptOpen = false
      root.pendingAction = ""
      root._closeNow()
    }
    return true
  }

  // ---------------------------------------------------------------- feedback

  function notify(text) {
    root.toast = String(text)
    root.toastActive = true
    toastClock.restart()
  }

  function _loadPreferences() {
    let state = null
    try { state = ShellState.section("paint") } catch (e) { state = null }
    if (state === null || state === undefined) {
      root.ink = root._defaultInk()
      return
    }
    root.tool = Tools.resolve(state.tool)
    root.themeMode = Appearance.MODES.indexOf(String(state.themeMode)) !== -1
      ? String(state.themeMode) : "system"
    root.brushSize = Tools.clampSize(state.brushSize)
    root.saveFormat = Model.normalizeFormat(state.format)
    const savedInk = String(state.ink ?? "")
    root.ink = /^#[0-9a-f]{6}$/i.test(savedInk) ? savedInk : root._defaultInk()
    // Preferences remember which appearance an ink belonged to, so a palette
    // color stays readable when the next launch or the host lands on the other
    // appearance. Older sections have no flag; their palette colors came from
    // the light sheet.
    const savedInkDark = typeof state.inkDark === "boolean" ? state.inkDark : false
    if (savedInkDark !== root.dark)
      root.ink = root._remapInk(root.ink, savedInkDark, root.dark)
  }

  function _defaultInk() {
    return CanvasTheme.swatch(root.palette, "black").solid
  }

  // Sliders, tool picks and color commits can arrive much faster than the
  // state store's flush. Keep the UI immediate and write one snapshot after
  // the burst instead of republishing the section on every event.
  function _persistPreferences(immediate) {
    if (immediate === true) {
      prefsClock.stop()
      root._writePreferences()
      return
    }
    prefsClock.restart()
  }

  function _writePreferences() {
    try {
      ShellState.updateSection("paint", {
        tool: root.tool,
        ink: root.ink,
        brushSize: root.brushSize,
        inkDark: root.dark,
        themeMode: root.themeMode,
        format: root.saveFormat
      })
    } catch (e) { }
  }

  function keyPressed(event) {
    if (event.key === Qt.Key_Escape) {
      if (root.closePromptOpen) root.cancelPrompt()
      else if (root.pickerOpen) root.pickerOpen = false
      else if (root.menuOpen) root.menuOpen = false
      else return
      root._focusCanvas()
      event.accepted = true
      return
    }
    if (event.key === Qt.Key_Space) {
      if (root.modalOpen) return
      root.spaceHeld = true
      event.accepted = true
      return
    }
    if (root.modalOpen) return
    // Save and undo are Shortcut items, so they stay out of this handler;
    // handling both paths could fire one command twice.
    const ctrl = (event.modifiers & (Qt.ControlModifier | Qt.MetaModifier)) !== 0
    if (ctrl && event.key === Qt.Key_N) {
      event.accepted = true
      root.newDocument()
      return
    }
    if (ctrl && event.key === Qt.Key_0) {
      event.accepted = true
      surface.finishGesture()
      surface.zoomResetAnimated()
      return
    }
    if (ctrl && event.key === Qt.Key_1) {
      event.accepted = true
      surface.finishGesture()
      surface.zoomFitAnimated()
      return
    }
    if (!ctrl && (event.key === Qt.Key_BracketLeft || event.key === Qt.Key_Minus)) {
      event.accepted = true
      root.stepBrush(-1)
      return
    }
    if (!ctrl && (event.key === Qt.Key_BracketRight || event.key === Qt.Key_Plus
        || event.key === Qt.Key_Equal)) {
      event.accepted = true
      root.stepBrush(1)
      return
    }
    if (!ctrl && !(event.modifiers & Qt.AltModifier) && event.text !== "") {
      const picked = Tools.toolForShortcut(event.text)
      if (picked !== "") {
        event.accepted = true
        root.setTool(picked)
      }
    }
  }

  function keyReleased(event) {
    if (event.key === Qt.Key_Space) root.spaceHeld = false
  }

  // ---------------------------------------------------------------- processes

  property VbFileView ioReader: VbFileView {
    id: projectReader
    printErrors: false
  }

  property VbFileView ioWriter: VbFileView {
    id: projectWriter
    atomicWrites: true
    blockWrites: true
    printErrors: false
    property bool writeOk: true
    onSaveFailed: projectWriter.writeOk = false
  }

  property Timer toastTimer: Timer {
    id: toastClock
    interval: 2400
    repeat: false
    onTriggered: root.toastActive = false
  }

  property Timer prefsTimer: Timer {
    id: prefsClock
    interval: 250
    repeat: false
    onTriggered: root._writePreferences()
  }

  property Timer chromeTimer: Timer {
    id: chromeClock
    interval: 32
    repeat: false
    onTriggered: if (paintWindow.visible) root.chromeReady = true
  }

  property Connections surfaceLink: Connections {
    target: surface
    function onChanged() {
      root.dirty = surface.stateId !== root._savedStateId
        || surface.hasPendingWork()
    }
    function onPicked(color) { root.setInk(color, true) }
    function onImageFailed() {
      // A checkpoint image that cannot be adopted must never leave a
      // silently blank clean document behind.
      if (root._restoreImagePending) {
        root._restoreImagePending = false
        root._savedStateId = -1
        root.dirty = true
      }
      root.notify("Could not load the drawing image")
    }
    function onImageAdopted() { root._restoreImagePending = false }
  }

  // ---------------------------------------------------------------- window

  property Window nativeWindow: Window {
    id: paintWindow

    visible: root._appVisible
    screen: root._screenFor(Ui.primaryScreen)
    color: Ui.solid("background_0")
    title: root.title
    width: 1180
    height: 820
    minimumWidth: 1000
    minimumHeight: 480

    Component.onCompleted: if (paintWindow.visible) chromeClock.restart()

    onVisibleChanged: {
      if (!paintWindow.visible) {
        root.chromeReady = false
        chromeClock.stop()
        // A released operation may still be queued for the next Canvas frame;
        // commit it before retiring the gesture state so an output loss cannot
        // drop pixels the user already released.
        surface.flushArt()
        surface.cancelGesture()
        root.spaceHeld = false
        root.pickerOpen = false
        root.menuOpen = false
        root.closePromptOpen = false
        root.pendingAction = ""
        // Hiding retires the chooser request; its late answer must not save or
        // open a file after the window is gone.
        root._cancelPicker()
        return
      }
      // The first layout maps the window from zero height, which would make
      // the bottom bar slide down as if it were being revealed. Keep chrome
      // motion off until that layout has landed.
      chromeClock.restart()
      Qt.callLater(function() { if (paintWindow.visible) paintWindow.requestActivate() })
    }
    onActiveChanged: if (!paintWindow.active) root.spaceHeld = false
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

      Shortcut {
        sequence: "Ctrl+S"
        enabled: root.shortcutsEnabled
        onActivated: root.save()
      }
      Shortcut {
        sequence: "Ctrl+Shift+S"
        enabled: root.shortcutsEnabled
        onActivated: root.saveAs()
      }
      Shortcut {
        sequence: "Ctrl+Z"
        enabled: root.shortcutsEnabled
        onActivated: root.undo()
      }
      Shortcut {
        sequence: "Ctrl+Shift+Z"
        enabled: root.shortcutsEnabled
        onActivated: root.redo()
      }
      Shortcut {
        sequence: "Ctrl+Y"
        enabled: root.shortcutsEnabled
        onActivated: root.redo()
      }

      HoverHandler { id: chromeHover; objectName: "paintChromeHover" }

      // ---- drawing surface ----
      PaintSurface {
        id: surface

        anchors.left: root.focusMode ? parent.left : toolRail.right
        anchors.right: parent.right
        anchors.top: root.focusMode ? parent.top : topBar.bottom
        anchors.bottom: root.focusMode ? parent.bottom : bottomBar.top
        docWidth: root.docWidth
        docHeight: root.docHeight
        tool: root.tool
        ink: root.ink
        brushSize: root.brushSize
        paper: root.paper
        spaceHeld: root.spaceHeld

        Rectangle {
          // The workspace ground sits behind the Canvas item, not inside it:
          // the canvas owns pixels and nothing else.
          anchors.fill: parent
          z: -1
          color: Ui.solid("background_0")
        }
      }

      // ---- top bar ----
      Rectangle {
        id: topBar
        objectName: "paintTopBar"

        anchors.left: parent.left
        anchors.right: parent.right
        y: root.topBarShown ? 0 : -height
        height: 48
        z: 200
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.mix("background_1", "foreground_1", 0.08)

        Behavior on y {
          enabled: MotionPolicy.enabled && root.chromeReady
          NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
        }

        HoverHandler { id: topBarHover }

        // Focus mode puts the surface underneath the bar; empty chrome must
        // not leak a press or wheel event through to the drawing.
        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.AllButtons
          onWheel: wheel => wheel.accepted = true
        }

        Row {
          anchors.left: parent.left
          anchors.leftMargin: 12
          anchors.verticalCenter: parent.verticalCenter
          spacing: 8

          Icon { name: "brush"; size: 18; colorKey: "accent" }

          Text {
            anchors.verticalCenter: parent.verticalCenter
            text: "Paint"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontL
            font.bold: true
          }

          Text {
            anchors.verticalCenter: parent.verticalCenter
            text: root.currentPath === "" ? "Untitled" : Model.titleForPath(root.currentPath)
            color: Ui.tint("foreground_1", 0.75)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            elide: Text.ElideMiddle
            width: Math.min(220, implicitWidth)
          }

          Rectangle {
            anchors.verticalCenter: parent.verticalCenter
            visible: root.dirty
            width: 6
            height: 6
            radius: 3
            color: Ui.solid("accent")
          }
        }

        Row {
          anchors.right: parent.right
          anchors.rightMargin: 12
          anchors.verticalCenter: parent.verticalCenter
          spacing: 6

          IconButton {
            objectName: "paintSaveButton"
            name: "save"
            tipText: "Save"
            tipSide: "bottom"
            slotSize: 28
            iconSize: 15
            flat: true
            takesFocus: false
            enabled: root.canSave
            onClicked: root.save()
          }
          IconButton {
            objectName: "paintSaveAsButton"
            name: "save-all"
            tipText: "Save as"
            tipSide: "bottom"
            slotSize: 28
            iconSize: 15
            flat: true
            takesFocus: false
            onClicked: root.saveAs()
          }

          Rectangle {
            width: 1
            height: 18
            anchors.verticalCenter: parent.verticalCenter
            color: Ui.tint("foreground_1", 0.14)
          }

          IconButton {
            objectName: "paintUndoButton"
            name: "undo-2"
            tipText: "Undo"
            tipSide: "bottom"
            slotSize: 28
            iconSize: 15
            flat: true
            takesFocus: false
            enabled: surface.canUndo
            onClicked: root.undo()
          }
          IconButton {
            objectName: "paintRedoButton"
            name: "redo-2"
            tipText: "Redo"
            tipSide: "bottom"
            slotSize: 28
            iconSize: 15
            flat: true
            takesFocus: false
            enabled: surface.canRedo
            onClicked: root.redo()
          }
          IconButton {
            objectName: "paintClearButton"
            name: "clear"
            tipText: "Clear canvas"
            tipSide: "bottom"
            slotSize: 28
            iconSize: 15
            flat: true
            takesFocus: false
            colorKey: "red"
            enabled: surface.canClear
            onClicked: root.clearCanvas()
          }
          IconButton {
            objectName: "paintFitButton"
            name: "maximize"
            tipText: "Fit canvas"
            tipSide: "bottom"
            slotSize: 28
            iconSize: 15
            flat: true
            takesFocus: false
            onClicked: surface.zoomFitAnimated()
          }

          Rectangle {
            width: 1
            height: 18
            anchors.verticalCenter: parent.verticalCenter
            color: Ui.tint("foreground_1", 0.14)
          }

          IconButton {
            objectName: "paintThemeButton"
            // The icon names the current appearance and a click cycles, just
            // like Canvas's single theme button.
            name: root.themeMode === "system" ? "monitor" : (root.dark ? "moon" : "sun")
            tipText: root.themeMode === "system" ? "System"
              : root.dark ? "Dark" : "Light"
            tipSide: "bottom"
            slotSize: 28
            iconSize: 15
            flat: true
            takesFocus: false
            onClicked: root.cycleTheme()
          }
          IconButton {
            objectName: "paintFocusButton"
            // The same eye pair as the viewer's auto-hide toggle: an open eye
            // when chrome is pinned, a closed one when focus mode hides it.
            name: root.focusMode ? "eye-closed" : "eye"
            tipText: root.focusMode ? "Show chrome" : "Focus mode"
            tipSide: "bottom"
            slotSize: 28
            iconSize: 15
            flat: true
            takesFocus: false
            bright: root.focusMode
            onClicked: root.focusMode = !root.focusMode
          }
          IconButton {
            id: menuButton
            objectName: "paintMenuButton"
            name: "list"
            tipText: "Menu"
            tipSuppressed: root.menuOpen
            tipSide: "bottom"
            slotSize: 30
            iconSize: 16
            flat: true
            takesFocus: false
            bright: root.menuOpen
            onClicked: root.menuOpen = !root.menuOpen
          }
        }
      }

      // ---- tool rail ----
      Rectangle {
        id: toolRail
        objectName: "paintToolRail"

        x: root.toolRailShown ? 0 : -width
        anchors.top: root.focusMode ? parent.top : topBar.bottom
        anchors.bottom: root.focusMode ? parent.bottom : bottomBar.top
        width: 52
        z: 20
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.mix("background_1", "foreground_1", 0.08)

        Behavior on x {
          enabled: MotionPolicy.enabled && root.chromeReady
          NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
        }

        HoverHandler { id: toolRailHover }

        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.AllButtons
          onWheel: wheel => wheel.accepted = true
        }

        Column {
          anchors.top: parent.top
          anchors.topMargin: Ui.s
          anchors.horizontalCenter: parent.horizontalCenter
          spacing: 2

          Repeater {
            model: Tools.TOOLS

            delegate: ToolSlot {
              required property var modelData
              meta: modelData
              active: root.tool === modelData.id
              onClicked: root.setTool(modelData.id)
            }
          }
        }
      }

      // ---- bottom bar ----
      Rectangle {
        id: bottomBar
        objectName: "paintBottomBar"

        anchors.left: parent.left
        anchors.right: parent.right
        y: root.bottomBarShown ? parent.height - height : parent.height
        height: 64
        z: 200
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.mix("background_1", "foreground_1", 0.08)

        Behavior on y {
          enabled: MotionPolicy.enabled && root.chromeReady
          NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
        }

        HoverHandler { id: bottomBarHover }

        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.AllButtons
          onWheel: wheel => wheel.accepted = true
        }

        Row {
          id: paletteRow

          anchors.left: parent.left
          anchors.leftMargin: 12
          anchors.verticalCenter: parent.verticalCenter
          spacing: 8

          Column {
            id: paletteColumns
            objectName: "paintPalette"
            spacing: 3

            Row {
              spacing: 4
              Repeater {
                model: root.paletteColors.slice(0, 8)
                delegate: InkTile {
                  required property string modelData
                  hex: CanvasTheme.swatch(root.palette, modelData).solid
                  label: modelData
                  selected: String(root.ink).toLowerCase() === String(hex).toLowerCase()
                  onClicked: root.setInk(hex, true)
                }
              }
            }

            Row {
              spacing: 4
              Repeater {
                model: root.paletteColors.slice(8)
                delegate: InkTile {
                  required property string modelData
                  hex: CanvasTheme.swatch(root.palette, modelData).solid
                  label: modelData
                  selected: String(root.ink).toLowerCase() === String(hex).toLowerCase()
                  onClicked: root.setInk(hex, true)
                }
              }

              // A true black tile: the contextual palette's "black" is light
              // ink in dark appearance, so the neutral is offered explicitly.
              InkTile {
                objectName: "paintBlackInk"
                hex: "#000000"
                label: "Black"
                selected: String(root.ink).toLowerCase() === "#000000"
                onClicked: root.setInk("#000000", true)
              }

              InkTile {
                id: customTile
                objectName: "paintCustomInk"
                hex: root.ink
                label: "Custom color"
                custom: true
                selected: {
                  const wanted = String(root.ink).toLowerCase()
                  if (wanted === "#000000") return false
                  for (let i = 0; i < root.paletteColors.length; i++) {
                    if (String(CanvasTheme.swatch(root.palette, root.paletteColors[i]).solid).toLowerCase() === wanted)
                      return false
                  }
                  return true
                }
                onClicked: root.customizeInk()
              }
            }
          }

          // Mirror the two palette rows: the readout occupies the top 22px
          // band, the slider the bottom one, separated by the same 3px gap.
          // The lane is exactly as wide as the palette block.
          Column {
            width: paletteColumns.width
            spacing: paletteColumns.spacing

            Text {
              objectName: "paintBrushReadout"
              width: parent.width
              height: root.inkTileSize
              text: Math.round(root.brushSize) + " px"
              verticalAlignment: Text.AlignVCenter
              color: root.brushSize === 6
                ? Ui.tint("foreground_0", 0.55) : Ui.solid("accent")
              font.family: Ui.fontFamily
              font.pixelSize: Math.max(1, Math.round(height * 0.55))
              font.weight: Font.DemiBold
            }

            Item {
              width: parent.width
              height: root.inkTileSize

              SliderRow {
                objectName: "paintBrushSlider"
                compact: true
                trackOnly: true
                anchors.fill: parent
                value: root.brushSize
                from: 1
                to: 64
                step: 1
                resetValue: 6
                displayDecimals: 0
                displaySuffix: " px"
                onMoved: function(value) {
                  root.brushSize = Tools.clampSize(value)
                  root._persistPreferences()
                }
              }
            }
          }
        }

        // Contextual readout only: zoom and the document pixel under the
        // pointer. File formats and view actions live in the menu/top bar.
        Row {
          objectName: "paintContextReadout"

          anchors.right: parent.right
          anchors.rightMargin: 12
          anchors.verticalCenter: parent.verticalCenter
          spacing: 7

          Icon {
            name: "zoom-in"
            size: 13
            colorKey: "foreground_1"
            anchors.verticalCenter: parent.verticalCenter
          }
          Text {
            text: Math.round(surface.zoom * 100) + "%"
            width: 44
            horizontalAlignment: Text.AlignRight
            color: Ui.tint("foreground_1", 0.7)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            anchors.verticalCenter: parent.verticalCenter
          }

          Icon {
            name: "cursor"
            size: 13
            colorKey: "foreground_1"
            anchors.verticalCenter: parent.verticalCenter
          }
          Text {
            text: surface.cursorOnCanvas
              ? surface.cursorX + ", " + surface.cursorY : "—"
            width: 72
            horizontalAlignment: Text.AlignRight
            color: Ui.tint("foreground_1", 0.7)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            anchors.verticalCenter: parent.verticalCenter
          }
        }
      }

      // ---- app menu ----
      Rectangle {
        id: menuScrim

        anchors.fill: parent
        visible: root.menuOpen || opacity > 0.001
        z: 250
        color: Ui.solid("background_0")
        opacity: root.menuOpen ? 0.32 : 0
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
      }

      MouseArea {
        anchors.fill: parent
        visible: root.menuOpen
        z: 251
        acceptedButtons: Qt.AllButtons
        onClicked: {
          root.menuOpen = false
          root._focusCanvas()
        }
        onWheel: wheel => wheel.accepted = true
      }

      ContextMenu {
        id: appMenu
        objectName: "paintMenu"

        // The window owns the open flag, so an activation cannot break the
        // binding by closing the card itself.
        autoClose: false
        open: root.menuOpen
        entries: root.menuEntries
        placement: "point"
        point: Qt.point(content.width - 8, topBar.height + 4)
        boundWidth: content.width
        boundHeight: content.height
        edge: 8
        z: 270
        onActivated: entry => root.runMenu(entry.id)
      }

      // ---- custom ink popover ----
      MouseArea {
        anchors.fill: parent
        visible: root.pickerOpen
        z: 300
        onClicked: {
          root.pickerOpen = false
          root._focusCanvas()
        }
      }

      Card {
        id: inkCard
        objectName: "paintInkCard"

        visible: root.pickerOpen || inkCard.opacity > 0.001
        opacity: root.pickerOpen ? 1 : 0
        z: 301
        width: 248
        height: inkPicker.implicitHeight + 2 * Ui.outerPad
        x: Math.max(8, Math.min(content.width - width - 8, 372))
        y: content.height - bottomBar.height - height - 8

        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }

        ColorPicker {
          id: inkPicker

          anchors.fill: parent.contentArea
          fieldHeight: 104
          objectNamePrefix: "paint"
          color: root.ink
          onPicked: function(color) { root.setInk(color) }
          onCommitted: function(color) { root.setInk(color, true) }
          onDismissed: {
            root.pickerOpen = false
            root._focusCanvas()
          }
        }
      }

      // ---- unsaved-changes prompt ----
      Rectangle {
        id: closeScrim
        anchors.fill: parent
        visible: root.closePromptOpen || closeScrim.opacity > 0.001
        opacity: root.closePromptOpen ? 1 : 0
        // Above the bars but below the toast, so a save failure during the
        // prompt stays readable; the action card itself is above both.
        z: 220
        color: Ui.tint("background_0", 0.62)
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }

        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.AllButtons
          onWheel: wheel => wheel.accepted = true
        }
      }

      Card {
        id: closeCard
        visible: root.closePromptOpen || closeCard.opacity > 0.001
        opacity: root.closePromptOpen ? 1 : 0
        z: 501
        width: 380
        anchors.centerIn: parent
        height: closeColumn.implicitHeight + 2 * Ui.outerPad

        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }

        Column {
          id: closeColumn

          anchors.fill: parent.contentArea
          spacing: 12

          Text {
            text: "Save this painting?"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontCardTitle
            font.bold: true
          }

          Text {
            width: parent.width
            text: "Your changes will be lost"
            color: Ui.tint("foreground_1", 0.75)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            wrapMode: Text.WordWrap
          }

          // The three actions share the full padded card width. Card already
          // owns the outer margin, so no fixed-width buttons or leading spacer
          // can leave an asymmetric gutter at the edges.
          Row {
            width: parent.width
            spacing: 8

            Button {
              width: (parent.width - 2 * parent.spacing) / 3
              label: "Cancel"
              tabStop: false
              onClicked: root.cancelPrompt()
            }
            Button {
              width: (parent.width - 2 * parent.spacing) / 3
              label: "Discard"
              danger: true
              tabStop: false
              onClicked: root.confirmDiscard()
            }
            Button {
              width: (parent.width - 2 * parent.spacing) / 3
              label: "Save"
              variant: "primary"
              tabStop: false
              onClicked: root.confirmSave()
            }
          }
        }
      }

      // ---- external picker shield ----
      Rectangle {
        objectName: "paintExternalPickerShield"

        anchors.fill: parent
        visible: root.externalPickerOpen
        z: 700
        color: Ui.tint("background_0", 0.45)

        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.AllButtons
        }
      }

      // ---- toast ----
      // Toasts are content-level feedback: keep them below every modal layer
      // (menu, picker, close prompt) so they cannot cover a blocking action.
      SoftShadow { host: toastCard; z: 239; opacity: toastCard.opacity }

      Card {
        id: toastCard
        objectName: "paintToast"

        property real progress: root.toastActive ? 1 : 0

        visible: progress > 0.001
        opacity: progress
        z: 240
        // Notifications sit in the lower-right corner, above the palette.
        x: content.width - width - 16
        y: content.height - (root.focusMode ? 0 : bottomBar.height) - height - 12
        width: Math.min(content.width - 32, toastLabel.implicitWidth + 2 * Ui.outerPad)
        height: toastLabel.implicitHeight + 2 * Ui.outerPad
        captureInput: false

        Behavior on progress {
          enabled: MotionPolicy.enabled
          Glide {}
        }

        transform: Translate { y: 12 * (1 - toastCard.progress) }

        Text {
          id: toastLabel
          anchors.centerIn: toastCard.contentArea
          text: root.toast
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          elide: Text.ElideRight
          width: Math.min(implicitWidth, content.width - 56)
        }
      }
    }
  }

  // ---------------------------------------------------------------- controls

  // A two-row swatch tile. The custom tile and every palette entry use the
  // same 22px box so the picker cannot drift a pixel away from its neighbours.
  component InkTile: Rectangle {
    id: tile

    property string hex: "#000000"
    property string label: ""
    property bool selected: false
    property bool custom: false

    signal clicked()

    width: root.inkTileSize
    height: root.inkTileSize
    radius: RoundingPolicy.radius
    color: tile.hex
    border.width: tile.selected ? 2 : 1
    border.color: tile.selected ? Ui.solid("accent") : Ui.tint("foreground_0", 0.3)

    Icon {
      visible: tile.custom
      anchors.centerIn: parent
      name: "pipette"
      size: 12
      colorKey: Color.contrastText(Color.parse(tile.hex))
    }

    MouseArea {
      anchors.fill: parent
      anchors.margins: -2
      cursorShape: Qt.PointingHandCursor
      onClicked: tile.clicked()
    }

    ToolTip {
      anchorItem: tile
      text: tile.label
      open: tileHover.hovered
      side: "top"
      maxWidth: 160
    }
    HoverHandler { id: tileHover }
  }

  // The shared button at the rail's rectangle: explicit width/height
  // replace IconButton's square targetSize binding, `flat` keeps the
  // idle slot borderless, and `selected` (mirrored from `active`, the
  // delegate's spelling) owns the toggle fill. The accent glyph is the
  // consumer-side `colorKey`, since selected does not recolor the icon
  // raster. takesFocus preserves the old MouseArea slot's contract: a
  // press never moves keyboard focus off the drawing surface, where the
  // tool shortcuts live.
  component ToolSlot: IconButton {
    id: slot

    required property var meta
    property bool active: false

    width: 40
    height: 38
    name: slot.meta.icon
    iconSize: 18
    colorKey: slot.active ? "accent" : "foreground_0"
    selected: slot.active
    flat: true
    takesFocus: false
    tipText: slot.meta.label + " (" + slot.meta.key + ")"
    tipSide: "right"
    Accessible.name: slot.meta.label
  }
}
