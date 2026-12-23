pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0

// Playlist-delete confirmation dialog: the shell's internal
// dialog treatment — dim scrim, one centred card naming the
// playlist, Cancel/Delete actions — driven by the controller's
// pendingPlaylistDelete (set from the item context menu). Escape,
// a scrim click, or Cancel dismisses with nothing changed; Delete
// (or Enter) runs the controller's playlistDelete write. A refusal
// keeps the card up with its error line. The card stays alive
// through the exit fade (opened drops at once, reveal lands after).
FocusScope {
  id: dialog

  objectName: "deletePlaylistDialog"
  required property YtMusicController controller

  property real reveal: 0
  property string errorText: ""
  readonly property bool opened: dialog.controller !== null
    && dialog.controller.pendingPlaylistDelete !== null
  readonly property var pending: dialog.controller !== null
    && dialog.controller.pendingPlaylistDelete !== null
    && dialog.controller.pendingPlaylistDelete !== undefined
    ? dialog.controller.pendingPlaylistDelete : ({})
  readonly property string pendingTitle: String(dialog.pending.title ?? "")
  readonly property bool busy: dialog.controller !== null
    && dialog.controller.librarySaveBusy

  visible: dialog.opened || dialog.reveal > 0.001
  // The scope holds the keyboard while the card is up, so Escape
  // lands here even with no button focused.
  focus: dialog.visible

  Behavior on reveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  // Explicit focus on open (the page behind must not keep the
  // keyboard), handed back to the host content on close.
  onOpenedChanged: {
    dialog.reveal = dialog.opened ? 1 : 0
    dialog.errorText = ""
    if (dialog.opened) {
      VbContext.contextMenu.dialogCount++
      dialog.forceActiveFocus()
    } else {
      VbContext.contextMenu.dialogCount = Math.max(0,
        VbContext.contextMenu.dialogCount - 1)
    }
  }
  Component.onDestruction: {
    if (dialog.opened)
      VbContext.contextMenu.dialogCount = Math.max(0,
        VbContext.contextMenu.dialogCount - 1)
  }

  function close() {
    if (dialog.controller !== null) dialog.controller.dismissDeletePlaylist()
    if (dialog.parent !== null && dialog.parent !== undefined)
      dialog.parent.forceActiveFocus()
  }

  function confirmDelete() {
    if (!dialog.opened || dialog.busy || dialog.controller === null) return
    dialog.controller.deletePlaylist(String(dialog.pending.id ?? ""),
      function(result, error) {
        void result
        if (error !== null && error !== undefined) {
          dialog.errorText = error.message
            ? String(error.message) : "Couldn't delete playlist"
          return
        }
        dialog.close()
      })
  }

  Keys.onEscapePressed: dialog.close()
  Keys.onReturnPressed: dialog.confirmDelete()
  Keys.onEnterPressed: dialog.confirmDelete()

  Rectangle {
    anchors.fill: parent
    opacity: dialog.reveal
    color: "#7A000000"

    MouseArea {
      anchors.fill: parent
      enabled: dialog.opened && !dialog.busy
      hoverEnabled: dialog.opened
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
    height: Math.min(form.implicitHeight + 2 * Ui.l, parent.height - 64)
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.AllButtons
      onPressed: dialog.forceActiveFocus()
      onWheel: wheel => { wheel.accepted = true }
    }

    Column {
      id: form

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.margins: Ui.l
      spacing: Ui.m

      Row {
        width: parent.width
        spacing: Ui.s

        Icon {
          anchors.verticalCenter: parent.verticalCenter
          name: "trash"
          size: 18
          colorKey: "red"
        }
        Text {
          anchors.verticalCenter: parent.verticalCenter
          width: parent.width - 18 - Ui.s
          text: "Delete playlist"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontCardTitle
          font.bold: true
          elide: Text.ElideRight
          maximumLineCount: 1
          textFormat: Text.PlainText
        }
      }

      Text {
        width: parent.width
        text: dialog.pendingTitle !== ""
          ? "Delete \"" + dialog.pendingTitle + "\"? This cannot be undone."
          : "Delete this playlist? This cannot be undone."
        color: Ui.tint("foreground_0", 0.85)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        wrapMode: Text.Wrap
        textFormat: Text.PlainText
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
          objectName: "deletePlaylistConfirmButton"

          height: 28
          variant: "outline"
          danger: true
          animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
          label: dialog.busy ? "Deleting…" : "Delete"
          icon: "trash"
          iconColorKey: "red"
          actionable: !dialog.busy
          tabStop: true
          onClicked: dialog.confirmDelete()
        }
        Button {
          objectName: "deletePlaylistCancelButton"

          height: 28
          variant: "outline"
          animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
          label: "Cancel"
          actionable: !dialog.busy
          tabStop: true
          onClicked: dialog.close()
        }
      }
    }
  }
}
