pragma ComponentBehavior: Bound

// The loader's item is a holder whose `window` member cannot be inferred by
// qmllint; the read is the documented contract of FilePickerWindow.
// qmllint disable missing-property
import QtQuick
import qs.common

// Resident home for the picker window. Late boot constructs this host, not the
// window: the first visit builds FilePickerWindow once, and later visits reuse
// the same window and its already-scanned folder. A load failure retires the
// request instead of leaving a visible flag with no surface behind it.
Item {
  id: root

  visible: false
  width: 0
  height: 0

  readonly property var pickerWindow: loader.item
  property bool _focusPending: false

  function arm() {
    root._focusPending = true
    // A failed load left the loader active with no item behind it. Retire it
    // here so the next visit builds a fresh window instead of arming a dead
    // loader forever.
    if (loader.status === Loader.Error) loader.active = false
    if (!loader.active) loader.active = true
    Qt.callLater(root.focusWhenReady)
  }

  // Asynchronous loads have no item at arm() time. Focus is an intent, not a
  // one-shot call: hold it until the loader reports Ready.
  function focusWhenReady() {
    if (!root._focusPending) return
    const item = loader.item
    if (item === null || item === undefined) return
    root._focusPending = false
    const win = item.window
    if (win) win.requestActivate()
  }

  Component.onCompleted: {
    if (FilePicker.visible) root.arm()
  }

  Connections {
    target: FilePicker
    function onVisibleChanged() {
      if (FilePicker.visible) root.arm()
      else root._focusPending = false
    }
  }

  Loader {
    id: loader

    active: false
    asynchronous: true
    source: Qt.resolvedUrl("FilePickerWindow.qml")
    onStatusChanged: {
      if (status === Loader.Ready) {
        root.focusWhenReady()
      } else if (status === Loader.Error) {
        root._focusPending = false
        Log.warn("filePicker", "window failed to load")
        // Retire the failed loader before retiring the request: a dismissed
        // handler may immediately ask again, and arm() then needs an inactive
        // loader to reactivate instead of having this handler switch it off.
        loader.active = false
        FilePicker.dismiss()
      }
    }
  }
}
