pragma ComponentBehavior: Bound

import QtQml
import QtQuick
import Vibranium.Common.Context 1.0
import Vibranium.Common.Io 1.0
import Vibranium.Common.Ui 1.0
import Vibranium.Host 1.0
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri

// Standalone Document Viewer application root. Owns the window holder lifecycle,
// binds the shared context adapters and exposes the verbs the C++ entry
// invokes for org.freedesktop.Application, AppControl1 and probes.
Item {
  id: root

  readonly property var window: windowLoader.item
  readonly property var engineErrorWindow: errorLoader.item ? errorLoader.item.window : null
  readonly property string engineError: typeof documentViewerEngineError !== "undefined"
    ? String(documentViewerEngineError) : ""
  readonly property bool engineAvailable: root.engineError === ""
  property var _pending: null
  property bool _bootReady: false
  property bool appVisible: false
  property bool _loadWindow: false

  // --- context binding -------------------------------------------------------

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
  }

  // --- window verbs ----------------------------------------------------------

  onAppVisibleChanged: {
    if (root.appVisible)
      root._loadWindow = true
  }

  function presentWindow() {
    if (!root.engineAvailable) {
      const win = root.engineErrorWindow
      if (win !== null && win !== undefined) {
        win.visible = true
        win.requestActivate()
      }
      return true
    }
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

  function requestQuit() {
    root.appVisible = false
    if (root.engineAvailable)
      vbDocumentViewer.quitNow()
    else
      Qt.quit()
  }

  function focusWindow() {
    const win = root.engineAvailable ? root.window?.window : root.engineErrorWindow
    if (!win?.visible) return false
    win.requestActivate()
    return true
  }

  function documentViewerToggle() {
    if (!root.engineAvailable) {
      root.presentWindow()
      return "shown"
    }
    if (root.appVisible) {
      root.hideWindow()
      return "hidden"
    }
    const created = root.window === null
    root.presentWindow()
    return created ? "created" : "shown"
  }

  function documentViewerGracefulClose() {
    if (!root.engineAvailable) {
      root.requestQuit()
      return "closed"
    }
    const holder = root.window
    if (holder !== null && holder !== undefined) {
      return holder.requestClose() === true ? "closed" : "prompted"
    }
    root.requestQuit()
    return "closed"
  }

  function documentViewerStatus() {
    if (!root.engineAvailable) {
      const win = root.engineErrorWindow
      const shown = win !== null && win !== undefined && win.visible === true
      return {
        windows: shown ? 1 : 0,
        visible: shown,
        busy: false,
        dirty: false,
        path: "",
        pages: 0,
        page: 0
      }
    }
    const holder = root.window
    const has = holder !== null && holder !== undefined
    return {
      windows: has ? 1 : 0,
      visible: root.appVisible && has && holder.window !== null
        && holder.window !== undefined && holder.window.visible === true,
      busy: has ? holder.busy === true : false,
      dirty: has ? holder.dirty === true : false,
      path: has && holder.currentPath !== undefined && holder.currentPath !== null
        ? String(holder.currentPath) : "",
      pages: has ? Number(holder.pageCount) || 0 : 0,
      page: has ? Number(holder.currentPage) || 0 : 0
    }
  }

  // --- open / new intents ----------------------------------------------------

  function _openPaths(uris) {
    if (!root.engineAvailable) {
      root.presentWindow()
      return false
    }
    const list = uris !== null && uris !== undefined && typeof uris.length === "number" && typeof uris !== "string" ? uris : [uris]
    let chosen = ""
    for (let i = 0; i < list.length; i++) {
      const clean = FileUri.localAbsolutePath(String(list[i] ?? ""))
      if (clean !== "") {
        chosen = clean
        break
      }
    }
    if (chosen === "")
      return false
    const holder = root.window
    if (holder !== null && holder !== undefined && holder._presented === true) {
      holder.requestOpenPath(chosen)
      return true
    }
    root._pending = { kind: "open", path: chosen }
    root.presentWindow()
    return true
  }

  function documentViewerOpenUri(uri) {
    return root._openPaths([uri])
  }

  function documentViewerOpenUris(uris) {
    return root._openPaths(uris !== undefined && uris !== null ? uris : [])
  }

  function documentViewerNew() {
    if (!root.engineAvailable) {
      root.presentWindow()
      return true
    }
    const holder = root.window
    if (holder !== null && holder !== undefined && holder._presented === true) {
      holder.newDocument()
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

  // --- lifecycle -------------------------------------------------------------

  Component.onCompleted: {
    root.bindContext()
    root._bootReady = true
    if (!root.engineAvailable) {
      root.appVisible = true
      return
    }
    root.appVisible = vbDocumentViewer.startHidden !== true
  }

  Loader {
    id: windowLoader

    asynchronous: true
    active: root._bootReady && root._loadWindow && root.engineAvailable
    Component.onCompleted: setSource(Qt.resolvedUrl("DocumentViewerWindow.qml"), { controller: root })
    onLoaded: {
      if (root.window !== null && root.window !== undefined)
        root.window.acceptPendingRequest()
    }
    onStatusChanged: {
      if (status !== Loader.Error) return
      console.warn("document-viewer: window failed to load")
      Qt.callLater(root.requestQuit)
    }
  }

  Loader {
    id: errorLoader

    active: root._bootReady && !root.engineAvailable
    source: Qt.resolvedUrl("DocumentViewerEngineError.qml")
    onStatusChanged: {
      if (status === Loader.Error)
        console.warn("document-viewer: error window failed to load")
    }
  }

}
