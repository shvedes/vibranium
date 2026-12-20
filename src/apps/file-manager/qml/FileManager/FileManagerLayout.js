.pragma library

.import "../Vibranium/Common/Ui/FileListLayout.js" as FileListLayout

// One source for the File Manager's icon-grid geometry. The view and the
// window's minimum width both read these values, so the minimum is derived
// from the cells the grid actually lays out instead of a guessed constant.
// The cell formulas themselves are the shared zoom metrics in
// FileListLayout (the picker sizes its grid from the same functions).
//
// Reference geometry: Icons View at zoom 0 uses a 116px cell and the
// grid insets 8px on each side. Seven columns therefore need
// 7 * 116 + 2 * 8 = 828 logical pixels.
const REFERENCE_ZOOM = 0
const MINIMUM_COLUMNS = 7

function cellWidth(zoom) {
  return FileListLayout.cellWidth(zoom)
}

function cellHeight(zoom) {
  return FileListLayout.cellHeight(zoom)
}

function minimumWindowWidth(horizontalInset) {
  const inset = Number(horizontalInset)
  const side = Number.isFinite(inset) && inset > 0 ? inset : 0
  return Math.ceil(MINIMUM_COLUMNS * cellWidth(REFERENCE_ZOOM) + 2 * side)
}
