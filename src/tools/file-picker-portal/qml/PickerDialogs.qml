pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Io 1.0
import Vibranium.Common.Ui 1.0

// Modal dialogs for the portal file picker: scrim plus the properties,
// delete, unlock, network-auth, network-drive and new-folder cards.
//
// Extracted from FilePickerWindow.qml. All dialog state lives in
// PickerDialogsController and is aliased on the window root; this component
// renders the shared appear progress (`picker._dialogReveal` /
// `picker._dialogKind`) and routes every action back through the window.
// Object names and PasswordBox/InputField identities stay intact for probes
// and focus handoff.
Item {
  id: root

  required property var picker

  anchors.fill: parent

  readonly property var newFolderFieldItem: newFolderField
  readonly property var driveUriFieldItem: driveUriField
  readonly property bool unlockBoxVisible: unlockBox.visible
  readonly property var unlockInput: unlockBox.input
  readonly property bool authPasswordBoxVisible: authPasswordBox.visible
  readonly property var authPasswordInput: authPasswordBox.input

  // ------------------------------------------------------------ popups
  Rectangle {
    objectName: "filePickerPopupScrim"
    visible: picker._dialogKind !== "" && picker._dialogReveal > 0.001
    opacity: picker._dialogReveal
    anchors.fill: parent
    z: 44
    color: "#66000000"

    MouseArea {
      anchors.fill: parent
      enabled: picker._dialogOpen
      onClicked: {
        picker.propsOpen = false
        picker.unlockOpen = false
        picker.authOpen = false
        picker.driveOpen = false
        picker.newFolderOpen = false
        picker._cancelDelete()
      }
    }
  }

  Rectangle {
    objectName: "filePickerPropsCard"
    visible: picker._dialogKind === "props" && picker._dialogReveal > 0.001
    opacity: picker._dialogReveal
    scale: 0.97 + 0.03 * picker._dialogReveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - picker._dialogReveal) }
    anchors.centerIn: parent
    width: 440
    height: propsColumn.implicitHeight + Ui.m * 2
    z: 45
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)

    MouseArea { anchors.fill: parent; enabled: picker.propsOpen }

    Column {
      id: propsColumn
      anchors.fill: parent
      anchors.margins: Ui.m
      spacing: Ui.s

      Text {
        width: parent.width
        text: picker._propsTitle
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
        elide: Text.ElideMiddle
        textFormat: Text.PlainText
      }

      Repeater {
        model: picker._propsRows
        delegate: Row {
          required property var modelData
          width: parent.width
          spacing: Ui.s
          Text {
            width: 110
            text: modelData.label + ":"
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            textFormat: Text.PlainText
          }
          Text {
            width: parent.width - 110 - Ui.s
            text: modelData.value
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            elide: Text.ElideMiddle
            textFormat: Text.PlainText
          }
        }
      }

      Row {
        anchors.right: parent.right
        spacing: Ui.s
        Button {
          height: 28
          variant: "primary"
          label: "Close"
          onClicked: picker.propsOpen = false
        }
      }
    }
  }

  Rectangle {
    objectName: "filePickerDeleteCard"
    visible: picker._dialogKind === "delete" && picker._dialogReveal > 0.001
    opacity: picker._dialogReveal
    scale: 0.97 + 0.03 * picker._dialogReveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - picker._dialogReveal) }
    anchors.centerIn: parent
    width: 400
    height: deleteColumn.implicitHeight + Ui.m * 2
    z: 45
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)

    MouseArea { anchors.fill: parent; enabled: picker.deleteOpen }

    Column {
      id: deleteColumn
      anchors.fill: parent
      anchors.margins: Ui.m
      spacing: Ui.s

      Text {
        objectName: "filePickerDeleteTitle"
        width: parent.width
        text: "Delete permanently"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
        textFormat: Text.PlainText
      }
      Text {
        objectName: "filePickerDeleteMessage"
        width: parent.width
        text: picker._deleteMessage
        color: Ui.tint("foreground_1", 0.72)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        wrapMode: Text.Wrap
        textFormat: Text.PlainText
      }
      Row {
        anchors.right: parent.right
        spacing: Ui.s
        Button {
          objectName: "filePickerDeleteCancel"
          height: 28
          variant: "outline"
          label: "Cancel"
          onClicked: picker._cancelDelete()
        }
        Button {
          objectName: "filePickerDeleteConfirm"
          height: 28
          variant: "primary"
          danger: true
          label: "Delete"
          onClicked: picker._deleteConfirmed()
        }
      }
    }
  }

  Rectangle {
    objectName: "filePickerUnlockCard"
    visible: picker._dialogKind === "unlock" && picker._dialogReveal > 0.001
    opacity: picker._dialogReveal
    scale: 0.97 + 0.03 * picker._dialogReveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - picker._dialogReveal) }
    anchors.centerIn: parent
    width: 372
    height: unlockColumn.implicitHeight + Ui.m * 2
    z: 45
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)

    MouseArea { anchors.fill: parent; enabled: picker.unlockOpen }

    Column {
      id: unlockColumn
      anchors.fill: parent
      anchors.margins: Ui.m
      spacing: Ui.s

      Text {
        text: "Unlock volume"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
        textFormat: Text.PlainText
      }
      Text {
        width: parent.width
        text: picker._unlockTarget !== null
          ? "Enter the passphrase for " + picker._deviceLabel(picker._unlockTarget) + "."
          : ""
        color: Ui.tint("foreground_1", 0.6)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideMiddle
        textFormat: Text.PlainText
      }
      PasswordBox {
        id: unlockBox
        width: parent.width
        height: 44
        text: picker._unlockSecret
        onEdited: (text) => { picker._unlockSecret = text }
        onSubmitted: (text) => picker._submitUnlock(text)
      }
      Row {
        anchors.right: parent.right
        spacing: Ui.s
        Button {
          height: 28
          variant: "outline"
          label: "Cancel"
          onClicked: picker.unlockOpen = false
        }
        Button {
          height: 28
          variant: "primary"
          label: "Unlock"
          enabled: picker._unlockSecret !== ""
          onClicked: picker._submitUnlock(picker._unlockSecret)
        }
      }
    }
  }

  Rectangle {
    objectName: "filePickerAuthCard"
    visible: picker._dialogKind === "auth" && picker._dialogReveal > 0.001
    opacity: picker._dialogReveal
    scale: 0.97 + 0.03 * picker._dialogReveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - picker._dialogReveal) }
    anchors.centerIn: parent
    width: 372
    height: authColumn.implicitHeight + Ui.m * 2
    z: 45
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)

    MouseArea { anchors.fill: parent; enabled: picker.authOpen }

    Column {
      id: authColumn
      anchors.fill: parent
      anchors.margins: Ui.m
      spacing: Ui.s

      Text {
        text: "Connect to network location"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
        textFormat: Text.PlainText
      }
      Text {
        width: parent.width
        text: picker._authRow !== null ? String(picker._authRow.uri ?? "") : ""
        color: Ui.tint("foreground_1", 0.6)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideMiddle
        textFormat: Text.PlainText
      }
      InputField {
        width: parent.width
        height: 30
        placeholder: "Username"
        fieldColor: Ui.solid("background_0")
        clearable: false
        fontSize: Ui.fontS
        value: picker._authUsername
        onEdited: (text) => { picker._authUsername = text }
      }
      PasswordBox {
        id: authPasswordBox
        width: parent.width
        height: 44
        text: picker._authSecret
        onEdited: (text) => { picker._authSecret = text }
        onSubmitted: (text) => picker._connectNetwork(picker._authRow, picker._authUsername, text)
      }
      Row {
        anchors.right: parent.right
        spacing: Ui.s
        Button {
          height: 28
          variant: "outline"
          label: "Cancel"
          onClicked: picker.authOpen = false
        }
        Button {
          height: 28
          variant: "primary"
          label: "Connect"
          onClicked: picker._connectNetwork(picker._authRow, picker._authUsername, picker._authSecret)
        }
      }
    }
  }

  Rectangle {
    objectName: "filePickerDriveCard"
    visible: picker._dialogKind === "drive" && picker._dialogReveal > 0.001
    opacity: picker._dialogReveal
    scale: 0.97 + 0.03 * picker._dialogReveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - picker._dialogReveal) }
    anchors.centerIn: parent
    width: 400
    height: driveColumn.implicitHeight + Ui.m * 2
    z: 45
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)

    MouseArea { anchors.fill: parent; enabled: picker.driveOpen }

    Column {
      id: driveColumn
      anchors.fill: parent
      anchors.margins: Ui.m
      spacing: Ui.s

      Text {
        text: picker._driveMode === "edit" ? "Edit Network Drive" : "Add Network Drive"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
        textFormat: Text.PlainText
      }
      InputField {
        width: parent.width
        height: 30
        placeholder: "Label (optional)"
        fieldColor: Ui.solid("background_0")
        clearable: false
        fontSize: Ui.fontS
        value: picker._driveLabel
        onEdited: (text) => { picker._driveLabel = text }
      }
      InputField {
        id: driveUriField
        width: parent.width
        height: 30
        placeholder: "Address, e.g. smb://server/share"
        leadingIcon: "link"
        fieldColor: Ui.solid("background_0")
        clearable: false
        fontSize: Ui.fontS
        value: picker._driveUri
        onEdited: (text) => { picker._driveUri = text; picker._driveError = "" }
        onAccepted: picker._submitDrive()
        onEscaped: picker.driveOpen = false
      }
      InputField {
        width: parent.width
        height: 30
        placeholder: "Username (optional)"
        fieldColor: Ui.solid("background_0")
        clearable: false
        fontSize: Ui.fontS
        value: picker._driveUsername
        onEdited: (text) => { picker._driveUsername = text }
      }
      PasswordBox {
        width: parent.width
        height: 44
        text: picker._driveSecret
        onEdited: (text) => { picker._driveSecret = text }
        onSubmitted: (text) => picker._submitDrive()
      }
      Text {
        visible: picker._driveError !== ""
        width: parent.width
        text: picker._driveError
        color: Ui.solid("red")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        wrapMode: Text.Wrap
        textFormat: Text.PlainText
      }
      Row {
        anchors.right: parent.right
        spacing: Ui.s
        Button {
          height: 28
          variant: "outline"
          label: "Cancel"
          onClicked: picker.driveOpen = false
        }
        Button {
          height: 28
          variant: "primary"
          label: picker._driveMode === "edit" ? "Save" : "Add and Connect"
          onClicked: picker._submitDrive()
        }
      }
    }
  }

  // ---------------------------------------------------------- new folder
  Rectangle {
    objectName: "filePickerNewFolderCard"
    visible: picker._dialogKind === "newFolder" && picker._dialogReveal > 0.001
    opacity: picker._dialogReveal
    scale: 0.97 + 0.03 * picker._dialogReveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - picker._dialogReveal) }
    anchors.centerIn: parent
    width: 360
    height: 158
    z: 45
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)

    MouseArea { anchors.fill: parent; enabled: picker.newFolderOpen }

    Column {
      anchors.fill: parent
      anchors.margins: Ui.m
      spacing: Ui.s

      Text {
        text: "New folder in " + picker.dir
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
        elide: Text.ElideMiddle
        width: parent.width
        textFormat: Text.PlainText
      }

      InputField {
        id: newFolderField
        width: parent.width
        height: 30
        placeholder: "Folder name"
        leadingIcon: "file-folder"
        fieldColor: Ui.solid("background_0")
        clearable: false
        fontSize: Ui.fontS
        value: picker.newFolderName
        onEdited: (text) => { picker.newFolderName = text }
        onAccepted: picker._createFolder()
        onEscaped: picker.newFolderOpen = false
      }

      Row {
        anchors.right: parent.right
        spacing: Ui.s

        Button {
          height: 28
          variant: "outline"
          label: "Cancel"
          onClicked: picker.newFolderOpen = false
        }
        Button {
          height: 28
          variant: "primary"
          label: "Create"
          enabled: FilePickerModel.cleanName(picker.newFolderName) !== ""
          onClicked: picker._createFolder()
        }
      }
    }
  }
}
