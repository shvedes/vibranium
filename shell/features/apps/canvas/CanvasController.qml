pragma ComponentBehavior: Bound

import QtQuick
import qs.common

// A URL loader keeps the window graph cold until the facade is presented.
Item {
  id: root

  readonly property var window: windowLoader.item
  property bool _started: false

  function _start() {
    if (CanvasApp.visible && Ui.primaryScreen !== null) root._started = true
  }

  Component.onCompleted: root._start()

  Connections {
    target: Ui
    function onPrimaryScreenChanged() { root._start() }
  }

  function focusWindow() {
    const win = root.window?.window
    if (!win?.visible) return false
    win.requestActivate()
    return true
  }

  Loader {
    id: windowLoader

    asynchronous: true
    // Wait for the first screen. A running document survives screen changes
    // and lets the native window follow the new primary screen.
    active: root._started
    Component.onCompleted: setSource(Qt.resolvedUrl("CanvasWindow.qml"), { controller: root })
    onLoaded: root.window.acceptPendingRequest()
    onStatusChanged: {
      if (status === Loader.Error) Qt.callLater(CanvasApp.windowFailed, root)
    }
  }
}
