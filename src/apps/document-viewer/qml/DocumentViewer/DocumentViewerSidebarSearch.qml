pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "DocumentViewerSidebarModel.js" as Model

// Sidebar "Search" tab. Search state and match list belong to the window
// holder; this component exposes searchInput so the window can grab focus and
// select the query when the tab opens.
Item {
  id: searchTab

  property var win: null
  property var sidebar: null
  property alias searchInput: searchField

  InputField {
    id: searchField
    objectName: "documentViewerSearchField"

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.margins: 8
    height: 32
    placeholder: "Search document"
    inputRole: "search"
    emacsKeys: false
    clearable: true
    value: win !== null ? win.searchQuery : ""
    onEdited: text => { if (win) win.onSearchEdited(text) }
    onAccepted: text => { if (win) win.onSearchAccepted(text) }
    onEscaped: if (win) win.onSearchEscape()
  }

  Row {
    id: searchStatusRow

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: searchField.bottom
    anchors.leftMargin: 10
    anchors.rightMargin: 6
    height: 30
    spacing: 4

    Text {
      anchors.verticalCenter: parent.verticalCenter
      width: parent.width - 64
      elide: Text.ElideRight
      text: Model.searchStatus(win)
      color: Ui.tint("foreground_1", 0.72)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
    }

    IconButton {
      name: "chevron-left"
      tipText: "Previous match"
      tipSide: "top"
      slotSize: 26
      iconSize: 13
      flat: true
      takesFocus: false
      enabled: win !== null && win.searchMatches.length > 0
      onClicked: if (win) win.prevMatch()
    }
    IconButton {
      name: "chevron-right"
      tipText: "Next match"
      tipSide: "top"
      slotSize: 26
      iconSize: 13
      flat: true
      takesFocus: false
      enabled: win !== null && win.searchMatches.length > 0
      onClicked: if (win) win.nextMatch()
    }
  }

  ListView {
    id: searchList

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: searchStatusRow.bottom
    anchors.bottom: parent.bottom
    anchors.leftMargin: 6
    anchors.bottomMargin: 6
    anchors.rightMargin: 6 + sidebar.scrollLane
    anchors.topMargin: 2
    clip: true
    cacheBuffer: 400
    spacing: 2
    boundsBehavior: Flickable.StopAtBounds
    model: win !== null ? win.searchMatches : []

    WheelHandler {
      acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
      onWheel: event => sidebar._scrollWheel(searchList, event)
    }

    delegate: Item {
      id: matchRow

      required property var modelData
      required property int index
      readonly property bool active: win.activeMatch === index

      width: searchList.width
      height: 34

      Rectangle {
        anchors.fill: parent
        radius: RoundingPolicy.radius
        color: matchRow.active ? Ui.tint("accent", 0.16)
          : (matchHover.hovered ? Ui.tint("foreground_1", 0.06) : "transparent")
        border.width: matchRow.active ? 1 : 0
        border.color: Ui.tint("accent", 0.45)
      }

      Row {
        anchors.left: parent.left
        anchors.leftMargin: 10
        anchors.right: parent.right
        anchors.rightMargin: 8
        anchors.verticalCenter: parent.verticalCenter
        spacing: 8

        Rectangle {
          anchors.verticalCenter: parent.verticalCenter
          width: 42
          height: 20
          radius: 0
          color: Ui.tint("accent", 0.14)
          Text {
            anchors.centerIn: parent
            text: "p. " + (Number(matchRow.modelData.page) + 1)
            color: Ui.solid("accent")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
          }
        }

        Text {
          anchors.verticalCenter: parent.verticalCenter
          width: parent.width - 60
          text: "Match " + (matchRow.index + 1)
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          elide: Text.ElideRight
        }
      }

      MouseArea {
        anchors.fill: parent
        cursorShape: Qt.PointingHandCursor
        onClicked: win.goToMatch(matchRow.index)
      }

      HoverHandler { id: matchHover }
    }
  }

  ScrollBar {
    objectName: "documentViewerSearchScrollBar"
    anchors.right: parent.right
    anchors.rightMargin: 8
    anchors.top: searchList.top
    anchors.topMargin: 2
    anchors.bottom: searchList.bottom
    anchors.bottomMargin: 2
    thickness: 3
    restingOpacity: 0.38
    flickable: searchList
    z: 6
  }
}
