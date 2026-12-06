pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common

// The Paint app's resident facade. It registers its one id, builds its
// controller lazily on the first open and holds no window itself, so a shell
// that never opens Paint pays for this file and nothing else.
Singleton {
  id: root

  readonly property string tag: "paint"

  // Visibility is the state; open/new are the verbs. A `property bool open`
  // beside `function open()` is one name in QML and the function wins.
  property bool visible: false
  property var _pending: null
  property bool _unloadPending: false

  readonly property var controller: controllerLoader.item
  readonly property bool facadeReady: true
  readonly property string currentPath: root._windowValue("currentPath")
  readonly property bool documentDirty: root._windowValue("dirty") === true
  readonly property int documentWidth: Number(root._windowValue("docWidth")) || 0
  readonly property int documentHeight: Number(root._windowValue("docHeight")) || 0

  Component.onCompleted: Registry.register("paint", root)
  Component.onDestruction: {
    controllerLoader.active = false
    Registry.unregister("paint")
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
    root._pending = null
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
    const holder = root._unloadPending ? null : root.controller?.window
    if (holder !== null && holder !== undefined
        && typeof holder.requestClose === "function"
        && holder.requestClose() === false) return false
    root.hide()
    return !root.visible
  }

  function newDocument(width, height) {
    const w = Number(width) > 0 ? Math.round(Number(width)) : 0
    const h = Number(height) > 0 ? Math.round(Number(height)) : 0
    if (root.visible && !root._unloadPending && root.controller?.window) {
      root.controller.window.newDocument(w, h)
      root.present()
      return true
    }
    root._pending = { kind: "new", width: w, height: h }
    return root.show()
  }

  function takeRequest() {
    if (!root.visible || root._unloadPending) return null
    const request = root._pending
    root._pending = null
    return request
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

  function _windowValue(name) {
    const holder = root._unloadPending ? null : root.controller?.window
    if (holder === null || holder === undefined) return ""
    const value = holder[name]
    return value === undefined || value === null ? "" : value
  }

  function status() {
    return JSON.stringify({
      visible: root.visible,
      path: root.currentPath,
      dirty: root.documentDirty,
      width: root.documentWidth,
      height: root.documentHeight,
      controller: root.controller === null || root.controller === undefined
        ? "idle" : "ready"
    })
  }

  Loader {
    id: controllerLoader

    active: false
    asynchronous: true
    source: Qt.resolvedUrl("PaintController.qml")

    onStatusChanged: {
      if (status === Loader.Error) Qt.callLater(root._checkControllerError)
    }
  }

  function _checkControllerError() {
    if (controllerLoader.status === Loader.Error && !root._unloadPending) root.hide()
  }
}
