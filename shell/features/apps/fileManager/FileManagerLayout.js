.pragma library

// One source for the File Manager's icon-grid geometry. The view and the
// window's minimum width both read these values, so the minimum is derived
// from the cells the grid actually lays out instead of a guessed constant.
//
// Reference geometry: Icons View at zoom 0 uses a 116px cell (the cell in
// FileManagerWindow adds 16px per zoom step) and the grid insets 8px on each
// side. Seven columns therefore need 7 * 116 + 2 * 8 = 828 logical pixels.
const REFERENCE_ZOOM = 0
const MINIMUM_COLUMNS = 7
const MINIMUM_CELL_WIDTH = 84
const CELL_BASE_WIDTH = 116

function cellWidth(zoom) {
  const value = Number(zoom)
  const step = Number.isFinite(value) ? value : 0
  return Math.max(MINIMUM_CELL_WIDTH, CELL_BASE_WIDTH + step * 16)
}

function cellHeight(zoom) {
  const value = Number(zoom)
  const step = Number.isFinite(value) ? value : 0
  return Math.max(96, 124 + step * 14)
}

function minimumWindowWidth(horizontalInset) {
  const inset = Number(horizontalInset)
  const side = Number.isFinite(inset) && inset > 0 ? inset : 0
  return Math.ceil(MINIMUM_COLUMNS * cellWidth(REFERENCE_ZOOM) + 2 * side)
}
