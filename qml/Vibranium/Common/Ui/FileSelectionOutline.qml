pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The selection outline of a file row, shared by the File Manager and the
// File Picker. A contiguous selection is one outline, not one box per row:
// the shared horizontal edges are omitted inside a run and painted only at
// the run's first and last row. An isolated row gets a single rounded
// border instead of four square-joined edges.
Item {
  id: root

  property bool selected: false
  // The neighbours above/below are part of the same selected run.
  property bool joinAbove: false
  property bool joinBelow: false

  readonly property bool isolated: root.selected && !root.joinAbove && !root.joinBelow

  anchors.fill: parent
  visible: root.selected

  Rectangle {
    visible: root.selected && !root.isolated
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    height: 1
    color: Ui.tint("accent", 0.5)
    opacity: root.joinAbove ? 0 : 1
  }
  Rectangle {
    visible: root.selected && !root.isolated
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    height: 1
    color: Ui.tint("accent", 0.5)
    opacity: root.joinBelow ? 0 : 1
  }
  Rectangle {
    visible: root.selected && !root.isolated
    anchors.left: parent.left
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    width: 1
    color: Ui.tint("accent", 0.5)
  }
  Rectangle {
    visible: root.selected && !root.isolated
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    width: 1
    color: Ui.tint("accent", 0.5)
  }
  Rectangle {
    visible: root.isolated
    anchors.fill: parent
    radius: RoundingPolicy.radius
    color: "transparent"
    border.width: 1
    border.color: Ui.tint("accent", 0.5)
  }
}
