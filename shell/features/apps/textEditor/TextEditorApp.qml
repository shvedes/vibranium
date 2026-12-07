pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common
import "../../../common/text/FileUri.js" as FileUri

// The Text Editor's resident facade. It registers its one id, holds no window
// and builds the controller only on the first open, so a shell that never
// opens the editor pays for this file and nothing else.
Singleton {
  id: root

  readonly property string tag: "textEditor"

  property bool visible: false
  property var _pending: null
  property bool _unloadPending: false

  readonly property var controller: controllerLoader.item
  readonly property bool facadeReady: true
  // Read the live window through a typed property chain. Looking properties
  // up by string cannot notify QML, which leaves every status projection
  // frozen at the values it held when the controller loaded.
  readonly property var documentWindow: root._unloadPending
    ? null : root.controller?.window
  readonly property string currentPath: String(root.documentWindow?.currentPath ?? "")
  readonly property bool documentDirty: root.documentWindow?.dirty === true
  readonly property int documentLineCount: Number(root.documentWindow?.lineCount) || 0
  readonly property int documentWordCount: Number(root.documentWindow?.wordCount) || 0
  readonly property bool lineNumbers: root.documentWindow?.showLineNumbers !== false
  readonly property bool statusBar: root.documentWindow?.showStatusBar !== false
  readonly property bool wordWrap: root.documentWindow?.wordWrap !== false
  readonly property bool vimMode: root.documentWindow?.vimEnabled === true
  readonly property bool minimap: root.documentWindow?.showMinimap === true
  readonly property bool focusMode: root.documentWindow?.focusMode === true
  readonly property string wheelDebug: root.documentWindow?.wheelDebug ?? ""

  Component.onCompleted: Registry.register(root.tag, root)
  Component.onDestruction: {
    controllerLoader.active = false
    Registry.unregister(root.tag)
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
      root.controller.window.openFile(clean)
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

  function _asPath(asked) { return FileUri.localAbsolutePath(asked) }

  function status() {
    return JSON.stringify({
      visible: root.visible,
      path: root.currentPath,
      dirty: root.documentDirty,
      lines: root.documentLineCount,
      words: root.documentWordCount,
      lineNumbers: root.lineNumbers,
      statusBar: root.statusBar,
      wordWrap: root.wordWrap,
      vim: root.vimMode,
      minimap: root.minimap,
      wheel: root.wheelDebug,
      focus: root.focusMode,
      controller: root.controller === null || root.controller === undefined
        ? "idle" : "ready"
    })
  }

  Loader {
    id: controllerLoader

    active: false
    asynchronous: true
    source: Qt.resolvedUrl("TextEditorController.qml")

    onStatusChanged: {
      if (status === Loader.Error) Qt.callLater(root._checkControllerError)
    }
  }

  function _checkControllerError() {
    if (controllerLoader.status === Loader.Error && !root._unloadPending) root.hide()
  }
}
