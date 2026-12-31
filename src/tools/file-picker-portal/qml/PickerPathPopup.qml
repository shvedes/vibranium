pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Path-field completion popup for the portal file picker.
//
// Extracted from FilePickerWindow.qml. The window owns the completion state
// (PickerPathController); this component renders the scrim, suggestion list
// and outline anchored to the header's path bar. Wheel events are consumed
// here so the file view behind the popup never scrolls with the list.
Item {
  id: root

  required property var picker
  required property Item anchorBar
  required property real scrimTop
  required property real scrimBottomInset

  readonly property Item suggestionList: pathSuggestList

  // -------------------------------------------------------- path dropdown
  Rectangle {
    visible: picker.pathPopupOpen
    anchors.left: parent.left
    anchors.right: parent.right
    y: root.scrimTop
    height: Math.max(0, parent.height - root.scrimTop - root.scrimBottomInset)
    z: 30
    color: "#66000000"

    MouseArea {
      objectName: "filePickerPathScrim"
      anchors.fill: parent
      onClicked: picker._closePathPopup()
      onWheel: (wheel) => picker._pathScrimWheel(wheel)
    }
  }

  Rectangle {
    id: pathPopup
    objectName: "filePickerPathPopup"

    visible: picker.pathPopupOpen
    x: anchorBar.x
    width: anchorBar.width
    anchors.top: parent.top
    anchors.topMargin: anchorBar.y + anchorBar.height
    height: Math.min(300, Math.max(38, picker.pathSuggestions.length * 30 + Ui.m * 2))
    z: 31
    color: Ui.solid("background_0")
    topLeftRadius: 0
    topRightRadius: 0

    MouseArea {
      objectName: "filePickerPathPopupSurface"
      anchors.fill: parent
      onWheel: (wheel) => picker._pathSuggestWheel(wheel)
    }

    Text {
      anchors.centerIn: parent
      visible: picker.pathSuggestions.length === 0
      text: picker.pathSuggestLoading ? "Loading folders..." : "No matching folders"
      color: Ui.tint("foreground_1", 0.45)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      textFormat: Text.PlainText
    }

    ListView {
      id: pathSuggestList
      objectName: "filePickerPathSuggestList"

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      anchors.leftMargin: Ui.m
      anchors.rightMargin: Ui.m
      anchors.topMargin: Ui.s
      anchors.bottomMargin: Ui.m
      clip: true
      model: picker.pathSuggestions
      boundsBehavior: Flickable.StopAtBounds
      // Wheel scrolling is handled by the popup's own handlers so the
      // list cannot hand the event to the view behind it.
      interactive: false

      delegate: Rectangle {
        id: suggestionRow
        required property int index
        required property var modelData
        width: pathSuggestList.width
        height: 30
        radius: RoundingPolicy.radius
        color: suggestionRow.index === picker.pathSuggestIndex ? Ui.tint("accent", 0.14)
          : pathHover.containsMouse ? Ui.tint("foreground_1", 0.07) : "transparent"
        Row {
          anchors.left: parent.left
          anchors.leftMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          spacing: Ui.s
          Icon { size: 15; name: "file-folder"; colorKey: "accent" }
          Text {
            width: Math.max(0, pathPopup.width - 80)
            text: suggestionRow.modelData.path
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            elide: Text.ElideMiddle
            textFormat: Text.PlainText
          }
        }
        MouseArea {
          id: pathHover
          objectName: "filePickerPathSuggestion"
          anchors.fill: parent
          hoverEnabled: true
          onClicked: picker._pathPicked(suggestionRow.modelData.path)
          onWheel: (wheel) => picker._pathSuggestWheel(wheel)
        }
      }
    }

    Item {
      anchors.right: pathSuggestList.right
      anchors.rightMargin: 1
      anchors.top: pathSuggestList.top
      anchors.bottom: pathSuggestList.bottom
      width: 3
      visible: pathSuggestList.contentHeight > pathSuggestList.height
      ScrollBar { anchors.fill: parent; flickable: pathSuggestList; thickness: 3; restingOpacity: 0 }
    }
  }

  Rectangle {
    id: pathOutline

    visible: picker.pathPopupOpen
    x: anchorBar.x
    y: anchorBar.y
    width: anchorBar.width
    height: anchorBar.height + pathPopup.height
    z: 32
    radius: RoundingPolicy.radius
    color: "transparent"
    border.width: 1
    border.color: Ui.tint("accent", 0.5)
  }
}
