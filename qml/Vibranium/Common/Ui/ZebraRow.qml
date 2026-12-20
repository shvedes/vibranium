pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Selectable list row with Finder-style zebra striping: the shared row
// behind table-like lists (SystemUpdates packages, weather suggestions,
// weather forecast days).
//
// Library idiom, square and click-only unless opted in: even rows carry
// a faint band, the keyboard cursor renders a stronger accent band, and
// an opt-in hover wash exists for rows that are themselves the control
// (pickers, suggestion lists). Hover never overrides the selected band.
// Consumers that hand-roll the band Rectangle plus a fill
// MouseArea should use this instead.
//
// NOTE on translucency: all three bands are translucent tints selected
// by a ternary. This was render-probed offscreen (opaque black card
// behind the rows): faint zebra, subtle selected blue, invisible odd
// rows - all correct. A capture over a TRANSPARENT background flattens
// translucent fills to opaque, so a probe that reports solid bands is
// measuring the capture, not the paint. Do not "fix" the ternary on the
// strength of a transparent-background capture.
Item {
  id: root

  // Zero-based position; even rows carry the faint band. Required: a
  // row that does not say where it sits cannot be striped, and a default
  // of even would paint an odd row's band on it invisibly wrong instead
  // of failing at construction. Every production instantiation passes
  // its delegate index.
  required property int rowIndex
  // Keyboard cursor / active row highlight.
  property bool selected: false
  // Faint band color for even rows.
  property color bandColor: Ui.tint("foreground_1", 0.05)
  // Cursor band color for the selected row.
  property color selectedColor: Ui.tint("accent", 0.22)
  // Click surface. False for decorative rows (skeletons, forecast days)
  // that only want the band.
  property bool interactive: true
  // Pointer cursor on hover (click affordance for fully-clickable rows).
  // Off by default: checkbox tables keep the arrow and signal clicks
  // through their controls instead.
  property bool hoverCursor: false
  // Hover highlight for interactive rows. Off by default: checkbox tables
  // stay click-only per the table contract. Opt in where the row itself
  // is the control (pickers, suggestion lists).
  property bool hoverable: false
  property color hoverColor: Ui.tint("foreground_1", 0.10)
  readonly property bool hovered: root.enabled && root.hoverable
    && hoverArea.containsMouse
  // Disabled dimming uses Item's own `enabled` (default true) rather
  // than a redeclared property: redeclaring it would shadow
  // QQuickItem's own, while the inherited property is the one a call
  // site sets anyway (`enabled: false`) and it already silences the
  // row's input subtree. No consumer sets opacity on a ZebraRow, so
  // the dimming multiplies the paint colours rather than root opacity,
  // which a consumer remains free to use. At the default every existing
  // row paints and answers exactly as before.
  // The band the current state selects, before the disabled dimming:
  // at the default enabled:true this is the colour itself, untouched.
  readonly property color _paintColor: root.selected ? root.selectedColor
    : (root.hovered ? root.hoverColor
      : (root.rowIndex % 2 === 0 ? root.bandColor : "transparent"))

  signal clicked(mouse: var)

  Rectangle {
    anchors.fill: parent
    color: root.enabled ? root._paintColor
      : Qt.alpha(root._paintColor, root._paintColor.a * Ui.disabledOpacity)
  }

  MouseArea {
    id: hoverArea
    anchors.fill: parent
    visible: root.interactive && root.enabled
    hoverEnabled: root.hoverable || root.hoverCursor
    cursorShape: root.hoverCursor ? Qt.PointingHandCursor : Qt.ArrowCursor
    onClicked: mouse => root.clicked(mouse)
  }
}
