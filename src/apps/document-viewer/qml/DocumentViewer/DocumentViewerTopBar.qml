pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Top chrome bar: title, file actions and view toggles. All state lives
// on the DocumentViewerWindow holder (win); this component only renders and calls it.
Rectangle {
  id: bar

  property var win: null

  height: 48
  color: Ui.solid("background_1")
  border.width: 1
  border.color: Ui.mix("background_1", "foreground_1", 0.08)

  MouseArea {
    anchors.fill: parent
    acceptedButtons: Qt.AllButtons
    onWheel: wheel => wheel.accepted = true
  }

  Row {
    anchors.left: parent.left
    anchors.leftMargin: 12
    anchors.verticalCenter: parent.verticalCenter
    spacing: 8

    Text {
      objectName: "documentViewerTopBarTitle"
      anchors.verticalCenter: parent.verticalCenter
      visible: bar.win !== null && bar.win.hasDoc
      text: bar.win !== null ? bar.win.docTitle : ""
      color: Ui.solid("foreground_0")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontL
      font.bold: true
      elide: Text.ElideMiddle
      width: Math.min(implicitWidth, Math.max(0, bar.width - actionsRow.width - 48))
    }

  }

  Row {
    id: actionsRow

    anchors.right: parent.right
    anchors.rightMargin: 12
    anchors.verticalCenter: parent.verticalCenter
    spacing: 6

    IconButton {
      objectName: "documentViewerSearchButton"
      name: "search"
      tipText: "Search (Ctrl+F)"
      tipSide: "bottom"
      slotSize: 28
      iconSize: 15
      flat: true
      takesFocus: false
      selected: bar.win !== null && bar.win.sidebarVisible && bar.win.sidebarTab === "search"
      enabled: bar.win !== null && bar.win.hasDoc && !bar.win.sidebarVisible
      onClicked: if (bar.win) bar.win.openSearch()
    }

    Rectangle {
      width: 1
      height: 18
      anchors.verticalCenter: parent.verticalCenter
      color: Ui.tint("foreground_1", 0.14)
    }

    IconButton {
      objectName: "documentViewerSaveButton"
      name: "save"
      tipText: "Save (Ctrl+S)"
      tipSide: "bottom"
      slotSize: 28
      iconSize: 15
      flat: true
      takesFocus: false
      enabled: bar.win !== null && bar.win.hasDoc
        && (bar.win.dirty || bar.win.currentPath === "")
      onClicked: if (bar.win) bar.win.save()
    }

    IconButton {
      objectName: "documentViewerSaveAsButton"
      name: "save-all"
      tipText: "Save as (Ctrl+Shift+S)"
      tipSide: "bottom"
      slotSize: 28
      iconSize: 15
      flat: true
      takesFocus: false
      enabled: bar.win !== null && bar.win.hasDoc
      onClicked: if (bar.win) bar.win.saveAs()
    }

    IconButton {
      objectName: "documentViewerUndoButton"
      name: "undo-2"
      tipText: "Undo (Ctrl+Z)"
      tipSide: "bottom"
      slotSize: 28
      iconSize: 15
      flat: true
      takesFocus: false
      enabled: bar.win !== null && bar.win.canUndo
      onClicked: if (bar.win) bar.win.undo()
    }

    IconButton {
      objectName: "documentViewerRedoButton"
      name: "redo-2"
      tipText: "Redo (Ctrl+Shift+Z)"
      tipSide: "bottom"
      slotSize: 28
      iconSize: 15
      flat: true
      takesFocus: false
      enabled: bar.win !== null && bar.win.canRedo
      onClicked: if (bar.win) bar.win.redo()
    }

    Rectangle {
      width: 1
      height: 18
      anchors.verticalCenter: parent.verticalCenter
      color: Ui.tint("foreground_1", 0.14)
    }

    IconButton {
      objectName: "documentViewerInvertButton"
      name: bar.win !== null && bar.win.invertMode ? "sun" : "moon"
      tipText: "Invert page colors"
      tipSide: "bottom"
      slotSize: 28
      iconSize: 15
      flat: true
      takesFocus: false
      selected: bar.win !== null && bar.win.invertMode
      enabled: bar.win !== null && bar.win.hasDoc
      onClicked: if (bar.win) bar.win.toggleInvert()
    }

    IconButton {
      objectName: "documentViewerFitButton"
      name: "maximize"
      tipText: "Toggle fit width / fit page"
      tipSide: "bottom"
      slotSize: 28
      iconSize: 15
      flat: true
      takesFocus: false
      enabled: bar.win !== null && bar.win.hasDoc
      onClicked: if (bar.win) bar.win.toggleFitMode()
    }

    IconButton {
      objectName: "documentViewerRotateViewButton"
      name: "rotate-cw"
      tipText: "Rotate view clockwise"
      tipSide: "bottom"
      slotSize: 28
      iconSize: 15
      flat: true
      takesFocus: false
      enabled: bar.win !== null && bar.win.hasDoc
      onClicked: if (bar.win) bar.win.rotateView(90)

      TapHandler {
        acceptedButtons: Qt.RightButton
        onTapped: if (bar.win) bar.win.rotateView(-90)
      }
    }

    IconButton {
      id: menuButton
      objectName: "documentViewerMenuButton"
      name: "list"
      tipText: "Menu"
      tipSuppressed: bar.win !== null && bar.win.menuOpen
      tipSide: "bottom"
      slotSize: 30
      iconSize: 16
      flat: true
      takesFocus: false
      bright: bar.win !== null && bar.win.menuOpen
      onClicked: if (bar.win) bar.win.toggleMenu()
    }
  }
}
