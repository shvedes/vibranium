pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Bottom chrome bar: tool options on the left and page/zoom controls on the
// right. State and mutations stay on the window holder.
Rectangle {
  id: bar

  property var win: null

  height: 40
  color: Ui.solid("background_1")
  border.width: 1
  border.color: Ui.mix("background_1", "foreground_1", 0.08)

  MouseArea {
    anchors.fill: parent
    acceptedButtons: Qt.AllButtons
    onWheel: wheel => wheel.accepted = true
  }

  Item {
    id: optionsArea

    objectName: "documentViewerBottomTools"

    anchors.left: parent.left
    anchors.leftMargin: 8
    anchors.right: rightCluster.left
    anchors.rightMargin: 8
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    clip: true

    Row {
      anchors.verticalCenter: parent.verticalCenter
      spacing: 8

      // --- selected annotation color --------------------------------------
      Row {
        objectName: "documentViewerSelectedAnnotColorRow"
        visible: bar.win !== null && bar.win.selectedAnnotRecolorable
        spacing: 6
        anchors.verticalCenter: parent.verticalCenter

        DocumentViewerColorRow {
          objectName: "documentViewerSelectedAnnotColor"
          color: bar.win !== null ? bar.win.selectedAnnotColor : "#f1ac4b"
          colors: bar.win !== null ? bar.win.colorPalette : []
          anchors.verticalCenter: parent.verticalCenter
          onPicked: color => { if (bar.win) bar.win.recolorSelectedAnnot(color) }
        }
      }

      // --- markup color ----------------------------------------------------
      Row {
        visible: bar.win !== null && !bar.win.selectedAnnotRecolorable
          && (bar.win.tool === "highlight" || bar.win.tool === "underline"
            || bar.win.tool === "strikeout" || bar.win.tool === "squiggly")
        spacing: 6
        anchors.verticalCenter: parent.verticalCenter

        DocumentViewerColorRow {
          color: bar.win !== null ? bar.win.markupColor : "#f1ac4b"
          colors: bar.win !== null ? bar.win.colorPalette : []
          anchors.verticalCenter: parent.verticalCenter
          onPicked: color => { if (bar.win) bar.win.setMarkupColor(color) }
        }
      }

      // --- ink options -----------------------------------------------------
      Row {
        visible: bar.win !== null && bar.win.tool === "ink"
        spacing: 6
        anchors.verticalCenter: parent.verticalCenter

        DocumentViewerColorRow {
          visible: bar.win !== null && !bar.win.selectedAnnotRecolorable
          color: bar.win !== null ? bar.win.drawingColor : "#e03131"
          colors: bar.win !== null ? bar.win.colorPalette : []
          anchors.verticalCenter: parent.verticalCenter
          onPicked: color => { if (bar.win) bar.win.setDrawingColor(color) }
        }
        Item { width: 2; height: 1 }
        Repeater {
          model: [1.5, 3, 6, 10]
          delegate: Button {
            required property real modelData
            label: String(modelData)
            variant: "ghost"
            padH: 6
            height: 24
            tabStop: false
            takesFocus: false
            selected: bar.win !== null && Math.abs(bar.win.inkWidth - modelData) < 0.01
            onClicked: if (bar.win) bar.win.setInkWidth(modelData)
          }
        }
      }

      // --- text options ----------------------------------------------------
      Row {
        visible: bar.win !== null && bar.win.tool === "text"
        spacing: 6
        anchors.verticalCenter: parent.verticalCenter

        Text {
          anchors.verticalCenter: parent.verticalCenter
          text: "Size"
          color: Ui.tint("foreground_1", 0.72)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
        }
        Repeater {
          model: [12, 16, 24, 32]
          delegate: Button {
            required property int modelData
            label: String(modelData)
            variant: "ghost"
            padH: 6
            height: 24
            tabStop: false
            takesFocus: false
            selected: bar.win !== null && Math.abs(bar.win.fontSize - modelData) < 0.5
            onClicked: if (bar.win) { bar.win.fontSize = modelData; bar.win._persistPrefs() }
          }
        }
        Item { width: 2; height: 1 }
        DocumentViewerColorRow {
          visible: bar.win !== null && !bar.win.selectedAnnotRecolorable
          color: bar.win !== null ? bar.win.textColor : "#1d1d1d"
          colors: bar.win !== null ? bar.win.colorPalette : []
          anchors.verticalCenter: parent.verticalCenter
          onPicked: color => { if (bar.win) bar.win.setTextColor(color) }
        }
      }

      // --- note options ----------------------------------------------------
      Row {
        visible: bar.win !== null && bar.win.tool === "note"
        spacing: 6
        anchors.verticalCenter: parent.verticalCenter

        DocumentViewerColorRow {
          visible: bar.win !== null && !bar.win.selectedAnnotRecolorable
          color: bar.win !== null ? bar.win.noteColor : "#f1ac4b"
          colors: bar.win !== null ? bar.win.colorPalette : []
          anchors.verticalCenter: parent.verticalCenter
          onPicked: color => { if (bar.win) bar.win.setNoteColor(color) }
        }
      }

      // --- shape options ---------------------------------------------------
      Row {
        visible: bar.win !== null && bar.win.tool === "shape"
        spacing: 6
        anchors.verticalCenter: parent.verticalCenter

        DocumentViewerShapePicker {
          shapeType: bar.win !== null ? bar.win.shapeType : "rectangle"
          anchors.verticalCenter: parent.verticalCenter
          onPicked: shape => { if (bar.win) bar.win.setShapeType(shape) }
        }
        DocumentViewerColorRow {
          visible: bar.win !== null && !bar.win.selectedAnnotRecolorable
          color: bar.win !== null ? bar.win.drawingColor : "#e03131"
          colors: bar.win !== null ? bar.win.colorPalette : []
          anchors.verticalCenter: parent.verticalCenter
          onPicked: color => { if (bar.win) bar.win.setDrawingColor(color) }
        }
        Button {
          label: "Fill"
          variant: "ghost"
          padH: 6
          height: 24
          tabStop: false
          takesFocus: false
          selected: bar.win !== null && bar.win.shapeFill
          onClicked: if (bar.win) bar.win.shapeFill = !bar.win.shapeFill
        }
      }

      // --- redaction options -----------------------------------------------
      Row {
        visible: bar.win !== null
          && (bar.win.tool === "redact" || bar.win.hasAnyRedactions)
        spacing: 8
        anchors.verticalCenter: parent.verticalCenter

        Button {
          objectName: "documentViewerApplyRedactionsButton"
          label: "Apply redactions"
          variant: "outline"
          danger: true
          padH: 8
          height: 24
          tabStop: false
          takesFocus: false
          enabled: bar.win !== null && bar.win.hasAnyRedactions
          onClicked: if (bar.win) bar.win.applyRedactionsAll()
        }
      }

      // --- signature options -----------------------------------------------
      Row {
        visible: bar.win !== null && bar.win.tool === "signature"
        spacing: 8
        anchors.verticalCenter: parent.verticalCenter

        Button {
          label: "Signatures"
          variant: "ghost"
          padH: 8
          height: 24
          tabStop: false
          takesFocus: false
          onClicked: if (bar.win) bar.win.openSignatureDialog(false)
        }
        Text {
          anchors.verticalCenter: parent.verticalCenter
          text: bar.win !== null && bar.win.hasSignature
            ? bar.win.signatureLabel : "No signature set"
          color: bar.win !== null && bar.win.hasSignature
            ? Ui.solid("foreground_0") : Ui.tint("foreground_1", 0.6)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          font.italic: bar.win !== null && bar.win.signatureKind !== "drawn"
            && bar.win.signatureStyle === "script"
          font.bold: bar.win !== null && bar.win.signatureKind !== "drawn"
            && bar.win.signatureStyle === "bold"
          elide: Text.ElideRight
          width: Math.min(180, implicitWidth)
        }
      }

      // --- image options ---------------------------------------------------
      Row {
        visible: bar.win !== null && bar.win.tool === "image"
        spacing: 8
        anchors.verticalCenter: parent.verticalCenter

        Button {
          label: "Choose image"
          variant: "ghost"
          padH: 8
          height: 24
          tabStop: false
          takesFocus: false
          onClicked: if (bar.win) bar.win.openImagePicker()
        }
        Text {
          anchors.verticalCenter: parent.verticalCenter
          text: bar.win !== null && String(bar.win.stampImagePath) !== ""
            ? bar.win._fileName(bar.win.stampImagePath) : "No image selected"
          color: bar.win !== null && String(bar.win.stampImagePath) !== ""
            ? Ui.solid("foreground_0") : Ui.tint("foreground_1", 0.6)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          elide: Text.ElideMiddle
          width: Math.min(180, implicitWidth)
        }
      }
    }
  }

  Row {
    id: rightCluster

    objectName: "documentViewerBottomStatus"

    anchors.right: parent.right
    anchors.rightMargin: 8
    anchors.verticalCenter: parent.verticalCenter
    spacing: 4

    IconButton {
      name: "chevron-left"
      tipText: "Previous page (Page Up)"
      tipSide: "top"
      slotSize: 24
      iconSize: 13
      flat: true
      takesFocus: false
      enabled: bar.win !== null && bar.win.currentPage > 0
      onClicked: if (bar.win) bar.win.goToAdjacentPage(-1)
    }

    TextMetrics {
      id: pageCountMetrics
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      text: bar.win !== null ? String(Math.max(1, bar.win.pageCount)) : "1"
    }

    InputField {
      id: pageField
      objectName: "documentViewerPageField"

      width: Math.max(32, Math.ceil(pageCountMetrics.width) + 20)
      height: 24
      fontSize: Ui.fontS
      horizontalAlignment: TextInput.AlignHCenter
      emacsKeys: false
      clearable: false
      placeholder: "1"
      value: bar.win !== null ? bar.win.pageInputText : "1"
      onEdited: text => { if (bar.win) bar.win.onPageInputEdited(text) }
      onAccepted: text => { if (bar.win) bar.win.submitPageInput(text) }
      onEscaped: if (bar.win) bar.win.cancelPageInput()
    }

    Text {
      anchors.verticalCenter: parent.verticalCenter
      text: bar.win !== null ? "/ " + bar.win.pageCount : ""
      color: Ui.tint("foreground_1", 0.72)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
    }

    IconButton {
      name: "chevron-right"
      tipText: "Next page (Page Down)"
      tipSide: "top"
      slotSize: 24
      iconSize: 13
      flat: true
      takesFocus: false
      enabled: bar.win !== null && bar.win.currentPage < bar.win.pageCount - 1
      onClicked: if (bar.win) bar.win.goToAdjacentPage(1)
    }

    Rectangle {
      width: 1
      height: 16
      anchors.verticalCenter: parent.verticalCenter
      color: Ui.tint("foreground_1", 0.14)
    }

    IconButton {
      name: "zoom-out"
      tipText: "Zoom out (Ctrl+-)"
      tipSide: "top"
      slotSize: 24
      iconSize: 13
      flat: true
      takesFocus: false
      enabled: bar.win !== null && bar.win.hasDoc
      onClicked: if (bar.win) bar.win.zoomOut()
    }

    Item {
      id: zoomLabelWrap

      width: 50
      height: 24
      anchors.verticalCenter: parent.verticalCenter

      Button {
        id: zoomButton

        anchors.fill: parent
        label: bar.win !== null ? bar.win.zoomPercentText : "100%"
        variant: "ghost"
        padH: 3
        tabStop: false
        takesFocus: false
        onClicked: if (bar.win) bar.win.cycleZoom()
      }

      HoverHandler { id: zoomHover }
      ToolTip {
        anchorItem: zoomLabelWrap
        text: "Cycle fit width, fit page and 100%"
        open: zoomHover.hovered
        side: "top"
      }
    }

    IconButton {
      name: "zoom-in"
      tipText: "Zoom in (Ctrl+=)"
      tipSide: "top"
      slotSize: 24
      iconSize: 13
      flat: true
      takesFocus: false
      enabled: bar.win !== null && bar.win.hasDoc
      onClicked: if (bar.win) bar.win.zoomIn()
    }
  }
}
