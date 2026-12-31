#!/usr/bin/env node
import { fileURLToPath } from 'node:url'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish } from '../../../../../tests/shell/lib/assert.mjs'

const recent = loadLib(fileURLToPath(
  new URL('../../qml/MediaPlayer/lib/RecentList.js', import.meta.url)))

function listModel(rows) {
  const items = rows.map(path => ({ path }))
  return {
    get count() { return items.length },
    get(i) { return items[i] },
    insert(i, row) { items.splice(i, 0, row) },
    move(from, to, n) {
      const [moved] = items.splice(from, n)
      items.splice(to, 0, moved)
    },
    remove(i) { items.splice(i, 1) },
    paths() { return items.map(item => item.path) },
    rows() { return items }
  }
}

suite('media-player-recent-list', 'recent path normalization, ordering and model moves')

section('sequence-wrapped disk arrays normalize to plain path arrays')
eq('null is empty', recent.pathList(null), [])
eq('a JSON sequence round-trips', recent.pathList(JSON.parse('["/a.png","/b.jpg"]')),
  ['/a.png', '/b.jpg'])
eq('a QVariant-shaped object with length is indexed',
  recent.pathList({ length: 2, 0: '/a.png', 1: '/b.jpg' }), ['/a.png', '/b.jpg'])
eq('blank entries are dropped', recent.pathList(['/a.png', '', null, '/b.jpg']),
  ['/a.png', '/b.jpg'])
eq('the shelf is capped at eight previews',
  recent.recentPathList(Array.from({ length: 12 }, (_, i) => '/p' + i)).length, 8)

section('note prepends unique paths without redundant writes')
eq('an empty path is a no-op', recent.note(['/a.png'], ''), null)
eq('an existing head is a no-op', recent.note(['/a.png', '/b.png'], '/a.png'), null)
eq('a new file goes to the front', recent.note(['/a.png', '/b.png'], '/c.png'),
  ['/c.png', '/a.png', '/b.png'])
eq('reopening an older file moves it to the front',
  recent.note(['/a.png', '/b.png'], '/b.png'), ['/b.png', '/a.png'])

section('remove prunes only the matching path')
eq('an absent path is a no-op', recent.remove(['/a.png'], '/b.png'), null)
eq('a matching path is removed', recent.remove(['/a.png', '/b.png', '/a.png'], '/a.png'),
  ['/b.png'])

section('model reconciliation preserves surviving rows')
const model = listModel(['/a.png', '/b.png', '/c.png'])
const beforeRows = model.rows()
recent.syncPreviewPaths(model, ['/c.png', '/a.png', '/b.png'])
eq('reordering moves rows instead of rebuilding them', model.paths(),
  ['/c.png', '/a.png', '/b.png'])
eq('reordering keeps the same row objects by path',
  model.rows().map(row => beforeRows.find(old => old.path === row.path) === row).join(','),
  'true,true,true')
recent.syncPreviewPaths(model, ['/c.png', '/b.png', '/d.png'])
eq('only the rows that left are removed and new rows inserted', model.paths(),
  ['/c.png', '/b.png', '/d.png'])

finish()
