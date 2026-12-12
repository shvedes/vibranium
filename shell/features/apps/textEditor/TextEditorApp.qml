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

  readonly property string historyPath: Paths.vibraniumState === "" ? ""
    : Paths.vibraniumState + "/text-editor-history.json"
  readonly property var controller: windowLoader.surface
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

  // The window can be presented by setting `visible` directly, not only
  // through show(); both paths own the same service lifetime.
  onVisibleChanged: if (root.visible) {
    TextEditorBackend.startSession()
    TextEditorBackend.setHistoryPath(root.historyPath)
  }

  Component.onCompleted: Registry.register(root.tag, root)
  Component.onDestruction: {
    TextEditorBackend.endSession()
    Registry.unregister(root.tag)
  }

  function show() {
    if (root.visible) return true
    root.visible = true
    TextEditorBackend.startSession()
    TextEditorBackend.setHistoryPath(root.historyPath)
    return true
  }

  function hide() {
    if (!root.visible) return
    root._unloadPending = true
    root._pending = null
    // Retire delegates while their window and binding context still exist;
    // dropping presentation unloads the surface on the next turn.
    root.controller?.window?.prepareForUnload()
    root.visible = false
    Qt.callLater(root._unloadController)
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
    if (root.visible && !root._unloadPending && root.controller?.window?._presented) {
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
    if (root.visible && !root._unloadPending && root.controller?.window?._presented) {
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

  function windowFailed(message) {
    if (!root._unloadPending) root.hide()
  }

  function _unloadController() {
    // Presentation already dropped with _unloadPending, so the loader has
    // released the surface; clearing the flag re-presents a reopened facade
    // (its binding recreates the surface) or leaves it unloaded.
    root._unloadPending = false
    if (root.visible) return
    // The service flushes its journal and finishes in-flight writes
    // before it exits, so stopping after unload cannot discard them.
    root._stopBackend()
  }

  function _stopBackend() {
    if (root.visible || TextEditorBackend.savePending) return
    TextEditorBackend.endSession()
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

  property AppWindowLoader _windowLoader: AppWindowLoader {
    id: windowLoader

    presented: root.visible && !root._unloadPending
    contentSource: Qt.resolvedUrl("TextEditorWindow.qml")
    surfaceComponent: TextEditorController {
      app: root
      contentComponent: windowLoader.contentComponent
    }
    onLoadFailed: (message) => root.windowFailed(message)
  }
}
