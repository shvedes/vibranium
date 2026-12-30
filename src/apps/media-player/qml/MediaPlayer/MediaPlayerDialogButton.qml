pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Shared button for the viewer's welcome actions and in-window prompts.
// The holder supplies the motion policy switch (`animOn`); all button state,
// hover, icon cycling and accessible identity live here so both surfaces
// animate and paint from one rule.
Rectangle {
  id: root

  property bool animOn: true
  property string label: ""
  // Optional leading glyph from the shipped icon set. The welcome actions
  // use it to say what each one opens; the prompts leave it empty and stay
  // the plain text buttons they were. `iconCycle` is the welcome Open
  // button's slidefade: the same fade/travel primitive the launcher uses
  // for its badge strip, on a shorter slot.
  property string icon: ""
  property var iconCycle: []
  property int _iconIndex: 0
  readonly property string _shownIcon: root.iconCycle.length > 0
    ? root.iconCycle[root._iconIndex % root.iconCycle.length] : root.icon
  property bool primary: false
  property bool danger: false

  signal clicked()

  implicitWidth: Math.max(96, dbRow.implicitWidth + 28)
  implicitHeight: 34
  radius: RoundingPolicy.radius
  opacity: root.enabled ? 1 : Ui.disabledOpacity
  Behavior on opacity {
    enabled: root.animOn
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }
  color: !root.enabled ? Ui.tint("foreground_0", 0.05)
    : root.danger
      ? (dbMa.pressed ? Ui.tint("red", 0.30)
        : (dbMa.containsMouse ? Ui.tint("red", 0.22) : Ui.tint("red", 0.14)))
      : root.primary
        ? (dbMa.pressed ? Ui.tint("accent", 0.34)
          : (dbMa.containsMouse ? Ui.tint("accent", 0.28) : Ui.tint("accent", 0.18)))
        : (dbMa.pressed ? Ui.tint("foreground_0", 0.14)
          : (dbMa.containsMouse ? Ui.tint("foreground_0", 0.10) : "transparent"))
  border.width: 1
  border.color: !root.enabled ? Ui.tint("foreground_0", 0.10)
    : root.danger ? Ui.tint("red", 0.75)
    : root.primary ? Ui.tint("accent", 0.75)
    : Ui.tint("foreground_0", 0.18)

  Behavior on color {
    enabled: root.animOn
    ColorAnimation { duration: Ui.fastMs }
  }

  Timer {
    interval: 1800
    repeat: true
    running: root.iconCycle.length > 1 && root.visible && root.animOn
    onTriggered: root._iconIndex = (root._iconIndex + 1) % root.iconCycle.length
  }

  Row {
    id: dbRow

    anchors.centerIn: parent
    spacing: 7

    // Cycling glyphs use the shared double-buffered slidefade, so the old
    // icon finishes painting while the new one is staged. The single-glyph
    // path below stays the direct SVG load the other dialogs rely on.
    Item {
      anchors.verticalCenter: parent.verticalCenter
      visible: root.iconCycle.length > 1
      width: visible ? 15 : 0
      height: 15

      CrossfadeIcon {
        anchors.centerIn: parent
        name: root._shownIcon
        size: 15
        colorKey: root.danger ? "red" : root.primary ? "accent" : "foreground_0"
        slideX: 5
        durationMs: Ui.fastMs
        animate: root.animOn
        directionFor: glyph => glyph === root.iconCycle[0] ? -1 : 1
      }
    }

    // The shared Icon (theme-aware) rather than a direct asset path:
    // glyph names are theme names here, and several (file-folder)
    // have no shipped file behind them any more.
    Icon {
      anchors.verticalCenter: parent.verticalCenter
      visible: root.icon !== "" && root.iconCycle.length <= 1
      name: root.icon
      size: 15
      colorKey: root.danger ? "red" : root.primary ? "accent" : "foreground_0"
    }

    Text {
      id: dbText

      anchors.verticalCenter: parent.verticalCenter
      text: root.label
      color: root.danger ? Ui.solid("red")
        : root.primary ? Ui.solid("accent") : Ui.solid("foreground_0")
      font.pixelSize: Ui.fontM
      font.family: Ui.fontFamily
      font.weight: root.primary || root.danger ? Font.DemiBold : Font.Normal
    }
  }

  MouseArea {
    id: dbMa

    anchors.fill: parent
    enabled: root.enabled
    hoverEnabled: root.enabled
    cursorShape: Qt.ArrowCursor
    onClicked: root.clicked()
  }

  Accessible.role: Accessible.Button
  Accessible.name: root.label
}
