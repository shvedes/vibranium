pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Edit Bookmark overlay. The window owns the draft path, label and error;
// the editor reports edits and submission as signals, and exposes focus
// placement for the window's open sequence.
Item {
  id: dialog

  required property bool opened
  required property real reveal
  required property string pathText
  required property string labelText
  required property string errorText
  required property bool pathInvalid

  signal pathEdited(string text)
  signal labelEdited(string text)
  signal submitted()
  signal closed()

  anchors.fill: parent
  z: 84

  function focusPath() {
    bookmarkPathField.grabFocus()
  }

  Rectangle {
    visible: dialog.reveal > 0.001
    opacity: dialog.reveal
    anchors.fill: parent
    color: "#7A000000"
    MouseArea {
      anchors.fill: parent
      enabled: dialog.opened
      onClicked: dialog.closed()
    }
  }

  Rectangle {
    id: bookmarkEditCard
    objectName: "fileManagerBookmarkDialog"
    visible: dialog.reveal > 0.001
    opacity: dialog.reveal
    scale: 0.97 + 0.03 * dialog.reveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - dialog.reveal) }
    anchors.centerIn: parent
    width: Math.min(460, dialog.width - 80)
    height: bookmarkEditColumn.implicitHeight + Ui.l * 2
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)
    z: 1
    Behavior on height {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    MouseArea { anchors.fill: parent; enabled: dialog.opened }

    Column {
      id: bookmarkEditColumn
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.margins: Ui.l
      spacing: Ui.s

      Text {
        objectName: "fileManagerBookmarkDialogTitle"
        width: parent.width
        text: "Edit Bookmark"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
        textFormat: Text.PlainText
      }
      Item { width: 1; height: 4 }

      InputField {
        id: bookmarkPathField
        objectName: "fileManagerBookmarkPath"
        width: parent.width
        height: 34
        placeholder: "/home/you/Documents"
        leadingIcon: "file-folder"
        fieldColor: Ui.solid("background_0")
        invalid: dialog.pathInvalid
        value: dialog.pathText
        onEdited: (text) => dialog.pathEdited(text)
        onAccepted: dialog.submitted()
        onEscaped: dialog.closed()
      }

      InputField {
        id: bookmarkNameField
        objectName: "fileManagerBookmarkName"
        width: parent.width
        height: 34
        placeholder: "Name (optional)"
        leadingIcon: "pencil"
        fieldColor: Ui.solid("background_0")
        value: dialog.labelText
        onEdited: (text) => dialog.labelEdited(text)
        onAccepted: dialog.submitted()
        onEscaped: dialog.closed()
      }

      Text {
        objectName: "fileManagerBookmarkNameHint"
        width: parent.width
        text: "Leave the name empty to use the folder name."
        color: Ui.tint("foreground_1", 0.55)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        wrapMode: Text.Wrap
        textFormat: Text.PlainText
      }

      Text {
        objectName: "fileManagerBookmarkError"
        width: parent.width
        visible: dialog.errorText !== ""
        text: dialog.errorText
        color: Ui.solid("red")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        wrapMode: Text.Wrap
        textFormat: Text.PlainText
      }

      Row {
        width: parent.width
        spacing: Ui.s
        layoutDirection: Qt.RightToLeft
        Button {
          objectName: "fileManagerBookmarkAccept"
          height: 28
          variant: "primary"
          animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
          label: "Save"
          enabled: String(dialog.pathText ?? "").trim() !== ""
            && !dialog.pathInvalid
          onClicked: dialog.submitted()
        }
        Button {
          objectName: "fileManagerBookmarkCancel"
          height: 28
          variant: "outline"
          animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
          label: "Cancel"
          onClicked: dialog.closed()
        }
      }
    }
  }
}
