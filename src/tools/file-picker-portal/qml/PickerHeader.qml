pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Top chrome for the portal file picker.
//
// Extracted from FilePickerWindow.qml: the navigation buttons, path bar and
// view toggle strip. The window and the path controller keep aliases to the
// path bar and suggestion field so keyboard focus, popup geometry and tooltip
// suppression stay owned by their existing controllers.
Item {
  id: root

  required property var picker

  anchors.left: parent.left
  anchors.right: parent.right
  anchors.top: parent.top
  height: 48

  readonly property Item pathBarItem: pathBar
  readonly property Item pathSuggestFieldItem: pathSuggestField

  component ToolbarButton: Rectangle {
    id: tool
    property string iconName: ""
    property string tip: ""
    property bool active: false
    property bool usable: true
    // Suppress the hint while a popup this button opened is expanded.
    property bool suppressed: false
    signal clicked()
    signal alternateClicked()
    width: 30
    height: 30
    radius: RoundingPolicy.radius
    color: tool.active ? Ui.tint("accent", 0.2)
      : hover.containsMouse && tool.usable ? Ui.tint("foreground_1", 0.1) : "transparent"
    opacity: tool.usable ? 1 : 0.38
    Behavior on color {
      enabled: MotionPolicy.enabled
      ColorAnim {}
    }
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    CrossfadeIcon {
      anchors.centerIn: parent
      size: 16
      name: tool.iconName
      colorKey: tool.active ? "accent" : "foreground_1"
      animate: MotionPolicy.enabled
    }
    MouseArea {
      id: hover
      anchors.fill: parent
      hoverEnabled: true
      enabled: tool.usable
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      cursorShape: Qt.ArrowCursor
      onClicked: (mouse) => {
        picker._focusView()
        if (mouse.button === Qt.RightButton) tool.alternateClicked()
        else tool.clicked()
      }
    }
    ToolTip {
      anchorItem: tool
      text: tool.tip
      open: hover.containsMouse && tool.usable && tool.tip !== ""
      suppressed: tool.suppressed
      side: "bottom"
      maxWidth: 220
    }
  }

  Rectangle {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    height: 1
    color: Ui.tint("foreground_1", 0.12)
  }
  MouseArea {
    anchors.fill: parent
    onClicked: picker._focusView()
  }

  Row {
    anchors.left: parent.left
    anchors.leftMargin: Ui.m
    anchors.verticalCenter: parent.verticalCenter
    spacing: 2
    ToolbarButton {
      iconName: "chevron-left"
      tip: "Back"
      usable: picker._back.length > 0
      onClicked: picker._goBack()
    }
    ToolbarButton {
      iconName: "chevron-right"
      tip: "Forward"
      usable: picker._forward.length > 0
      onClicked: picker._goForward()
    }
    ToolbarButton {
      iconName: "arrow"
      tip: "Up one folder"
      usable: picker.dir !== "" && picker.dir !== "/"
      onClicked: picker._goUp()
    }
    ToolbarButton {
      iconName: "home"
      tip: "Home"
      usable: picker.dir !== picker._svc.home
      onClicked: picker._navigate(picker._svc.home, true)
    }
  }

  Rectangle {
    id: pathBar
    objectName: "filePickerPathBar"

    anchors.left: parent.left
    anchors.leftMargin: 146
    anchors.right: controls.left
    anchors.rightMargin: Ui.m
    anchors.verticalCenter: parent.verticalCenter
    height: 30
    radius: RoundingPolicy.radius
    // A field sits below its strip, never above it. The hover lift is
    // the border only; tinting the fill made the pointer flash twice.
    color: Ui.solid("background_0")
    border.width: picker.pathPopupOpen ? 0 : 1
    bottomLeftRadius: picker.pathPopupOpen ? 0 : radius
    bottomRightRadius: picker.pathPopupOpen ? 0 : radius
    border.color: picker.pathPopupOpen || pathBarHover.containsMouse
      ? Ui.tint("accent", 0.5) : Ui.tint("foreground_1", 0.18)

    Behavior on border.color {
      enabled: MotionPolicy.enabled
      ColorAnim {}
    }

    Row {
      visible: !picker.pathPopupOpen
      anchors.fill: parent
      anchors.leftMargin: Ui.s
      anchors.rightMargin: Ui.s
      spacing: Ui.s
      Icon {
        width: 16
        height: 16
        anchors.verticalCenter: parent.verticalCenter
        size: 16
        name: "file-folder"
        colorKey: "accent"
      }
      Text {
        width: Math.max(0, parent.width - 40)
        anchors.verticalCenter: parent.verticalCenter
        text: picker.placeLabel
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideMiddle
        textFormat: Text.PlainText
      }
    }
    MouseArea {
      id: pathBarHover
      anchors.fill: parent
      enabled: !picker.pathPopupOpen
      hoverEnabled: true
      cursorShape: Qt.ArrowCursor
      onClicked: picker._openPathPopup()
    }
    InputField {
      id: pathSuggestField
      visible: picker.pathPopupOpen
      anchors.fill: parent
      anchors.margins: 1
      anchors.rightMargin: 28
      placeholder: "Type a path"
      leadingIcon: "file-folder"
      fieldColor: Ui.solid("background_0")
      focusColor: "transparent"
      showBorder: false
      pathSegmentKeys: true
      fontSize: Ui.fontS
      clearable: false
      forwardNavigation: true
      value: picker.pathDraft
      onEdited: (text) => { picker.pathDraft = text }
      onAccepted: picker._pathAccept()
      onEscaped: picker._closePathPopup()
      onNavigationRequested: (key, modifiers) => picker._pathNavKey(key)
    }
    Rectangle {
      width: 24
      height: 24
      anchors.right: parent.right
      anchors.rightMargin: 3
      anchors.verticalCenter: parent.verticalCenter
      radius: RoundingPolicy.radius
      color: pathCloseHover.containsMouse ? Ui.tint("foreground_1", 0.12) : "transparent"
      Icon {
        anchors.centerIn: parent
        size: 13
        name: "chevron"
        rotation: picker.pathPopupOpen ? -90 : 90
        colorKey: "foreground_1"
        Behavior on rotation {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
      }
      MouseArea {
        id: pathCloseHover
        anchors.fill: parent
        hoverEnabled: true
        cursorShape: Qt.ArrowCursor
        onClicked: {
          if (picker.pathPopupOpen) picker._closePathPopup()
          else picker._openPathPopup()
        }
      }
      ToolTip {
        anchorItem: pathCloseHover
        text: picker.pathPopupOpen ? "Close path" : "Open path"
        open: pathCloseHover.containsMouse
        side: "bottom"
        maxWidth: 140
      }
    }
    ToolTip {
      anchorItem: pathBar
      text: "Type a path"
      open: pathBarHover.containsMouse && !picker.pathPopupOpen && !pathCloseHover.containsMouse
      side: "bottom"
      maxWidth: 180
    }
  }

  Row {
    id: controls

    anchors.right: parent.right
    anchors.rightMargin: Ui.m
    anchors.verticalCenter: parent.verticalCenter
    spacing: 3

    ToolbarButton {
      iconName: picker._viewIcon(picker.prefs.view)
      tip: "View: " + picker._viewLabel(picker.prefs.view)
        + " (right-click for previous)"
      onClicked: picker._cycleView(1)
      onAlternateClicked: picker._cycleView(-1)
    }
    ToolbarButton {
      id: sortButton

      iconName: "sort"
      tip: "Sort: " + (picker.prefs.sortKey === "name" ? "Name"
        : picker.prefs.sortKey === "size" ? "Size"
        : picker.prefs.sortKey === "modified" ? "Modified" : "Type")
      active: picker._menusView.sortMenuObj.open
      suppressed: picker._menusView.sortMenuObj.open
      onClicked: {
        picker._focusView()
        if (picker._menusView.sortMenuObj.open) {
          picker._menusView.sortMenuObj.close()
          return
        }
        picker._openSortMenu(sortButton.mapToItem(picker.contentItem, 0, 0,
          sortButton.width, sortButton.height))
      }
    }
    ToolbarButton {
      iconName: picker._svc.prefs.showHidden ? "eye" : "eye-closed"
      tip: picker._svc.prefs.showHidden ? "Hide hidden files" : "Show hidden files"
      active: picker._svc.prefs.showHidden
      onClicked: picker._toggleHidden()
    }
    ToolbarButton {
      iconName: "image"
      tip: picker._svc.prefs.preview ? "Hide preview pane" : "Show preview pane"
      active: picker._svc.prefs.preview
      onClicked: picker._svc.setPref("preview", picker._svc.prefs.preview !== true)
    }
    ToolbarButton {
      iconName: "book"
      tip: picker._svc.prefs.bookmarksOpen ? "Hide bookmarks panel" : "Show bookmarks panel"
      active: picker._svc.prefs.bookmarksOpen
      onClicked: picker._svc.setPref("bookmarksOpen", picker._svc.prefs.bookmarksOpen !== true)
    }
  }

  Divider {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.bottom
  }
}
