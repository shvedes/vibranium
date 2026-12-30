.pragma library

// Pure geometry shared by the File Manager and the File Picker: the
// zoom-derived row/grid metrics both surfaces size their rows, headers
// and cells from, the conventional List view's column flow, and the
// details-column width fallbacks. The caller measures text with its
// own FontMetrics (the widest name advance over a bounded sample) and
// passes the plain numbers in, so this file has no Qt imports and can
// be exercised without a window.
//
// The zoom step is the caller's already-clamped preference value
// (-3..6, clamped by each app's prefs store); these functions only
// guard a non-finite step to the zoom-0 reference, they never clamp,
// so a caller's displayed step always sizes exactly as passed.

// ------------------------------------------------------------- zoom metrics

function _step(zoom) {
  const value = Number(zoom)
  return Number.isFinite(value) ? value : 0
}

// Row/list label size: one step above the small UI font, floored so a
// zoomed-out list stays legible.
function viewFont(fontSize, zoom) {
  return Math.max(11, (Number(fontSize) || 0) + 1 + _step(zoom))
}

// List/details row pitch, and the details header height (the header is
// exactly one row tall in both surfaces). The File Manager's search
// results view overrides this with its own denser pitch; that policy
// stays in the File Manager.
function rowHeight(zoom) {
  return Math.max(24, 34 + _step(zoom) * 4)
}

// The square artwork slot at the head of a list/details row.
function rowIconSize(zoom) {
  return Math.max(14, 18 + _step(zoom) * 2)
}

// Icon-grid cell footprint.
function cellWidth(zoom) {
  return Math.max(84, 116 + _step(zoom) * 16)
}

function cellHeight(zoom) {
  return Math.max(96, 124 + _step(zoom) * 14)
}

// The artwork tile inside an icon cell, and its label metrics: the
// label font tracks the zoom step from the small UI font, and its
// line height is that size at the grid's 1.35 leading.
function artSize(zoom) {
  return Math.max(40, Math.min(96, 58 + _step(zoom) * 8))
}

function gridLabelFont(fontSize, zoom) {
  return Math.max(10, (Number(fontSize) || 0) + _step(zoom))
}

function gridLabelLineHeight(fontSize, zoom) {
  return Math.ceil(gridLabelFont(fontSize, zoom) * 1.35)
}

// Group section header typography and height follow the same zoom step as
// the file rows, so headers grow and shrink with the pane's file view zoom.
function groupHeaderFont(fontSize, zoom) {
  return Math.max(11, (Number(fontSize) || 0) + 1 + _step(zoom))
}

function groupHeaderHeight(fontSize, zoom) {
  return Math.max(28, groupHeaderFont(fontSize, zoom) + 16)
}

// Balanced top-to-bottom columns for a compact-list group chunk: rows are
// distributed as evenly as possible across the available columns.
function balancedRowsPerCol(count, columns) {
  const total = Math.max(0, Math.floor(Number(count) || 0))
  const cols = Math.max(1, Math.floor(Number(columns) || 1))
  return Math.max(1, Math.ceil(total / cols))
}

// ------------------------------------------------- details column fallbacks

// The width a details column starts at before either surface's
// persisted/resized width replaces it. Both surfaces share these
// starting widths; an unknown key keeps the generic column width.
function detailColumnWidth(key) {
  const fallback = { size: 84, type: 140, path: 220, modified: 150,
    git: 132, permissions: 110, octal: 74, owner: 110, group: 110, created: 150 }
  const width = fallback[String(key ?? "")]
  return width !== undefined ? width : 100
}

// A list column is sized from the longest name it shows: at least
// roughly eight characters (so an empty folder still has a usable
// column) and never more than the cap, which keeps one pathological
// name from pushing every other column off screen. `spacing` is the
// shell's small spacing token, passed in by the caller.
function columnWidth(widestAdvance, font, icon, spacing) {
  const widest = Math.max(Number(font) * 8, Number(widestAdvance) || 0)
  const pad = (Number(icon) || 0) + 3 * (Number(spacing) || 0)
  return Math.min(440, Math.max(190, Math.ceil(widest) + pad))
}

// Rows that fit in one top-to-bottom column of the flow.
function rowsPerColumn(height, rowHeight) {
  const h = Number(height) || 0
  const row = Number(rowHeight) || 0
  if (row <= 0) return 1
  return Math.max(1, Math.floor(h / row))
}

// The model index at a flow cell: columns fill top-to-bottom, so the
// index walks down a column before moving right.
function indexAt(col, row, rowsPerCol) {
  return col * rowsPerCol + row
}

function colOf(index, rowsPerCol) {
  if (rowsPerCol <= 0) return 0
  return Math.floor(index / rowsPerCol)
}

function rowOf(index, rowsPerCol) {
  if (rowsPerCol <= 0) return 0
  return index % rowsPerCol
}
