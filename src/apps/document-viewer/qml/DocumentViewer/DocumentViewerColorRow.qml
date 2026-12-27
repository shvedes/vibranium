pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls as Ctl
import Vibranium.Common.Ui 1.0
import "../Vibranium/Common/Core/math/Color.js" as Color

// A compact row of predefined swatches plus one custom-color tile whose
// shared HSV picker pops above the row. Every document tool and dialog uses this
// row so colors come from the same Canvas/Paint palette and tile style.
Row {
  id: root

  property string color: "#000000"
  property var colors: []
  property real tileSize: 22
  property real tileSpacing: 4
  signal picked(string color)

  readonly property string _cur: String(root.color ?? "").toLowerCase()
  readonly property bool _paletteHasCurrent: {
    const list = root.colors
    for (let i = 0; list && i < list.length; i++) {
      if (String(list[i]).toLowerCase() === root._cur) return true
    }
    return false
  }

  function _placePicker() {
    const win = Window.window
    const winW = win !== null && win !== undefined ? Number(win.width) : 0
    const popupW = pickerCard.implicitWidth
    const centerGlobal = root.mapToItem(null, customTile.x + customTile.width / 2, 0).x
    const rootLeft = root.mapToItem(null, 0, 0).x
    const globalX = Math.max(8, Math.min(Math.max(8, winW - popupW - 8),
      centerGlobal - popupW / 2))
    pickerPopup.x = Math.round(globalX - rootLeft)
  }

  spacing: tileSpacing

  Repeater {
    model: root.colors

    delegate: DocumentViewerSwatch {
      required property string modelData

      size: root.tileSize
      swatchColor: modelData
      selected: root._cur === modelData.toLowerCase()
      onClicked: root.picked(modelData)
    }
  }

  Item {
    id: customTile

    readonly property bool isCustom: !root._paletteHasCurrent
    readonly property string tileColor: root._cur !== "" ? root._cur : "#000000"

    width: root.tileSize
    height: root.tileSize

    Rectangle {
      anchors.fill: parent
      radius: RoundingPolicy.radius
      color: customTile.tileColor
      border.width: customTile.isCustom ? 2 : 1
      border.color: customTile.isCustom
        ? Ui.solid("accent") : Ui.tint("foreground_0", 0.3)

      Icon {
        anchors.centerIn: parent
        name: "pipette"
        size: Math.max(10, root.tileSize - 10)
        colorKey: Color.contrastText(Color.parse(customTile.tileColor))
      }
    }

    MouseArea {
      anchors.fill: parent
      anchors.margins: -3
      cursorShape: Qt.ArrowCursor
      onClicked: {
        if (pickerPopup.opened) pickerPopup.close()
        else pickerPopup.open()
      }
    }

    HoverHandler { id: customTileHover }
    ToolTip {
      anchorItem: customTile
      text: "Custom color"
      open: customTileHover.hovered
      side: "top"
      maxWidth: 180
    }
  }

  Ctl.Popup {
    id: pickerPopup

    objectName: "documentViewerColorPickerPopup"
    parent: root
    x: 0
    y: -height - 6
    padding: 0
    modal: false
    focus: true
    closePolicy: Ctl.Popup.CloseOnEscape | Ctl.Popup.CloseOnPressOutside
    background: null

    contentItem: Card {
      id: pickerCard

      objectName: "documentViewerColorPickerCard"
      implicitWidth: 248
      implicitHeight: colorPicker.implicitHeight + 2 * Ui.outerPad

      ColorPicker {
        id: colorPicker

        anchors.fill: parent.contentArea
        objectNamePrefix: "documentViewer"
        color: root.color
        onPicked: color => root.picked(color)
        onCommitted: color => root.picked(color)
        onDismissed: pickerPopup.close()
      }
    }

    onAboutToShow: {
      root._placePicker()
      colorPicker.seed(root.color)
    }
  }
}
