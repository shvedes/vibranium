pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Io 1.0
import Vibranium.Host 1.0
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri

// One presentation of the in-process backend. The facade and controller
// live in the QML engine. The native app can release that engine while the
// backend keeps playback, transfers, MPRIS and the tray active.
QtObject {
  id: root

  readonly property string tag: "ytMusic"

  property bool visible: false
  property string _pendingUri: ""

  // The request frontend belongs to this engine generation.
  property YtMusicBackend backend: backendObj

  readonly property var controller: controllerLoader.item
  readonly property bool facadeReady: true
  readonly property bool backendReady: backendObj.ready === true
  // The last backend snapshot stays authoritative while the controller
  // is hidden and destroyed, so status and the title remain truthful.
  property var _liveSnapshot: ({})
  property string _lastPage: ""
  function _controllerLoaded() {
    const holder = root.controller
    return holder !== null && holder !== undefined
  }
  function _liveTrack() {
    const track = root._liveSnapshot.track
    return track !== null && track !== undefined && typeof track === "object"
      ? track : ({})
  }
  readonly property string playbackState: root._controllerLoaded()
    ? String(root._controllerValue("playbackState") ?? "")
    : String(root._liveSnapshot.state ?? "")
  readonly property string currentTitle: root._controllerLoaded()
    ? String(root._controllerValue("currentTitle") ?? "")
    : String(root._liveTrack().title ?? "")
  readonly property string currentArtist: root._controllerLoaded()
    ? String(root._controllerValue("currentArtist") ?? "")
    : String(root._liveTrack().artist ?? "")
  readonly property string providerMode: root._controllerLoaded()
    ? String(root._controllerValue("providerMode") ?? "")
    : String(root._liveSnapshot.providerMode ?? "")
  readonly property real playbackPosition: root._controllerLoaded()
    ? Number(root._controllerValue("position"))
    : Number(root._liveSnapshot.positionSec ?? 0)

  Component.onCompleted: root.bindContext()

  onSessionKeyChanged: vbYt.noteSessionDirty()
  readonly property bool probeReady: root._controllerLoaded() && Icons.ready
  readonly property int indexedIconCount: Icons.indexedCount
  onVisibleChanged: vbYt.notePresentationState()
  onProbeReadyChanged: vbYt.notePresentationState()
  onIndexedIconCountChanged: vbYt.notePresentationState()
  property Connections controllerState: Connections {
    target: root.controller
    ignoreUnknownSignals: true
    function onPageChanged() { vbYt.notePresentationState() }
    function onSessionKeyChanged() { vbYt.notePresentationState() }
  }
  Component.onDestruction: {
    // Drop callbacks that reference this engine's objects.
    backendObj.disconnectOnly()
  }

  property Connections backendEvents: Connections {
    target: backendObj

    function onSnapshotChanged(snapshot) {
      root._liveSnapshot = snapshot !== null && snapshot !== undefined
        && typeof snapshot === "object" ? snapshot : ({})
    }

    // Tray / MPRIS Quit: the service is going away on purpose. Close the
    // window too (the facade already stopped reconnecting); the next
    // open starts the service again.
    function onQuitAnnounced() {
      root.hide()
    }
  }

  function show() {
    if (root.visible) return true
    root.visible = true
    root._ensureController()
    backendObj.ensureStarted()
    return true
  }

  function hide() {
    // The controller and its view models are presentation state:
    // hold the navigation snapshot for the next present, detach the
    // client, then hide the window. The C++ side releases the QML
    // engine, which destroys the controller, window and view models
    // together. The backend service stays alive, so playback,
    // transfers, MPRIS and the tray continue with no window and no
    // view models resident.
    root._pendingUri = ""
    if (root._controllerLoaded()) {
      root._lastPage = String(root.controller.page ?? "")
      if (typeof root.controller.sessionSnapshot === "function") {
        const snapshot = root.controller.sessionSnapshot()
        if (snapshot !== null && snapshot !== undefined)
          root._pendingSession = snapshot
      }
      if (typeof root.controller.detach === "function")
        root.controller.detach()
    }
    root.visible = false
    vbYt.noteWindowHidden()
    return true
  }

  // One tray hint per presentation (and in practice per profile: the
  // flag persists through the backend). Set before the blocking D-Bus
  // notify so repeated close requests cannot stack notifications.
  property bool _trayHintSent: false

  // Window close (the title-bar close action): hide first, then show
  // the tray hint once and persist the flag. Programmatic hide/Toggle
  // and owner quit keep using hide().
  function closeWindow() {
    if (!root.visible) return true
    const showHint = root._claimTrayHint()
    const hidden = root.hide()
    if (showHint) {
      VbHost.notify("YouTube Music",
        "YouTube Music is still running. Open it again from the tray icon.",
        "", "normal", [], -1, "YouTube Music", 0)
    }
    return hidden
  }

  function _claimTrayHint() {
    if (root._trayHintSent) return false
    const c = root._controllerLoaded() ? root.controller : null
    if (c === null || c.trayHintShownSetting === true
        || c.trayEnabledSetting !== true) return false
    root._trayHintSent = true
    if (typeof c.setSetting === "function")
      c.setSetting("trayHintShown", true, function() { })
    return true
  }

  function present() {
    if (root.visible) {
      root.surface?.focusWindow()
      return true
    }
    return root.show()
  }

  function openUri(uri) {
    root._pendingUri = uri
    if (!root.present()) return false
    root._openPendingUri()
    return true
  }

  function _openPendingUri() {
    if (root._pendingUri === "" || root.controller === null) return
    const uri = root._pendingUri
    root._pendingUri = ""
    root.controller.openUri(uri)
  }

  function close() {
    if (!root.visible) return true
    root.hide()
    return !root.visible
  }

  function _ensureController() {
    controllerLoader.active = true
    if (controllerLoader.item === null && controllerLoader.status !== Loader.Loading)
      controllerLoader.setSource(Qt.resolvedUrl("YtMusicController.qml"),
                                 { backend: backendObj })
  }

  function _controllerValue(name) {
    const holder = root.controller
    if (holder === null || holder === undefined) return ""
    const value = holder[name]
    return value === undefined || value === null ? "" : value
  }

  function status() {
    const loaded = root._controllerLoaded()
    return JSON.stringify({
      visible: root.visible,
      connected: root.backendReady,
      state: root.playbackState,
      title: root.currentTitle,
      artist: root.currentArtist,
      providerMode: root.providerMode,
      authenticated: loaded
        ? root._controllerValue("authenticated") === true
        : root._liveSnapshot.authenticated === true,
      playbackAvailable: loaded
        ? root._controllerValue("canPlay") === true
        : root._liveSnapshot.capabilities?.playback !== false,
      errorCode: loaded
        ? String(root._controllerValue("errorCode") ?? "")
        : String(root._liveSnapshot.errorCode ?? ""),
      controller: loaded ? "ready" : "idle"
    })
  }

  property YtMusicBackend _backendObj: YtMusicBackend {
    id: backendObj
  }

  // The window is the File Manager's surface/content split in the
  // MPD shape: on show a lightweight AppWindow maps at once
  // (blank while loading), while YtMusicWindow compiles in the
  // background. The controller loads beside it on present and is
  // destroyed on hide with the surface and its content; the facade
  // keeps only the backend transport and the last snapshot.
  // Backend readiness never gates presentation.
  readonly property var surface: windowLoader.surface
  readonly property var contentView: root.surface?.contentView ?? null

  property AppWindowLoader _windowLoader: AppWindowLoader {
    id: windowLoader

    presented: root.visible
    precompileAfterEntrance: false
    contentSource: Qt.resolvedUrl("YtMusicWindow.qml")
    surfaceComponent: AppWindow {
      id: surface

      presented: true
      fadeColdContent: true
      loadingLabel: ""
      contentComponent: root.controller ? windowLoader.contentComponent : null
      contentProperties: ({ controller: root.controller, surface: surface, app: root })
      title: root.currentTitle !== "" ? root.currentTitle + " - YT Music" : "YT Music"
      width: 1320
      height: 840
      // Below this the playback bar's groups overlap (centre
      // transport into the right cluster) and pages cramp.
      minimumWidth: 1080
      minimumHeight: 640

      onCloseRequested: root.closeWindow()
      onContentFailed: message => {
        Log.warn("ytMusic: " + message)
        root.hide()
      }
    }
    onLoadFailed: message => {
      Log.warn("ytMusic: " + message)
      root.hide()
    }
  }

  property Loader controllerLoader: Loader {
    id: controllerLoader

    active: false
    asynchronous: true
    onLoaded: {
      root._openPendingUri()
      root._applyPendingRestore()
      vbYt.notePresentationState()
    }

    onStatusChanged: {
      if (status === Loader.Error) {
        Log.warn("ytMusic: controller failed to load")
        root.hide()
      }
    }
  }

  // ------------------------------------------------------------- standalone
  // Context binding, the session contract (navigation state lives
  // in the controller; the facade forwards), and the verbs the
  // C++ entry invokes. The backend transport stays facade-owned
  // exactly as in the shell: hide detaches the client only.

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

  // --- session (salvage contract) -------------------------------------------

  property var _pendingSession: null

  readonly property var sessionKey: root.controller !== null
    && root.controller !== undefined ? root.controller.sessionKey : null

  function sessionSnapshot() {
    const holder = root.controller
    if (holder === null || holder === undefined
        || typeof holder.sessionSnapshot !== "function") return root._pendingSession
    return holder.sessionSnapshot()
  }

  function restoreSession(sessionJson) {
    let session = null
    try { session = JSON.parse(String(sessionJson ?? "")) } catch (e) { session = null }
    if (session === null || session === undefined || typeof session !== "object"
        || Array.isArray(session)) return false
    const holder = root.controller
    if (holder !== null && holder !== undefined
        && typeof holder.restoreSession === "function") {
      holder.restoreSession(session)
      return true
    }
    root._pendingSession = session
    Qt.callLater(root._applyPendingRestore)
    return true
  }

  function _applyPendingRestore() {
    const session = root._pendingSession
    if (session === null || session === undefined)
      return
    const holder = root.controller
    if (holder === null || holder === undefined
        || typeof holder.restoreSession !== "function")
      return
    root._pendingSession = null
    holder.restoreSession(session)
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

  function mpStatus() {
    const snap = root._controllerLoaded()
      ? (root.controller.snapshot ?? null) : root._liveSnapshot
    const downloads = snap !== null && typeof snap === "object"
      && snap.downloads !== null && typeof snap.downloads === "object"
      ? snap.downloads : null
    return {
      windows: root.surface !== null && root.surface !== undefined ? 1 : 0,
      visible: root.visible,
      busy: downloads !== null && Number(downloads.active ?? 0) > 0,
      dirty: false,
      path: "",
      page: root._controllerLoaded()
        ? String(root.controller.page ?? "") : root._lastPage,
      connected: root.backendReady
    }
  }

  function mpOpenUri(uri) {
    return root.openUri(String(uri ?? ""))
  }

}
