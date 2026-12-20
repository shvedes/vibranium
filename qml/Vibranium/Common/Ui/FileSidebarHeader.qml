pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The shared sidebar section heading (PLACES / BOOKMARKS / DISKS /...):
// a 36px row with the muted bold caps label both file surfaces use.
// Right-click is reported through contextMenu(point) in hostItem
// coordinates for callers that offer a header menu (the Disks header).
Item {
  id: root

  property string text: ""
  property int headerHeight: 36
  property Item hostItem: null
  property bool suppressed: false
  signal contextMenu(point p)

  width: parent ? parent.width : 0
  height: root.headerHeight

  Row {
    anchors.left: parent.left
    anchors.leftMargin: Ui.s
    anchors.verticalCenter: parent.verticalCenter
    spacing: 7
    opacity: 0.6
    Text {
      text: root.text
      color: Ui.solid("foreground_1")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      font.bold: true
      font.letterSpacing: 1.2
      textFormat: Text.PlainText
    }
  }
  MouseArea {
    anchors.fill: parent
    enabled: !root.suppressed
    acceptedButtons: Qt.RightButton
    onWheel: (wheel) => wheel.accepted = false
    onClicked: (mouse) => {
      if (mouse.button === Qt.RightButton && root.hostItem !== null)
        root.contextMenu(mapToItem(root.hostItem, mouse.x, mouse.y))
    }
  }
}
