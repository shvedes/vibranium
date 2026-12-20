pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Create-playlist popup for the Library page: the shell's internal
// dialog treatment (file manager's archive dialog shape) — a dim
// scrim over the page, one centred card, a single name field, and
// Cancel/Create actions. Escape, a scrim click, or Cancel dismiss;
// Enter or Create submits through the controller's playlistCreate
// write, and a refusal keeps the card up with its error line. The
// card stays alive through the exit fade (opened drops at once,
// reveal lands after), so dismissing never flashes an emptied form.
FocusScope {
  id: dialog

  objectName: "createPlaylistDialog"
  required property YtMusicController controller

  property bool opened: false
  property real reveal: 0
  property string nameDraft: ""
  property string errorText: ""

  readonly property bool busy: dialog.controller !== null
    && dialog.controller.librarySaveBusy
  readonly property bool canSubmit: dialog.controller !== null
    && dialog.controller.snapshot.actions?.createPlaylist?.available === true
    && !dialog.busy && dialog.nameDraft.trim() !== ""

  visible: dialog.opened || dialog.reveal > 0.001
  // The scope holds the keyboard while the card is up, so Escape
  // lands here even with the field unfocused.
  focus: dialog.visible

  Behavior on reveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  function open() {
    dialog.opened = true
    dialog.nameDraft = ""
    dialog.errorText = ""
    dialog.reveal = 1
    Qt.callLater(dialog.focusField)
  }

  function close() {
    if (!dialog.opened) return
    dialog.opened = false
    dialog.reveal = 0
  }

  function focusField() {
    if (!dialog.opened) return
    nameField.grabFocus()
    if (nameField.input !== null && nameField.input !== undefined)
      nameField.input.selectAll()
  }

  function releaseFieldFocus() {
    nameField.releaseFocus()
  }

  function submit() {
    if (!dialog.canSubmit) return
    dialog.controller.createPlaylist(dialog.nameDraft.trim(),
      function(result, error) {
        void result
        if (error !== null && error !== undefined) {
          dialog.errorText = error.message
            ? String(error.message) : "Couldn't create playlist"
          return
        }
        dialog.close()
      })
  }

  Keys.onEscapePressed: dialog.close()

  Rectangle {
    anchors.fill: parent
    opacity: dialog.reveal
    color: "#7A000000"

    MouseArea {
      anchors.fill: parent
      enabled: dialog.opened
      acceptedButtons: Qt.AllButtons
      onClicked: dialog.close()
      onWheel: wheel => { wheel.accepted = true }
    }
  }

  Rectangle {
    opacity: dialog.reveal
    scale: 0.97 + 0.03 * dialog.reveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - dialog.reveal) }
    anchors.centerIn: parent
    width: Math.min(420, parent.width - 32)
    height: form.implicitHeight + 2 * Ui.l
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.AllButtons
      onClicked: dialog.releaseFieldFocus()
      onWheel: wheel => { wheel.accepted = true }
    }

    Column {
      id: form

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.margins: Ui.l
      spacing: Ui.s

      Text {
        width: parent.width
        text: "Create playlist"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
        elide: Text.ElideRight
        textFormat: Text.PlainText
      }

      Item { width: 1; height: 4 }

      InputField {
        id: nameField
        objectName: "createPlaylistNameField"

        width: parent.width
        height: 34
        placeholder: "Playlist name"
        leadingIcon: "list"
        fieldColor: Ui.solid("background_0")
        value: dialog.nameDraft
        onEdited: text => {
          dialog.nameDraft = text
          dialog.errorText = ""
        }
        onAccepted: dialog.submit()
        onEscaped: dialog.close()
      }

      Text {
        visible: dialog.errorText !== ""
        width: parent.width
        text: dialog.errorText
        color: Ui.solid("red")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        wrapMode: Text.Wrap
        textFormat: Text.PlainText
      }

      Row {
        width: parent.width
        layoutDirection: Qt.RightToLeft
        spacing: Ui.s

        Button {
          objectName: "createPlaylistAccept"

          height: 28
          variant: "primary"
          animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
          label: dialog.busy ? "Creating…" : "Create"
          icon: dialog.busy ? "update" : ""
          iconSpinning: dialog.busy
          enabled: dialog.canSubmit
          tabStop: true
          onClicked: dialog.submit()
        }
        Button {
          height: 28
          variant: "outline"
          animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
          label: "Cancel"
          tabStop: true
          onClicked: dialog.close()
        }
      }
    }
  }
}
