pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Io 1.0

// Edit-playlist popup for an owned playlist's detail page: the
// shell's internal dialog treatment (file manager's archive dialog
// shape, as in CreatePlaylistPopup) — name and description fields
// prefilled from the page facts, plus the artwork row: the current
// cover preview and a Choose button through the shell file picker.
// Submitting sends one playlistEdit with the changed fields (and
// the picked local artwork file when newly chosen; the backend
// uploads it before the edit lands). Escape, a scrim click, or
// Cancel dismiss; a refusal keeps the card up with its error line.
FocusScope {
  id: dialog

  objectName: "editPlaylistDialog"
  required property YtMusicController controller

  property bool opened: false
  property real reveal: 0
  property string playlistId: ""
  property string nameDraft: ""
  property string descriptionDraft: ""
  property string privacyDraft: ""
  property string artworkPath: ""
  property string artworkUrl: ""
  property string _wantedArtUrl: ""
  property string errorText: ""
  property int pickerId: 0
  // Open-time values: Save stays disabled until a draft differs.
  property string origName: ""
  property string origDescription: ""
  property string origPrivacy: ""
  readonly property var privacyOptions: [
    { key: "private", label: "Private", hint: "Only you can see this playlist." },
    { key: "unlisted", label: "Unlisted", hint: "Anyone with the link can see this playlist." },
    { key: "public", label: "Public", hint: "Anyone can find and see this playlist." }
  ]

  readonly property bool busy: dialog.controller !== null
    && dialog.controller.librarySaveBusy
  readonly property bool dirty: dialog.nameDraft !== dialog.origName
    || dialog.descriptionDraft !== dialog.origDescription
    || dialog.privacyDraft !== dialog.origPrivacy
    || dialog.artworkPath !== ""
  readonly property bool canSubmit: dialog.controller !== null
    && dialog.controller.snapshot.actions?.editPlaylist?.available === true
    && !dialog.busy && dialog.dirty && dialog.nameDraft.trim() !== ""
  readonly property string previewSource: dialog.artworkPath !== ""
    ? (dialog.artworkPath.startsWith("file:")
        ? dialog.artworkPath : "file://" + dialog.artworkPath)
    : dialog.controller !== null
      ? dialog.controller.artworkSourceForUrl(dialog.artworkUrl, 128) : ""

  visible: dialog.opened || dialog.reveal > 0.001
  // The scope holds the keyboard while the card is up, so Escape
  // lands here even with a field unfocused.
  focus: dialog.visible

  Behavior on reveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  function open(item, info) {
    dialog.playlistId = String(item?.id ?? "")
    dialog.nameDraft = String(item?.title ?? "")
    dialog.origName = dialog.nameDraft
    dialog.descriptionDraft = String(info?.description ?? "")
    dialog.origDescription = dialog.descriptionDraft
    const privacy = String(info?.privacy ?? "").toLowerCase()
    dialog.origPrivacy = dialog.privacyOptions.some(option => option.key === privacy) ? privacy : ""
    dialog.privacyDraft = dialog.origPrivacy
    dialog.artworkUrl = String(item?.artworkUrl ?? "")
    dialog._syncArtDemand()
    dialog.artworkPath = ""
    dialog.errorText = ""
    dialog.opened = true
    dialog.reveal = 1
    Qt.callLater(dialog.focusField)
  }

  function _syncArtDemand() {
    if (dialog.artworkUrl === dialog._wantedArtUrl) return
    if (dialog._wantedArtUrl !== "")
      dialog.controller.releaseArtworkDemand(dialog._wantedArtUrl, 128)
    dialog._wantedArtUrl = dialog.artworkUrl
    if (dialog._wantedArtUrl !== "")
      dialog.controller.ensureArtwork(dialog._wantedArtUrl, 128)
  }

  function close() {
    if (!dialog.opened) return
    dialog.opened = false
    dialog.reveal = 0
    if (dialog._wantedArtUrl !== "") {
      dialog.controller.releaseArtworkDemand(dialog._wantedArtUrl, 128)
      dialog._wantedArtUrl = ""
    }
  }

  Component.onDestruction: {
    if (dialog._wantedArtUrl !== "")
      dialog.controller.releaseArtworkDemand(dialog._wantedArtUrl, 128)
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

  function pickArtwork() {
    if (dialog.pickerId !== 0) return
    const id = dialog.picker.open({
      mode: "open",
      title: "Choose playlist artwork",
      filters: [{ name: "Images", globs: ["*.jpg", "*.jpeg", "*.png"] }],
      currentFolder: Paths.home
    })
    if (id === 0) {
      dialog.errorText = "Close the other file picker before choosing artwork."
      return
    }
    dialog.pickerId = id
  }

  function submit() {
    if (!dialog.canSubmit) return
    // Only the changed fields ride along (the web client's edit
    // actions are per-field; resending untouched values is noise).
    const fields = {}
    if (dialog.nameDraft !== dialog.origName) fields.title = dialog.nameDraft
    if (dialog.descriptionDraft !== dialog.origDescription)
      fields.description = dialog.descriptionDraft
    if (dialog.privacyDraft !== dialog.origPrivacy)
      fields.privacy = dialog.privacyDraft
    if (dialog.artworkPath !== "") fields.thumbnailPath = dialog.artworkPath
    dialog.controller.editPlaylist(dialog.playlistId, fields,
      function(result, error) {
      void result
      if (error !== null && error !== undefined) {
        dialog.errorText = error.message
          ? String(error.message) : "Couldn't save playlist"
        return
      }
      dialog.close()
    })
  }

  // The portal chooser adapter for the artwork pick.
  property Chooser picker: Chooser {
    parentWindow: dialog.Window.window
  }

  Connections {
    target: dialog.picker

    function onFinished(id, result) {
      if (id !== dialog.pickerId) return
      dialog.pickerId = 0
      if (result?.response === 0 && result.paths?.length > 0)
        dialog.artworkPath = String(result.paths[0])
      dialog.returnFocus()
    }
  }

  function returnFocus() {
    const hostWindow = dialog.Window.window
    if (hostWindow !== null && hostWindow !== undefined)
      hostWindow.requestActivate()
    Qt.callLater(dialog.focusField)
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
    width: Math.min(480, parent.width - 32)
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
        text: "Edit playlist"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
        elide: Text.ElideRight
        textFormat: Text.PlainText
      }

      Item { width: 1; height: 4 }

      Row {
        width: parent.width
        spacing: Ui.m

        // Artwork at the fields' height, square: the picture itself
        // is the picker button — a translucent white wash and the
        // file-image glyph ride over it at all times, brightening
        // on hover.
        Rectangle {
          objectName: "editPlaylistArtworkTile"

          width: fieldsCol.implicitHeight
          height: fieldsCol.implicitHeight
          radius: RoundingPolicy.radius
          color: Ui.solid("background_2")
          clip: true

          Image {
            anchors.fill: parent
            asynchronous: true
            cache: true
            fillMode: Image.PreserveAspectCrop
            onStatusChanged: if (status === Image.Error
                && dialog.artworkPath === "")
              dialog.controller.invalidateArtwork(dialog.artworkUrl, 128)
            source: dialog.previewSource
          }
          // Hover dims the picture and reveals the pick glyph;
          // at rest the artwork stands clean.
          Rectangle {
            anchors.fill: parent
            color: Ui.solid("background_0")
            opacity: artworkHover.hovered ? 0.35 : 0

            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
          }
          Icon {
            anchors.centerIn: parent
            name: "file-image"
            size: 26
            colorKey: "foreground_0"
            opacity: artworkHover.hovered ? 1 : 0

            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
          }
          HoverHandler {
            id: artworkHover
            cursorShape: Qt.PointingHandCursor
          }
          MouseArea {
            anchors.fill: parent
            cursorShape: Qt.PointingHandCursor
            onClicked: dialog.pickArtwork()
          }
        }

        Column {
          id: fieldsCol

          width: parent.width - parent.spacing - fieldsCol.implicitHeight
          spacing: Ui.s

          InputField {
            id: nameField
            objectName: "editPlaylistNameField"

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

          InputField {
            objectName: "editPlaylistDescriptionField"

            width: parent.width
            height: 34
            placeholder: "Description (optional)"
            fieldColor: Ui.solid("background_0")
            value: dialog.descriptionDraft
            onEdited: text => {
              dialog.descriptionDraft = text
              dialog.errorText = ""
            }
            onAccepted: dialog.submit()
            onEscaped: dialog.close()
          }
        }
      }

      Row {
        id: visibilityRow

        width: parent.width
        spacing: Ui.s

        Repeater {
          model: dialog.privacyOptions

          Button {
            required property var modelData

            objectName: "playlistPrivacy-" + modelData.key
            width: (visibilityRow.width - 2 * visibilityRow.spacing) / 3
            height: 30
            label: modelData.label
            selected: dialog.privacyDraft === modelData.key
            enabled: !dialog.busy
            tabStop: true
            Accessible.role: Accessible.RadioButton
            Accessible.name: modelData.label
            Accessible.checked: selected
            onClicked: {
              dialog.privacyDraft = modelData.key
              dialog.errorText = ""
            }
          }
        }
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
        id: footer

        width: parent.width
        spacing: Ui.s

        Text {
          anchors.verticalCenter: footer.verticalCenter
          width: Math.max(0, footer.width - cancelButton.width - saveButton.width - 2 * footer.spacing)
          text: dialog.privacyOptions.find(option => option.key === dialog.privacyDraft)?.hint
            ?? "Choose who can see this playlist."
          color: Ui.solid("foreground_1")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          textFormat: Text.PlainText
          wrapMode: Text.Wrap
        }

        Button {
          id: cancelButton

          anchors.verticalCenter: footer.verticalCenter
          height: 28
          variant: "outline"
          animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
          label: "Cancel"
          tabStop: true
          onClicked: dialog.close()
        }
        Button {
          id: saveButton
          objectName: "editPlaylistAccept"

          anchors.verticalCenter: footer.verticalCenter
          height: 28
          variant: "primary"
          animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
          label: dialog.busy ? "Saving…" : "Save"
          icon: dialog.busy ? "update" : ""
          iconSpinning: dialog.busy
          enabled: dialog.canSubmit
          tabStop: true
          onClicked: dialog.submit()
        }
      }
    }
  }
}
