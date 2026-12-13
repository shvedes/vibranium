pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common

// The MPD Player's resident facade, in the Paint shape: it registers its
// one id, builds its controller lazily on the first open and holds no
// window itself, so a shell that never opens the player pays for this file
// and nothing else. The controller owns the native backend session: it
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
      if (!root._unloadPending) root.controller?.focusWindow()
      return true
    }
    return root.show()
  }

  function close() {
    if (!root.visible) return true
    root.hide()
    return !root.visible
  }

  function windowFailed(controller) {
    if (controller === root.controller && !root._unloadPending) root.hide()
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
