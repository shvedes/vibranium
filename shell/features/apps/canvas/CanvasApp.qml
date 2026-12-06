pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common
import "../../../common/text/FileUri.js" as FileUri

// The Canvas app's resident facade. The app is reached through AppHost (there
// is no IpcHandler and no Registry.offer here), registers its one id, and
// builds its controller lazily on the first open. The controller holds the
// window, so a shell that never opens Canvas pays for this file and nothing
// else.
Singleton {
  id: root

  readonly property string tag: "canvas"

  // Visibility is the state; the functions below are the verbs. Keeping the
  // names apart is deliberate: a `property bool open` beside `function open()`
  // is one name in QML and the function wins.
  property bool visible: false
  property var _pending: null
  property bool _unloadPending: false

  readonly property var controller: controllerLoader.item
  readonly property bool facadeReady: true
  readonly property string currentPath: root._windowValue("currentPath")
  readonly property bool documentDirty: root._windowValue("dirty") === true

  Component.onCompleted: Registry.register("canvas", root)
  Component.onDestruction: {
    controllerLoader.active = false
    Registry.unregister("canvas")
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

  function newDocument() {
    if (root.visible && !root._unloadPending && root.controller?.window) {
      root.controller.window.newDocument()
      return true
    }
    root._pending = { kind: "new" }
    return root.show()
  }

  function openPath(path) {
    const raw = path === undefined || path === null ? "" : String(path)
    const clean = raw.trim() === "" ? "" : root._asPath(raw)
    if (raw.trim() !== "" && clean === "") return { error: "invalid-argument" }
    if (clean === "") return root.present() ? { state: "accepted" } : { error: "unavailable" }
    if (root.visible && !root._unloadPending && root.controller?.window) {
      root.controller.window.openPath(clean)
      return { state: "accepted", path: clean }
    }
    root._pending = { kind: "open", path: clean }
    if (!root.show()) return { error: "unavailable" }
    return { state: "accepted", path: clean }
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

  function _asPath(asked) { return FileUri.localAbsolutePath(asked) }

  function status() {
    return JSON.stringify({
      visible: root.visible,
      path: root.currentPath,
      dirty: root.documentDirty,
      controller: root.controller === null ? "idle" : "ready"
    })
  }

  Loader {
    id: controllerLoader

    active: false
    asynchronous: true
    source: Qt.resolvedUrl("CanvasController.qml")

    onStatusChanged: {
      if (status === Loader.Error) Qt.callLater(root._checkControllerError)
    }
  }

  function _checkControllerError() {
    if (controllerLoader.status === Loader.Error && !root._unloadPending) root.hide()
  }
}
