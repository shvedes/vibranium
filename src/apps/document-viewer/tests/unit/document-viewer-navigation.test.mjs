#!/usr/bin/env node

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const QML = path.join(SHELL_DIR, '../src/apps/document-viewer/qml/DocumentViewer')
const Nav = loadLib(path.join(QML, 'DocumentViewerNavigation.js'))
const Geo = loadLib(path.join(QML, 'DocumentViewerGeometry.js'))
const Utils = loadLib(path.join(QML, 'DocumentViewerUtils.js'))

const sizes = [
  { width: 595, height: 842 },
  { width: 842, height: 595 },
  { width: 612, height: 792 }
]
const clamp = (v, lo, hi) => Math.max(lo, Math.min(hi, v))

suite('document-viewer-navigation', 'Document Viewer pure navigation geometry')

section('page display size')
eq('default page size is 612x792 at zoom 1',
  Nav.pageDisplaySize(9, [], 0, 1, Geo), { w: 612, h: 792 })
eq('page size honors document dimensions and zoom',
  Nav.pageDisplaySize(0, sizes, 0, 2, Geo), { w: 1190, h: 1684 })
eq('90-degree view rotation swaps dimensions',
  Nav.pageDisplaySize(0, sizes, 90, 1, Geo), { w: 842, h: 595 })
eq('zero zoom clamps to 1 instead of collapsing',
  Nav.pageDisplaySize(0, sizes, 0, 0, Geo), { w: 595, h: 842 })

section('layout rectangles')
const tops = [0, 900, 1700]
const lefts = [10, 10, 10]
eq('rectangle includes the 24 px slot gap',
  Nav.layoutRectForPage(0, tops, lefts, sizes, 0, 1, Geo),
  { x: 10, y: 0, w: 595, h: 866 })
eq('out-of-range page returns null',
  Nav.layoutRectForPage(7, tops, lefts, sizes, 0, 1, Geo), null)
eq('unsynced layout arrays return null',
  Nav.layoutRectForPage(0, null, lefts, sizes, 0, 1, Geo), null)

section('transition visual transform')
const target = { x: 20, y: 900, w: 600, h: 816 }
const origin = { x: 40, y: 800, w: 500, h: 700 }
eq('no transition keeps identity scale',
  Nav.visualTransform(target, null, 1, clamp),
  { x: 20, y: 900, sx: 1, sy: 1 })
eq('progress 0 matches the source slot with constant top margin',
  Nav.visualTransform(target, origin, 0, clamp),
  { x: 40, y: 800 + 12 * (1 - (700 - 24) / (816 - 24)), sx: 500 / 600, sy: (700 - 24) / (816 - 24) })
eq('progress 1 reaches the target slot exactly',
  Nav.visualTransform(target, origin, 1, clamp),
  { x: 20, y: 900, sx: 1, sy: 1 })
eq('progress is clamped to [0, 1]',
  Nav.visualTransform(target, origin, 5, clamp),
  Nav.visualTransform(target, origin, 1, clamp))

section('current page from scroll')
eq('unsynced tops return null',
  Nav.currentPageFromScroll([0], [0], 100, 300, 3, false, 0, sizes, 0, 1, Geo, clamp), null)
eq('viewport center selects the matching row',
  Nav.currentPageFromScroll(tops, lefts, 1000, 300, 3, false, 0, sizes, 0, 1, Geo, clamp), 1)
eq('single-page view ignores horizontal center',
  Nav.currentPageFromScroll([0, 900, 1700], [0, 620, 0], 100, 900, 3, false, 0, sizes, 0, 1, Geo, clamp), 0)
eq('two-page view picks the nearer column',
  Nav.currentPageFromScroll([0, 0, 900], [0, 620, 0], 100, 900, 3, true, 0, sizes, 0, 1, Geo, clamp), 1)
eq('two-page tie keeps the current page',
  Nav.currentPageFromScroll([0, 0, 900], [0, 620, 0], 100, 669.25, 3, true, 1, sizes, 0, 1, Geo, clamp), 1)
eq('two-page tie picks the first column when it is current',
  Nav.currentPageFromScroll([0, 0, 900], [0, 620, 0], 100, 669.25, 3, true, 0, sizes, 0, 1, Geo, clamp), 0)

section('visible pages')
eq('no document returns an empty list',
  Nav.visiblePagesAt([], sizes, 0, 400, 0, 0, 1, Geo), [])
eq('unsynced tops return null',
  Nav.visiblePagesAt([0], sizes, 0, 400, 3, 0, 1, Geo), null)
eq('small scroll keeps the pre-render window around visible pages',
  Nav.visiblePagesAt([0, 900, 1700], sizes, 0, 400, 3, 0, 1, Geo), [0, 1])
eq('scrolling keeps partially visible upper pages in the pre-render window',
  Nav.visiblePagesAt([0, 900, 1700, 2600], sizes, 1200, 400, 4, 0, 1, Geo), [0, 1, 2])
eq('view rotation narrows the upper pre-render window',
  Nav.visiblePagesAt([0, 900, 1700, 2600], sizes, 1200, 400, 4, 90, 1, Geo), [1, 2])

finish()
