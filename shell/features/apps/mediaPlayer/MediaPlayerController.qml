pragma ComponentBehavior: Bound

import QtQuick
import qs.common

// The controller holds the window and any intent waiting for a usable screen.
Item {
  id: root

  property string startupError: ""
  readonly property var window: windowLoader.item
  property var _pending: null
  property bool _loadWindow: false

  // The native backend lives with the controller: it starts lazily when
  // the window loads (never at shell boot) and stops on teardown, where
  // the backend defers exit while a retained encode job is running.
  property MediaPlayerBackend backend: MediaPlayerBackend {}

  function focusWindow() {
    const win = root.window?.window
    if (!win?.visible) return false
    win.requestActivate()
    return true
  }

  function openPath(path) {
    if (path === "" || root.startupError !== "") return false
    if (root._pending?.flowId > 0 || root.window?.annotateSession) return false
    if (MediaPlayerApp.visible && root.window !== null) return root.window.openPath(path)
    root._pending = { path, flowId: 0 }
    return true
  }

  function annotatePath(path, savePath, flowId) {
    if (path === "" || !(flowId > 0) || root.startupError !== "") return false
    if (MediaPlayerApp.visible && root.window !== null)
      return root.window.beginAnnotation(path, savePath, flowId)
    if (root._pending?.flowId > 0) return false
    root._pending = { path, savePath, flowId }
    return true
  }

  function takeRequest() {
    const request = root._pending
    root._pending = null
    return request
  }

  function retireRequest() {
    const request = root.takeRequest()
    if (request?.flowId > 0)
      Registry.call("screenshots", "noteCancelled", request.flowId)
  }

  function cancelAnnotation(flowId) {
    if (root._pending?.flowId === flowId) {
      root.retireRequest()
      return true
    }
    return root.window?.cancelAnnotation(flowId) === true
  }

  function _visibilityChanged() {
    // Hiding unmaps the window through its own visible binding. The holder
    // stays loaded for the facade's close settle, so reopening before it
    // fires reuses the same window instead of rebuilding it; teardown is what
    // retires the controller and the loader.
    if (!MediaPlayerApp.visible) return
    if (root.window !== null) root.window.acceptPendingRequest()
    root._loadWindow = true
    root.backend?.startSession()
  }

  Component.onCompleted: root._visibilityChanged()
  Component.onDestruction: {
    root.retireRequest()
    root.backend?.endSession()
  }

  Connections {
    target: MediaPlayerApp
    function onVisibleChanged() { root._visibilityChanged() }
  }

  Loader {
    id: windowLoader

    // The launcher can still be fading out in this engine when the open arrives.
    // Compile the window off-thread and incubate its items across frames.
    asynchronous: true
    active: root._loadWindow && Ui.primaryScreen !== null
    Component.onCompleted: setSource(Qt.resolvedUrl("MediaPlayerWindow.qml"), { controller: root })
    onStatusChanged: {
      if (status !== Loader.Error) return
      root.startupError = "window"
      root.retireRequest()
      Qt.callLater(MediaPlayerApp.windowFailed, root)
    }
  }
}
