pragma ComponentBehavior: Bound

// qmllint disable uncreatable-type
import QtQuick
import Quickshell.Wayland
import qs.common

LayerSurface {
  id: overlay

  signal accepted(real x, real y, real w, real h)
  signal cancelled()
  signal failed(string reason)

  property alias seedUrl: selection.seedUrl
  property alias seedFrameW: selection.seedFrameW
  property alias seedFrameH: selection.seedFrameH
  property alias immediate: selection.immediate
  property alias silentSelection: selection.silentSelection
  readonly property alias grabFrameW: selection.grabFrameW
  readonly property alias grabFrameH: selection.grabFrameH
  readonly property alias _grabResult: selection._grabResult

  surface: "vibranium:capture-region"
  WlrLayershell.keyboardFocus: overlay.visible ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None

  RegionSelection {
    id: selection

    anchors.fill: parent
    visible: overlay.visible
    screen: overlay.screen
    devicePixelRatio: overlay.devicePixelRatio
    onAccepted: (x, y, w, h) => overlay.accepted(x, y, w, h)
    onCancelled: overlay.cancelled()
    onFailed: reason => overlay.failed(reason)
  }
}
