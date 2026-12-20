pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// A settings section heading: small caps, bold, deliberately
// quiet, with a hairline rule running from the label to the
// card's right edge. This is the file manager's settings heading,
// shared so every settings surface reads the same way.
//
// `air` is the total air around the heading, split evenly above
// and below it; entries inside a section sit close together, the
// heading owns the only gap. A long grouped list (diagnostics)
// can ask for more air without changing every other section.
Item {
  id: root

  property string text: ""
  property int air: Ui.m
  property string labelObjectName: "settingsSectionTitle"
  property string ruleObjectName: "settingsSectionRule"

  width: parent ? parent.width : 0
  height: Math.max(1, label.implicitHeight) + root.air

  Text {
    id: label

    objectName: root.labelObjectName
    anchors.left: parent.left
    anchors.verticalCenter: parent.verticalCenter
    text: root.text
    color: Ui.solid("foreground_1")
    opacity: 0.6
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontS
    font.bold: true
    font.letterSpacing: 1.2
    textFormat: Text.PlainText
  }

  Divider {
    objectName: root.ruleObjectName
    anchors.left: label.right
    anchors.right: parent.right
    anchors.leftMargin: Ui.s
    anchors.verticalCenter: label.verticalCenter
    color: Ui.tint("foreground_0", 0.14)
  }
}
