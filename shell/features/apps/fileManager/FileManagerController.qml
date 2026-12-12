pragma ComponentBehavior: Bound

import QtQuick
import qs.common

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
  property bool _listingBudgetElapsed: false

  // The loader that owns this surface presents it for exactly the
  // window's lifetime, so presence here is constant while it lives.
  presented: true
  contentProperties: ({ controller: root, windowId: root.windowId })
  // The loading surface owns the first frame; content fades in only once the
  // first listing is ready. The budget is the fallback for a slow or
  // unavailable location; normal local listings resolve well inside it.
  firstFrameReady: (!root.app.placesLoading || root._placesBudgetElapsed)
    && (root.window === null || root.window._firstLoad !== true
      || root._listingBudgetElapsed)
  title: root.window?.windowTitle ?? "File Manager"

  function adoptRequest() {
    root.window?.adoptRequest()
  }

  function focusWindow() {
    if (!root.visible) return false
    // Asking the compositor to activate the named toplevel is the native
    // path that actually takes focus; requestActivate alone only marks the
    // window urgent under Hyprland's default focus policy.
    if (WindowFocus.activateTitle(String(root.title ?? ""))) return true
    root.requestActivate()
    return true
  }

  Component.onCompleted: Registry.call("keyboard", "sync")

  onWindowChanged: root._listingBudgetElapsed = false

  Timer {
    // Locations are a small independent read. Cap the first-frame wait if
    // a configured XDG folder is on a slow filesystem.
    interval: 32
    running: root.presented && root.app.placesLoading && !root._placesBudgetElapsed
    onTriggered: root._placesBudgetElapsed = true
  }

  Timer {
    // A listing on a network mount or a stalled disk may never answer in a
    // useful startup window. Cap the wait so the loading surface can hand
    // over instead of leaving the app invisible.
    interval: 200
    running: root.presented && root.window !== null
      && root.window._firstLoad === true && !root._listingBudgetElapsed
    onTriggered: root._listingBudgetElapsed = true
  }

  Binding {
    target: root.window
    property: "capsOn"
    value: Registry.get("keyboard", "capsOn") === true
    when: root.window !== null
    restoreMode: Binding.RestoreNone
  }

  Connections {
    target: root.window
    function onCapsToggleRequested() { Registry.call("keyboard", "toggleCaps") }
  }

  onVisibleChanged: {
    if (root.visible) root.app._noteActiveWindow(root.windowId)
  }

  onCloseRequested: root.app.requestCloseWindow(root.windowId, "wm-close")

  onContentFailed: (message) => root.app.windowFailed(message, root.windowId)
}
