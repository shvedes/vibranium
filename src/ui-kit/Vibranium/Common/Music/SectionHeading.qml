pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The shelf supplies the title and its optional See-all target.
Item {
  id: root

  property string title: ""
  property var more: null
  // Shelf size by default; compact hosts (MPD Player views) pass
  // their smaller heading size.
  property int titleSize: 34
  signal seeAll(var more, string title)

  readonly property bool _titled: root.title !== ""
    && root.title !== "Results"

  width: parent ? parent.width : 0
  height: Math.max(root._titled ? label.implicitHeight : 0,
    seeAllButton.visible ? seeAllButton.implicitHeight : 0)
  visible: root._titled || root.more !== null

  Text {
    id: label

    anchors.verticalCenter: parent.verticalCenter
    width: seeAllButton.visible ? Math.max(0, seeAllButton.x - Ui.m) : root.width
    visible: root._titled
    text: root.title
    color: Ui.solid("foreground_0")
    font.family: Ui.fontFamily
    font.pixelSize: root.titleSize
    font.bold: true
    elide: Text.ElideRight
    maximumLineCount: 1
  }
  Button {
    id: seeAllButton

    anchors.right: parent.right
    anchors.verticalCenter: parent.verticalCenter
    width: implicitWidth
    focusRing: false
    variant: "ghost"
    label: "See all"
    visible: root.more !== null
    onClicked: root.seeAll(root.more, root.title)
  }
}
