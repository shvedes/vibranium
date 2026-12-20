pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Io 1.0
import Vibranium.Host 1.0
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri
import Vibranium.Host 1.0

// The MPD Player's resident facade, in the Paint shape: it registers its
// one id and builds its controller and window lazily on the first open,
// so a shell that never opens the player pays for this file and nothing
// else. The controller owns the native backend session: it
// starts with the window and stops when the window goes away, because
// playback itself lives in the MPD daemon, not in this process.
QtObject {
  id: root

  readonly property string tag: "mpdPlayer"

  // Visibility is the state; show/hide/present are the verbs. A
  // `property bool open` beside `function open` is one name in QML and
  // the function wins.
  property bool visible: false
  property bool _unloadPending: false

  readonly property var controller: controllerLoader.item
  readonly property bool facadeReady: true
  readonly property bool connected: root._controllerValue("connected") === true
  readonly property string playbackState: String(root._controllerValue("playState") ?? "")
  readonly property string currentTitle: String(root._controllerValue("currentTitle") ?? "")

  property bool appVisible: false

  Component.onCompleted: {
    root.bindContext()
    root.appVisible = vbMpd.startHidden !== true
    if (root.appVisible)
      root.show()
  }

  onAppVisibleChanged: {
    if (root.appVisible && !root.visible)
      root.show()
  }
  Component.onDestruction: {
    controllerLoader.active = false
  }

  function show() {
    if (root.visible) return true
    root.visible = true
    if (!root._unloadPending) controllerLoader.active = true
    return true
  }

  function hide() {
    if (!root.visible) return
    root.visible = false
    root._unloadPending = true
    Qt.callLater(root._finishClose)
  }

  function present() {
    if (root.visible) {
      if (!root._unloadPending) root.surface?.focusWindow()
      return true
    }
    return root.show()
  }

  function close() {
    if (!root.visible) return true
    root.hide()
    return !root.visible
  }

  function _finishClose() {
    // Defer destruction until the window's close handler has returned.
    controllerLoader.active = false
    root._unloadPending = false
    if (root.visible) controllerLoader.active = true
  }

  function _controllerValue(name) {
    const holder = root._unloadPending ? null : root.controller
    if (holder === null || holder === undefined) return ""
    const value = holder[name]
    return value === undefined || value === null ? "" : value
  }

  function status() {
    return JSON.stringify({
      visible: root.visible,
      connected: root.connected,
      state: root.playbackState,
      title: root.currentTitle,
      controller: root.controller === null || root.controller === undefined
        ? "idle" : "ready"
    })
  }

  // The window is the File Manager's surface/content split: on show a
  // lightweight AppWindow maps at once (blank while loading), while the
  // ~4.7k-line MpdPlayerWindow graph compiles in the background (and the
  // controller loads beside it). The content is created only once both
  // are ready and fades in; the compiled component is retained across
  // close/reopen, so later opens skip the compile entirely.
  readonly property var surface: windowLoader.surface
  readonly property var contentView: root.surface?.contentView ?? null
  onSurfaceChanged: root._applyPendingRestore()

  property AppWindowLoader _windowLoader: AppWindowLoader {
    id: windowLoader

    presented: root.visible && !root._unloadPending
    contentSource: Qt.resolvedUrl("MpdPlayerWindow.qml")
    surfaceComponent: AppWindow {
      id: surface

      presented: true
      fadeColdContent: true
      // Silent cold load: the surface maps blank and the content fades
      // in when ready; no centred loading text.
      loadingLabel: ""
      contentComponent: root.controller ? windowLoader.contentComponent : null
      contentProperties: ({ controller: root.controller, surface: surface, app: root })
      title: root.currentTitle !== "" ? root.currentTitle + " - MPD Player" : "MPD Player"
      width: 1320
      height: 840
      minimumWidth: 800
      minimumHeight: 560

      onCloseRequested: root.hide()
      onContentFailed: message => {
        Log.warn("mpdPlayer: " + message)
        if (!root._unloadPending) root.hide()
      }
    }
    onLoadFailed: message => {
      Log.warn("mpdPlayer: " + message)
      if (!root._unloadPending) root.hide()
    }
  }

  property Loader controllerLoader: Loader {
    id: controllerLoader

    active: false
    asynchronous: true
    source: Qt.resolvedUrl("MpdPlayerController.qml")
    onLoaded: {
      if (item !== null && item !== undefined) item.app = root
      root._applyPendingRestore()
    }

    onStatusChanged: {
      if (status === Loader.Error) Qt.callLater(root._checkControllerError)
    }
  }

  function _checkControllerError() {
    if (controllerLoader.status === Loader.Error && !root._unloadPending) root.hide()
  }

  // ------------------------------------------------------------- standalone
  // Context binding, the session contract, and the verbs the C++
  // entry invokes. The controller owns the backend session; the
  // facade owns visibility and presentation only.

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

  property VbFileView paletteView: VbFileView {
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
  }

  // --- session (geometry + selected page; playback is MPD's) -----------------

  readonly property var sessionKey: {
    const win = root.surface
    return [win !== null && win !== undefined ? win.width : 0,
            win !== null && win !== undefined ? win.height : 0,
            win !== null && win !== undefined ? win.x : 0,
            win !== null && win !== undefined ? win.y : 0,
            root.controller !== null && root.controller !== undefined
              ? String(root.controller.view ?? "") : ""]
  }

  function sessionSnapshot() {
    const win = root.surface
    return {
      version: 1,
      width: win !== null && win !== undefined ? win.width : 0,
      height: win !== null && win !== undefined ? win.height : 0,
      x: win !== null && win !== undefined ? win.x : 0,
      y: win !== null && win !== undefined ? win.y : 0,
      page: root.controller !== null && root.controller !== undefined
        ? String(root.controller.view ?? "home") : "home"
    }
  }

  function restoreSession(sessionJson) {
    let session = null
    try { session = JSON.parse(String(sessionJson ?? "")) } catch (e) { session = null }
    if (session === null || typeof session !== "object") {
      if (!vbMpd.startHidden)
        return root.presentWindow()
      return true
    }
    root._pendingRestore = session
    if (!vbMpd.startHidden)
      root.presentWindow()
    Qt.callLater(root._applyPendingRestore)
    return true
  }

  property var _pendingRestore: null

  function _applyPendingRestore() {
    const session = root._pendingRestore
    if (session === null || session === undefined)
      return
    const page = String(session.page ?? "")
    if (page !== "" && (root.controller === null || root.controller === undefined))
      return
    const win = root.surface
    if (win === null || win === undefined)
      return
    root._pendingRestore = null
    const w = Number(session.width) || 0
    const h = Number(session.height) || 0
    if (w > 0 && h > 0) {
      win.width = w
      win.height = h
    }
    if (page !== "" && typeof root.controller.setView === "function"
        && page !== String(root.controller.view ?? ""))
      root.controller.setView(page, false)
  }

  // --- verbs -------------------------------------------------------------------

  function presentWindow() {
    if (root.visible) {
      root.surface?.focusWindow()
      return true
    }
    return root.show()
  }

  function hideWindow() {
    root.hide()
    return true
  }

  function requestQuit() {
    root.appVisible = false
    vbMpd.quitNow()
  }

  function mpToggle() {
    if (root.visible) {
      root.hide()
      return "hidden"
    }
    const created = root.controller === null
    root.show()
    return created ? "created" : "shown"
  }

  function mpGracefulClose() {
    root.hide()
    root.requestQuit()
    return "closed"
  }

  function mpStatus() {
    const win = root.surface
    return {
      windows: win !== null && win !== undefined ? 1 : 0,
      visible: root.visible && win !== null && win !== undefined
        && win.visible === true,
      busy: false,
      dirty: false,
      path: "",
      page: root.controller !== null && root.controller !== undefined
        ? String(root.controller.view ?? "") : "",
      connected: root.connected
    }
  }

  function mpOpenUri(uri) {
    root.show()
    return true
  }

  function mpOpenUris(uris) {
    root.show()
    return true
  }

  function mpNew() {
    root.show()
    return true
  }

  // --- probes (test seams) ---------------------------------------------------
  //
  // --probe-open (any path): present the window, print KV lines once
  // the controller exists, then quit. --probe-drive <file>: JSON
  // steps ({do:"waitBackend"}, {do:"wait",ms}, {do:"kvStatus"},
  // {do:"present"}, {do:"hide"}, {do:"quit"}).

  readonly property bool _probeOpen: vbMpd.probeMode === "open"
  readonly property bool _probeDrive: vbMpd.probeMode === "drive"
  property int _probeElapsed: 0
  property bool _probeOpened: false
  property bool _probeReported: false
  property var _driveSteps: []
  property int _driveIndex: 0
  property bool _driveWaiting: false
  property int _driveWaitUntil: 0

  property VbFileView driveView: VbFileView {
    id: driveView

    path: vbMpd.driveFile || ""
    printErrors: false
    onLoaded: root._readDriveFile()
  }

  function _readDriveFile() {
    if (!vbMpd.driveFile)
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
      backend_ready: root.controller !== null && root.controller !== undefined
        && (root.controller.backendReady === true || root.controller.connected === true),
      visible: root.visible,
      icons: Icons.indexedCount,
      windows: st.windows,
      busy: st.busy,
      dirty: st.dirty,
      path: st.path,
      page: st.page,
      connected: st.connected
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
      root.show()
      return
    }
    if (root._probeReported)
      return
    if (root.controller === null || root.controller === undefined
        || root.surface === null || root.surface === undefined
        || root.controller.connected !== true)
      return
    if (!Icons.ready)
      return
    root._probeReported = true
    root._probeKvStatus("open")
    console.log("KV DONE=open")
    probeTimer.stop()
    vbMpd.quitNow()
  }

  function _probeDriveTick() {
    if (root._driveWaiting) {
      if (root._probeElapsed < root._driveWaitUntil)
        return
      root._driveWaiting = false
      root._driveIndex++
      if (root._driveIndex >= root._driveSteps.length) {
        console.log("KV DONE=drive")
        probeTimer.stop()
        vbMpd.quitNow()
      }
      return
    }
    if (root._driveIndex >= root._driveSteps.length) {
      if (root._driveSteps.length === 0 && vbMpd.driveFile && driveView.loaded)
        root._readDriveFile()
      return
    }
    const step = root._driveSteps[root._driveIndex] || {}
    const doWhat = String(step.do ?? "")
    let wait = false
    if (doWhat === "waitBackend") {
      if (root.controller === null || root.controller === undefined
          || (root.controller.backendReady !== true && root.controller.connected !== true))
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
    } else if (doWhat === "quit") {
      console.log("KV DONE=drive-quit")
      probeTimer.stop()
      vbMpd.quitNow()
      return
    } else {
      console.log("KV step" + root._driveIndex + "_unknown=" + doWhat)
    }
    root._driveWaiting = true
    root._driveWaitUntil = root._probeElapsed + (wait ? 300 : 0)
  }

}
