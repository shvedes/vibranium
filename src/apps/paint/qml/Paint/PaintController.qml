pragma ComponentBehavior: Bound

import QtQml
import QtQuick
import Vibranium.Common.Context 1.0
import Vibranium.Common.Io 1.0
import Vibranium.Common.Ui 1.0
import Vibranium.Host 1.0
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri

// The standalone app root: holds the window and every intent
// waiting for presentation, owns visibility, binds VbContext for
// the Common modules, and exposes the named verbs the C++ entry
// invokes for org.freedesktop.Application and AppControl1. Hiding
// unmaps the window while this root (and the document) stay alive;
// an accepted close quits the process. Backend-less: the raster
// document lives in QML-land.
Item {
  id: root

  readonly property var window: windowLoader.item
  property var _pending: null
  property var _pendingUris: []
  property bool _bootReady: false

  // Visibility is the state; presentWindow/hideWindow are the verbs.
  property bool appVisible: false
  property bool _loadWindow: false

  // --- context binding (the Settings/MediaPlayer app pattern) ----------------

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
      try { doc = JSON.parse(paletteView.text()) } catch (e) { return }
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

  VbFileView {
    id: paletteView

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

  readonly property QtObject execAdapter: QtObject {
    function detached(argv) {
      return VbHost.execDetached(argv)
    }
  }

  function bindContext() {
    VbContext.theme = themeAdapter
    VbContext.icons = Icons
    VbContext.appIcons = AppIcons
    VbContext.host = hostAdapter
    VbContext.paths = pathsAdapter
    VbContext.exec = execAdapter
    // settings/hyprland/motion/appIcons/log/contextMenu/idle keep
    // the context stubs: nothing in this app reads them.
  }

  // --- window verbs ------------------------------------------------------------

  onAppVisibleChanged: {
    if (root.appVisible)
      root._loadWindow = true
  }

  function presentWindow() {
    if (root.appVisible) {
      root.focusWindow()
      return true
    }
    root.appVisible = true
    return true
  }

  function hideWindow() {
    root.appVisible = false
    return true
  }

  // The accepted close path: the holder has already answered its
  // own guard, so the process exits (which writes the clean
  // session checkpoint from C++ aboutToQuit).
  function requestQuit() {
    root.appVisible = false
    vbPaint.quitNow()
  }

  function focusWindow() {
    const win = root.window?.window
    if (!win?.visible) return false
    win.requestActivate()
    return true
  }

  function mpToggle() {
    if (root.appVisible) {
      root.hideWindow()
      return "hidden"
    }
    const created = root.window === null
    root.presentWindow()
    return created ? "created" : "shown"
  }

  function _anyDirty() {
    const holder = root.window
    return holder !== null && holder !== undefined && holder.dirty === true
  }

  function mpGracefulClose() {
    const holder = root.window
    if (holder !== null && holder !== undefined) {
      // The holder's guard: clean closes (and quits), dirty prompts.
      return holder.requestClose() === true ? "closed" : "prompted"
    }
    root.requestQuit()
    return "closed"
  }

  function mpStatus() {
    const holder = root.window
    return {
      windows: holder !== null && holder !== undefined ? 1 : 0,
      visible: root.appVisible && holder !== null && holder !== undefined
        && holder.window !== null && holder.window !== undefined
        && holder.window.visible === true,
      busy: false,
      dirty: root._anyDirty(),
      path: holder !== null && holder !== undefined
        && holder.currentPath !== undefined && holder.currentPath !== null
        ? String(holder.currentPath) : "",
      width: holder !== null && holder !== undefined ? Number(holder.docWidth) || 0 : 0,
      height: holder !== null && holder !== undefined ? Number(holder.docHeight) || 0 : 0
    }
  }

  // --- open / new / restore intents ------------------------------------------

  function _openPaths(uris) {
    const paths = []
    const list = Array.isArray(uris) ? uris : [uris]
    for (let i = 0; i < list.length; i++) {
      const clean = FileUri.localAbsolutePath(String(list[i] ?? ""))
      if (clean !== "")
        paths.push(clean)
    }
    if (paths.length === 0)
      return false
    const holder = root.window
    if (holder !== null && holder !== undefined && holder._presented === true) {
      for (let i = 0; i < paths.length; i++)
        root._openOne(holder, paths[i])
      return true
    }
    root._pending = { kind: "open", path: paths[0] }
    root._pendingUris = paths.slice(1)
    root.presentWindow()
    return true
  }

  // Project JSON loads as a drawing; anything else is an image
  // opened onto a fresh sheet (the standalone Open verb). The
  // dispatch itself lives on the holder.
  function _openOne(holder, path) {
    return holder.openStandalonePath(path) === true
  }

  function mpOpenUri(uri) {
    return root._openPaths([uri])
  }

  function mpOpenUris(uris) {
    return root._openPaths(uris !== undefined && uris !== null ? uris : [])
  }

  function mpNew() {
    const holder = root.window
    if (holder !== null && holder !== undefined && holder._presented === true) {
      holder.newDocument(0, 0, false)
      return true
    }
    root._pending = { kind: "new" }
    root.presentWindow()
    return true
  }

  function takeRequest() {
    const request = root._pending
    root._pending = null
    return request
  }

  // --- session restore -------------------------------------------------------

  readonly property var sessionKey: root.window?.sessionKey ?? null

  function sessionSnapshot() {
    return root.window?.sessionSnapshot() ?? null
  }

  function restoreSession(sessionJson) {
    const session = typeof sessionJson === "string"
      ? JSON.parse(sessionJson) : sessionJson
    const holder = root.window
    if (holder !== null && holder !== undefined && holder._presented === true) {
      holder.restoreSession(session)
      return true
    }
    root._pending = { kind: "restore", session: session }
    if (!vbPaint.startHidden)
      root.presentWindow()
    return true
  }

  Connections {
    target: root.window
    ignoreUnknownSignals: true
    function onSessionKeyChanged() { vbPaint.noteSessionDirty() }
    function on_PresentedChanged() {
      const holder = root.window
      if (holder === null || holder === undefined || holder._presented !== true)
        return
      const rest = root._pendingUris
      root._pendingUris = []
      for (let i = 0; i < rest.length; i++)
        root._openOne(holder, rest[i])
    }
  }

  // --- lifecycle ---------------------------------------------------------------

  Component.onCompleted: {
    root.bindContext()
    root._bootReady = true
    if (vbPaint.startNew)
      root._pending = { kind: "new" }
    // A first process presents (argv launch, D-Bus activation and
    // probes alike); only --toggle as the first process loads hidden.
    root.appVisible = vbPaint.startHidden !== true
    root._probeBoot()
  }

  Loader {
    id: windowLoader

    asynchronous: true
    active: root._bootReady && root._loadWindow
    Component.onCompleted: setSource(Qt.resolvedUrl("PaintWindow.qml"), { controller: root })
    onLoaded: {
      if (root.window !== null && root.window !== undefined)
        root.window.acceptPendingRequest()
    }
    onStatusChanged: {
      if (status !== Loader.Error) return
      console.warn("paint: window failed to load")
      Qt.callLater(vbPaint.quitNow)
    }
  }

  // --- probes (test seams) ---------------------------------------------------
  //
  // --probe-open <path>: open the file, print KV lines, then quit.
  // --probe-drive <file>: JSON steps ({do:"open",path}, {do:"new"},
  // {do:"setDirty"}, {do:"wait",ms}, {do:"kvStatus"}, {do:"present"},
  // {do:"hide"}, {do:"quit"}), each printing KV lines.

  readonly property bool _probeOpen: vbPaint.probeMode === "open"
  readonly property bool _probeDrive: vbPaint.probeMode === "drive"
  property int _probeElapsed: 0
  property bool _probeOpened: false
  property bool _probeReported: false
  property var _driveSteps: []
  property int _driveIndex: 0
  property bool _driveWaiting: false
  property int _driveWaitUntil: 0

  VbFileView {
    id: driveView

    path: vbPaint.driveFile || ""
    printErrors: false
    onLoaded: root._readDriveFile()
  }

  function _readDriveFile() {
    if (!vbPaint.driveFile)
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

  function _probeBoot() {
    if (root._probeDrive)
      root._readDriveFile()
  }

  function _probeKvStatus(tag) {
    const st = root.mpStatus()
    console.log("KV " + tag + " " + JSON.stringify({
      backend_ready: true,
      visible: root.appVisible,
      icons: Icons.indexedCount,
      windows: st.windows,
      busy: st.busy,
      dirty: st.dirty,
      path: st.path,
      width: st.width,
      height: st.height
    }))
  }

  Timer {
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
      const target = vbPaint.probeOpenPath || ""
      if (target !== "")
        root.mpOpenUri(target)
      return
    }
    const holder = root.window
    if (root._probeReported)
      return
    if (holder === null || holder === undefined || holder.currentPath === "")
      return
    if (!Icons.ready)
      return
    root._probeReported = true
    root._probeKvStatus("open")
    console.log("KV DONE=open")
    probeTimer.stop()
    vbPaint.quitNow()
  }

  function _probeDriveTick() {
    if (!root._bootReady)
      return
    if (root._driveWaiting) {
      if (root._probeElapsed < root._driveWaitUntil)
        return
      root._driveWaiting = false
      root._driveIndex++
      if (root._driveIndex >= root._driveSteps.length) {
        console.log("KV DONE=drive")
        probeTimer.stop()
        vbPaint.quitNow()
      }
      return
    }
    if (root._driveIndex >= root._driveSteps.length) {
      if (root._driveSteps.length === 0 && vbPaint.driveFile && driveView.loaded)
        root._readDriveFile()
      return
    }
    const step = root._driveSteps[root._driveIndex] || {}
    const doWhat = String(step.do ?? "")
    let wait = false
    if (doWhat === "open") {
      console.log("KV step" + root._driveIndex + "_open="
        + String(root.mpOpenUri(String(step.path ?? ""))))
      wait = true
    } else if (doWhat === "new") {
      console.log("KV step" + root._driveIndex + "_new="
        + String(root.mpNew()))
      wait = true
    } else if (doWhat === "setDirty") {
      const holder = root.window
      const ok = holder !== null && holder !== undefined
      if (ok)
        holder.dirty = true
      console.log("KV step" + root._driveIndex + "_set_dirty=" + ok)
      wait = true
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
    } else if (doWhat === "close") {
      const holder = root.window
      const ok = holder !== null && holder !== undefined
      console.log("KV step" + root._driveIndex + "_close="
        + String(ok ? holder.requestClose() : false))
      wait = true
    } else if (doWhat === "discard") {
      const holder = root.window
      const ok = holder !== null && holder !== undefined
      if (ok)
        holder.confirmDiscard()
      console.log("KV step" + root._driveIndex + "_discard=" + ok)
      wait = true
    } else if (doWhat === "quit") {
      console.log("KV DONE=drive-quit")
      probeTimer.stop()
      vbPaint.quitNow()
      return
    } else {
      console.log("KV step" + root._driveIndex + "_unknown=" + doWhat)
    }
    root._driveWaiting = true
    root._driveWaitUntil = root._probeElapsed + (wait ? 300 : 0)
  }
}
