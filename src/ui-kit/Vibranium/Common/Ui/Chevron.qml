pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0

// Disclosure affordance: two round-capped bars meeting at 45 degrees.
// Rotated Rectangles instead of a painted Canvas - vector AA renders the
// tip cleanly, with no pixel-grid snapping to fight.
//
// Extracted from two byte-identical inline `component Chevron` copies
// (menu Entry, the volume island), each of which had been ported from the
// previous one by hand. Geometry is fixed here so a retune lands on both
// at once.
Item {
  id: root

  // "right" | "left" | "up" | "down"
  property string direction: "right"
  property color color: VbContext.theme.color("foreground_1")
  // Stroke width in pixels.
  property real thickness: 1.5

  readonly property real halfH: root.height * 0.25
  readonly property real legL: root.halfH * Math.SQRT2

  readonly property real _spin: ({
    "right": 0,
    "down": 90,
    "left": 180,
    "up": 270
  })[root.direction] ?? 0

  rotation: root._spin
  width: 16
  height: 16

  // A direction change spins the chevron instead of snapping, so opening and
  // closing reads as one motion with the slot it discloses. The initial
  // binding is not animated; only later direction changes are.
  Behavior on rotation {
    enabled: MotionPolicy.enabled
    NumberAnimation {
      duration: Ui.fastMs
      easing.type: Easing.OutCubic
    }
  }

  // Tone changes (idle foreground to accent and back) cross-fade rather than
  // flipping on one frame. Both bars read root.color, so one behavior covers
  // the whole glyph.
  Behavior on color {
    enabled: MotionPolicy.enabled
    ColorAnimation {
      duration: Ui.fastMs
      easing.type: Easing.OutCubic
    }
  }

  Rectangle {
    width: root.legL
    height: root.thickness
    radius: root.thickness / 2
    antialiasing: true
    color: root.color
    rotation: 45
    x: root.width / 2 - root.legL / 2
    y: root.height / 2 - root.halfH / 2 - root.thickness / 2
  }

  Rectangle {
    width: root.legL
    height: root.thickness
    radius: root.thickness / 2
    antialiasing: true
    color: root.color
    rotation: -45
    x: root.width / 2 - root.legL / 2
    y: root.height / 2 + root.halfH / 2 - root.thickness / 2
  }
}
