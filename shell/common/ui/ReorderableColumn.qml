pragma ComponentBehavior: Bound

import QtQuick
import qs.common

// Shared drag-reorder movement model for a column of uniform rows.
//
// Two consumption paths share this one engine:
//
//   * Data-only (default, unchanged): the consumer owns its Repeater and row
//     delegate and binds each delegate's y to _rowY(index) with a Behavior
//     gated by _rowShiftAnimated(index). Only the consumer knows what each
//     row contains, so this type owns just the geometry: the dragged row's
//     offset, the neighbours' animated displacement, the insertion index and
//     the insertion line.
//   * Declarative: set rowContent to a Component. An internal Repeater then
//     creates one wrapper per row owning that same y binding and shift
//     Behavior, so the consumer declares only the row artwork. The wrapper
//     exposes rowIndex/rowData; a rowContent root declaring writable plain
//     properties of those names (or of index/modelData) receives them (they
//     are "required-ish": the Loader that instantiates rowContent cannot
//     supply `required` properties at creation, so they are assigned by
//     binding once loaded, and only when
//     the root declares them). The root should fill its parent (anchors.fill
//     or bind to parent width/height); its collapsed presentation stays its
//     own responsibility, exactly as with an external delegate, while
//     _collapsed/collapseCheck still drive the shared prefix geometry via
//     _rowY. In this path the shared insertion line shows while dragging
//     without also setting showInsertionLine.
//
// The sidebar's disks and bookmarks and the bulk rename rule stack all use
// this one engine, so they settle the same way and no surface grows a
// private reorder animation.
//
// Pointer input comes from ReorderHandle, which finds its enclosing column
// (or uses an explicitly assigned column) and calls
// beginDrag/updateDrag/endDrag with scene coordinates, or from a whole-row
// gesture (FileSidebarRow) forwarding the same scene-Y calls — both input
// paths drive the one public drag contract. Inputs inside the row keep
// their own pointer handling; dragging cannot begin from them because only
// the handle or the row's own reorder surface forwards a gesture.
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
  // The same flickable as var, for the duck-typed seatTo probe in
  // _stepAutoScroll: a shared List routes contentY through seatTo, a plain
  // Flickable takes the raw write (the ScrollBar target shape).
  readonly property var _flickableTarget: column.flickable
  // The sidebar draws its own line between sections; other consumers let the
  // shared one mark the insertion position. The declarative rowContent path
  // shows the shared line while dragging regardless of this flag.
  property bool showInsertionLine: false
  // Declarative delegate content (see the header). Null keeps the data-only
  // path exactly as before: no internal rows are created.
  property Component rowContent: null
  // Insertion-target dead zone, as a fraction of unit. The target index only
  // changes once the dragged row's relative position has crossed the
  // midpoint between the current and candidate slots by this fraction, so
  // hovering on a boundary cannot flicker the insertion line or the
  // neighbours' shift. Effective values are clamped to [0, 0.49].
  property real hysteresis: 0.25

  property int _from: -1
  property int _to: -1
  property real _offset: 0
  property real _pressOffset: 0
  property real _lastSceneY: 0
  property int _autoScrollStep: 0
  // How far into the edge margin the pointer sits, 0 at the margin boundary
  // to 1 at (or beyond) the viewport edge; scales the auto-scroll velocity.
  property real _autoScrollDepth: 0
  // Memoized natural-Y prefix sums: _naturalCache[i] is _naturalY(i). The
  // binding below rebuilds it only when its inputs change (rows, unit,
  // collapseCheck and whatever collapseCheck reads, or _naturalEpoch bumped
  // at drag end), never per _rowY call during a drag. _naturalY reads this
  // cache, so delegate bindings subscribe to the cache, not to a fresh loop.
  property int _naturalEpoch: 0
  property var _naturalCache: column._buildNaturalCache()
  readonly property bool dragActive: column._from >= 0
  // The first populated frame is a direct layout, not a movement.
  property bool _heightSettled: false
  onRowsChanged: if (!column._heightSettled && column.rows.length > 0)
    Qt.callLater(function() { column._heightSettled = true })

  signal moved(int from, int to)

  width: parent ? parent.width : 0
  // Derived from the memoized prefix sums: the last entry is the total
  // occupied height including the trailing gap slot of the last row.
  height: {
    const n = column.rows.length
    const cache = column._naturalCache
    if (n === 0 || !cache || cache.length === 0)
      return column.emptyHeight
    const total = cache[Math.min(n, cache.length - 1)]
    const visible = column.unit > 0 ? Math.round(total / column.unit) : 0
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

  // Builds the prefix sums behind _naturalCache. Reading _naturalEpoch here
  // is what lets _cancel() force a rebuild at drag end even when no other
  // input changed during the drag (e.g. collapse state flipped mid-drag).
  function _buildNaturalCache() {
    if (column._naturalEpoch < 0) return [0]
    const cache = [0]
    let y = 0
    for (let i = 0; i < column.rows.length; i++) {
      if (!column._collapsed(i)) y += column.unit
      cache.push(y)
    }
    return cache
  }

  function _naturalY(index) {
    if (index <= 0) return 0
    const cache = column._naturalCache
    if (!cache || cache.length === 0) return 0
    // Beyond the last row every further row is collapsed (undefined), so the
    // prefix sum stops at the total: clamp to the sentinel entry.
    return cache[Math.min(index, cache.length - 1)]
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

  // Declarative path only: the wrapper item for a row, carrying the slot
  // geometry (y from _rowY, height rowHeight), or null in the data-only
  // path or for an out-of-range index. Consumers hit-testing a row's slot
  // (the File Manager's bookmark drop target) read it here instead of
  // reaching into the internal Repeater.
  function rowWrapper(index) {
    return rowRepeater.itemAt(index)
  }

  // Supplies the declarative context to a loaded rowContent root: binds its
  // rowIndex/rowData to the wrapper's, so a reused delegate follows its row,
  // and likewise index/modelData when the root declares those Repeater-style
  // names instead. Only properties the root actually declares are bound.
  // Both arguments are untyped on purpose: the loaded root's type is the
  // consumer's, known only by duck-typing, the same shape as seatTo above.
  function _supplyRowContext(item, wrap) {
    if (item === null || item === undefined) return
    if (item.rowIndex !== undefined)
      item.rowIndex = Qt.binding(function() { return wrap.rowIndex })
    if (item.rowData !== undefined)
      item.rowData = Qt.binding(function() { return wrap.rowData })
    if (item.index !== undefined)
      item.index = Qt.binding(function() { return wrap.index })
    if (item.modelData !== undefined)
      item.modelData = Qt.binding(function() { return wrap.modelData })
  }

  // The dragged row may not leave the section: its own slot is the first and
  // the last boundary, so pulling past either end pins it there instead of
  // letting it travel into clipped space where it is no longer visible.
  function _clampOffset(from, offset) {
    const base = column._naturalY(from)
    const bottom = Math.max(base, column.height - column.rowHeight)
    return Math.max(-base, Math.min(bottom - base, offset))
  }

  // Sticky insertion target. The raw candidate is still the rounded relative
  // position, but it only replaces the current target once the relative
  // position has crossed the midpoint between current and candidate by the
  // hysteresis fraction of a unit (see the hysteresis property). The band is
  // symmetric: moving back requires crossing the same midpoint by the same
  // fraction in the other direction. Because _drop re-derives the target
  // through _drag with the same clamped offset that produced the displayed
  // target, the dropped index always equals the displayed insertion index.
  function _insertionTarget(from, offset) {
    const count = column.rows.length
    if (count === 0) return -1
    const origin = Math.max(0, Math.min(count - 1, from))
    if (column.unit <= 0) return origin
    const rel = from + offset / column.unit
    const candidate = Math.max(0, Math.min(count - 1, Math.round(rel)))
    let current = column._to
    if (current < 0 || current >= count) current = origin
    if (candidate === current) return current
    const h = Math.max(0, Math.min(0.49, Number(column.hysteresis) || 0))
    const direction = candidate > current ? 1 : -1
    const threshold = current + direction * (0.5 + h)
    if (direction > 0 ? rel >= threshold : rel <= threshold)
      return candidate
    return current
  }

  function _drag(from, offset) {
    if (column.rows.length === 0) return
    if (column._from !== from) {
      column._from = from
      column._to = from
    }
    column._offset = column._clampOffset(from, offset)
    column._to = column._insertionTarget(from, column._offset)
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
    column._autoScrollDepth = 0
    // Drag end is a cache invalidation edge: any collapse state that flipped
    // while dragging is picked up by the settled layout from here on.
    column._naturalEpoch++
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
      let depth = 0
      if (local < margin && column.flickable.contentY > 0) {
        step = -1
        depth = Math.max(0, Math.min(1, (margin - local) / margin))
      } else if (local > column.flickable.height - margin
                 && column.flickable.contentY < maxY) {
        step = 1
        depth = Math.max(0, Math.min(1,
          (local - (column.flickable.height - margin)) / margin))
      }
      column._autoScrollStep = step
      column._autoScrollDepth = depth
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

  // Auto-scroll velocity in px/s. The ceiling is Ui.slotVpx (1000 px/s at
  // the normal pace, divided by MotionPolicy.speedScale so Fast/Slow pace it
  // like every other Ui token). The floor preserves the previous fixed pace
  // at the shallowest edge entry: 7 px per 16 ms is 437.5 px/s at normal
  // pace, i.e. 0.4375 of slotVpx. Depth between the margin boundary and the
  // viewport edge interpolates linearly between floor and ceiling.
  function _autoScrollVelocity() {
    const maxV = Ui.slotVpx
    const minV = maxV * 0.4375
    const depth = Math.max(0, Math.min(1, column._autoScrollDepth))
    return column._autoScrollStep * (minV + (maxV - minV) * depth)
  }

  // One frame of edge auto-scroll. dtSeconds is the frame clock's elapsed
  // time, so the travelled distance is refresh-rate independent; a missing
  // or non-positive reading falls back to one 60 Hz frame, and the delta is
  // clamped to 1/30 s so a stalled frame cannot jump the view. The write
  // goes through seatTo when the flickable offers one (a shared List owns
  // its contentY that way); a plain Flickable takes the clamped raw write.
  // If the landed position did not move, the seat refused the step (its own
  // clamp is tighter) and stepping stops instead of spinning.
  function _stepAutoScroll(dtSeconds) {
    if (column.flickable === null || column._autoScrollStep === 0) {
      column._autoScrollStep = 0
      column._autoScrollDepth = 0
      return
    }
    let dt = Number(dtSeconds)
    if (!(dt > 0) || !isFinite(dt)) dt = 1 / 60
    dt = Math.min(dt, 1 / 30)
    const f = column._flickableTarget
    const maxY = Math.max(0, f.contentHeight - f.height)
    const before = f.contentY
    const next = Math.max(0, Math.min(maxY,
      before + column._autoScrollVelocity() * dt))
    if (next === before) {
      column._autoScrollStep = 0
      column._autoScrollDepth = 0
      return
    }
    if (typeof f.seatTo === "function")
      f.seatTo(next, false, "reorder-auto-scroll")
    else
      f.contentY = next
    if (f.contentY === before) {
      column._autoScrollStep = 0
      column._autoScrollDepth = 0
      return
    }
    column.updateDrag(column._lastSceneY)
  }

  FrameAnimation {
    id: autoScrollAnim

    running: column.dragActive && column._autoScrollStep !== 0
      && column.flickable !== null
    onTriggered: column._stepAutoScroll(autoScrollAnim.frameTime)
  }

  // Declarative path: one wrapper per row, present only when rowContent is
  // set (an empty model otherwise, so the data-only path creates nothing).
  // The wrapper owns the same y binding and shift Behavior an external
  // delegate writes today, both through _rowY/_rowShiftAnimated and thus
  // through the shared _collapsed prefix geometry.
  Repeater {
    id: rowRepeater

    model: column.rowContent !== null ? column.rows : []

    delegate: Item {
      id: rowWrap

      required property int index
      required property var modelData
      readonly property int rowIndex: index
      readonly property var rowData: modelData

      objectName: "reorderRow" + index
      x: 0
      width: column.width
      height: column.rowHeight
      y: column._rowY(index)
      // The dragged row travels over its neighbours; the insertion line
      // (z 20) still marks the target above everything.
      z: column._from === index ? 10 : 0
      Behavior on y {
        enabled: column._rowShiftAnimated(rowWrap.index)
        NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
      }

      Loader {
        id: rowLoader

        anchors.fill: parent
        sourceComponent: column.rowContent
        onLoaded: column._supplyRowContext(rowLoader.item, rowWrap)
      }
    }
  }

  // Single shared insertion line, styled as the consumer copies it replaced:
  // 2 px accent bar, radius 1, sitting in the gap on the target side of the
  // target row. Visible while dragging when showInsertionLine is set, or in
  // the declarative rowContent path (which owns no line of its own).
  Rectangle {
    objectName: "reorderInsertionLine"
    visible: column.dragActive
      && (column.showInsertionLine || column.rowContent !== null)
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
