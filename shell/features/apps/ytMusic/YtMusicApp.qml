pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common

// The YT Music facade. It registers its one id and builds its
// controller lazily on the first open, so a shell that never opens
// the player pays for this file and little else.
//
// Deviation from the MPD shape, by design: the facade owns the
// backend transport, not the controller. Playback lives in
// vb-yt-music itself, so closing the window must not stop the
// process — hide() only unpresents the surface. The controller
// (also facade-owned, never unloaded on hide) reports client
// attach/detach as the window comes and goes, and only the
// explicit Settings quit sends `shutdown`.
Singleton {
  id: root

  readonly property string tag: "ytMusic"

  property bool visible: false
  property string _pendingUri: ""

  // The one backend transport. Declared here so its lifetime is the
  // facade's, independent of any window or controller.
  property YtMusicBackend backend: backendObj

  readonly property var controller: controllerLoader.item
  readonly property bool facadeReady: true
  readonly property bool backendReady: backendObj.ready === true
  readonly property string playbackState: String(root._controllerValue("playbackState") ?? "")
  readonly property string currentTitle: String(root._controllerValue("currentTitle") ?? "")
  readonly property string currentArtist: String(root._controllerValue("currentArtist") ?? "")
  readonly property string providerMode: String(root._controllerValue("providerMode") ?? "")

  Component.onCompleted: Registry.register("ytMusic", root)
  Component.onDestruction: {
    Registry.unregister("ytMusic")
    // The service is independent: dropping this client on shell exit
    // must not ask it to stop. Only the explicit Settings quit sends
    // `shutdown` (see shutdownBackend in YtMusicBackend).
    backendObj.disconnectOnly()
  }

  // The backend asks to be shown (tray / MPRIS raise): present the
  // window through the same verb `app open` uses.
  property Connections backendEvents: Connections {
    target: backendObj

    function onActivateRequested() {
      root.present()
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
    // Presentation only: closing the window detaches this client
    // (the window surface reports client-detached as it unloads),
    // but the controller and the independent backend service
    // survive, so playback continues with no window up.
    root._pendingUri = ""
    root.visible = false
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
    return JSON.stringify({
      visible: root.visible,
      connected: root.backendReady,
      state: root.playbackState,
      title: root.currentTitle,
      artist: root.currentArtist,
      providerMode: root.providerMode,
      authenticated: root._controllerValue("authenticated") === true,
      playbackAvailable: root._controllerValue("canPlay") === true,
      errorCode: String(root._controllerValue("errorCode") ?? ""),
      controller: root.controller === null || root.controller === undefined
        ? "idle" : "ready"
    })
  }

  YtMusicBackend {
    id: backendObj
  }

  // The window is the File Manager's surface/content split in the
  // MPD shape: on show() a lightweight AppWindow maps at once
  // (blank while loading), while YtMusicWindow compiles in the
  // background. The controller loads beside it and is retained
  // across close/reopen; only the surface (and its content) goes
  // away on hide, which the window reports as client-detached.
  // Backend readiness never gates presentation.
  readonly property var surface: windowLoader.surface
  readonly property var contentView: root.surface?.contentView ?? null

  property AppWindowLoader _windowLoader: AppWindowLoader {
    id: windowLoader

    presented: root.visible
    contentSource: Qt.resolvedUrl("YtMusicWindow.qml")
    surfaceComponent: AppWindow {
      id: surface

      presented: true
      fadeColdContent: true
      loadingLabel: ""
      contentComponent: root.controller ? windowLoader.contentComponent : null
      contentProperties: ({ controller: root.controller, surface: surface })
      title: root.currentTitle !== "" ? root.currentTitle + " - YT Music" : "YT Music"
      width: 1320
      height: 840
      // Below this the playback bar's groups overlap (centre
      // transport into the right cluster) and pages cramp.
      minimumWidth: 1080
      minimumHeight: 640

      onCloseRequested: root.hide()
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

  Loader {
    id: controllerLoader

    active: false
    asynchronous: true
    onLoaded: root._openPendingUri()

    onStatusChanged: {
      if (status === Loader.Error) {
        Log.warn("ytMusic: controller failed to load")
        root.hide()
      }
    }
  }
}
