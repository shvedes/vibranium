pragma ComponentBehavior: Bound

// qmllint disable uncreatable-type signal-handler-parameters
import QtQuick
import Quickshell.Wayland
import qs.common

LayerSurface {
  id: picker

  signal chosen(real x, real y, real w, real h, string address)
  signal cancelled()

  surface: AnnotationActions.windowLayerNamespace
  WlrLayershell.keyboardFocus: picker.visible ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None

  function dismiss() {
    picker.visible = false
    picker.cancelled()
  }

  Component.onCompleted: WindowChoices.live = true
  Component.onDestruction: WindowChoices.live = false

  WindowSelection {
    anchors.fill: parent
    windows: WindowChoices.windowChoices(picker.screen).rects
    onChosen: (x, y, w, h, address) => picker.chosen(x, y, w, h, address)
    onCancelled: picker.cancelled()
  }
}
