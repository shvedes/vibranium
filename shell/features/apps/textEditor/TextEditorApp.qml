pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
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
  property string pendingHistory: ""
  property bool _historyQueued: false
  property bool _historyWriting: false
  readonly property bool historyWritePending: root._historyQueued || root._historyWriting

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
    root._unloadPending = true
    root.visible = false
    root._pending = null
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

  function windowFailed(controller) {
    if (controller === root.controller && !root._unloadPending) root.hide()
  }

  function _finishClose() {
    // Retire delegates while their window and binding context still exist.
    root.controller?.window?.prepareForUnload()
    Qt.callLater(root._unloadController)
  }

  function _unloadController() {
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

  function queueHistory(text) {
    root.pendingHistory = text
    root._historyQueued = true
    Qt.callLater(root._writeHistory)
  }

  function _writeHistory() {
    if (root._historyWriting || !root._historyQueued) return
    root._historyQueued = false
    root._historyWriting = true
    historyWriter.payload = root.pendingHistory
    historyWriter.stdinEnabled = true
    historyWriter.running = true
  }

  function _historyWriteFinished(ok) {
    root._historyWriting = false
    if (ok && !root._historyQueued) root.pendingHistory = ""
    if (!ok) {
      console.warn("Text Editor could not write its undo history")
      root.documentWindow?.notify("Could not save undo history")
    }
    if (root._historyQueued) Qt.callLater(root._writeHistory)
  }

  function _checkHistoryWriter() {
    if (root._historyWriting && !historyWriter.running) root._historyWriteFinished(false)
  }

  // The facade owns the writer so it can finish a checkpoint after the
  // window closes. Queued checkpoints coalesce while a write is in flight.
  Process {
    id: historyWriter
    command: ["node", Quickshell.shellDir + "/features/apps/textEditor/TextEditorWriteHistory.mjs",
      root.historyPath]
    property string payload: ""

    onStarted: {
      historyWriter.write(historyWriter.payload)
      historyWriter.payload = ""
      historyWriter.stdinEnabled = false
    }
    onExited: exitCode => root._historyWriteFinished(exitCode === 0)
    onRunningChanged: if (!running) Qt.callLater(root._checkHistoryWriter)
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
