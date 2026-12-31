pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Dedicated drag handle for ReorderableColumn. The handle is the only pointer
// surface a reorder gesture starts from, so the row's inputs, dropdowns and
// checkboxes never initiate a drag.
Item {
  id: handle

  property int index: -1
  property bool enabled: true
  property color color: Ui.tint("foreground_1", 0.42)
  property string tipText: "Drag to reorder"
  // Explicit owning column. When null (the default) the ancestor walk in
  // _column finds the enclosing ReorderableColumn, as before.
  property ReorderableColumn column: null

  // Implicit only: a consumer may override width/height for its layout; the
  // glyph below centers itself either way.
  implicitWidth: 16
  implicitHeight: 26
  opacity: handle.enabled ? 1 : 0.35

  function _column() {
    if (handle.column !== null) return handle.column
    for (let node = handle.parent; node !== null && node !== undefined; node = node.parent) {
      if (typeof node.beginDrag === "function"
          && typeof node.updateDrag === "function"
          && typeof node.endDrag === "function")
        return node
    }
    return null
  }

  property var activeColumn: null

  Component.onDestruction: {
    // A handle destroyed mid-drag (its row went away) gets no release event,
    // so it must retire the gesture it owns rather than leave the column
    // stuck in dragActive.
    if (handle.activeColumn !== null)
      handle.activeColumn.cancelDrag()
    handle.activeColumn = null
  }

  // Six 2x2 dots in a 2-column grid, row-major: the same 3x2 glyph, spacing
  // and total 6x10 footprint as the nested Column/Row repeaters it replaced,
  // with one container and one repeater instead of three of each.
  Grid {
    anchors.centerIn: parent
    columns: 2
    spacing: 2
    Repeater {
      model: 6
      delegate: Rectangle {
        width: 2
        height: 2
        radius: 1
        color: handle.color
      }
    }
  }

  MouseArea {
    id: area

    anchors.fill: parent
    hoverEnabled: true
    preventStealing: true
    acceptedButtons: Qt.LeftButton
    cursorShape: area.pressed ? Qt.ClosedHandCursor : Qt.OpenHandCursor
    enabled: handle.enabled

    onPressed: {
      handle.activeColumn = handle._column()
      if (handle.activeColumn !== null)
        handle.activeColumn.beginDrag(handle.index,
          handle.mapToItem(null, mouse.x, mouse.y).y)
    }
    onPositionChanged: {
      if (handle.activeColumn !== null && area.pressed)
        handle.activeColumn.updateDrag(handle.mapToItem(null, mouse.x, mouse.y).y)
    }
    onReleased: {
      if (handle.activeColumn !== null)
        handle.activeColumn.endDrag()
      handle.activeColumn = null
    }
    onCanceled: {
      if (handle.activeColumn !== null)
        handle.activeColumn.cancelDrag()
      handle.activeColumn = null
    }
    onEnabledChanged: if (!area.enabled && handle.activeColumn !== null) {
      handle.activeColumn.cancelDrag()
      handle.activeColumn = null
    }
  }

  // The bubble exists only when there is a hint to show. A consumer that
  // keeps the handle for its gesture but supplies no text (a compact rule row)
  // then owns no tooltip at all: a bubble declared inside a row reparents
  // itself onto the window while that row is still being built, and on this Qt
  // build the row's next sibling never paints.
  Loader {
    id: tipLoader

    active: handle.tipText !== ""

    sourceComponent: Component {
      ToolTip {
        host: null
        anchorItem: handle
        text: handle.tipText
        side: "right"
        open: area.containsMouse && !area.pressed && handle.enabled
        suppressed: handle.activeColumn !== null
          && handle.activeColumn !== undefined
          && handle.activeColumn.dragActive === true
        maxWidth: 220
      }
    }
  }
}
