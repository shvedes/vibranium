pragma ComponentBehavior: Bound

import QtQuick
import qs.common

// Sidebar section headers and the settings section headers are the same
// label: small caps, bold, and deliberately quiet. The application picker's
// categories use this component too, so there is one heading pattern.
Item {
  id: sectionTitle
  objectName: "fileManagerSettingsSectionHeader"

  property string text: ""
  // Total air around the heading, split evenly above and below it. Surfaces
  // with denser neighbours keep the default; a long grouped list can ask for
  // more without changing every section in the shell.
  property int air: Ui.m
  width: parent ? parent.width : 0
  // Sections keep their air above and below the heading, while the
  // entries inside a section sit close together: the heading owns the
  // only gap.
  height: Math.max(1, sectionTitleLabel.implicitHeight) + air

  Text {
    id: sectionTitleLabel
    objectName: "fileManagerSettingsSectionTitle"
    anchors.left: parent.left
    anchors.verticalCenter: parent.verticalCenter
    text: sectionTitle.text
    color: Ui.solid("foreground_1")
    opacity: 0.6
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontS
    font.bold: true
    font.letterSpacing: 1.2
    textFormat: Text.PlainText
  }

  // The same section rule the media viewer puts after a shelf title:
  // the label ends where the hairline begins, and the line reaches the
  // right edge of the settings card.
  Divider {
    objectName: "fileManagerSettingsSectionRule"
    anchors.left: sectionTitleLabel.right
    anchors.right: parent.right
    anchors.leftMargin: Ui.s
    anchors.verticalCenter: sectionTitleLabel.verticalCenter
    color: Ui.tint("foreground_0", 0.14)
  }
}
