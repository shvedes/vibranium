#!/usr/bin/env node
// Suite: the shared List-view column-flow geometry.
//
// FileListLayout.js is pure: the column width clamp (measured from the
// widest name advance) and the top-to-bottom flow index mapping are
// asserted directly, so List hit-testing, rubber-band selection and
// keyboard strides agree on one index arithmetic.

import path from 'node:path'
import { loadLib } from '../../../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, group, eq, finish, SHELL_DIR } from '../../../../../../../tests/shell/lib/assert.mjs'

const L = loadLib(path.join(SHELL_DIR, '../src/ui-kit/Vibranium/Common/Ui/FileListLayout.js'))

suite('file-list-layout', 'one column width and flow mapping for both file surfaces')

section('the column width follows the widest name, clamped')
group('an empty folder keeps the eight-character floor', () => {
  eq('floor width', L.columnWidth(0, 13, 18, 8), 190)
})
group('a short widest name', () => {
  eq('measured width', L.columnWidth(120, 13, 18, 8), 190)
})
group('a long widest name', () => {
  eq('widest plus icon and padding', L.columnWidth(300, 13, 18, 8), 342)
})
group('a pathological name hits the cap', () => {
  eq('capped width', L.columnWidth(900, 13, 18, 8), 440)
})
group('zoom grows the icon share', () => {
  eq('larger icon, wider column', L.columnWidth(300, 17, 30, 8), 354)
})

section('the flow mapping walks down before right')
group('rows per column', () => {
  eq('exact fit', L.rowsPerColumn(340, 34), 10)
  eq('partial row does not count', L.rowsPerColumn(339, 34), 9)
  eq('at least one', L.rowsPerColumn(10, 34), 1)
  eq('zero height still one', L.rowsPerColumn(0, 34), 1)
})
group('index and cell coordinates agree', () => {
  eq('first cell', L.indexAt(0, 0, 10), 0)
  eq('down one', L.indexAt(0, 1, 10), 1)
  eq('next column top', L.indexAt(1, 0, 10), 10)
  eq('col of', L.colOf(23, 10), 2)
  eq('row of', L.rowOf(23, 10), 3)
  eq('round trip', L.indexAt(L.colOf(23, 10), L.rowOf(23, 10), 10), 23)
})

section('the zoom-derived row metrics follow the File Manager formulas')
group('view font is one step above the small font, floored at 11', () => {
  eq('zoom 0', L.viewFont(13, 0), 14)
  eq('zoomed out floor', L.viewFont(13, -3), 11)
  eq('zoomed in', L.viewFont(13, 6), 20)
})
group('row pitch and icon size', () => {
  eq('row height at zoom 0', L.rowHeight(0), 34)
  eq('row height floor', L.rowHeight(-3), 24)
  eq('row height zoomed in', L.rowHeight(6), 58)
  eq('icon at zoom 0', L.rowIconSize(0), 18)
  eq('icon floor', L.rowIconSize(-3), 14)
  eq('icon zoomed in', L.rowIconSize(6), 30)
})
group('icon grid cells', () => {
  eq('cell width at zoom 0', L.cellWidth(0), 116)
  eq('cell width floor', L.cellWidth(-3), 84)
  eq('cell width zoomed in', L.cellWidth(6), 212)
  eq('cell height at zoom 0', L.cellHeight(0), 124)
  eq('cell height floor', L.cellHeight(-3), 96)
  eq('cell height zoomed in', L.cellHeight(6), 208)
})
group('grid artwork and label metrics', () => {
  eq('art at zoom 0', L.artSize(0), 58)
  eq('art floor', L.artSize(-3), 40)
  eq('art cap', L.artSize(6), 96)
  eq('label font at zoom 0', L.gridLabelFont(13, 0), 13)
  eq('label font floor', L.gridLabelFont(13, -4), 10)
  eq('label line height', L.gridLabelLineHeight(13, 0), 18)
  eq('label line height zoomed in', L.gridLabelLineHeight(13, 6), 26)
})
group('a non-finite zoom step reads as the zoom-0 reference', () => {
  eq('row height', L.rowHeight(NaN), 34)
  eq('cell width', L.cellWidth(undefined), 116)
})

section('group header metrics scale with the view zoom')
group('header font follows the row font zoom curve', () => {
  eq('zoom floor', L.groupHeaderFont(11, -3), 11)
  eq('zoom 0', L.groupHeaderFont(11, 0), 12)
  eq('zoom 6', L.groupHeaderFont(11, 6), 18)
  eq('non-finite zoom reads as 0', L.groupHeaderFont(11, NaN), 12)
})
group('header height stays above the font and grows with zoom', () => {
  eq('minimum height', L.groupHeaderHeight(11, -3), 28)
  eq('zoom 0 height', L.groupHeaderHeight(11, 0), 28)
  eq('zoom 6 height', L.groupHeaderHeight(11, 6), 34)
  eq('balanced rows per column', L.balancedRowsPerCol(10, 3), 4)
  eq('empty chunk still one row', L.balancedRowsPerCol(0, 3), 1)
})

section('the details column fallbacks are the shared starting widths')
group('every column', () => {
  eq('size', L.detailColumnWidth('size'), 84)
  eq('type', L.detailColumnWidth('type'), 140)
  eq('path', L.detailColumnWidth('path'), 220)
  eq('modified', L.detailColumnWidth('modified'), 150)
  eq('permissions', L.detailColumnWidth('permissions'), 110)
  eq('octal', L.detailColumnWidth('octal'), 74)
  eq('owner', L.detailColumnWidth('owner'), 110)
  eq('group', L.detailColumnWidth('group'), 110)
  eq('created', L.detailColumnWidth('created'), 150)
  eq('unknown keeps the generic width', L.detailColumnWidth('name'), 100)
})

finish()
