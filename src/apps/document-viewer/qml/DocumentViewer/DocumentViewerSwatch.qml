pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// A palette color tile matching the Canvas and Paint apps: a rounded tile
// with an accent outline when selected and no inner marker.
Rectangle {
  id: root

  property color swatchColor: "#ffffff"
  property bool selected: false
  property string tip: ""
  property real size: 22
  signal clicked()

  width: size
  height: size
  radius: RoundingPolicy.radius
  color: swatchColor
  border.width: selected ? 2 : 1
  border.color: selected ? Ui.solid("accent") : Ui.tint("foreground_0", 0.3)

  MouseArea {
    anchors.fill: parent
    anchors.margins: -4
    cursorShape: Qt.ArrowCursor
    onClicked: root.clicked()
  }

  HoverHandler { id: hover }
  ToolTip {
    anchorItem: root
    text: root.tip
    open: hover.hovered && root.tip !== ""
    side: "top"
    maxWidth: 180
  }
}
