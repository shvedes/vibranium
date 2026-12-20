pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Title + subtext on the left, a segmented choice (a row of the
// shared chips) on the right. `value` is the owner's confirmed
// selection, read-only here: clicking another chip emits
// chosen(requested) and the owner writes it back through the
// binding, so a deferred or refused write leaves the confirmed
// chip selected. `options` is a plain list of {value, label}.
// While `busy` (or not `actionable`) the chips are inert but stay
// visible, the confirmed one still painted; an error message
// shows under the row.
Rectangle {
  id: root

  property string title: ""
  property string subtext: ""
  property string subtextObjectName: ""
  property var options: []
  property string value: ""
  property string optionObjectNamePrefix: ""
  property bool busy: false
  property bool actionable: true
  property string errorText: ""
  property string errorObjectName: ""
  property string disabledTip: ""
  property string tipSide: "bottom"

  signal chosen(string value)

  readonly property bool _live: root.enabled && root.actionable && !root.busy

  width: parent ? parent.width : 0
  height: Math.max(root.subtext !== "" ? 34 : 24, chipsRow.implicitHeight)
    + (root.errorText !== "" ? errorLabel.implicitHeight + 2 : 0)
  radius: RoundingPolicy.radius
  color: "transparent"

  Column {
    anchors.left: parent.left
    anchors.leftMargin: Ui.s
    anchors.right: chipsRow.left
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

  Row {
    id: chipsRow

    anchors.right: parent.right
    anchors.rightMargin: Ui.s
    anchors.verticalCenter: parent.verticalCenter
    spacing: Ui.s

    Repeater {
      model: root.options

      delegate: Chip {
        required property var modelData

        readonly property string optionValue: String(root.valueOf(modelData))

        objectName: root.optionObjectNamePrefix + optionValue
        text: String(modelData.label ?? "")
        fontSize: Ui.fontS
        interactive: root._live
        enabled: root._live
        selected: root.value === optionValue
        onClicked: {
          if (optionValue !== "" && optionValue !== root.value)
            root.chosen(optionValue)
        }
      }
    }
  }

  function valueOf(option) {
    return option !== null && option !== undefined ? option.value ?? "" : ""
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
