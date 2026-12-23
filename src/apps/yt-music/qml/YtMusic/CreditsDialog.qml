pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0

// Song credits dialog (kind:"credits"): the shell's internal
// dialog treatment — dim scrim, one centred card, grouped credit
// lines — driven by the controller's creditsOpen flag. Escape, a
// scrim click, or Close dismisses.
FocusScope {
  id: dialog

  objectName: "creditsDialog"
  required property YtMusicController controller

  property real reveal: 0
  readonly property bool opened: dialog.controller !== null
    && dialog.controller.creditsOpen
  readonly property var reply: dialog.controller !== null
    ? dialog.controller.creditsReply : ({})
  readonly property var info: dialog.reply.info ?? ({})
  readonly property var credits: Array.isArray(dialog.info.credits)
    ? dialog.info.credits : []
  readonly property string heading: String(dialog.reply.title
    ?? dialog.info.track?.title ?? "Credits")

  visible: dialog.opened || dialog.reveal > 0.001
  focus: dialog.visible

  Behavior on reveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  // Explicit focus: the scope grabs the keyboard on open (so
  // Escape lands here, not on the page behind) and hands it back
  // to the host content on close. Openness also publishes to
  // VbContext.contextMenu.dialogCount: hover surfaces behind the
  // scrim gate their hovered state on it (a disabled ancestor does
  // not stop HoverHandlers), and the scrim captures pointer hover
  // so MouseAreas and controls underneath stop reacting too.
  onOpenedChanged: {
    dialog.reveal = dialog.opened ? 1 : 0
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
    if (dialog.controller !== null) dialog.controller.closeCredits()
    if (dialog.parent !== null && dialog.parent !== undefined)
      dialog.parent.forceActiveFocus()
  }

  Keys.onEscapePressed: dialog.close()

  Rectangle {
    anchors.fill: parent
    opacity: dialog.reveal
    color: "#7A000000"

    MouseArea {
      anchors.fill: parent
      enabled: dialog.opened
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
    width: Math.min(520, parent.width - 32)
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

        Text {
          anchors.verticalCenter: parent.verticalCenter
          width: parent.width - closeButton.width - Ui.s
          text: dialog.heading
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontCardTitle
          font.bold: true
          elide: Text.ElideRight
          maximumLineCount: 1
          textFormat: Text.PlainText
        }
        IconButton {
          id: closeButton

          anchors.verticalCenter: parent.verticalCenter
          name: "xmark"
          slotSize: 28
          iconSize: 14
          flat: true
          tipText: "Close"
          tipSide: "bottom"
          onClicked: dialog.close()
        }
      }

      Flickable {
        width: parent.width
        height: Math.min(creditsColumn.implicitHeight, 420)
        clip: true
        interactive: false
        boundsBehavior: Flickable.StopAtBounds
        contentHeight: creditsColumn.implicitHeight

        Column {
          id: creditsColumn

          width: parent.width
          spacing: Ui.s

          Repeater {
            model: dialog.credits

            delegate: Column {
              id: groupCol

              required property var modelData
              required property int index

              width: parent ? parent.width : 0
              spacing: 2

              Text {
                width: parent.width
                text: String(groupCol.modelData.title ?? "")
                color: Ui.solid("accent")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
                font.bold: true
                maximumLineCount: 1
                elide: Text.ElideRight
                textFormat: Text.PlainText
              }
              Text {
                width: parent.width
                text: (groupCol.modelData.names ?? []).join(", ")
                color: Ui.tint("foreground_0", 0.85)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontM
                wrapMode: Text.Wrap
                textFormat: Text.PlainText
              }
            }
          }

          Text {
            visible: dialog.credits.length === 0
            width: parent.width
            text: "No credits listed"
            color: Ui.tint("foreground_1", 0.55)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            textFormat: Text.PlainText
          }
        }
      }
    }
  }
}
