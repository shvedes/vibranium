pragma ComponentBehavior: Bound

import QtQuick
import qs.common

// Shared checkbox: 14px box, corners follow RoundingPolicy, accent fill
// with centered checkmark. No internal MouseArea; parent handles toggle
// (delegate rowArea or header row). Visual only - hover and cursor
// affordances are the parent's business.
//
// An inert box is the whole contract, and the table's two placements
// disagree about who owns the click: the package delegate paints this box
// above the row's own click surface, the header paints its click surface
// above the box. A self-toggling control serves only the first of those.
// Measured with synthesized input on both orders, a native CheckBox in the
// delegate's position takes the click and leaves the row at zero clicks,
// and the same click in the header's position reaches the header area and
// never reaches the control. The size policy, the accent fill, the
// checkmark and the border tint stay here for the reason the interaction
// does.
//
// The pointer contract above is unchanged: there is still no MouseArea
// here and the parent still owns the click.
//
// Checked state is a fade, not a swap. One progress value drives the fill,
// the border tint and the checkmark together, so an interrupted toggle
// (rapid clicks, a model refresh, disabled motion) always lands on the value
// the application actually holds. The property starts at its checked value,
// so construction paints the correct state without an entrance animation.
Rectangle {
  id: root

  property bool checked: false
  // Optional size override for non-list contexts; 0 means 14px default.
  property real size: 0
  readonly property real boxSize: root.size > 0 ? root.size : 14

  // 0 unchecked, 1 checked. A Behavior rather than a parallel animation
  // because the binding is the authority: every change retargets from the
  // value currently on screen, and the disabled policy snaps it in one tick.
  property real reveal: root.checked ? 1 : 0
  Behavior on reveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  readonly property color _accent: Ui.solid("accent")
  readonly property color _idleBorder: Ui.tint("foreground_1", 0.45)
  // Color.mix drops alpha, so the two border tones are blended channel by
  // channel here to keep the idle tint's 0.45 weight through the fade.
  readonly property color _border: {
    const idle = root._idleBorder
    const accent = root._accent
    const t = Math.max(0, Math.min(1, root.reveal))
    return Qt.rgba(idle.r + (accent.r - idle.r) * t,
                   idle.g + (accent.g - idle.g) * t,
                   idle.b + (accent.b - idle.b) * t,
                   idle.a + (accent.a - idle.a) * t)
  }

  implicitWidth: root.boxSize
  implicitHeight: root.boxSize
  width: root.boxSize
  height: root.boxSize
  radius: RoundingPolicy.radius
  // The accent fill and the border share the reveal progress, so an
  // interrupted toggle never leaves the box half-filled with the wrong
  // border. Alpha zero is visually transparent, exactly as before.
  color: Qt.rgba(root._accent.r, root._accent.g, root._accent.b, root.reveal)
  border.width: 1
  border.color: root._border

  Text {
    visible: root.reveal > 0.001
    anchors.centerIn: parent
    text: "\u2713"
    color: Ui.solid("background_0")
    font.pixelSize: Ui.fontL
    font.bold: true
    opacity: root.reveal
    textFormat: Text.PlainText
  }
}
