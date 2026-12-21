pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

FileManagerSurface {
  id: root

  required property var app
  // The facade's identity for this surface. It namespaces backend
  // replaceKeys and watch slots, tags its operations, and keys its
  // stored session, so windows never share interaction state.
  required property string windowId
  readonly property var window: root.contentView
  readonly property Window surface: root
  property bool _placesBudgetElapsed: false

  // The loader that owns this surface presents it for exactly the
  // window's lifetime, so presence here is constant while it lives.
  presented: true
  contentProperties: ({ controller: root, windowId: root.windowId })
  // The loading surface owns the first frame; content fades in as soon as
  // the window exists and the small places read has settled or hit its
  // budget. The folder listing streams into the content after the fade
  // starts, so startup never waits for the folder's size.
  firstFrameReady: !root.app.placesLoading || root._placesBudgetElapsed
  title: root.window?.windowTitle ?? "File Manager"

  function adoptRequest() {
    root.window?.adoptRequest()
  }

  function focusWindow() {
    if (!root.visible) return false
    root.requestActivate()
    return true
  }

  Timer {
    // Locations are a small independent read. Cap the first-frame wait if
    // a configured XDG folder is on a slow filesystem.
    interval: 32
    running: root.presented && root.app.placesLoading && !root._placesBudgetElapsed
    onTriggered: root._placesBudgetElapsed = true
  }

  // Caps Lock follows the physical keyboard state the bridge
  // tracks from native key modifiers (no shell keyboard service
  // in this process); the toggle request is a no-op there.
  Binding {
    target: root.window
    property: "capsOn"
    value: vbFileManager.capsLock === true
    when: root.window !== null
    restoreMode: Binding.RestoreNone
  }

  Connections {
    target: root.window
    function onCapsToggleRequested() { vbFileManager.toggleCapsLock() }
  }

  onVisibleChanged: {
    if (root.visible) root.app._noteActiveWindow(root.windowId)
  }

  onCloseRequested: root.app.requestCloseWindow(root.windowId, "wm-close")

  onContentFailed: (message) => root.app.windowFailed(message, root.windowId)
}
