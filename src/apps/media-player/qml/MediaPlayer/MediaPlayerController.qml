pragma ComponentBehavior: Bound

import QtQml
import QtQuick
import Vibranium.Common.Context 1.0
import Vibranium.Common.Io 1.0
import Vibranium.Common.Ui 1.0
import Vibranium.Host 1.0
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri

// The standalone app root: holds the window and every intent
// waiting for a usable screen, owns visibility, binds VbContext
// for the Common modules, and exposes the named verbs the C++
// entry invokes for org.freedesktop.Application, AppControl1 and
// Annotation1. The shell facade's lease/settle lifecycle is gone:
// hiding unmaps the window while this root (and the backend
// session) stay alive; quitting is a real process exit.
Item {
  id: root

  property string startupError: ""
  readonly property var window: windowLoader.item
  property var _pending: null
  property bool _bootReady: false
  property bool _probeUnloaded: false
  property bool _probeEncodeDone: false
  property bool _windowRetained: false
  property int _loadGeneration: 0
  property bool _quitAfterLoad: false

  // Playback to resume once a restored file is open: {path, position, playing}.
  property var pendingPlayback: null

  // The native backend lives with the controller: it starts lazily when
  // the window first presents and stops on destruction, where the
  // backend defers exit while a retained encode job is running.
  property MediaPlayerBackend backend: MediaPlayerBackend {}

  // --- context binding (the Settings app pattern) ------------------------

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
    // settings/hyprland/motion/icons/appIcons/log/contextMenu/idle
    // keep the context stubs: nothing in this app reads them.
  }

  // --- window verbs --------------------------------------------------------

  function presentWindow() {
    return vbPresentation.present()
  }

  function hideWindow() {
    return vbPresentation.hide()
  }

  // The accepted close path: the holder has already answered its
  // own guard, so C++ retires the generation and quits after the
  // Loader deactivates (aboutToQuit writes the clean session).
  function requestQuit() {
    if (typeof vbMediaPlayer.markCleanClose === "function")
      vbMediaPlayer.markCleanClose()
    vbPresentation.close()
  }

  function focusWindow() {
    const win = root.window?.window
    if (!win?.visible) return false
    win.requestActivate()
    return true
  }

  function mpToggle() {
    return vbPresentation.toggle()
  }

  function mpGracefulClose() {
    const holder = root.window
    if (holder !== null && holder !== undefined
        && (holder.exportBusy === true || holder.copyBusy === true))
      return "refused-busy"
    // A close arriving while the first presentation is still loading must
    // wait until the window has finished becoming ready; tearing down the
    // Loader/presentation mid-load crashes QtQuick's scene teardown.
    if (vbPresentation !== null && vbPresentation !== undefined
        && vbPresentation.state === "loading") {
      root._quitAfterLoad = true
      return "closed"
    }
    if (holder !== null && holder !== undefined) {
      // The holder's own guard: clean closes (and quits), dirty
      // prompts and stays. exportBusy/copyBusy were answered
      // above, so a false here is the prompt.
      return holder.requestClose() === true ? "closed" : "prompted"
    }
    root.requestQuit()
    return "closed"
  }

  function mpStatus() {
    const holder = root.window
    const backendDetail = root.backend ? root.backend.busyDetail() : ""
    const holderBusy = holder !== null && holder !== undefined
      && (holder.exportBusy === true || holder.copyBusy === true)
    const pendingClose = root._quitAfterLoad === true
    const realized = !pendingClose && holder !== null && holder !== undefined
      && vbPresentation !== null && vbPresentation !== undefined
      && (vbPresentation.state === "visible" || vbPresentation.state === "hidden")
    return {
      windows: realized ? 1 : 0,
      visible: !pendingClose
        && vbPresentation !== null && vbPresentation !== undefined
        && vbPresentation.state === "visible"
        && holder !== null && holder !== undefined
        && holder.window !== null && holder.window !== undefined
        && holder.window.visible === true,
      busy: holderBusy || backendDetail !== "",
      dirty: (holder !== null && holder !== undefined
        && holder.dirtyState === true) || backendDetail === "unsaved edits",
      busyDetail: backendDetail,
      path: holder !== null && holder !== undefined
        && holder.currentPath !== undefined && holder.currentPath !== null
        ? String(holder.currentPath) : ""
    }
  }

  // --- open / annotate intents -------------------------------------------

  function deliverOpen(uri) {
    const text = String(uri ?? "")
    if (text === "" || root.startupError !== "")
      return false
    if (root._pending?.flowId > 0 || root.window?.annotateSession)
      return false
    if (root.window !== null && root.window !== undefined)
      return root.window.openPath(text) === true
    root._pending = { path: text, flowId: 0 }
    return true
  }

  function mpOpenUri(uri) {
    const opened = root.deliverOpen(uri)
    if (!opened)
      return false
    if (root.window !== null && root.window !== undefined)
      root.focusWindow()
    return true
  }

  function openPath(path) {
    return root.mpOpenUri(path)
  }

  function mpBeginAnnotation(sourcePath, savePath, token) {
    const text = String(sourcePath ?? "")
    const id = Number(token)
    if (text === "" || !(id > 0) || root.startupError !== "")
      return false
    if (root.window !== null && root.window !== undefined) {
      vbPresentation.present()
      return root.window.beginAnnotation(text, String(savePath ?? ""), id) === true
    }
    if (root._pending?.flowId > 0)
      return false
    root._pending = { path: text, savePath: String(savePath ?? ""), flowId: id }
    vbPresentation.present()
    return true
  }

  function annotatePath(path, savePath, flowId) {
    return root.mpBeginAnnotation(path, savePath, flowId)
  }

  function takeRequest() {
    const request = root._pending
    root._pending = null
    return request
  }

  function retireRequest() {
    const request = root.takeRequest()
    if (request?.flowId > 0)
      vbMediaPlayer.annotationCancelled(request.flowId)
  }

  function cancelAnnotation(flowId) {
    if (root._pending?.flowId === flowId) {
      root.retireRequest()
      return true
    }
    return root.window?.cancelAnnotation(flowId) === true
  }

  function probeAnnotateCancel() {
    const holder = root.window
    if (holder !== null && holder !== undefined
        && holder.annotateFlowId !== undefined && holder.annotateFlowId >= 0)
      return holder.cancelAnnotation(holder.annotateFlowId) === true
    if (root._pending?.flowId > 0) {
      root.retireRequest()
      return true
    }
    return false
  }

  function probeAnnotateSave() {
    const holder = root.window
    if (holder === null || holder === undefined || !holder.annotateSession)
      return false
    return holder._startExport(String(holder.annotateSavePath ?? "")) === true
  }

  // --- session restore -----------------------------------------------------

  readonly property var sessionKey: root.window?.sessionKey ?? null

  function sessionSnapshot() {
    return root.window?.sessionSnapshot() ?? null
  }

  function restoreSession(session) {
    const path = String(session?.path ?? "")
    if (path === "")
      return true
    if (!root.deliverOpen(path))
      return false
    root.pendingPlayback = {
      path: path, position: Number(session.position) || 0,
      playing: session.playing === true
    }
    if (root.window !== null && root.window !== undefined)
      Qt.callLater(() => { if (root.window) root.window._applyPendingPlayback() })
    return true
  }

  function showSessionLosses(losses) {
    const list = Array.isArray(losses) ? losses : []
    for (let i = 0; i < list.length; i++) {
      if (String(list[i]) === "unsavedEdits")
        Exec.notify("Media Player",
                    "Restored your last session; unsaved edits were not restored.",
                    { app: "Media Player" })
    }
  }

  // --- lifecycle -------------------------------------------------------------

  function _updateLoaderActive() {
    let want = false
    if (root._bootReady && !root._probeUnloaded
        && vbPresentation !== null && vbPresentation !== undefined) {
      const intent = vbPresentation.intent
      want = intent === "visible"
        || (root._windowRetained && intent !== "closing" && intent !== "exited")
    }
    if (windowLoader.active !== want)
      windowLoader.active = want
  }

  Component.onCompleted: {
    root.bindContext()
    root._bootReady = true
    root._updateLoaderActive()
    root._probeBoot()
  }
  Component.onDestruction: {
    root.retireRequest()
    root.backend?.endSession()
  }

  Connections {
    target: vbPresentation
    function onIntentChanged() {
      root._updateLoaderActive()
      if (vbPresentation === null || vbPresentation.intent !== "visible")
        return
      root.backend?.startSession()
      if (root.window !== null && root.window !== undefined)
        root.window.acceptPendingRequest()
    }
    function onGenerationChanged() {
      if (vbPresentation === null
          || vbPresentation.intent !== "visible" || vbPresentation.state !== "loading")
        return
      if (root.window !== null && root.window !== undefined
          && windowLoader.status === Loader.Ready) {
        root._loadGeneration = vbPresentation.generation
        vbPresentation.ready(vbPresentation.generation)
      }
    }
    function onStateChanged() {
      root._updateLoaderActive()
      if (root._quitAfterLoad && vbPresentation !== null
          && vbPresentation.state !== "loading") {
        Qt.callLater(() => {
          if (!root._quitAfterLoad)
            return
          root.requestQuit()
          root._quitAfterLoad = false
        })
        return
      }
      if (vbPresentation !== null && vbPresentation.state === "closing"
          && !windowLoader.active)
        vbPresentation.hidden(vbPresentation.generation)
    }
  }

  Connections {
    target: root.window
    ignoreUnknownSignals: true
    function onSessionKeyChanged() { vbMediaPlayer.noteSessionDirty() }
  }

  Loader {
    id: windowLoader

    // The launcher can still be fading out in this engine when the open arrives.
    // Compile the window off-thread and incubate its items across frames.
    // No primary-screen gate: Qt picks the default output for the
    // window, and the offscreen platform's unnamed screen would
    // otherwise block the only window this app has.
    asynchronous: true
    active: false
    Component.onCompleted: setSource(Qt.resolvedUrl("MediaPlayerWindow.qml"), { controller: root })
    onActiveChanged: {
      if (active) {
        root._loadGeneration = vbPresentation.generation
      } else if (vbPresentation !== null && vbPresentation.state === "closing") {
        vbPresentation.hidden(vbPresentation.generation)
      }
    }
    onStatusChanged: {
      if (status === Loader.Ready) {
        root._windowRetained = true
        if (vbPresentation !== null && vbPresentation.state === "loading") {
          const gen = root._loadGeneration > 0
            ? root._loadGeneration : vbPresentation.generation
          Qt.callLater(() => {
            if (vbPresentation !== null && vbPresentation !== undefined
                && vbPresentation.state === "loading")
              vbPresentation.ready(gen)
          })
        }
        return
      }
      if (status !== Loader.Error) return
      const failedGen = root._loadGeneration > 0
        ? root._loadGeneration : vbPresentation.generation
      vbPresentation.failed(failedGen)
      root.startupError = "window"
      root.retireRequest()
      console.warn("media-player: window failed to load")
      Qt.callLater(Qt.quit)
    }
  }

  // --- probes (test seams) ---------------------------------------------------
  //
  // --probe-open <path>: open the file, print KV lines once the
  // backend is ready, sample the playhead twice a second apart,
  // then quit. --probe-drive <file>: JSON steps ({do:"open",path},
  // {do:"waitBackend"}, {do:"wait",ms}, {do:"kvStatus"},
  // {do:"annotateBegin",source,save}, {do:"annotateSave"},
  // {do:"annotateCancel"}, {do:"present"}, {do:"hide"},
  // {do:"quit"}), each printing KV lines. Neither runs without the
  // argv that names it.

  readonly property bool _probeOpen: vbMediaPlayer.probeMode === "open"
  readonly property bool _probeDrive: vbMediaPlayer.probeMode === "drive"
  property int _probeElapsed: 0
  property bool _probeOpened: false
  property bool _probeReported: false
  property int _probeSampleAt: -1
  property var _driveSteps: []
  property int _driveIndex: 0
  property bool _driveWaiting: false
  property int _driveWaitUntil: 0

  VbFileView {
    id: driveView

    path: vbMediaPlayer.driveFile || ""
    printErrors: false
    onLoaded: root._readDriveFile()
  }

  function _readDriveFile() {
    if (!vbMediaPlayer.driveFile)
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

  function _probePosition() {
    const holder = root.window
    if (holder === null || holder === undefined
        || typeof holder.sessionSnapshot !== "function")
      return -1
    const snap = holder.sessionSnapshot()
    return snap !== null && snap !== undefined ? Number(snap.position) || 0 : -1
  }

  function _probeKvStatus(tag) {
    const st = root.mpStatus()
    console.log("KV " + tag + " " + JSON.stringify({
      backend_ready: root.backend?.ready === true,
      visible: st.visible,
      icons: Icons.indexedCount,
      windows: st.windows,
      busy: st.busy,
      dirty: st.dirty,
      path: st.path,
      position: root._probePosition()
    }))
  }

  function probeEncodeTrim(sourcePath, destPath, startMs, endMs) {
    if (root.backend === null || root.backend === undefined) return false
    const jobKey = "probe-encode-" + Date.now()
    root._probeEncodeDone = false
    return root.backend.encodeTrim({
      jobKey: jobKey,
      srcPath: String(sourcePath ?? ""),
      destPath: String(destPath ?? ""),
      startMs: Number(startMs) || 0,
      endMs: Number(endMs) || 0
    }, function() {
      root._probeEncodeDone = true
      console.log("KV encode_done=ok")
    }, function(error) {
      root._probeEncodeDone = true
      console.log("KV encode_done=" + String(error?.code ?? "failed"))
    }) !== 0
  }

  function probeUnloadWindow() {
    root._probeUnloaded = true
    root._updateLoaderActive()
    root.hideWindow()
    return true
  }

  function probePreviewWarm(ms) {
    const holder = root.window
    if (holder === null || holder === undefined
        || typeof holder.probePreviewWarm !== "function")
      return false
    return holder.probePreviewWarm(Number(ms) || 0)
  }

  function probePreviewHover(ms, replacePath) {
    const holder = root.window
    if (holder === null || holder === undefined
        || typeof holder.probePreviewHover !== "function")
      return false
    const ok = holder.probePreviewHover(Number(ms) || 0)
    if (ok && String(replacePath ?? "") !== "")
      Qt.callLater(() => root.mpOpenUri(String(replacePath)))
    return ok
  }

  function probePreviewScrub(ms) {
    const holder = root.window
    if (holder === null || holder === undefined
        || typeof holder.probePreviewScrub !== "function")
      return false
    return holder.probePreviewScrub(Number(ms) || 0)
  }

  function probePreviewLeave() {
    const holder = root.window
    if (holder === null || holder === undefined
        || typeof holder.probePreviewLeave !== "function")
      return false
    return holder.probePreviewLeave()
  }

  function probePlay() {
    const holder = root.window
    if (holder === null || holder === undefined
        || typeof holder.probePlay !== "function")
      return false
    return holder.probePlay()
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
      const target = vbMediaPlayer.probeOpenPath || ""
      if (target !== "")
        root.mpOpenUri(target.startsWith("file:") ? target : "file://" + target)
      return
    }
    const holder = root.window
    if (!root._probeReported) {
      if (holder === null || holder === undefined
          || root.backend?.ready !== true || holder.currentPath === "")
        return
      if (!Icons.ready)
        return
      root._probeReported = true
      root._probeKvStatus("open")
      root._probeSampleAt = root._probeElapsed + 1000
      return
    }
    if (root._probeElapsed >= root._probeSampleAt) {
      root._probeKvStatus("open_later")
      console.log("KV DONE=open")
      probeTimer.stop()
      vbMediaPlayer.quitNow()
    }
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
        vbMediaPlayer.quitNow()
      }
      return
    }
    if (root._driveIndex >= root._driveSteps.length) {
      if (root._driveSteps.length === 0 && vbMediaPlayer.driveFile && driveView.loaded)
        root._readDriveFile()
      return
    }
    const step = root._driveSteps[root._driveIndex] || {}
    const doWhat = String(step.do ?? "")
    let wait = false
    if (doWhat === "open") {
      const target = String(step.path ?? "")
      console.log("KV step" + root._driveIndex + "_open="
        + String(root.mpOpenUri(target.startsWith("file:") || target.startsWith("/")
            ? target : "file://" + target)))
      wait = true
    } else if (doWhat === "waitBackend") {
      if (root.backend?.ready !== true)
        return
      console.log("KV step" + root._driveIndex + "_backend_ready=true")
    } else if (doWhat === "wait") {
      root._driveWaiting = true
      root._driveWaitUntil = root._probeElapsed + Number(step.ms || 0)
      return
    } else if (doWhat === "waitEncode") {
      if (!root._probeEncodeDone)
        return
    } else if (doWhat === "kvStatus") {
      root._probeKvStatus("step" + root._driveIndex)
    } else if (doWhat === "annotateBegin") {
      const ok = vbMediaPlayer.beginAnnotationLocal(String(step.source ?? ""),
                                                    String(step.save ?? ""))
      console.log("KV step" + root._driveIndex + "_annotate_begin=" + ok
        + " token=" + vbMediaPlayer.annotationToken)
      wait = true
    } else if (doWhat === "annotateSave") {
      console.log("KV step" + root._driveIndex + "_annotate_save="
        + String(root.probeAnnotateSave()))
      wait = true
    } else if (doWhat === "annotateCancel") {
      console.log("KV step" + root._driveIndex + "_annotate_cancel="
        + String(root.probeAnnotateCancel()))
    } else if (doWhat === "previewWarm") {
      const ok = root.probePreviewWarm(Number(step.ms) || 0)
      if (!ok) return
      console.log("KV step" + root._driveIndex + "_warm=true")
    } else if (doWhat === "previewHover") {
      const ok = root.probePreviewHover(Number(step.ms) || 0,
        String(step.replace ?? ""))
      if (!ok) return
      console.log("KV step" + root._driveIndex + "_hover=true")
    } else if (doWhat === "previewScrub") {
      const ok = root.probePreviewScrub(Number(step.ms) || 0)
      if (!ok) return
      console.log("KV step" + root._driveIndex + "_scrub=true")
    } else if (doWhat === "previewLeave") {
      console.log("KV step" + root._driveIndex + "_leave="
        + String(root.probePreviewLeave()))
    } else if (doWhat === "play") {
      const ok = root.probePlay()
      if (!ok) return
      console.log("KV step" + root._driveIndex + "_play=true")
    } else if (doWhat === "present") {
      console.log("KV step" + root._driveIndex + "_present="
        + String(root.presentWindow()))
    } else if (doWhat === "hide") {
      console.log("KV step" + root._driveIndex + "_hide="
        + String(root.hideWindow()))
    } else if (doWhat === "encodeTrim") {
      console.log("KV step" + root._driveIndex + "_encode="
        + String(root.probeEncodeTrim(String(step.source ?? ""),
                                      String(step.dest ?? ""),
                                      Number(step.startMs) || 0,
                                      Number(step.endMs) || 0)))
      wait = true
    } else if (doWhat === "unloadWindow") {
      console.log("KV step" + root._driveIndex + "_unload="
        + String(root.probeUnloadWindow()))
      wait = true
    } else if (doWhat === "quit") {
      console.log("KV DONE=drive-quit")
      probeTimer.stop()
      vbMediaPlayer.quitNow()
      return
    } else {
      console.log("KV step" + root._driveIndex + "_unknown=" + doWhat)
    }
    if (wait) {
      // One readiness turn for the async window/backend edges.
      root._driveWaiting = true
      root._driveWaitUntil = root._probeElapsed + 300
    } else {
      root._driveWaiting = true
      root._driveWaitUntil = root._probeElapsed
    }
  }
}
