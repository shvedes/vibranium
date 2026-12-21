pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Io 1.0

// The shred surface: one card with the shred options and a MenuLib-style
// two-step destructive confirmation. The Shred and Shred and delete buttons
// start as red outlines. The first press fills the chosen button red with no
// extra text, and the second press runs the shred. Any option edit or arming
// the other button disarms the first.
FocusScope {
  id: dialog

  property var targets: []
  property var targetNames: []
  property bool opened: false
  property real reveal: 0
  property string pane: "main"
  // "" = not armed, "shred" = keep files, "delete" = remove files.
  property string armedAction: ""
  readonly property bool armed: dialog.armedAction !== ""

  // Defaults mirror the dialog's documented starting state: 3 passes, remove
  // the file with wipesync, no zero pass, no forced writes, no exact size.
  // open() replaces them with the last submitted options from the state file.
  property string iterationsText: "3"
  property string sizeText: ""
  property string randomSourceText: ""
  property string removeMode: "wipesync"
  property bool zeroPass: false
  property bool forceWrite: false
  property bool exactSize: false
  property int pickerId: 0

  signal submitted(var targets, var options)
  signal closed()
  signal activationRequested()

  readonly property var removeModes: [
    { id: "wipesync", label: "Wipe and sync",
      tip: "Wipes the file name and syncs it to disk." },
    { id: "wipe", label: "Wipe",
      tip: "Wipes the file name without syncing to disk." },
    { id: "unlink", label: "Unlink",
      tip: "Deletes the file name at once without wiping it." }
  ]
  readonly property int targetCount: Array.isArray(dialog.targets) ? dialog.targets.length : 0
  readonly property bool singleTarget: dialog.targetCount === 1
  readonly property string subjectText: {
    if (dialog.singleTarget) {
      const name = String(dialog.targetNames?.[0] ?? "")
      return name !== "" ? name : "file"
    }
    return dialog.targetCount + (dialog.targetCount === 1 ? " file" : " files")
  }
  readonly property int iterationsValue: {
    const text = dialog.iterationsText.trim()
    if (!/^\d+$/.test(text)) return -1
    const value = Number(text)
    return value >= 0 && value <= 100 ? value : -1
  }
  readonly property bool sizeValid: dialog.sizeText.trim() === ""
    || /^\d+(?:[KMGTPEkmgtpe](?:i?B)?|[bB])?$/.test(dialog.sizeText.trim())
  readonly property bool randomSourceValid: dialog.randomSourceText.trim() === ""
    || dialog.randomSourceText.trim().startsWith("/")
  readonly property bool optionsValid: dialog.iterationsValue >= 0
    && dialog.sizeValid && dialog.randomSourceValid
  readonly property string validationMessage: {
    if (dialog.iterationsValue < 0)
      return "Passes must be a whole number from 0 to 100."
    if (!dialog.sizeValid)
      return "Size must be bytes or use a suffix such as K, M or G."
    if (!dialog.randomSourceValid)
      return "Random source must be an absolute path."
    return ""
  }
  readonly property string introText: "Overwrites each file's contents. Shred keeps the file. Shred and delete removes it. This cannot be undone."
  // SettingsToggleRow is a compact settings page row (34 px for two lines).
  // The dialog's other rows pair a label with a 34 px field, so these local
  // toggle rows keep the same vertical rhythm and readable line spacing.
  component OptionToggle: Item {
    id: toggleRow

    property string title: ""
    property string subtext: ""
    property string toggleObjectName: ""
    property bool checkedValue: false
    property bool animationsEnabled: true
    signal toggled(bool checked)

    width: parent ? parent.width : 0
    height: 46

    Column {
      anchors.left: parent.left
      anchors.leftMargin: Ui.s
      anchors.right: toggleSwitch.left
      anchors.rightMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      spacing: 2

      Text {
        width: parent.width
        text: toggleRow.title
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        elide: Text.ElideRight
        textFormat: Text.PlainText
      }
      Text {
        width: parent.width
        visible: text !== ""
        text: toggleRow.subtext
        color: Ui.tint("foreground_1", 0.55)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        elide: Text.ElideRight
        textFormat: Text.PlainText
      }
    }

    Toggle {
      id: toggleSwitch

      objectName: toggleRow.toggleObjectName !== "" ? toggleRow.toggleObjectName
        : "shredToggle"
      anchors.right: parent.right
      anchors.rightMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      checked: toggleRow.checkedValue
      animationsEnabled: toggleRow.animationsEnabled
      onToggled: checked => toggleRow.toggled(checked)
    }
  }

  visible: dialog.opened || dialog.reveal > 0.001
  focus: dialog.visible

  Behavior on reveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  onRevealChanged: {
    if (!dialog.opened && dialog.reveal <= 0.001) {
      dialog.targets = []
      dialog.targetNames = []
    }
  }

  function open(spec) {
    dialog.targets = Array.isArray(spec?.targets) ? spec.targets.slice() : []
    dialog.targetNames = Array.isArray(spec?.names) ? spec.names.slice() : []
    dialog.pane = String(spec?.pane ?? "main")
    dialog.armedAction = ""
    const saved = spec?.options !== null && typeof spec?.options === "object"
      && !Array.isArray(spec.options) ? spec.options : {}
    const savedPasses = Number(saved.iterations)
    dialog.iterationsText = Number.isFinite(savedPasses)
      ? String(Math.max(0, Math.min(100, Math.round(savedPasses)))) : "3"
    dialog.sizeText = typeof saved.size === "string" ? saved.size : ""
    dialog.randomSourceText = typeof saved.randomSource === "string" ? saved.randomSource : ""
    dialog.removeMode = ["wipesync", "wipe", "unlink"].includes(String(saved.removeMode))
      ? String(saved.removeMode) : "wipesync"
    dialog.zeroPass = saved.zero === true
    dialog.forceWrite = saved.force === true
    dialog.exactSize = saved.exact === true
    formFlick.contentY = 0
    dialog.opened = true
    dialog.reveal = 1
    Qt.callLater(function() {
      if (dialog.opened) dialog.forceActiveFocus()
    })
  }

  function close() {
    if (!dialog.opened) return
    dialog.opened = false
    dialog.reveal = 0
    dialog.armedAction = ""
    const id = dialog.pickerId
    dialog.pickerId = 0
    if (id !== 0) {
      dialog.chooser.cancel(id)
      dialog.activationRequested()
    }
    dialog.closed()
  }

  function disarm() {
    if (dialog.armedAction !== "") dialog.armedAction = ""
  }

  // First press fills the chosen button red, second press runs the shred.
  // Both action buttons share the same confirmation fill.
  function advance(action) {
    if (!dialog.optionsValid || dialog.targetCount === 0) return
    if (dialog.armedAction !== action) {
      dialog.armedAction = action
      return
    }
    dialog.submit(action === "delete")
  }

  function submit(remove) {
    if (!dialog.optionsValid || dialog.targetCount === 0) return
    const targets = dialog.targets.slice()
    const options = {
      iterations: dialog.iterationsValue,
      size: dialog.sizeText.trim(),
      randomSource: dialog.randomSourceText.trim(),
      zero: dialog.zeroPass,
      remove: remove === true,
      removeMode: dialog.removeMode,
      force: dialog.forceWrite,
      exact: dialog.exactSize
    }
    dialog.close()
    dialog.submitted(targets, options)
  }

  function _escapeHtml(value) {
    return String(value ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;")
      .replace(/>/g, "&gt;").replace(/"/g, "&quot;")
  }

  function _titleText() {
    const accent = String(Ui.solid("accent")).replace(/"/g, "")
    const subject = dialog._escapeHtml(dialog.subjectText)
    return "Shred <font color=\"" + accent + "\">" + subject + "</font>"
  }

  function _randomSourceFolder() {
    const path = dialog.randomSourceText.trim()
    if (!path.startsWith("/")) return ""
    const slash = path.lastIndexOf("/")
    return slash <= 0 ? "/" : path.slice(0, slash)
  }

  property Chooser chooser: Chooser {
    parentWindow: dialog.Window.window
  }

  function pickRandomSource() {
    if (dialog.pickerId !== 0) return
    const id = dialog.chooser.open({
      mode: "open",
      title: "Choose a random source file",
      currentFolder: dialog._randomSourceFolder()
    })
    if (id === 0) return
    dialog.pickerId = id
  }

  Connections {
    target: dialog.chooser
    function onFinished(id, result) {
      if (id !== dialog.pickerId) return
      dialog.pickerId = 0
      if (result?.response === 0 && result.paths?.length > 0) {
        dialog.randomSourceText = String(result.paths[0])
        dialog.disarm()
      }
      dialog.activationRequested()
      Qt.callLater(function() {
        if (dialog.opened) dialog.forceActiveFocus()
      })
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
    id: card

    objectName: "fileManagerShredDialog"
    opacity: dialog.reveal
    scale: 0.97 + 0.03 * dialog.reveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - dialog.reveal) }
    anchors.centerIn: parent
    width: Math.min(520, parent.width - 32)
    height: Math.min(form.implicitHeight + 2 * Ui.l, parent.height - 32)
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)
    clip: false

    Behavior on height {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.AllButtons
      onClicked: {
        const focused = dialog.Window.window?.activeFocusItem ?? null
        if (focused !== null && focused !== undefined && focused !== dialog)
          focused.focus = false
        dialog.forceActiveFocus()
      }
      onWheel: wheel => { wheel.accepted = true }
    }

    Flickable {
      id: formFlick

      anchors.fill: parent
      anchors.margins: Ui.l
      contentWidth: width
      contentHeight: form.implicitHeight
      flickableDirection: Flickable.VerticalFlick
      boundsBehavior: Flickable.StopAtBounds
      clip: true
      interactive: contentHeight > height

      Column {
        id: form

        width: formFlick.width
        spacing: Ui.s

        Text {
          objectName: "fileManagerShredTitle"
          width: parent.width
          text: dialog._titleText()
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontCardTitle
          font.bold: true
          elide: Text.ElideRight
          textFormat: Text.StyledText
        }

        Text {
          objectName: "fileManagerShredMessage"
          width: parent.width
          text: dialog.introText
          color: Ui.tint("foreground_1", 0.65)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          wrapMode: Text.Wrap
          textFormat: Text.PlainText
        }

        Column {
          id: optionsBlock

          width: parent.width
          spacing: Ui.s

          Item { width: 1; height: 2 }

          Row {
            width: parent.width
            spacing: Ui.s

            Column {
              width: (parent.width - parent.spacing) / 2
              spacing: Ui.s / 2

              Text {
                width: parent.width
                text: "Overwrite passes"
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
                textFormat: Text.PlainText
              }
              InputField {
                id: passesField

                objectName: "fileManagerShredPasses"
                width: parent.width
                height: 34
                placeholder: "3"
                fieldColor: Ui.solid("background_0")
                invalid: dialog.iterationsValue < 0
                value: dialog.iterationsText
                onEdited: text => {
                  dialog.iterationsText = text
                  dialog.disarm()
                }
                onEscaped: dialog.close()
              }
            }

            Column {
              width: (parent.width - parent.spacing) / 2
              spacing: Ui.s / 2

              Text {
                width: parent.width
                text: "Bytes per pass (optional)"
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
                textFormat: Text.PlainText
              }
              InputField {
                id: sizeField

                objectName: "fileManagerShredSize"
                width: parent.width
                height: 34
                placeholder: "Whole file"
                fieldColor: Ui.solid("background_0")
                invalid: !dialog.sizeValid
                value: dialog.sizeText
                onEdited: text => {
                  dialog.sizeText = text
                  dialog.disarm()
                }
                onEscaped: dialog.close()
              }
            }
          }

          Column {
            width: parent.width
            spacing: Ui.s / 2

            Text {
              width: parent.width
              text: "Random source (optional)"
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              textFormat: Text.PlainText
            }
            Row {
              width: parent.width
              spacing: Ui.s

              InputField {
                id: randomSourceField

                objectName: "fileManagerShredRandomSource"
                width: parent.width - pickButton.width - parent.spacing
                height: 34
                placeholder: "Absolute path to a file"
                leadingIcon: "file"
                fieldColor: Ui.solid("background_0")
                invalid: !dialog.randomSourceValid
                value: dialog.randomSourceText
                onEdited: text => {
                  dialog.randomSourceText = text
                  dialog.disarm()
                }
                onEscaped: dialog.close()
              }
              IconButton {
                id: pickButton

                objectName: "fileManagerShredRandomBrowse"
                name: "file"
                slotSize: 34
                iconSize: 17
                tipText: "Choose a file"
                onClicked: dialog.pickRandomSource()
              }
            }
          }

          Column {
            width: parent.width
            spacing: Ui.s / 2

            Text {
              width: parent.width
              text: "Remove method"
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              textFormat: Text.PlainText
            }
            Row {
              id: modeRow
              width: parent.width
              spacing: Ui.s / 2

              Repeater {
                model: dialog.removeModes

                delegate: Item {
                  id: modeItem

                  required property var modelData
                  readonly property int chipCount: Math.max(1, dialog.removeModes.length)
                  width: Math.max(0, ((modeRow ? modeRow.width : 0)
                    - (chipCount - 1) * Ui.s / 2) / chipCount)
                  height: 28

                  Button {
                    objectName: "fileManagerShredRemoveMode-" + modeItem.modelData.id
                    anchors.fill: parent
                    label: modeItem.modelData.label
                    variant: modeItem.modelData.id === dialog.removeMode
                      ? "primary" : "outline"
                    padH: Ui.s
                    tabStop: true
                    animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
                    onClicked: {
                      dialog.removeMode = modeItem.modelData.id
                      dialog.disarm()
                    }
                  }
                  HoverHandler {
                    id: modeHover
                  }
                  ToolTip {
                    anchorItem: modeItem
                    text: String(modeItem.modelData.tip ?? "")
                    open: dialog.opened && modeHover.hovered
                    side: "top"
                    maxWidth: 260
                  }
                }
              }
            }
          }

          OptionToggle {
            objectName: "fileManagerShredZeroRow"
            toggleObjectName: "fileManagerShredZeroToggle"
            title: "Add a final zero pass"
            subtext: "Overwrite once more with zeros"
            checkedValue: dialog.zeroPass
            animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
            onToggled: checked => {
              dialog.zeroPass = checked
              dialog.disarm()
            }
          }

          OptionToggle {
            objectName: "fileManagerShredForceRow"
            toggleObjectName: "fileManagerShredForceToggle"
            title: "Force write access"
            subtext: "Allow writes to read-only files"
            checkedValue: dialog.forceWrite
            animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
            onToggled: checked => {
              dialog.forceWrite = checked
              dialog.disarm()
            }
          }

          OptionToggle {
            objectName: "fileManagerShredExactRow"
            toggleObjectName: "fileManagerShredExactToggle"
            title: "Exact file size"
            subtext: "Do not round the size up to a block"
            checkedValue: dialog.exactSize
            animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
            onToggled: checked => {
              dialog.exactSize = checked
              dialog.disarm()
            }
          }
        }

        Text {
          objectName: "fileManagerShredError"
          width: parent.width
          visible: !dialog.optionsValid
          text: dialog.validationMessage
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
            id: deleteShredButton

            objectName: "fileManagerShredAcceptDelete"
            height: 30
            label: "Shred and delete"
            variant: dialog.armedAction === "delete" ? "primary" : "outline"
            accentColor: Ui.solid("red")
            borderKey: dialog.armedAction === "delete" ? "" : "red"
            labelColor: Ui.solid("red")
            enabled: dialog.optionsValid && dialog.targetCount > 0
            animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
            tabStop: true
            onClicked: dialog.advance("delete")
          }
          Button {
            id: mainShredButton

            objectName: "fileManagerShredAccept"
            height: 30
            label: "Shred"
            variant: dialog.armedAction === "shred" ? "primary" : "outline"
            accentColor: Ui.solid("red")
            borderKey: dialog.armedAction === "shred" ? "" : "red"
            labelColor: Ui.solid("red")
            enabled: dialog.optionsValid && dialog.targetCount > 0
            animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
            tabStop: true
            onClicked: dialog.advance("shred")
          }
          Button {
            objectName: "fileManagerShredCancel"
            height: 30
            variant: "outline"
            label: "Cancel"
            animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
            tabStop: true
            onClicked: dialog.close()
          }
        }
      }
    }

    ScrollBar {
      objectName: "fileManagerShredScrollBar"
      flickable: formFlick
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      anchors.right: parent.right
      anchors.topMargin: Ui.l
      anchors.bottomMargin: Ui.l
      anchors.rightMargin: 4
      thickness: 3
      visible: formFlick.contentHeight > formFlick.height + 0.5
    }
  }
}
