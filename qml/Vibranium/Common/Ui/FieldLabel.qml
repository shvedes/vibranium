pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// A field heading with an optional explanation.
//
// The label names the control below it; `help` adds the shared info glyph and
// its ToolTip, so a configuration option explains itself in place instead of
// growing a second row of copy inside the form. The tooltip is the one shared
// ToolTip type: same chrome, hover delay, placement and motion as every other
// hint in the shell.
//
// A field that is not applicable passes `muted` and reads as disabled without
// losing its explanation: the glyph stays interactive so the reason is still
// available.
Item {
  id: root

  property string text: ""
  property string help: ""
  property bool muted: false
  // Suppress the help bubble while a popup owned by the labelled control
  // is expanded (the shared ToolTip contract).
  property bool helpSuppressed: false
  // Name reported by the glyph, so a probe can find one heading in a form
  // without depending on its position or its text.
  property string helpObjectName: "fieldHelp"
  readonly property alias labelItem: labelText
  readonly property alias helpItem: helpIcon

  implicitHeight: Math.max(labelText.implicitHeight, helpIcon.height)
  height: implicitHeight

  Text {
    id: labelText

    anchors.left: parent.left
    // Yields to the explanation glyph when one is present, so a long heading
    // elides instead of painting under it.
    width: Math.min(implicitWidth, Math.max(0, parent.width
      - (root.help !== "" ? helpIcon.width + Ui.s : 0)))
    anchors.verticalCenter: parent.verticalCenter
    elide: Text.ElideRight
    text: root.text
    color: root.muted ? Ui.tint("foreground_1", 0.3) : Ui.tint("foreground_1", 0.62)
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontXs
    font.weight: Font.Medium
    textFormat: Text.PlainText
  }

  Icon {
    id: helpIcon

    objectName: root.helpObjectName
    anchors.left: labelText.right
    anchors.leftMargin: Ui.s
    anchors.verticalCenter: labelText.verticalCenter
    visible: root.help !== ""
    name: "info"
    size: 12
    colorKey: "foreground_1"
    opacity: 0.55
  }

  MouseArea {
    id: helpArea

    anchors.fill: helpIcon
    anchors.margins: -4
    enabled: root.help !== ""
    hoverEnabled: true
    acceptedButtons: Qt.NoButton
  }

  // Only a field with an explanation owns a bubble. A compact field with no
  // help (the Bulk Rename rule slots) therefore instantiates no tooltip at all:
  // a bubble declared inside a row reparents itself onto the window while that
  // row is still being built, and on this Qt build the row's next sibling then
  // never paints.
  Loader {
    active: root.help !== ""

    sourceComponent: Component {
      ToolTip {
        objectName: root.helpObjectName + "Tip"
        anchorItem: helpIcon
        text: root.help
        open: helpArea.containsMouse
        suppressed: root.helpSuppressed
        side: "bottom"
        maxWidth: 300
      }
    }
  }
}
