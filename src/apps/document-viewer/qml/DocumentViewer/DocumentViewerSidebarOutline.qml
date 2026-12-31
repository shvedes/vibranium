pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Sidebar "Outline" tab. Read-only projection of win.outlineFlat; clicking a
// row opens the entry through the window holder.
Item {
  id: outlineTab

  property var win: null
  property var sidebar: null

  ListView {
    id: outlineList

    anchors.fill: parent
    anchors.leftMargin: 4
    anchors.topMargin: 4
    anchors.bottomMargin: 4
    anchors.rightMargin: 4 + sidebar.scrollLane
    clip: true
    cacheBuffer: 400
    spacing: 1
    boundsBehavior: Flickable.StopAtBounds
    model: win !== null ? win.outlineFlat : []

    WheelHandler {
      acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
      onWheel: event => sidebar._scrollWheel(outlineList, event)
    }

    delegate: Item {
      id: outlineRow

      required property var modelData
      required property int index

      width: ListView.view.width
      height: 34

      readonly property bool highlighted: win !== null
        && win.outlineHighlightIndex === outlineRow.index

      Rectangle {
        anchors.fill: parent
        radius: RoundingPolicy.radius
        color: outlineHover.hovered ? Ui.tint("foreground_1", 0.07)
          : (outlineRow.highlighted ? Ui.tint("accent", 0.10) : "transparent")
      }

      Text {
        anchors.left: parent.left
        anchors.leftMargin: 10 + Math.min(8, Number(outlineRow.modelData.depth) || 0) * 13
        anchors.right: parent.right
        anchors.rightMargin: 8
        anchors.verticalCenter: parent.verticalCenter
        text: outlineRow.modelData.title
        color: outlineRow.highlighted
          ? Ui.solid("accent") : Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideRight
      }

      MouseArea {
        anchors.fill: parent
        cursorShape: Qt.PointingHandCursor
        onClicked: win.openOutlineEntry(outlineRow.modelData, outlineRow.index)
      }

      HoverHandler { id: outlineHover }
    }
  }

  ScrollBar {
    objectName: "documentViewerOutlineScrollBar"
    anchors.right: parent.right
    anchors.rightMargin: 8
    anchors.top: outlineList.top
    anchors.topMargin: 4
    anchors.bottom: outlineList.bottom
    anchors.bottomMargin: 4
    thickness: 3
    restingOpacity: 0.38
    flickable: outlineList
    z: 6
  }

  Text {
    anchors.centerIn: parent
    visible: win !== null && win.outlineFlat.length === 0
    text: "No outline in this document"
    color: Ui.tint("foreground_1", 0.6)
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontS
  }
}
