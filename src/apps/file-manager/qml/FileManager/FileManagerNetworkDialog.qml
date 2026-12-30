pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Add/Edit/Connect Network Drive overlay. The window owns the draft fields,
// validation and error; the dialog presents them and reports edits, submit,
// cancellation and Caps Lock toggles as signals.
Item {
  id: dialog

  required property bool opened
  required property real reveal
  required property string mode
  required property string titleText
  required property string errorText
  required property string labelText
  required property string uriText
  required property string usernameText
  required property string passwordText
  required property string exampleText
  required property bool addressInvalid
  required property bool addressValid
  required property bool capsOn

  signal labelEdited(string text)
  signal uriEdited(string text)
  signal usernameEdited(string text)
  signal passwordEdited(string text)
  signal submitted()
  signal closed()
  signal capsToggleRequested()

  anchors.fill: parent
  z: 82

  function focusUri() {
    networkUriField.grabFocus()
  }

  function focusPassword() {
    networkPasswordField.grabFocus()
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
    id: networkDialogCard
    objectName: "fileManagerNetworkDialog"
    visible: dialog.reveal > 0.001
    opacity: dialog.reveal
    scale: 0.97 + 0.03 * dialog.reveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - dialog.reveal) }
    anchors.centerIn: parent
    width: Math.min(500, dialog.width - 80)
    height: networkDialogColumn.implicitHeight + Ui.l * 2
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
      id: networkDialogColumn
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.margins: Ui.l
      spacing: Ui.s

      Text {
        objectName: "fileManagerNetworkDialogTitle"
        width: parent.width
        text: dialog.titleText
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
        textFormat: Text.PlainText
      }
      Item {
        width: 1
        height: 4
      }
      Text {
        width: parent.width
        visible: dialog.mode === "auth"
        text: String(dialog.uriText ?? "")
        color: Ui.tint("foreground_1", 0.7)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideMiddle
        textFormat: Text.PlainText
      }

      InputField {
        id: networkLabelField
        objectName: "fileManagerNetworkName"
        visible: dialog.mode !== "auth"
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
      InputField {
        id: networkUriField
        objectName: "fileManagerNetworkAddress"
        visible: dialog.mode !== "auth"
        width: parent.width
        height: 34
        placeholder: dialog.exampleText
        // The rotating hint is the only text in this dialog that moves
        // on its own. A slower slide keeps it legible while the 2s beat
        // between changes stays the owner timer's.
        ghostSwapDuration: Ui.slowMs
        leadingIcon: "file-network"
        fieldColor: Ui.solid("background_0")
        invalid: dialog.addressInvalid
        value: dialog.uriText
        onEdited: (text) => dialog.uriEdited(text)
        onAccepted: dialog.submitted()
        onEscaped: dialog.closed()
      }
      InputField {
        id: networkUserField
        objectName: "fileManagerNetworkUsername"
        width: parent.width
        height: 34
        placeholder: "Username (optional)"
        leadingIcon: "user-artist"
        fieldColor: Ui.solid("background_0")
        value: dialog.usernameText
        onEdited: (text) => dialog.usernameEdited(text)
        onAccepted: dialog.submitted()
        onEscaped: dialog.closed()
      }
      InputField {
        id: networkPasswordField
        objectName: "fileManagerNetworkPassword"
        width: parent.width
        height: 34
        placeholder: "Password or key passphrase (optional)"
        leadingIcon: "key"
        echoMode: TextInput.Password
        sensitive: true
        revealable: true
        capsActive: dialog.capsOn
        fieldColor: Ui.solid("background_0")
        value: dialog.passwordText
        onEdited: (text) => dialog.passwordEdited(text)
        onAccepted: dialog.submitted()
        onEscaped: dialog.closed()
        onCapsToggled: dialog.capsToggleRequested()
      }
      Text {
        width: parent.width
        text: "Passwords are not saved."
        color: Ui.tint("foreground_1", 0.55)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        wrapMode: Text.Wrap
        textFormat: Text.PlainText
      }
      Text {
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
          objectName: "fileManagerNetworkAccept"
          height: 28
          variant: "primary"
          animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
          label: dialog.mode === "edit" ? "Save" : "Connect"
          enabled: dialog.addressValid
          onClicked: dialog.submitted()
        }
        Button {
          objectName: "fileManagerNetworkCancel"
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
