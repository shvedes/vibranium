pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Title + subtext on the left, the shared text field on the
// right: a path field (with an optional folder-picker button)
// or a number field (with an optional unit suffix and the
// field's own wheel step). `value` is the owner's confirmed
// text, bound through the field's guarded bridge, so the field
// shows the confirmed value until the owner writes a new one
// back — never an optimistic echo of a refused write.
//
// Commits ride the field's own edges: Enter (accepted) or
// leaving the field after an edit emits committed(text) exactly
// once. Escape reverts the editing text to the confirmed value
// and releases focus (unless `revertOnEscape` is off, for owners
// whose field keeps the typed text). While `busy` or not
// `actionable` the field is inert; a validation message shows
// under the row, and resetToConfirmed restores the editing
// text from `value` after a refused write whose confirmed value
// did not change (so no binding edge would push it back).
//
// Set `longestValue` on a bounded field (for example the largest
// number it accepts) and the field sizes itself to those glyphs
// plus its unit suffix and any clear affordance. Leave it empty
// for free-form fields and set `fieldWidth` instead.
Rectangle {
  id: root

  property string title: ""
  property string subtext: ""
  property string subtextObjectName: ""
  // The confirmed text; owners bind their normalized projection.
  property string value: ""
  property string placeholder: ""
  property string unit: ""
  property string leadingIcon: ""
  property bool clearable: true
  property bool picker: false
  property string pickerObjectName: ""
  property string pickerTip: "Choose folder"
  property string fieldObjectName: ""
  // Widest text the field can hold. When non-empty, the field sizes
  // itself from this sample, the unit suffix, and any clear control.
  property string longestValue: ""
  property real fieldWidth: 180
  property int fieldHeight: 26
  property int fontSize: Ui.fontS
  property color fieldColor: Ui.solid("background_0")
  property bool wheelAdjustable: false
  property bool revertOnEscape: true
  property bool busy: false
  property bool actionable: true
  property string errorText: ""
  property string errorObjectName: ""
  property string disabledTip: ""
  property string tipSide: "bottom"

  signal committed(string text)
  signal edited(string text)
  signal escaped()
  signal stepped(int direction)
  signal pickRequested()

  readonly property bool _live: root.enabled && root.actionable && !root.busy
  readonly property var field: fieldItem
  readonly property alias input: fieldItem.input

  property bool _dirty: false

  readonly property int basePadding: fieldItem.basePadding
  readonly property real trailingInset: fieldItem.trailingInset
  readonly property real _fitWidth: Math.ceil(
    fieldItem.leadInset
      + valueMetrics.advanceWidth(root.longestValue)
      + Math.max(root.basePadding, root.trailingInset,
        root.clearable ? 16 + Ui.s : 0)
      + 2)

  function grabFocus() { fieldItem.grabFocus() }
  function releaseFocus() { fieldItem.releaseFocus() }

  function resetToConfirmed() {
    root._dirty = false
    if (fieldItem.input.text !== root.value)
      fieldItem.input.text = root.value
  }

  function _commit() {
    if (!root._dirty) return
    root._dirty = false
    root.committed(String(fieldItem.input.text ?? ""))
  }

  width: parent ? parent.width : 0
  height: (root.subtext !== "" ? 34 : 24)
    + (root.errorText !== "" ? errorLabel.implicitHeight + 2 : 0)
  radius: RoundingPolicy.radius
  color: "transparent"

  FontMetrics {
    id: valueMetrics

    font.family: Ui.fontFamily
    font.pixelSize: root.fontSize
  }

  Column {
    anchors.left: parent.left
    anchors.leftMargin: Ui.s
    anchors.right: fieldItem.left
    anchors.rightMargin: Ui.s
    anchors.verticalCenter: parent.verticalCenter
    spacing: 0

    Text {
      width: parent.width
      text: root.title
      color: Ui.solid("foreground_0")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontM
      elide: Text.ElideRight
      textFormat: Text.PlainText
    }
    Text {
      objectName: root.subtextObjectName
      width: parent.width
      visible: text !== ""
      text: root.subtext
      color: Ui.tint("foreground_1", 0.55)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      elide: Text.ElideRight
      textFormat: Text.PlainText
    }
    Text {
      id: errorLabel

      objectName: root.errorObjectName
      width: parent.width
      visible: text !== ""
      text: root.errorText
      color: Ui.solid("red")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      elide: Text.ElideRight
      textFormat: Text.PlainText
    }
  }

  InputField {
    id: fieldItem

    objectName: root.fieldObjectName !== "" ? root.fieldObjectName : "settingsField"
    anchors.right: root.picker ? pickerButton.left : parent.right
    anchors.rightMargin: root.picker ? Ui.s / 2 : Ui.s
    anchors.verticalCenter: parent.verticalCenter
    width: root.longestValue !== "" ? root._fitWidth : root.fieldWidth
    height: root.fieldHeight
    fontSize: root.fontSize
    leadingIcon: root.leadingIcon
    clearable: root.clearable
    trailingInset: root.unit !== "" ? unitLabel.implicitWidth + Ui.s * 2 : 0
    fieldColor: root.fieldColor
    placeholder: root.placeholder
    enabled: root._live
    value: root.value

    Text {
      id: unitLabel

      anchors.right: parent.right
      anchors.rightMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      visible: root.unit !== ""
      text: root.unit
      color: Ui.tint("foreground_1", 0.6)
      font.pixelSize: fieldItem.fontSize
      font.family: Ui.fontFamily
      textFormat: Text.PlainText
    }

    wheelAdjustable: root.wheelAdjustable && root._live
    onWheelStepped: direction => root.stepped(direction)
    onEdited: text => {
      root._dirty = true
      root.edited(text)
    }
    onAccepted: root._commit()
    onEscaped: {
      if (root.revertOnEscape) root.resetToConfirmed()
      else root._dirty = false
      fieldItem.releaseFocus()
      root.escaped()
    }
    onFocusedChanged: {
      if (!fieldItem.focused && root._dirty) root._commit()
    }
  }

  IconButton {
    id: pickerButton

    objectName: root.pickerObjectName
    visible: root.picker
    anchors.right: parent.right
    anchors.rightMargin: Ui.s
    anchors.verticalCenter: parent.verticalCenter
    enabled: root._live
    name: "file-folder"
    slotSize: fieldItem.height
    iconSize: 16
    flat: true
    borderKey: "foreground_1"
    tipText: root.pickerTip
    onClicked: root.pickRequested()
  }

  HoverHandler {
    id: rowHover

    enabled: root.disabledTip !== ""
    cursorShape: root._live ? Qt.ArrowCursor : Qt.ForbiddenCursor
  }

  Loader {
    active: root.disabledTip !== ""

    sourceComponent: Component {
      ToolTip {
        anchorItem: root
        text: root.disabledTip
        side: root.tipSide
        open: rowHover.hovered && !root._live
      }
    }
  }
}
