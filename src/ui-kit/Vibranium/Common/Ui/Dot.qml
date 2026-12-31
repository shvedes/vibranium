pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// A small round dot. Self-contained shared primitive: no required
// properties, it renders immediately. Used as a little separator mark
// (e.g. between faint subtext segments) or any tiny indicator.
//
// Geometry is a `size`-px square with full rounding; `antialiasing` keeps
// the edge clean at any scale. `color` defaults to the shell's faint
// foreground ink; override it per call site. The caller owns placement
// (anchors / Row spacing) and any `visible`/`opacity` policy.
Rectangle {
  id: root

  // Dot diameter in pixels.
  property real size: 3

  implicitWidth: root.size
  implicitHeight: root.size
  width: root.size
  height: root.size
  radius: root.size / 2
  antialiasing: true
  // Dot ink. Default: faint foreground (same weight as faint subtext);
  // callers override `color` like any Rectangle.
  color: Ui.tint("foreground_1", 0.55)
}
