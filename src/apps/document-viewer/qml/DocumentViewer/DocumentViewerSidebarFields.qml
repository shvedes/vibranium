pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "DocumentViewerSidebarModel.js" as Model

// Sidebar "Form fields" tab. Projects the current page's form widgets from
// win.pageOverlays; activating a row delegates to the window holder.
Item {
  id: fieldsTab

  property var win: null
  property var sidebar: null

  Text {
    id: fieldsHeader

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.margins: 10
    text: win !== null
      ? "Form fields on page " + (win.currentPage + 1) : ""
    color: Ui.tint("foreground_1", 0.72)
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontS
  }

  ListView {
    id: fieldsList

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: fieldsHeader.bottom
    anchors.bottom: parent.bottom
    anchors.leftMargin: 6
    anchors.bottomMargin: 6
    anchors.rightMargin: 6 + sidebar.scrollLane
    clip: true
    cacheBuffer: 400
    spacing: 2
    boundsBehavior: Flickable.StopAtBounds
    model: {
      if (win === null) return []
      const ov = win.pageOverlays[win.currentPage]
      if (ov === undefined || ov === null || ov.widgets === undefined
          || ov.widgets === null || typeof ov.widgets.length !== "number") return []
      return Array.prototype.slice.call(ov.widgets)
    }

    WheelHandler {
      acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
      onWheel: event => sidebar._scrollWheel(fieldsList, event)
    }

    delegate: Item {
      id: fieldRow

      required property var modelData
      required property int index

      width: ListView.view.width
      height: 38

      Rectangle {
        anchors.fill: parent
        radius: RoundingPolicy.radius
        color: fieldHover.hovered ? Ui.tint("foreground_1", 0.07) : "transparent"
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.1)
      }

      Row {
        anchors.left: parent.left
        anchors.leftMargin: 8
        anchors.right: parent.right
        anchors.rightMargin: 8
        anchors.verticalCenter: parent.verticalCenter
        spacing: 8

        Icon {
          name: "text-input"
          size: 14
          colorKey: fieldRow.modelData.readonly ? "foreground_1" : "accent"
          anchors.verticalCenter: parent.verticalCenter
        }

        Column {
          anchors.verticalCenter: parent.verticalCenter
          width: parent.width - 26
          spacing: 1

          Text {
            width: parent.width
            text: Model.fieldLabel(fieldRow.modelData)
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            elide: Text.ElideRight
          }

          Text {
            width: parent.width
            text: Model.fieldSummary(fieldRow.modelData)
            color: Ui.tint("foreground_1", 0.62)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            elide: Text.ElideRight
          }
        }
      }

      MouseArea {
        anchors.fill: parent
        cursorShape: Qt.PointingHandCursor
        onClicked: win.activateWidget(win.currentPage, fieldRow.index)
      }

      HoverHandler { id: fieldHover }
    }

    ScrollBar {
      objectName: "documentViewerFieldsScrollBar"
      anchors.right: parent.right
      anchors.rightMargin: 8
      anchors.top: fieldsList.top
      anchors.topMargin: 2
      anchors.bottom: fieldsList.bottom
      anchors.bottomMargin: 2
      thickness: 3
      restingOpacity: 0.38
      flickable: fieldsList
      z: 6
    }

    Text {
      anchors.centerIn: parent
      width: parent.width - 24
      horizontalAlignment: Text.AlignHCenter
      wrapMode: Text.WordWrap
      visible: win !== null && fieldsList.count === 0
      text: "No form fields on this page.\nClick an editable field on the page to fill it in."
      color: Ui.tint("foreground_1", 0.6)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
    }
  }
}
