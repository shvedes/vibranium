pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// A pane-local root-mode warning, reused by the main and split file views.
// Each pane shows it only while that pane's active tab is elevated.
Rectangle {
  id: banner

  property string bannerName: "fileManagerRootBanner"
  property string iconName: "fileManagerRootIcon"
  property string labelName: "fileManagerRootLabel"
  property string exitName: "fileManagerRootExit"
  signal exitRequested()

  objectName: banner.bannerName
  visible: height > 0.5
  clip: true
  color: Ui.tint("red", 0.12)
  z: 3

  Behavior on height {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }

  Row {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.leftMargin: Ui.m
    anchors.rightMargin: Ui.m
    anchors.verticalCenter: parent.verticalCenter
    height: 20
    spacing: Ui.s
    Item {
      width: 13
      height: 20
      Icon {
        objectName: banner.iconName
        anchors.centerIn: parent
        size: 13
        name: "lock"
        colorKey: "red"
      }
    }
    Text {
      id: rootLabel
      objectName: banner.labelName
      height: 20
      verticalAlignment: Text.AlignVCenter
      width: Math.min(implicitWidth, Math.max(0, parent.width - 13
        - exitRoot.width - parent.spacing * 3))
      text: "Root mode is active. Be careful with your actions!"
      color: Ui.tint("foreground_1", 0.78)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      elide: Text.ElideRight
      textFormat: Text.PlainText
    }
    Item {
      width: Math.max(0, parent.width - 13 - rootLabel.width
        - exitRoot.width - parent.spacing * 3)
      height: 20
    }
    Button {
      id: exitRoot
      objectName: banner.exitName
      height: 20
      variant: "outline"
      danger: true
      label: "Exit"
      onClicked: banner.exitRequested()
    }
  }
}
