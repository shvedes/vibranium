pragma ComponentBehavior: Bound

import QtQuick
import qs.common

// Retain the compiled content while releasing the window and its scene on close.
QtObject {
  id: root

  required property url contentSource
  required property Component surfaceComponent
  property bool presented: false
  property bool precompileAfterEntrance: true
  // An externally owned compilation shared by several loaders (the
  // multi-window file manager): when set, this loader compiles nothing
  // of its own and the shared component outlives every window. Null
  // keeps the single-window behaviour exactly as before.
  property Component sharedContent: null
  readonly property var surface: root._surface
  readonly property Component contentComponent: root.sharedContent !== null
    ? root.sharedContent : root._compiledContent

  signal loadFailed(string message)

  property Component _compiledContent: null
  property var _surface: null
  property bool _complete: false

  function prepare() {
    if (root._compiledContent === null)
      root._compiledContent = Qt.createComponent(root.contentSource, Component.Asynchronous, root)
  }

  function _syncPresentation() {
    if (!root._complete) return
    if (root.presented) {
      if (root.sharedContent === null) root.prepare()
      if (root._surface === null) {
        root._surface = root.surfaceComponent.createObject(root)
        if (root._surface === null) root.loadFailed("Could not create the window")
      }
    } else {
      Qt.callLater(root._unload)
    }
  }

  function _unload() {
    if (root.presented || root._surface === null) return
    const surface = root._surface
    root._surface = null
    surface.destroy()
  }

  function _prepareAfterEntrance() {
    if (root.sharedContent === null && root.precompileAfterEntrance
        && DesktopLayoutState.bootEntrancePlayed)
      Qt.callLater(root.prepare)
  }

  Component.onCompleted: {
    root._complete = true
    root._syncPresentation()
    root._prepareAfterEntrance()
  }

  onPresentedChanged: root._syncPresentation()

  property Connections _entrance: Connections {
    target: DesktopLayoutState
    enabled: root.precompileAfterEntrance
    function onBootEntrancePlayedChanged() { root._prepareAfterEntrance() }
  }

}
