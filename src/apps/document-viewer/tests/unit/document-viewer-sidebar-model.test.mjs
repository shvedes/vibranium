#!/usr/bin/env node

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const QML = path.join(SHELL_DIR, '../src/apps/document-viewer/qml/DocumentViewer')
const Model = loadLib(path.join(QML, 'DocumentViewerSidebarModel.js'))
const Geo = loadLib(path.join(QML, 'DocumentViewerGeometry.js'))

const sizes = [
  { width: 595, height: 842 },
  { width: 842, height: 595 }
]

suite('document-viewer-sidebar-model', 'Document Viewer pure sidebar rules')

section('focus span')
eq('single page view highlights one row',
  Model.focusSpan(3, 10, false), { start: 3, count: 1 })
eq('two page view highlights the containing spread',
  Model.focusSpan(3, 10, true), { start: 2, count: 2 })
eq('last page of an even document still pairs with its predecessor',
  Model.focusSpan(9, 10, true), { start: 8, count: 2 })
eq('odd document gives the last page a single row',
  Model.focusSpan(8, 9, true), { start: 8, count: 1 })
eq('negative current page clamps to zero',
  Model.focusSpan(-2, 10, true), { start: 0, count: 2 })
eq('focus membership uses the whole span',
  [Model.isFocusPage(2, { start: 2, count: 2 }),
    Model.isFocusPage(3, { start: 2, count: 2 }),
    Model.isFocusPage(4, { start: 2, count: 2 })], [true, true, false])

section('wheel scrolling')
const wheel = (px, ag) => ({ pixelDelta: { y: px }, angleDelta: { y: ag } })
eq('zero wheel does not scroll', Model.wheelDelta(wheel(0, 0)), 0)
eq('pixel delta wins over angle delta',
  Model.wheelDelta(wheel(10, 120)), 96)
eq('angle delta scales to pixels',
  Model.wheelDelta(wheel(0, 120)), 684)
const list = { contentHeight: 1000, height: 200, contentY: 100 }
eq('wheel scrolls towards the delta and clamps at bounds',
  Model.scrollStep(list, wheel(10, 0), false, null, 0, null),
  { from: 100, to: 4 })
eq('running animation continues from its pending target',
  Model.scrollStep(list, wheel(10, 0), true, list, 400, list),
  { from: 100, to: 304 })
eq('wheel at the top bound yields no step',
  Model.scrollStep({ contentHeight: 1000, height: 200, contentY: 0 },
    wheel(10, 0), false, null, 0, null), null)
eq('wheel clamps to the bottom bound',
  Model.scrollStep({ contentHeight: 1000, height: 200, contentY: 800 },
    wheel(10, 0), false, null, 0, null), { from: 800, to: 704 })
eq('null list yields no step',
  Model.scrollStep(null, wheel(10, 0), false, null, 0, null), null)

section('drag row hit testing')
eq('empty list returns -1', Model.rowAtGlobalY(0, 94, 0, 50, 100), -1)
eq('global y maps to the row under the pointer',
  Model.rowAtGlobalY(10, 94, 188, 50, 50 + 94 + 10), 3)
eq('row index clamps to the list bounds',
  Model.rowAtGlobalY(10, 94, 0, 50, 5000), 9)

section('thumbnail preview geometry')
eq('portrait page fits the height of a 64x70 box',
  Model.previewGeometry(sizes, 0, 0, Geo, 64, 70),
  { w: 70 * (595 / 842), h: 70 })
eq('landscape page fits the width of a 64x70 box',
  Model.previewGeometry(sizes, 1, 0, Geo, 64, 70),
  { w: 64, h: 64 / (842 / 595) })
eq('90-degree view rotation swaps the preview aspect',
  Model.previewGeometry(sizes, 0, 90, Geo, 64, 70),
  { w: 64, h: 64 / (842 / 595) })
eq('out-of-range page falls back to default paper aspect',
  Model.previewGeometry(sizes, 9, 0, Geo, 64, 70),
  { w: 70 * (595 / 842), h: 70 })

section('form field presentation')
eq('named widget uses its name', Model.fieldLabel({ name: "Given", type: "text" }), "Given")
eq('unnamed widget falls back to its type',
  Model.fieldLabel({ name: "", type: "checkbox" }), "Unnamed checkbox")
eq('read-only widget reports its state',
  Model.fieldSummary({ readonly: true, type: "text" }), "Read-only · text")
eq('checked widget reports checked',
  Model.fieldSummary({ checked: true, type: "checkbox" }), "Checked")
eq('filled widget shows its value',
  Model.fieldSummary({ value: "Ada", type: "text" }), "Ada")
eq('empty widget falls back to its type',
  Model.fieldSummary({ value: "", type: "text" }), "text")

section('search status')
eq('null window has no status', Model.searchStatus(null), "")
const win = {
  searching: false, searchMatches: [], searchTruncated: false,
  activeMatch: -1, searchCount: 0, searchQuery: ""
}
eq('empty query invites search', Model.searchStatus(win), "Search this document")
win.searchQuery = "  "
eq('whitespace query invites search', Model.searchStatus(win), "Search this document")
win.searchQuery = "fitz"
eq('unmatched query reports no matches', Model.searchStatus(win), "No matches")
win.searching = true
eq('in-flight search reports searching', Model.searchStatus(win), "Searching")
win.searching = false
win.searchMatches = [1, 2]
win.searchCount = 14
win.searchTruncated = true
win.activeMatch = 2
eq('truncated matches show active index', Model.searchStatus(win), "14+ matches · 3")

finish()
