pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Structured editing modal dialogs (annotation edit and form field).
// The window holder owns the selected annotation/widget and commits
// the edits; these cards only bind and dispatch actions.
Item {
  id: root

  required property var win

  Loader {
    anchors.fill: parent
    z: 1
    active: root.win !== null && root.win.activeDialog === "editAnnot"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: editAnnotCard

    objectName: "documentViewerEditAnnotCard"
    visible: root.win !== null && root.win.activeDialog === "editAnnot"
    anchors.centerIn: parent
    width: 430
    height: editAnnotCol.implicitHeight + 2 * Ui.outerPad
    z: 1

    Component.onCompleted: {
      if (root.win !== null && root.win.editAnnotHasText)
        Qt.callLater(() => editField.forceActiveFocus())
    }

    Column {
      id: editAnnotCol

      anchors.fill: parent.contentArea
      spacing: 9

      Text {
        width: parent.width
        text: root.win !== null
          ? "Edit " + root.win._annotTypeLabel(root.win.dialogData.type, root.win.dialogData.annot ? root.win.dialogData.annot.shape : "") : ""
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
      }
      Text {
        width: parent.width
        visible: !(root.win !== null && root.win.editAnnotHasText)
        wrapMode: Text.WordWrap
        text: "Adjust the color of this annotation, or delete it."
        color: Ui.tint("foreground_1", 0.72)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
      InputField {
        id: editField
        width: parent.width
        height: 32
        placeholder: "Annotation text"
        emacsKeys: false
        clearable: false
        visible: root.win !== null && root.win.editAnnotHasText
        value: root.win !== null ? root.win.dlgText : ""
        onEdited: text => { if (root.win) root.win.dlgText = text }
        onAccepted: text => { if (root.win) root.win.commitEditAnnot() }
      }
      DocumentViewerColorRow {
        width: parent.width
        color: root.win !== null ? root.win.dlgColor : "#f1ac4b"
        colors: root.win !== null ? root.win.colorPalette : []
        onPicked: color => { if (root.win) root.win.dlgColor = color }
      }
      Item {
        width: parent.width
        height: 28
        Button {
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          label: "Delete"
          danger: true
          tabStop: false
          onClicked: if (root.win) root.win.deleteEditAnnot()
        }
        Row {
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: 8
          Button {
            label: "Cancel"
            tabStop: false
            onClicked: if (root.win) root.win.cancelDialog()
          }
          Button {
            label: "Save"
            variant: "primary"
            tabStop: false
            onClicked: if (root.win) root.win.commitEditAnnot()
          }
        }
      }
    }
  }
      }
    }
  }

  Loader {
    anchors.fill: parent
    z: 1
    active: root.win !== null && root.win.activeDialog === "form"
    sourceComponent: Component {
      // Full-size host Item: Loader resizes its direct item to its own
      // size, so the fixed-size Card must sit inside this item.
      Item {
        anchors.fill: parent

  Card {
    id: formCard

    objectName: "documentViewerFormCard"
    visible: root.win !== null && root.win.activeDialog === "form"
    anchors.centerIn: parent
    width: 420
    height: formCol.implicitHeight + 2 * Ui.outerPad
    z: 1

    Component.onCompleted: {
      if (root.win !== null && root.win.formWidgetIsText())
        Qt.callLater(() => formField.forceActiveFocus())
    }

    Column {
      id: formCol

      anchors.fill: parent.contentArea
      spacing: 9

      Text {
        text: "Form field"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
      }
      Text {
        width: parent.width
        text: {
          if (root.win === null) return ""
          const w = root.win.dialogData.widget || {}
          const name = String(w.name ?? "")
          const type = root.win._widgetTypeLabel(w.type)
          return (name !== "" ? name : "Unnamed field") + " · " + type
        }
        color: Ui.tint("foreground_1", 0.72)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideRight
      }

      // Text entry
      InputField {
        id: formField
        width: parent.width
        height: 32
        visible: root.win !== null && root.win.formWidgetIsText()
        placeholder: root.win !== null && root.win.formWidgetType === "password"
          ? "Password field" : "Field value"
        emacsKeys: false
        clearable: false
        value: root.win !== null ? root.win.dlgText : ""
        onEdited: text => { if (root.win) root.win.dlgText = text }
        onAccepted: text => { if (root.win) root.win.commitFormDialog() }
      }

      // Combo / list options
      Flickable {
        width: parent.width
        height: Math.min(230, optionsCol.implicitHeight)
        visible: root.win !== null && root.win.formWidgetIsChoice()
        contentWidth: width
        contentHeight: optionsCol.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds

        Column {
          id: optionsCol

          width: parent.width
          spacing: 4

          Repeater {
            model: root.win !== null ? root.win.formWidgetOptions : []
            delegate: Button {
              required property var modelData
              width: optionsCol.width
              label: String(modelData)
              variant: root.win !== null && root.win.dlgText === String(modelData)
                ? "primary" : "outline"
              tabStop: false
              onClicked: if (root.win) root.win.setWidgetValueAndClose(String(modelData))
            }
          }
        }
      }

      // Checkbox / radio
      Row {
        spacing: 8
        visible: root.win !== null && root.win.formWidgetIsToggle()
        Button {
          label: root.win !== null && root.win.formWidgetType === "radio"
            ? "Select" : "Checked"
          variant: "primary"
          tabStop: false
          onClicked: if (root.win) root.win.setWidgetValueAndClose(
            root.win.formWidgetOnValue())
        }
        Button {
          label: "Unchecked"
          tabStop: false
          onClicked: if (root.win) root.win.setWidgetValueAndClose("Off")
        }
      }

      Text {
        width: parent.width
        visible: root.win !== null && root.win.formWidgetUnsupported()
        wrapMode: Text.WordWrap
        text: "This field type cannot be edited here."
        color: Ui.tint("foreground_1", 0.72)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }

      Item {
        width: parent.width
        height: 28
        Row {
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: 8
          Button {
            label: root.win !== null && root.win.formWidgetIsText() ? "Cancel" : "Close"
            tabStop: false
            onClicked: if (root.win) root.win.cancelDialog()
          }
          Button {
            visible: root.win !== null && root.win.formWidgetIsText()
            label: "Save"
            variant: "primary"
            tabStop: false
            onClicked: if (root.win) root.win.commitFormDialog()
          }
        }
      }
    }
  }
      }
    }
  }

}
