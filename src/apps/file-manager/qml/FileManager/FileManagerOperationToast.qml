pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

Card {
  id: toastCard
  property string namePrefix: "fileManagerToast"
  property bool active: false
  property bool busy: false
  property bool failed: false
  property bool cancelled: false
  property bool showProgress: false
  property real completion: -1
  property string glyph: ""
  property string message: ""
  // A title may carry an accented target (the archive name), so only the
  // caller that builds that markup opts in; every other label stays plain.
  property bool richMessage: false
  property string stats: ""
  property string summary: ""
  property bool showAction: false
  property bool actionEnabled: true
  property string actionIcon: "xmark"
  property string actionTip: "Cancel operation"
  property real maxWidth: 0
  // Short labels must not shrink the card until the stats and summary have
  // nowhere to go. The viewport cap still wins in a narrow window.
  readonly property real minWidth: 390

  readonly property alias hovered: toastHover.hovered
  signal actionRequested()

  objectName: toastCard.namePrefix
  // A card is created with its entry already active, so the first binding
  // would jump straight to 1 and skip the entry fade. One event-loop turn
  // later the Glide animates it in like every later card.
  property bool _booted: false
  property real progress: toastCard.active && toastCard._booted ? 1 : 0
  Component.onCompleted: Qt.callLater(function() { toastCard._booted = true })
  // Visibility follows the entry, not the fade value: a card created for a
  // settled notice must be found on its first frame even while its opacity
  // is still climbing from zero.
  visible: toastCard.active || progress > 0.001
  opacity: progress
  captureInput: false
  // The card grows to the viewport bound, but never below the readable floor.
  // Height is already the column's implicit height below.
  readonly property real contentWidth: Math.max(
    toastLabel.implicitWidth
      + (toastSpinner.visible ? toastSpinner.width + toastRow.spacing : 0)
      + (toastGlyph.visible ? toastGlyph.width + toastRow.spacing : 0)
      + (toastPercent.visible ? toastPercent.implicitWidth + toastRow.spacing : 0)
      + (toastCancel.visible ? toastCancel.width + toastRow.spacing : 0),
    toastStats.visible ? toastStats.implicitWidth : 0)
  width: Math.min(maxWidth, Math.max(minWidth, contentWidth + 2 * Ui.outerPad))
  height: toastColumn.implicitHeight + 2 * Ui.outerPad
  border.color: toastCard.failed ? Ui.tint("red", 0.7)
    : toastCard.busy ? Ui.tint("accent", 0.55) : Ui.solid("background_3")

  Behavior on progress {
    enabled: MotionPolicy.enabled
    Glide {}
  }
  transform: Translate { y: 12 * (1 - toastCard.progress) }

  HoverHandler {
    id: toastHover
    objectName: toastCard.namePrefix + "Hover"
    // A card that hides under the pointer receives no hover leave, so a flag
    // left set would pause the deadline of the next card that appears on the
    // same pixels. A disabled handler drops its hover state, so gating on the
    // card's own visibility clears it on the way out.
    enabled: toastCard.visible
  }

  Column {
    id: toastColumn

    anchors.horizontalCenter: parent.horizontalCenter
    anchors.verticalCenter: parent.verticalCenter
    width: Math.max(0, parent.width - 2 * Ui.outerPad)
    spacing: 7

    Row {
      id: toastRow

      width: parent.width
      spacing: 8
      BusySpinner {
        id: toastSpinner
        objectName: toastCard.namePrefix + "Spinner"
        visible: toastCard.busy
        running: toastCard.busy
        width: visible ? 16 : 0
        height: 16
        anchors.verticalCenter: parent.verticalCenter
        size: 16
        colorKey: toastCard.failed ? "red" : "accent"
      }
      Icon {
        id: toastGlyph

        visible: !toastCard.busy && toastCard.glyph !== ""
        width: visible ? 16 : 0
        height: 16
        anchors.verticalCenter: parent.verticalCenter
        size: 16
        name: toastCard.glyph
        colorKey: toastCard.failed ? "red" : "foreground_1"
      }
      Text {
        id: toastLabel

        width: Math.max(0, parent.width - (toastGlyph.visible
          ? toastGlyph.width + toastRow.spacing : 0)
          - (toastSpinner.visible ? toastSpinner.width + toastRow.spacing : 0)
          - (toastPercent.visible ? toastPercent.width + toastRow.spacing : 0)
          - (toastCancel.visible ? toastCancel.width + toastRow.spacing : 0))
        anchors.verticalCenter: parent.verticalCenter
        text: toastCard.message
        color: toastCard.failed ? Ui.solid("red") : Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideMiddle
        textFormat: toastCard.richMessage ? Text.StyledText : Text.PlainText
      }
      Text {
        id: toastPercent

        visible: toastCard.showProgress && toastCard.completion >= 0
        anchors.verticalCenter: parent.verticalCenter
        text: Math.round(Math.max(0, toastCard.completion) * 100) + "%"
        color: Ui.tint("foreground_1", 0.6)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        textFormat: Text.PlainText
      }
      IconButton {
        id: toastCancel
        objectName: toastCard.namePrefix + "Cancel"
        visible: toastCard.showAction
        width: visible ? 22 : 0
        anchors.verticalCenter: parent.verticalCenter
        name: toastCard.actionIcon
        hoverColorKey: "red"
        slotSize: 22
        iconSize: 11
        flat: true
        takesFocus: false
        enabled: toastCard.actionEnabled
        tipText: toastCard.actionTip
        tipSide: "top"
        onClicked: toastCard.actionRequested()
      }
    }

    ProgressBar {
      objectName: toastCard.namePrefix + "Progress"
      width: parent.width
      height: 7
      visible: toastCard.showProgress
      value: Math.max(0, toastCard.completion) * 100
      indeterminate: toastCard.busy && toastCard.completion < 0
      dimWhenEmpty: false
      animationsEnabled: MotionPolicy.enabled
      glideMs: Ui.normalMs
      fillColor: toastCard.failed ? Ui.solid("red") : Ui.solid("accent")
    }

    Text {
      id: toastStats
      objectName: toastCard.namePrefix + "Stats"
      width: parent.width
      visible: toastCard.stats !== ""
      text: toastCard.stats
      color: Ui.tint("foreground_1", 0.55)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      elide: Text.ElideRight
      textFormat: Text.StyledText
    }

    Text {
      objectName: toastCard.namePrefix + "Summary"
      width: parent.width
      visible: toastCard.summary !== ""
      text: toastCard.summary
      color: toastCard.cancelled ? Ui.tint("foreground_1", 0.6)
        : toastCard.failed ? Ui.solid("red") : Ui.tint("foreground_1", 0.55)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      wrapMode: Text.WordWrap
      textFormat: Text.StyledText
    }
  }
}
