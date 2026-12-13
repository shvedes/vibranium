pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common

// The MPD Player's resident facade, in the Paint shape: it registers its
// one id and builds its controller and window lazily on the first open,
// so a shell that never opens the player pays for this file and nothing
// else. The controller owns the native backend session: it
// starts with the window and stops when the window goes away, because
// playback itself lives in the MPD daemon, not in this process.
Singleton {
  id: root

  readonly property string tag: "mpdPlayer"

  // Visibility is the state; show/hide/present are the verbs. A
  // `property bool open` beside `function open()` is one name in QML and
  // the function wins.
  property bool visible: false
  property bool _unloadPending: false

  readonly property var controller: controllerLoader.item
  readonly property bool facadeReady: true
  readonly property bool connected: root._controllerValue("connected") === true
  readonly property string playbackState: String(root._controllerValue("playState") ?? "")
  readonly property string currentTitle: String(root._controllerValue("currentTitle") ?? "")

  Component.onCompleted: Registry.register("mpdPlayer", root)
  Component.onDestruction: {
    controllerLoader.active = false
    Registry.unregister("mpdPlayer")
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

  // The window is the File Manager's surface/content split: on show() a
  // lightweight AppWindow maps at once (blank while loading), while the
  // ~4.7k-line MpdPlayerWindow graph compiles in the background (and the
  // controller loads beside it). The content is created only once both
  // are ready and fades in; the compiled component is retained across
  // close/reopen, so later opens skip the compile entirely.
  readonly property var surface: windowLoader.surface
  readonly property var contentView: root.surface?.contentView ?? null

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
      contentProperties: ({ controller: root.controller, surface: surface })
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

  Loader {
    id: controllerLoader

    active: false
    asynchronous: true
    source: Qt.resolvedUrl("MpdPlayerController.qml")

    onStatusChanged: {
      if (status === Loader.Error) Qt.callLater(root._checkControllerError)
    }
  }

  function _checkControllerError() {
    if (controllerLoader.status === Loader.Error && !root._unloadPending) root.hide()
  }
}
