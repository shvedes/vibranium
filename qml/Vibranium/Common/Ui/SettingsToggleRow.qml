pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// One plain toggle entry: title, optional muted subtext and the
// shared switch, sized together so a settings page reads as a
// list instead of a column of cards. The row is only as tall as
// two lines of type plus a small inset (one line without
// subtext), plus one more line while an error message shows
// under it.
//
// State is externalized exactly like the switch itself:
// `checkedValue` is read, never written here. A click emits
// toggled(requested); the owner writes the backing value and the
// binding follows — so an owner that refuses or defers the write
// (a backend settingsSet in flight, a validation error) leaves
// the switch showing the confirmed state, never the request.
// While `busy` the switch is inert; while not `actionable` it
// stays visible but inert, with `disabledTip` as its reason.
Rectangle {
  id: root

  property string title: ""
  property string subtext: ""
  // Optional substring of `subtext` shown red, for a warning inside an
  // otherwise muted row description.
  property string subtextWarning: ""
  property string subtextObjectName: ""
  property string toggleObjectName: ""
  property bool checkedValue: false
  property bool busy: false
  property bool actionable: true
  property string errorText: ""
  property string errorObjectName: ""
  property string disabledTip: ""
  property string tipSide: "bottom"
  property bool animationsEnabled: MotionPolicy.enabled

  signal toggled(bool checked)

  readonly property bool _live: root.enabled && root.actionable && !root.busy

  function _subtextText() {
    if (root.subtextWarning === "") return root.subtext
    const escape = function(value) {
      return String(value).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
    }
    const marked = "<font color=\"" + Ui.solid("red") + "\">"
      + escape(root.subtextWarning) + "</font>"
    if (root.subtext.indexOf(root.subtextWarning) < 0)
      return escape(root.subtext) + (root.subtext === "" ? "" : " ") + marked
    return root.subtext.split(root.subtextWarning).map(escape).join(marked)
  }

  width: parent ? parent.width : 0
  height: (root.subtext !== "" ? 34 : 24)
    + (root.errorText !== "" ? errorLabel.implicitHeight + 2 : 0)
  radius: RoundingPolicy.radius
  color: "transparent"

  Column {
    anchors.left: parent.left
    anchors.leftMargin: Ui.s
    anchors.right: toggleSwitch.left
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
      text: root._subtextText()
      color: Ui.tint("foreground_1", 0.55)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      elide: Text.ElideRight
      textFormat: root.subtextWarning === "" ? Text.PlainText : Text.StyledText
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

  Toggle {
    id: toggleSwitch

    objectName: root.toggleObjectName !== "" ? root.toggleObjectName : "settingsToggle"
    anchors.right: parent.right
    anchors.rightMargin: Ui.s
    anchors.verticalCenter: parent.verticalCenter
    checked: root.checkedValue
    enabled_: root._live
    animationsEnabled: root.animationsEnabled
    onToggled: checked => root.toggled(checked)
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
