#!/usr/bin/env node
// Suite: src/apps/file-manager/qml/FileManager/FileManagerDragDrop.js -
// pure File Manager drag/drop geometry, destination validity and URI payload.
//
// The QML window and FileManagerDragRouting.qml own all live drag state; these
// helpers resolve rects, pane ownership, folder destinations and native drag
// payloads without touching a QML object other than coordinate mapping.

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, group, eq, is, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const DD = loadLib(path.join(SHELL_DIR,
  '../src/apps/file-manager/qml/FileManager/FileManagerDragDrop.js'))

const normalize = (v) => String(v ?? '').replace(/\/+$/, '')
const parentPath = (v) => {
  const clean = normalize(v)
  const idx = clean.lastIndexOf('/')
  return idx <= 0 ? '/' : clean.slice(0, idx)
}
const nestsInOpts = { nestsIn: (p, f) => DD.pathNestsIn(p, f, normalize), parentPath }

suite('file-manager-drag-drop', 'FileManagerDragDrop - pure drag/drop routing rules')

section('pointInRect and contentRect')
group('pointInRect includes the borders', () => {
  const rect = { x: 10, y: 20, width: 100, height: 40 }
  eq('inside', DD.pointInRect(rect, 50, 40), true)
  eq('top-left corner', DD.pointInRect(rect, 10, 20), true)
  eq('bottom-right corner', DD.pointInRect(rect, 110, 60), true)
  eq('left of rect', DD.pointInRect(rect, 9, 40), false)
  eq('below rect', DD.pointInRect(rect, 50, 61), false)
})

group('contentRect maps the item origin into content coordinates', () => {
  const item = {
    width: 240,
    height: 180,
    mapToItem: (target, x, y) => ({ x: x + 202, y: y + 48 }),
  }
  eq('mapped rect', DD.contentRect(item, {}),
    { x: 202, y: 48, width: 240, height: 180 })
})

section('pathNestsIn')
group('normalization and boundaries (first argument is the prospective ancestor)', () => {
  eq('equal path is nesting', DD.pathNestsIn('/a/b', '/a/b', normalize), true)
  eq('descendant is nesting', DD.pathNestsIn('/a', '/a/b', normalize), true)
  eq('trailing slash normalizes', DD.pathNestsIn('/a/', '/a/b', normalize), true)
  eq('sibling prefix is not nesting', DD.pathNestsIn('/a/b', '/a/bc', normalize), false)
  eq('reverse direction is not nesting', DD.pathNestsIn('/a/b', '/a', normalize), false)
  eq('empty descendant is not nesting', DD.pathNestsIn('/a/b', '', normalize), false)
  eq('empty ancestor is not nesting', DD.pathNestsIn('', '/a', normalize), false)
  eq('null values are not nesting', DD.pathNestsIn(null, undefined, normalize), false)
})

section('dropFolderValid')
group('destination must leave at least one source and contain none', () => {
  eq('different folder accepted', DD.dropFolderValid(['/a/one.txt'], '/b', nestsInOpts), true)
  eq('source folder rejects', DD.dropFolderValid(['/a/one.txt'], '/a', nestsInOpts), false)
  eq('one source already there, one moving accepted',
    DD.dropFolderValid(['/a/one.txt', '/b/two.txt'], '/b', nestsInOpts), true)
  eq('dragged folder rejects itself', DD.dropFolderValid(['/a/sub'], '/a/sub', nestsInOpts), false)
  eq('dragged folder rejects descendant', DD.dropFolderValid(['/a/sub'], '/a/sub/inner', nestsInOpts), false)
  eq('empty destination rejects', DD.dropFolderValid(['/a/one.txt'], '', nestsInOpts), false)
  eq('no sources rejects', DD.dropFolderValid([], '/b', nestsInOpts), false)
})

section('chooseDropFolder')
group('first valid candidate wins', () => {
  const candidates = [
    { path: '/a', pane: 'main' },
    { path: '/b', pane: 'split' },
    { path: '/c', pane: 'split' },
  ]
  eq('skips the dragged folder and picks the first valid destination',
    DD.chooseDropFolder(['/a/one.txt'], candidates, nestsInOpts),
    { path: '/b', pane: 'split' })
  eq('null candidates are skipped',
    DD.chooseDropFolder(['/a/one.txt'], [null, candidates[2]], nestsInOpts),
    { path: '/c', pane: 'split' })
  eq('no valid candidate returns null',
    DD.chooseDropFolder(['/a/one.txt'], [candidates[0]], nestsInOpts), null)
  eq('a destination inside a dragged folder is refused',
    DD.chooseDropFolder(['/a/sub'], [{ path: '/a/sub/inner', pane: 'main' }], nestsInOpts),
    null)
})

section('dropPaneAt')
const paneOpts = {
  sourcePane: 'main',
  mainRect: { x: 202, y: 48, width: 600, height: 600 },
  splitRect: { x: 802, y: 48, width: 400, height: 600 },
  splitTop: 36,
  pointInRect: DD.pointInRect,
}
group('pane wins over tab strip and split source', () => {
  eq('main source over split body targets split',
    DD.dropPaneAt(900, 200, paneOpts), 'split')
  eq('main source over split tab strip targets nothing',
    DD.dropPaneAt(900, 60, paneOpts), '')
  eq('main source over main body targets nothing',
    DD.dropPaneAt(300, 200, paneOpts), '')
  eq('split source over main body targets main',
    DD.dropPaneAt(300, 200, { ...paneOpts, sourcePane: 'split' }), 'main')
  eq('split source over split body targets nothing',
    DD.dropPaneAt(900, 200, { ...paneOpts, sourcePane: 'split' }), '')
  eq('right edge of split body is inclusive',
    DD.dropPaneAt(1202, 648, paneOpts), 'split')
})

section('externalFileUris')
const uriOpts = {
  toUri: (p) => 'file://' + encodeURIComponent(p).replace(/%2F/g, '/'),
  isRemote: (p) => p.startsWith('gvfs://'),
}
group('local paths and remote URIs share one RFC 2483 payload', () => {
  eq('empty paths produce empty payload', DD.externalFileUris([], uriOpts), '')
  eq('single local path', DD.externalFileUris(['/home/a b'], uriOpts),
    'file:///home/a%20b\r\n')
  eq('multiple paths use CRLF', DD.externalFileUris(['/a', 'gvfs://host/b'], uriOpts),
    'file:///a\r\ngvfs://host/b\r\n')
  eq('relative path refuses the drag', DD.externalFileUris(['/a', 'b.txt'], uriOpts), '')
})

section('sourcesNotInDestination and isCopyModifiers')
group('transfer source selection and modifier meaning', () => {
  eq('drops entries already in destination',
    DD.sourcesNotInDestination(['/a/one.txt', '/b/two.txt'], '/b', parentPath),
    ['/a/one.txt'])
  eq('all entries in destination yields empty list',
    DD.sourcesNotInDestination(['/b/two.txt'], '/b', parentPath), [])
  eq('Ctrl requests copy', DD.isCopyModifiers(0x04000000, 0x04000000), true)
  eq('no Ctrl means move', DD.isCopyModifiers(0, 0x04000000), false)
  eq('Shift alone means move', DD.isCopyModifiers(0x01000000, 0x04000000), false)
  is('fresh array on every call',
    DD.sourcesNotInDestination(['/a/one.txt'], '/b', parentPath) !==
    DD.sourcesNotInDestination(['/a/one.txt'], '/b', parentPath),
    v => v === true)
})

finish()
