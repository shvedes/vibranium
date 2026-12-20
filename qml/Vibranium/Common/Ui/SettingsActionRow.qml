pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Title, an optional muted value beside it (a cache size in
// parentheses, say) and the shared Button at the right. The
// button's own state model paints the danger variant; `busy`
// makes it inert while its action runs (the owner swaps the
// label to a progress wording). An error message shows under
// the row. Height is the file manager's action-row slot: 32px.
Rectangle {
  id: root

  property string title: ""
  property string valueText: ""
  property string valueObjectName: ""
  property string buttonLabel: ""
  property string buttonObjectName: ""
  property string buttonVariant: "outline"
  property bool danger: false
  property bool busy: false
  property bool actionable: true
  property string errorText: ""
  property string errorObjectName: ""
  property string disabledTip: ""
  property bool animationsEnabled: MotionPolicy.enabled

  signal activated()

  readonly property bool _live: root.enabled && root.actionable && !root.busy

  width: parent ? parent.width : 0
  height: 32 + (root.errorText !== "" ? errorLabel.implicitHeight + 2 : 0)
  radius: RoundingPolicy.radius
  color: "transparent"

  Row {
    anchors.left: parent.left
    anchors.leftMargin: Ui.s
    anchors.right: actionButton.left
    anchors.rightMargin: Ui.s
    anchors.verticalCenter: parent.verticalCenter
    spacing: Ui.s / 2
    clip: true

    Text {
      anchors.verticalCenter: parent.verticalCenter
      text: root.title
      color: Ui.solid("foreground_0")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontM
      textFormat: Text.PlainText
    }
    Text {
      objectName: root.valueObjectName
      anchors.verticalCenter: parent.verticalCenter
      visible: text !== ""
      text: root.valueText
      color: Ui.solid("foreground_1")
      opacity: 0.55
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontM
      textFormat: Text.PlainText
    }
  }

  Button {
    id: actionButton

    objectName: root.buttonObjectName
    anchors.right: parent.right
    anchors.rightMargin: Ui.s
    anchors.verticalCenter: parent.verticalCenter
    height: 28
    label: root.buttonLabel
    variant: root.buttonVariant
    danger: root.danger
    enabled: root.enabled
    actionable: root._live
    disabledTip: root.disabledTip
    animationsEnabled: root.animationsEnabled
    onClicked: root.activated()
  }

  Text {
    id: errorLabel

    objectName: root.errorObjectName
    anchors.left: parent.left
    anchors.leftMargin: Ui.s
    anchors.right: parent.right
    anchors.rightMargin: Ui.s
    anchors.bottom: parent.bottom
    visible: text !== ""
    text: root.errorText
    color: Ui.solid("red")
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontXs
    elide: Text.ElideRight
    textFormat: Text.PlainText
  }
}
