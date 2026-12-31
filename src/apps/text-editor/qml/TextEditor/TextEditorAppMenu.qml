pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The editor's app-menu layer: the dimming scrim, the dismiss shield and the
// ContextMenu built from the window's `menuEntries`, plus the transient toast.
// All menu state and commands remain owned by `host`; this layer renders the
// lower chrome overlays below the settings card (host z 270 < settings z 490).
Item {
  id: root

  required property var host
  required property var surface
  required property var topBar
  required property var statusBar

  // ---- app menu ----
  Rectangle {
    id: menuScrim

    anchors.fill: parent
    visible: root.host.menuOpen || opacity > 0.001
    z: 250
    color: Ui.solid("background_0")
    opacity: root.host.menuOpen ? 0.32 : 0

    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
  }

  MouseArea {
    anchors.fill: parent
    visible: root.host.menuOpen
    z: 251
    acceptedButtons: Qt.AllButtons
    onClicked: {
      root.host.menuOpen = false
      root.host._focusEditor()
    }
    onWheel: function(wheel) { wheel.accepted = true }
  }

  ContextMenu {
    id: appMenu
    objectName: "textEditorMenu"

    autoClose: false
    open: root.host.menuOpen
    entries: root.host.menuEntries
    placement: "point"
    point: Qt.point(root.surface.width - 8, root.topBar.height + 4)
    boundWidth: root.surface.width
    boundHeight: root.surface.height
    edge: 8
    z: 270
    onActivated: entry => root.host.runMenu(entry.id)

    WheelHandler {
      blocking: true
      onWheel: function(wheel) { wheel.accepted = true }
    }
  }

  // ---- toast ----
  SoftShadow { host: toastCard; z: 239; opacity: toastCard.opacity }

  Card {
    id: toastCard
    objectName: "textEditorToast"

    visible: toastCard.progress > 0.001
    opacity: toastCard.progress
    z: 240
    transform: Translate { y: 12 * (1 - toastCard.progress) }
    x: root.surface.width - width - 16
    y: root.surface.height - (root.host.statusBarShown ? root.statusBar.height : 0) - height - 12
    width: Math.min(root.surface.width - 32, toastLabel.implicitWidth + 2 * Ui.outerPad)
    height: toastLabel.implicitHeight + 2 * Ui.outerPad
    captureInput: false
    property real progress: root.host.toastActive ? 1 : 0

    Behavior on progress {
      enabled: MotionPolicy.enabled
      Glide {}
    }

    Text {
      id: toastLabel
      anchors.centerIn: toastCard.contentArea
      text: root.host.toast
      color: Ui.solid("foreground_0")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      elide: Text.ElideRight
      width: Math.min(implicitWidth, root.surface.width - 56)
    }
  }
}
