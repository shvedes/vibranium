#!/usr/bin/env node
// Suite: src/apps/file-manager/qml/FileManager/FileManagerSidebarLayout.js -
// sidebar width clamping and the bookmark drag insertion line.
//
// Both functions are pure: the resize handle clamps the live width to the
// same band the persisted preference uses, and the bookmark drop cue resolves
// a pointer in scene coordinates to a row index and a section-local line y
// without reading back the binding it drives.

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import {
  suite, section, group, eq, is, finish, SHELL_DIR,
} from '../../../../../tests/shell/lib/assert.mjs'

const SL = loadLib(path.join(SHELL_DIR, '../src/apps/file-manager/qml/FileManager/FileManagerSidebarLayout.js'))

suite('file-manager-sidebar-layout', 'FileManagerSidebarLayout - sidebar width clamp and bookmark drop cue')

section('clampSidebarWidth - resize band')
group('values inside the band pass through', () => {
  eq('default width', SL.clampSidebarWidth(202), 202)
  eq('lower bound', SL.clampSidebarWidth(140), 140)
  eq('upper bound', SL.clampSidebarWidth(360), 360)
  eq('fractional width', SL.clampSidebarWidth(202.5), 202.5)
})

group('values outside the band are clamped', () => {
  eq('too narrow', SL.clampSidebarWidth(20), 140)
  eq('too wide', SL.clampSidebarWidth(900), 360)
  eq('negative', SL.clampSidebarWidth(-50), 140)
  eq('zero', SL.clampSidebarWidth(0), 140)
})

group('malformed input falls back to the lower bound', () => {
  eq('NaN', SL.clampSidebarWidth(NaN), 140)
  eq('undefined', SL.clampSidebarWidth(undefined), 140)
  eq('null', SL.clampSidebarWidth(null), 140)
  eq('numeric string', SL.clampSidebarWidth('250'), 250)
  eq('non-numeric string', SL.clampSidebarWidth('bad'), 140)
})

section('bookmarkDrop - pointer to insertion line')
const sectionRect = { x: 0, y: 60, width: 200, height: 140 }
const columnRect = { x: 0, y: 84, width: 200, height: 116 }
const headerHeight = 24
const rows = [
  { y: 0, height: 30 },
  { y: 31, height: 30 },
  { y: 62, height: 30 },
]

group('outside the section clears the cue', () => {
  eq('left of the section',
    SL.bookmarkDrop(sectionRect, columnRect, headerHeight, 3, rows, { x: -10, y: 100 }),
    { inside: false, index: -1, lineY: -1 })
  eq('right of the section',
    SL.bookmarkDrop(sectionRect, columnRect, headerHeight, 3, rows, { x: 210, y: 100 }),
    { inside: false, index: -1, lineY: -1 })
  eq('above the section',
    SL.bookmarkDrop(sectionRect, columnRect, headerHeight, 3, rows, { x: 20, y: 50 }),
    { inside: false, index: -1, lineY: -1 })
  eq('below the section',
    SL.bookmarkDrop(sectionRect, columnRect, headerHeight, 3, rows, { x: 20, y: 210 }),
    { inside: false, index: -1, lineY: -1 })
})

group('the line lands on the row boundary the pointer picks', () => {
  eq('above the first row midpoint clamps to the heading',
    SL.bookmarkDrop(sectionRect, columnRect, headerHeight, 3, rows, { x: 20, y: 90 }),
    { inside: true, index: 0, lineY: 24 })
  eq('below the first row midpoint',
    SL.bookmarkDrop(sectionRect, columnRect, headerHeight, 3, rows, { x: 20, y: 115 }),
    { inside: true, index: 1, lineY: 54 })
  eq('below the second row midpoint',
    SL.bookmarkDrop(sectionRect, columnRect, headerHeight, 3, rows, { x: 20, y: 145 }),
    { inside: true, index: 2, lineY: 85 })
  eq('below the last row midpoint appends at the section floor',
    SL.bookmarkDrop(sectionRect, columnRect, headerHeight, 3, rows, { x: 20, y: 190 }),
    { inside: true, index: 3, lineY: 138 })
})

group('empty and partial rows', () => {
  eq('no bookmarks puts the line under the heading',
    SL.bookmarkDrop(sectionRect, columnRect, headerHeight, 0, [], { x: 20, y: 110 }),
    { inside: true, index: 0, lineY: 24 })
  eq('null delegate holes are skipped',
    SL.bookmarkDrop(sectionRect, columnRect, headerHeight, 2, [null, rows[1]], { x: 20, y: 100 }),
    { inside: true, index: 1, lineY: 54 })
  eq('row count larger than instantiated delegates appends',
    SL.bookmarkDrop(sectionRect, columnRect, headerHeight, 4, rows, { x: 20, y: 195 }),
    { inside: true, index: 4, lineY: 138 })
})

group('clamping and resilience', () => {
  eq('line never leaves the section',
    SL.bookmarkDrop(sectionRect, columnRect, headerHeight, 3,
      [{ y: 0, height: 30 }, { y: 500, height: 30 }, { y: 1000, height: 30 }],
      { x: 20, y: 100 }),
    { inside: true, index: 1, lineY: 138 })
  eq('null section',
    SL.bookmarkDrop(null, columnRect, headerHeight, 3, rows, { x: 20, y: 100 }),
    { inside: false, index: -1, lineY: -1 })
  eq('null column',
    SL.bookmarkDrop(sectionRect, null, headerHeight, 3, rows, { x: 20, y: 100 }),
    { inside: false, index: -1, lineY: -1 })
  eq('null point',
    SL.bookmarkDrop(sectionRect, columnRect, headerHeight, 3, rows, null),
    { inside: false, index: -1, lineY: -1 })
  eq('malformed row rects and header',
    SL.bookmarkDrop(sectionRect, columnRect, 'bad', 2, [{}, null], { x: 20, y: 100 }),
    { inside: true, index: 2, lineY: 115 })
})

group('the result is a fresh plain record', () => {
  const out = SL.bookmarkDrop(sectionRect, columnRect, headerHeight, 3, rows, { x: 20, y: 100 })
  eq('prototype is plain', Object.getPrototypeOf(out), Object.prototype)
  is('new object on every call',
    SL.bookmarkDrop(sectionRect, columnRect, headerHeight, 3, rows, { x: 20, y: 100 }) !== out,
    v => v === true)
})

finish()
