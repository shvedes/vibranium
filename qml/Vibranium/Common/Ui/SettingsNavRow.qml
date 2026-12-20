pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// A 32px navigation row: title (and optional subtext) with a
// chevron at the right edge, opening a sub-view on click. Hover
// washes the row with the shared faint fill. While not
// `actionable` it stays visible but inert, with `disabledTip`
// as its reason.
Rectangle {
  id: root

  property string title: ""
  property string subtext: ""
  property string subtextObjectName: ""
  property string chevronName: "chevron-right"
  property bool actionable: true
  property string disabledTip: ""
  property string tipSide: "bottom"

  signal activated()

  readonly property bool _live: root.enabled && root.actionable

  width: parent ? parent.width : 0
  height: root.subtext !== "" ? 34 : 32
  radius: RoundingPolicy.radius
  color: rowArea.containsMouse && root._live
    ? Ui.tint("foreground_1", 0.06) : "transparent"

  Column {
    anchors.left: parent.left
    anchors.leftMargin: Ui.s
    anchors.right: chevron.left
    anchors.rightMargin: Ui.s
    anchors.verticalCenter: parent.verticalCenter
    spacing: 0

    Text {
      width: parent.width
      text: root.title
      color: Ui.solid("foreground_0")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontM
      elide: Text.ElideRight
      textFormat: Text.PlainText
    }
    Text {
      objectName: root.subtextObjectName
      width: parent.width
      visible: text !== ""
      text: root.subtext
      color: Ui.tint("foreground_1", 0.55)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      elide: Text.ElideRight
      textFormat: Text.PlainText
    }
  }

  Icon {
    id: chevron

    anchors.right: parent.right
    anchors.rightMargin: Ui.s
    anchors.verticalCenter: parent.verticalCenter
    size: 12
    name: root.chevronName
    colorKey: "foreground_1"
  }

  MouseArea {
    id: rowArea

    anchors.fill: parent
    hoverEnabled: true
    cursorShape: root._live ? Qt.PointingHandCursor : Qt.ForbiddenCursor
    onClicked: if (root._live) root.activated()
  }

  HoverHandler {
    id: rowHover

    enabled: root.disabledTip !== ""
  }

  Loader {
    active: root.disabledTip !== ""

    sourceComponent: Component {
      ToolTip {
        anchorItem: root
        text: root.disabledTip
        side: root.tipSide
        open: rowHover.hovered && !root._live
      }
    }
  }
}
