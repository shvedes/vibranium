pragma ComponentBehavior: Bound

import QtQuick
import qs.common

// Shared drag-reorder movement model for a column of uniform rows.
//
// A consumer owns its Repeater and the row delegate, because only the consumer
// knows what each row contains. This type owns the geometry: the dragged row's
// offset, the neighbours' animated displacement, the insertion index and the
// insertion line. The sidebar's disks and bookmarks and the bulk rename rule
// stack all use this one engine, so they settle the same way and no surface
// grows a private reorder animation.
//
// Pointer input comes from ReorderHandle, which finds its enclosing column and
// calls beginDrag/updateDrag/endDrag with scene coordinates. Inputs inside the
// row keep their own pointer handling; dragging cannot begin from them because
// only the handle forwards a gesture.
Item {
  id: column

  property var rows: []
  property int rowHeight: 30
  property int rowGap: 1
  readonly property int unit: rowHeight + rowGap
  // A row is collapsed (height 0, skipped by the layout) while the section's
  // removal/settle state says so.
  property var collapseCheck: null
  property real emptyHeight: 0
  // Optional ancestor scroller. When set, dragging near an edge scrolls it and
  // keeps the row under the pointer.
  property Flickable flickable: null
  // The sidebar draws its own line between sections; other consumers let the
  // shared one mark the insertion position.
  property bool showInsertionLine: false

  property int _from: -1
  property int _to: -1
  property real _offset: 0
  property real _pressOffset: 0
  property real _lastSceneY: 0
  property int _autoScrollStep: 0
  readonly property bool dragActive: column._from >= 0
  // The first populated frame is a direct layout, not a movement.
  property bool _heightSettled: false
  onRowsChanged: if (!column._heightSettled && column.rows.length > 0)
    Qt.callLater(function() { column._heightSettled = true })

  signal moved(int from, int to)

  width: parent ? parent.width : 0
  height: {
    let visible = 0
    for (let i = 0; i < column.rows.length; i++) {
      if (!column._collapsed(i)) visible++
    }
    return visible === 0 ? column.emptyHeight
      : visible * column.unit - column.rowGap
  }
  Behavior on height {
    enabled: MotionPolicy.enabled && column._heightSettled
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }

  function _collapsed(index) {
    const row = column.rows[index]
    if (row === undefined || row === null) return true
    return column.collapseCheck !== null
      && column.collapseCheck(row) === true
  }

  function _naturalY(index) {
    let y = 0
    for (let i = 0; i < index; i++) {
      if (!column._collapsed(i)) y += column.unit
    }
    return y
  }

  // The row's animated position: its natural slot plus the gap the dragged
  // row vacated (or the space the pending insertion opened).
  function _rowY(index) {
    const base = column._naturalY(index)
    if (column._from < 0) return base
    if (index === column._from) return base + column._offset
    if (column._from < column._to && index > column._from
        && index <= column._to) return base - column.unit
    if (column._from > column._to && index >= column._to
        && index < column._from) return base + column.unit
    return base
  }

  function _rowShiftAnimated(index) {
    return MotionPolicy.enabled && column._from >= 0
      && index !== column._from
  }

  // The dragged row may not leave the section: its own slot is the first and
  // the last boundary, so pulling past either end pins it there instead of
  // letting it travel into clipped space where it is no longer visible.
  function _clampOffset(from, offset) {
    const base = column._naturalY(from)
    const bottom = Math.max(base, column.height - column.rowHeight)
    return Math.max(-base, Math.min(bottom - base, offset))
  }

  function _drag(from, offset) {
    if (column.rows.length === 0) return
    if (column._from !== from) column._from = from
    column._offset = column._clampOffset(from, offset)
    column._to = Math.max(0, Math.min(column.rows.length - 1,
      Math.round(from + column._offset / column.unit)))
  }

  function _drop(from, offset) {
    if (column._from < 0) return
    column._drag(from, offset)
    const to = column._to
    column._cancel()
    if (to !== from) column.moved(from, to)
  }

  function _cancel() {
    column._from = -1
    column._to = -1
    column._offset = 0
    column._autoScrollStep = 0
  }

  // ReorderHandle's entry points. `sceneY` is the pointer position in scene
  // coordinates, which stays valid while the column or its flickable moves.
  function beginDrag(index, sceneY) {
    if (index < 0 || index >= column.rows.length || column._collapsed(index)) return
    column._from = index
    column._to = index
    column._offset = 0
    column._lastSceneY = sceneY
    const local = column.mapFromItem(null, 0, sceneY).y
    column._pressOffset = Math.max(0, Math.min(column.rowHeight,
      local - column._naturalY(index)))
    column.updateDrag(sceneY)
  }

  function updateDrag(sceneY) {
    if (column._from < 0) return
    column._lastSceneY = sceneY
    if (column.flickable !== null) {
      const local = column.flickable.mapFromItem(null, 0, sceneY).y
      const margin = Math.min(40, Math.max(12, column.flickable.height / 5))
      const maxY = Math.max(0, column.flickable.contentHeight - column.flickable.height)
      let step = 0
      if (local < margin && column.flickable.contentY > 0) step = -1
      else if (local > column.flickable.height - margin
               && column.flickable.contentY < maxY) step = 1
      column._autoScrollStep = step
    }
    const local = column.mapFromItem(null, 0, sceneY).y
    const desired = local - column._pressOffset
    column._drag(column._from, desired - column._naturalY(column._from))
  }

  function endDrag() {
    if (column._from < 0) return
    column._drop(column._from, column._offset)
  }

  function cancelDrag() {
    column._cancel()
  }

  Timer {
    interval: 16
    repeat: true
    running: column._from >= 0 && column._autoScrollStep !== 0
    onTriggered: {
      if (column.flickable === null || column._autoScrollStep === 0) {
        column._autoScrollStep = 0
        return
      }
      const maxY = Math.max(0, column.flickable.contentHeight - column.flickable.height)
      const next = Math.max(0, Math.min(maxY,
        column.flickable.contentY + column._autoScrollStep * 7))
      if (next === column.flickable.contentY) {
        column._autoScrollStep = 0
        return
      }
      column.flickable.contentY = next
      column.updateDrag(column._lastSceneY)
    }
  }

  Rectangle {
    objectName: "reorderInsertionLine"
    visible: column.showInsertionLine && column._from >= 0
    z: 20
    x: 0
    width: parent.width
    height: 2
    radius: 1
    color: Ui.solid("accent")
    y: (column._from < column._to
      ? column._naturalY(column._to) + column.rowHeight + column.rowGap / 2
      : column._naturalY(column._to) - column.rowGap / 2) - 1
    opacity: column._from >= 0 ? 1 : 0
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs }
    }
  }
}
