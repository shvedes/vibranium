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
  // Optional status shown next to the heading after a dot (for example a
  // drive health state). Hovering it explains the state through a tooltip.
  property string statusText: ""
  property color statusColor: Ui.solid("foreground_1")
  property string statusObjectName: "settingsSectionStatus"
  property string statusTooltip: ""
  property string statusToolTipObjectName: "settingsSectionStatusTip"
  // Optional trailing control (for example a Refresh button), right-aligned
  // across the heading rule. The rule runs between the label and the control.
  property Component trailingComponent: null
  readonly property real titleHeight: Math.max(1, label.implicitHeight)

  width: parent ? parent.width : 0
  height: Math.max(root.titleHeight, trailingLoader.height) + root.air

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

  Text {
    id: statusSeparator

    anchors.left: label.right
    anchors.leftMargin: Ui.s
    anchors.verticalCenter: label.verticalCenter
    visible: statusLabel.visible
    text: "·"
    color: Ui.tint("foreground_1", 0.45)
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontS
    font.bold: true
    textFormat: Text.PlainText
  }

  Text {
    id: statusLabel

    objectName: root.statusObjectName
    anchors.left: statusSeparator.right
    anchors.leftMargin: Ui.s / 2
    anchors.verticalCenter: label.verticalCenter
    visible: root.statusText !== ""
    text: root.statusText
    color: root.statusColor
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontS
    font.bold: true
    textFormat: Text.PlainText

    HoverHandler { id: statusHover }
  }

  Loader {
    active: root.statusText !== "" && root.statusTooltip !== ""

    sourceComponent: Component {
      ToolTip {
        objectName: root.statusToolTipObjectName
        anchorItem: statusLabel
        text: root.statusTooltip
        open: statusHover.hovered
        side: "top"
        maxWidth: 300
      }
    }
  }

  Loader {
    id: trailingLoader

    anchors.right: parent.right
    anchors.verticalCenter: parent.verticalCenter
    active: root.trailingComponent !== null
    sourceComponent: root.trailingComponent
    visible: active
  }

  Divider {
    objectName: root.ruleObjectName
    anchors.left: statusLabel.visible ? statusLabel.right : label.right
    anchors.right: trailingLoader.active && trailingLoader.item
      ? trailingLoader.left : parent.right
    anchors.leftMargin: Ui.s
    anchors.rightMargin: trailingLoader.active && trailingLoader.item ? Ui.s : 0
    anchors.verticalCenter: label.verticalCenter
    color: Ui.tint("foreground_0", 0.14)
  }
}
