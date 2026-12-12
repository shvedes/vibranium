pragma ComponentBehavior: Bound

import QtQuick
import qs.common
import qs.features.pickers.filePicker
import "../../pickers/filePicker/FilePickerModel.js" as Model
import "../../../common/text/FileUri.js" as FileUri

// The compress and extract surface. One dialog owns both jobs: only the fields
// the command needs are shown, and the reuse keeps the two entries identical.
// The layout follows the shell's other dialogs - a card title, fields carrying
// their names as ghost hints, leading glyphs instead of labels - so the two
// flows do not present a second visual language.
FocusScope {
  id: dialog

  required property var formats
  // The format picked last time, and the level each format was left at. Both
  // come from the persisted prefs; the dialog only reads them at open and on
  // a format switch.
  property string lastFormat: ""
  property var formatLevels: ({})
  required property bool capsOn
  property var job: null
  property string folderDraft: ""
  property string nameDraft: ""
  property string password: ""
  property string formatId: ""
  property int level: 0
  property int pickerId: 0
  property int validationGeneration: 0
  property bool writable: false
  property string folderError: ""
  property string jobError: ""
  // The logical open state. It drops on close, while `job` and the form stay
  // alive until the exit animation lands, so the fade out shows the same
  // surface the user just dismissed instead of an emptied one.
  property bool opened: false
  property real reveal: 0
  // Levels written by open() and a format switch are initial values, not a
  // transition: the handle must land on its geometry directly. Motion is
  // armed by the first user-driven adjustment and stays on for the rest of
  // that visit.
  property bool sliderMotionArmed: false

  readonly property bool compressing: dialog.job?.command === "archiveCompress"
  readonly property bool needsPassword: dialog.job?.needsPassword === true
  readonly property var format: dialog.formats.find(option => option.id === dialog.formatId) ?? null
  readonly property bool adjustable: Number(dialog.format?.maxLevel ?? 0) > 0
  readonly property bool passwordEnabled: dialog.needsPassword || dialog.format?.password === true
  // The extension is chrome, not text: it is painted beside the field's value
  // and the value itself never carries it.
  readonly property string suffix: String(dialog.format?.suffix ?? "")
  readonly property string destination: {
    if (dialog.job === null) return ""
    const raw = dialog.folderDraft
    if (raw === "") return dialog.compressing ? dialog.job.destination : ""
    if (/^file:/i.test(raw)) return FileUri.localAbsolutePath(raw)
    if (raw === "~" || raw.startsWith("~/")) return Model.normalizePath(Paths.home + raw.slice(1))
    if (/^[A-Za-z][A-Za-z0-9+.-]*:/.test(raw)) return ""
    return Model.normalizePath(raw, dialog.job.destination)
  }
  readonly property string baseName: dialog._withoutSuffix(dialog.nameDraft)
  readonly property bool nameValid: {
    const name = dialog.baseName.trim()
    return name !== "" && name !== "." && name !== ".." && !/[\/\x00]/.test(name)
  }
  readonly property bool canSubmit: dialog.writable
    && (!dialog.compressing || (dialog.format?.enabled === true && dialog.nameValid))
    && (!dialog.needsPassword || dialog.password !== "")

  signal checkFolder(string path, var respond)
  signal submitted(var job, var args)
  signal closed()
  signal capsToggleRequested()
  signal formatChosen(string formatId)
  signal levelChosen(string formatId, int level)
  // A picker or another overlay may have taken the kernel keyboard focus. The
  // window owns the request that brings it back to this toplevel.
  signal activationRequested()

  visible: dialog.opened || dialog.reveal > 0.001
  // The scope holds the keyboard while the card is up, so a click on empty
  // card space leaves every field unfocused and Escape still lands here.
  focus: dialog.visible

  Behavior on reveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  onRevealChanged: {
    if (!dialog.opened && dialog.reveal <= 0.001) dialog.job = null
  }

  function open(spec, error) {
    levelSave.stop()
    dialog.opened = true
    dialog.sliderMotionArmed = false
    dialog.folderDraft = spec.command === "archiveCompress" ? "" : spec.destination
    dialog.password = ""
    passwordField.revealed = false
    const preferred = dialog.formats.find(option => option.id === dialog.lastFormat
      && option.enabled === true)
    const initial = preferred ?? dialog.formats.find(option => option.enabled === true)
    dialog.formatId = initial?.id ?? ""
    dialog.level = dialog._rememberedLevel(initial)
    // The suffix is chosen above: a proposed name that already carries it
    // would otherwise show the extension twice.
    dialog.nameDraft = dialog._withoutSuffix(String(spec.name ?? ""))
    dialog.jobError = String(error ?? "")
    dialog.job = spec
    dialog.reveal = 1
    dialog.validateFolder()
    Qt.callLater(dialog.focusField)
  }

  function focusField() {
    if (!dialog.opened) return
    if (dialog.needsPassword) {
      passwordField.grabFocus()
    } else if (dialog.compressing) {
      nameField.grabFocus()
      nameField.input.selectAll()
    } else {
      folderField.grabFocus()
      folderField.input.selectAll()
    }
  }

  function close() {
    if (!dialog.opened) return
    dialog.flushLevel()
    dialog.opened = false
    dialog.reveal = 0
    const id = dialog.pickerId
    dialog.pickerId = 0
    if (id !== 0 && FilePicker.pendingId() === id) {
      FilePicker.dismiss()
      dialog.activationRequested()
    }
    dialog.password = ""
    passwordField.revealed = false
    dialog.closed()
  }

  // Click on empty card space: give the keyboard back to the scope so no field
  // keeps a caret after the pointer moved away from it.
  function releaseFieldFocus() {
    folderField.releaseFocus()
    nameField.releaseFocus()
    passwordField.releaseFocus()
  }

  function chooseFormat(option) {
    if (option.enabled !== true || dialog.formatId === option.id) return
    // The level just set belongs to the format being left, so save it before
    // the switch rewrites the level under a new id. A format switch is the
    // user's own change, so its handle travel is animated from here on.
    dialog.sliderMotionArmed = true
    dialog.flushLevel()
    dialog.formatId = option.id
    dialog.level = dialog._rememberedLevel(option)
    dialog.formatChosen(option.id)
    if (!option.password) {
      dialog.password = ""
      passwordField.revealed = false
    }
  }

  function _escapeHtml(value) {
    return String(value ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;")
      .replace(/>/g, "&gt;").replace(/"/g, "&quot;")
  }

  // Both titles name their subject: a single item is the thing the dialog is
  // about, so it belongs in the headline rather than on a second line. A
  // multi-selection has no one name, so it counts its items instead.
  function _titleText() {
    const accent = String(Ui.solid("accent")).replace(/"/g, "")
    if (dialog.compressing) {
      const sources = dialog.job?.sources ?? []
      if (sources.length === 0) return "Compress"
      if (sources.length > 1) return "Compress " + sources.length + " items"
      const name = dialog._escapeHtml(Model.basename(String(sources[0])))
      return "Compress <font color=\"" + accent + "\">" + name + "</font>"
    }
    const name = dialog._escapeHtml(Model.basename(dialog.job?.path ?? ""))
    return "Extract <font color=\"" + accent + "\">" + name + "</font> to..."
  }

  function _rememberedLevel(option) {
    if (!option) return 0
    const min = Number(option.minLevel ?? 0)
    const max = Number(option.maxLevel ?? 0)
    const saved = Number(dialog.formatLevels?.[option.id])
    if (!Number.isFinite(saved)) return Number(option.defaultLevel ?? min)
    return Math.max(min, Math.min(max, Math.round(saved)))
  }

  // The slider writes the level back only after the pointer (or key) settles:
  // one state write per adjustment instead of one per tick.
  function flushLevel() {
    if (!levelSave.running) return
    levelSave.stop()
    dialog.levelChosen(dialog.formatId, dialog.level)
  }

  function _withoutSuffix(text) {
    const value = String(text ?? "")
    const suffix = dialog.suffix.toLowerCase()
    if (suffix === "" || !value.toLowerCase().endsWith(suffix)) return value
    return value.slice(0, value.length - suffix.length)
  }

  function validateFolder() {
    ++dialog.validationGeneration
    folderCheck.stop()
    dialog.writable = false
    dialog.folderError = ""
    if (!dialog.visible) return
    if (dialog.destination === "") {
      dialog.folderError = "Choose an existing local folder."
      return
    }
    folderCheck.restart()
  }

  function submit() {
    if (!dialog.canSubmit) return
    const spec = dialog.job
    const args = { destination: dialog.destination }
    if (dialog.passwordEnabled && dialog.password !== "") args.password = dialog.password
    if (dialog.compressing) {
      args.sources = spec.sources
      args.format = dialog.formatId
      args.name = dialog.baseName.trim()
      if (dialog.adjustable) args.level = dialog.level
    } else {
      args.path = spec.path
    }
    dialog.close()
    dialog.submitted(spec, args)
  }

  function pickFolder() {
    if (dialog.pickerId !== 0) return
    const id = FilePicker.ask({
      mode: "folder",
      title: "Choose destination folder",
      path: dialog.destination || dialog.job.destination
    }, "fileManagerArchive")
    if (id === 0) {
      dialog.folderError = "Close the other file picker before choosing a destination."
      return
    }
    dialog.pickerId = id
  }

  onDestinationChanged: dialog.validateFolder()

  Timer {
    id: levelSave
    interval: 350
    onTriggered: dialog.levelChosen(dialog.formatId, dialog.level)
  }

  Timer {
    id: folderCheck
    interval: 120
    onTriggered: {
      const generation = dialog.validationGeneration
      dialog.checkFolder(dialog.destination, function(error) {
        if (generation !== dialog.validationGeneration || !dialog.visible) return
        dialog.writable = error === ""
        dialog.folderError = error
      })
    }
  }

  Connections {
    target: FilePicker
    function onAccepted(id, paths) {
      if (id !== dialog.pickerId) return
      dialog.pickerId = 0
      if (paths.length > 0) dialog.folderDraft = String(paths[0])
      folderField.grabFocus()
      dialog.activationRequested()
    }
    function onDismissed(id) {
      if (id !== dialog.pickerId) return
      dialog.pickerId = 0
      folderField.grabFocus()
      dialog.activationRequested()
    }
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
    objectName: "fileManagerArchiveDialog"
    opacity: dialog.reveal
    scale: 0.97 + 0.03 * dialog.reveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - dialog.reveal) }
    anchors.centerIn: parent
    width: Math.min(dialog.compressing ? 690 : 470, parent.width - 32)
    height: form.implicitHeight + 2 * Ui.l
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)

    Behavior on height {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }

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
        objectName: "fileManagerArchiveTitle"
        width: parent.width
        text: dialog._titleText()
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
        elide: Text.ElideRight
        // StyledText is what lets the target carry the accent without a
        // second Text item that could wrap away from its preposition.
        textFormat: Text.StyledText
      }

      Item { width: 1; height: 4 }

      Row {
        width: parent.width
        spacing: Ui.s
        InputField {
          id: folderField
          objectName: "fileManagerArchiveFolder"
          width: parent.width - folderButton.width - parent.spacing
          height: 34
          placeholder: dialog.compressing
            ? "Destination folder (optional)" : "Destination folder"
          leadingIcon: "file-folder"
          fieldColor: Ui.solid("background_0")
          invalid: dialog.folderError !== ""
          value: dialog.folderDraft
          onEdited: text => { dialog.folderDraft = text }
          onAccepted: dialog.submit()
          onEscaped: dialog.close()
        }
        IconButton {
          id: folderButton
          objectName: "fileManagerArchiveBrowse"
          name: "file-folder"
          slotSize: 34
          iconSize: 17
          tipText: "Choose a folder"
          onClicked: dialog.pickFolder()
        }
      }

      // The extension rides inside the field's right chrome and is never part
      // of the value: selection, the caret and the clear key only ever touch
      // the name before it.
      InputField {
        id: nameField
        objectName: "fileManagerArchiveName"
        visible: dialog.compressing
        width: parent.width
        height: 34
        placeholder: "Archive name"
        leadingIcon: "file-archive"
        fieldColor: Ui.solid("background_0")
        clearable: false
        trailingInset: suffixText.width + 2 * Ui.s
        value: dialog.nameDraft
        onEdited: text => { dialog.nameDraft = dialog._withoutSuffix(text) }
        onAccepted: dialog.submit()
        onEscaped: dialog.close()

        Text {
          id: suffixText
          objectName: "fileManagerArchiveSuffix"
          anchors.right: parent.right
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          text: dialog.suffix
          visible: text !== ""
          color: Ui.tint("foreground_1", 0.55)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          textFormat: Text.PlainText
        }
      }

      InputField {
        id: passwordField
        objectName: "fileManagerArchivePassword"
        visible: dialog.compressing || dialog.needsPassword
        width: parent.width
        height: 34
        enabled: dialog.passwordEnabled
        opacity: dialog.passwordEnabled ? 1 : 0.45
        placeholder: !dialog.passwordEnabled
          ? "Password protection unavailable for this format"
          : dialog.needsPassword ? "Password" : "Password (optional)"
        leadingIcon: "key"
        echoMode: TextInput.Password
        sensitive: true
        revealable: enabled
        capsActive: dialog.capsOn
        fieldColor: Ui.solid("background_0")
        value: dialog.password
        onEdited: text => {
          dialog.password = text
          dialog.jobError = ""
        }
        onAccepted: dialog.submit()
        onEscaped: dialog.close()
        onCapsToggled: dialog.capsToggleRequested()
      }

      // Format chips sit with the name they extend: no section title, and a
      // step shorter than a dialog action so the row reads as a choice inside
      // the form rather than a second toolbar.
      Flickable {
        id: formatFlick
        objectName: "fileManagerArchiveFormats"
        visible: dialog.compressing
        width: parent.width
        height: 24
        contentWidth: formatRow.width
        contentHeight: height
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.HorizontalFlick
        clip: true

        Row {
          id: formatRow
          width: formatFlick.width
          spacing: Ui.s / 2

          Repeater {
            model: dialog.formats

            delegate: Item {
              id: optionItem
              required property var modelData
              // Every chip takes the same share of the field width, so the row
              // spans the form and the labels stay centred in their boxes.
              readonly property int chipCount: Math.max(1, dialog.formats.length)
              width: Math.max(0, (formatRow.width - formatRow.spacing * (chipCount - 1)) / chipCount)
              height: formatFlick.height
              Button {
                id: formatButton
                objectName: "fileManagerArchiveFormat-" + optionItem.modelData.id
                anchors.fill: parent
                label: optionItem.modelData.label
                variant: optionItem.modelData.id === dialog.formatId ? "primary" : "outline"
                enabled: optionItem.modelData.enabled === true
                padH: Ui.s
                onClicked: dialog.chooseFormat(optionItem.modelData)
              }
              HoverHandler {
                id: disabledHover
                enabled: !formatButton.enabled
                cursorShape: Qt.ForbiddenCursor
              }
              ToolTip {
                anchorItem: optionItem
                text: String(optionItem.modelData.reason ?? "")
                open: dialog.opened && disabledHover.hovered && text !== ""
              }
            }
          }
        }
      }

      // Breathing room so the level row does not crowd the format chips.
      Item { width: 1; height: Ui.s; visible: dialog.compressing }

      Column {
        id: levelColumn
        visible: dialog.compressing
        width: parent.width
        spacing: Ui.s / 2

        Text {
          width: parent.width
          text: dialog.adjustable ? "Compression level · " + dialog.level : "Compression level"
          color: Ui.solid("foreground_0")
          opacity: dialog.adjustable ? 1 : 0.45
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          textFormat: Text.PlainText
        }

        // The handle is the shell's cursor block: a bar that lands on a step
        // instead of a knob that floats between them. The value, not the raw
        // pointer position, drives its x, so dragging snaps tick to tick and
        // the tour between them is the same glide everything else uses.
        Slider {
          id: levelSlider
          objectName: "fileManagerArchiveLevel"
          width: parent.width
          height: 26
          leftPadding: 0
          rightPadding: 0
          topPadding: 0
          bottomPadding: 0
          enabled: dialog.adjustable
          opacity: enabled ? 1 : 0.45
          from: enabled ? Number(dialog.format.minLevel) : 0
          to: enabled ? Number(dialog.format.maxLevel) : 1
          stepSize: 1
          snapMode: Slider.SnapAlways
          value: dialog.level
          onMoved: {
            dialog.sliderMotionArmed = true
            dialog.level = Math.round(value)
            levelSave.restart()
          }

          readonly property real span: Math.max(1, levelSlider.to - levelSlider.from)
          readonly property real trackInset: 7
          readonly property real trackLength: Math.max(0, levelSlider.availableWidth - 2 * trackInset)

          background: Item {
            x: levelSlider.leftPadding + levelSlider.trackInset
            width: levelSlider.trackLength
            height: levelSlider.height

            Rectangle {
              anchors.verticalCenter: parent.verticalCenter
              width: parent.width
              height: 4
              radius: Math.min(RoundingPolicy.radius, height / 2)
              color: Ui.tint("foreground_1", 0.25)
            }

            // One tick per step, all identical: the accent belongs to the
            // block alone, so the row reads as one scale instead of a trail.
            Repeater {
              model: levelSlider.enabled ? Math.round(levelSlider.span) + 1 : 0

              Rectangle {
                required property int index
                x: index * parent.width / Math.max(1, levelSlider.span) - width / 2
                y: (parent.height - height) / 2
                width: 2
                height: 8
                radius: Math.min(RoundingPolicy.radius, width / 2)
                color: Ui.tint("foreground_1", 0.55)
              }
            }
          }

          handle: Rectangle {
            readonly property real ratio: (levelSlider.value - levelSlider.from) / levelSlider.span
            x: levelSlider.trackInset + ratio * levelSlider.trackLength - width / 2
            y: (levelSlider.height - height) / 2
            width: 7
            height: 20
            radius: Math.min(RoundingPolicy.radius, width / 2)
            color: Ui.solid(levelSlider.enabled ? "accent" : "foreground_1")

            Behavior on x {
              enabled: MotionPolicy.enabled && dialog.sliderMotionArmed
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
          }
        }
      }

      // Sibling dialogs set error copy at fontXs; the surface keeps that size
      // so a rejected job does not read larger than the fields it describes.
      Text {
        visible: dialog.jobError !== ""
        width: parent.width
        text: dialog.jobError
        color: Ui.solid("red")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        wrapMode: Text.Wrap
        textFormat: Text.PlainText
      }

      // The actions keep their usual gap in Compress. Extract has no level
      // block between its last field and the buttons, so it gets one more step
      // of air here rather than a spacer that would double the column gap.
      Item {
        width: parent.width
        height: actions.height + (dialog.compressing ? 0 : Ui.s)

        Row {
          id: actions
          width: parent.width
          anchors.bottom: parent.bottom
          layoutDirection: Qt.RightToLeft
          spacing: Ui.s
          Button {
            objectName: "fileManagerArchiveAccept"
            height: 28
            variant: "primary"
            animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
            label: dialog.compressing ? "Compress" : "Extract"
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
}
