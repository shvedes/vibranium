#!/usr/bin/env node

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const Listing = loadLib(path.join(SHELL_DIR, '../src/apps/file-manager/qml/FileManager/FileManagerListing.js'))
const Git = loadLib(path.join(SHELL_DIR, '../src/apps/file-manager/qml/FileManager/FileManagerGit.js'))
const rows = (...paths) => paths.map(path => ({ path }))
const insert = (index, count) => ({ kind: 'insert', index, count })
const remove = (index, count) => ({ kind: 'remove', index, count })
const move = (index, to) => ({ kind: 'move', index, to })

suite('file-manager-listing', 'File Manager listing identities and projection helpers')

section('tab listing budget')
const oldTab = { id: 'old', selectedKeys: ['key'], listingUse: 1, listing: { entries: [1, 2] } }
const newTab = { id: 'new', listingUse: 2, listing: { entries: [1, 2] } }
const largeTab = { id: 'large', listingUse: 3, listing: { entries: [1, 2, 3, 4] } }
const limited = Listing.trimTabListings([oldTab, newTab, largeTab], 3)
eq('oversized listings and oldest snapshots drop first', limited.map(tab => tab.listing),
  [null, newTab.listing, null])
eq('eviction keeps selection state and leaves the prior snapshot intact',
  [limited[0].selectedKeys, oldTab.listing.entries], [['key'], [1, 2]])

section('structural ListModel edits')
eq('unchanged row identities need no edits',
  Listing.pathModelEdits(rows('a', 'b'), rows('a', 'b')), [])
eq('initial load inserts one run',
  Listing.pathModelEdits([], rows('a', 'b')), [insert(0, 2)])
eq('clearing removes one run',
  Listing.pathModelEdits(rows('a', 'b'), []), [remove(0, 2)])
eq('interleaved sorted inserts preserve every old row',
  Listing.pathModelEdits(rows('c', 'e', 'f'), rows('a', 'b', 'c', 'd', 'e', 'f', 'g')),
  [insert(0, 2), insert(3, 1), insert(6, 1)])
eq('reverse diff removes runs at their live positions',
  Listing.pathModelEdits(rows('a', 'b', 'c', 'd', 'e', 'f', 'g'), rows('c', 'e', 'f')),
  [remove(0, 2), remove(1, 1), remove(3, 1)])
eq('replacement falls back to replacing the changed middle',
  Listing.pathModelEdits(rows('a', 'b', 'c'), rows('a', 'd', 'e', 'c')),
  [remove(1, 1), insert(1, 2)])
eq('a refreshed page keeps shared rows between an insertion and eviction',
  Listing.pathModelEdits(rows('a', 'c', 'd', 'e'), rows('a', 'b', 'c', 'd')),
  [remove(3, 1), insert(1, 1)])
eq('mixed additions and removals preserve a common prefix and suffix',
  Listing.pathModelEdits(rows('a', 'b', 'd', 'e', 'g'), rows('a', 'c', 'd', 'f', 'g')),
  [remove(1, 1), remove(2, 1), insert(1, 1), insert(3, 1)])
eq('survivors that change relative order fall back to replacing the changed middle',
  Listing.pathModelEdits(rows('a', 'b', 'c', 'd', 'z'), rows('a', 'c', 'b', 'e', 'z')),
  [remove(1, 3), insert(1, 3)])
const staged = { path: 'pending:/staged', pending: true }
eq('a staged output moves forward in place',
  Listing.pathModelEdits([staged, ...rows('a', 'b')], [...rows('a', 'b'), staged]),
  [move(0, 2)])
eq('a staged output moves backward in place',
  Listing.pathModelEdits([...rows('a', 'b'), staged], [staged, ...rows('a', 'b')]),
  [move(2, 0)])
const a = { path: '/bad\uFFFD', pathKey: 'key-a' }
const b = { path: a.path, pathKey: 'key-b' }
eq('a distinct raw identity with the same display path inserts structurally',
  Listing.pathModelEdits([b], [a, b]), [insert(0, 1)])
eq('a display collision never picks one key',
  Listing.keysForPaths([a.path], [a, b]), [a.path])
eq('one raw identity resolves from a display path',
  Listing.keysForPaths([a.path, '/virtual'], [a, a]), ['key-a', '/virtual'])
eq('explicit keys take precedence over path keys',
  Listing.rowIdentity({ ...a, key: 'explicit' }), 'explicit')
eq('an absent or empty path key falls back to the path identity',
  [Listing.rowIdentity({ path: 'sftp://host/a', pathKey: '' }),
    Listing.rowIdentity({ path: '/ordinary', pathKey: '' }), Listing.rowIdentity({ path: '/plain' })],
  ['sftp://host/a', '/ordinary', '/plain'])
const remoteIndex = Listing.indexRows([
  { path: 'sftp://host/a', pathKey: '' }, { path: 'sftp://host/b', pathKey: '' }
])
eq('remote rows are indexed and selected by path when they have no local key',
  [remoteIndex.byKey['sftp://host/a'], remoteIndex.byKey['sftp://host/b'],
    remoteIndex.byKey[''], Listing.rowsForKeys(['sftp://host/a', 'sftp://host/b'],
    [{ path: 'sftp://host/a', pathKey: '' }, { path: 'sftp://host/b', pathKey: '' }],
    remoteIndex.byKey).map(row => row.path)],
  [0, 1, undefined, ['sftp://host/a', 'sftp://host/b']])

const indexed = [a, b, { path: '/ordinary' }]
const index = Listing.indexRows(indexed)
eq('path fallback excludes display collisions', index.byPath[a.path], -1)
eq('path fallback finds a unique display path', index.byPath['/ordinary'], 2)
eq('selected rows retain listing order and ignore missing or repeated keys',
  Listing.rowsForKeys(['key-b', 'missing', 'key-a', 'key-b'], indexed, index.byKey), [a, b])
eq('already ordered selections retain their order',
  Listing.rowsForKeys(['key-a', 'key-b', '/ordinary'], indexed, index.byKey), indexed)

section('location and highlight presentation')
eq('remote paths remain URIs',
  Listing.normalizeLocation(' sftp://host/a%20b ', '/tmp'), 'sftp://host/a%20b')
eq('a local file URI decodes path segments and drops its query',
  Listing.normalizeLocation('file://localhost/tmp/a%20b?x=1', '/'), '/tmp/a b')
eq('a file URI for another host does not resolve as a local URI',
  Listing.pathFromFileUri('file://server/tmp/test'), '')
eq('remote parent keeps the authority',
  Listing.parentLocation('sftp://alice@host/a/'), 'sftp://alice@host')
eq('crumbs keep remote path bytes and use the device label',
  Listing.buildCrumbs('mtp://[usb:001,042]/My%20Files', false, '', '/home/user', 'Phone'), [
    { label: 'Phone', path: 'mtp://[usb:001,042]', ellipsis: false },
    { label: 'My Files', path: 'mtp://[usb:001,042]/My%20Files', ellipsis: false }
  ])
eq('the containing directory highlights and escapes the matched text',
  Listing.searchPathHtml('/tmp/<Query>/file.txt', '<query>', 'yellow'),
  '/tmp/<span style="background-color: yellow">&lt;Query&gt;</span>')

section('git signs')
const GIT_CONFLICT = 1
const GIT_DELETED = 2
const GIT_MODIFIED = 4
const GIT_RENAMED = 8
const GIT_ADDED = 16
const GIT_UNTRACKED = 32
eq('a clean entry has no sign', [Git.segments(0), Git.colors(0), Git.summary(0), Git.tooltip(0)],
  [[], [], '', ''])
eq('modified reads as one yellow segment', Git.segments(GIT_MODIFIED), [
  { key: 'modified', label: 'Modified', colorKey: 'yellow' }
])
eq('folders keep the canonical status order', Git.segments(
  GIT_UNTRACKED | GIT_ADDED | GIT_RENAMED | GIT_MODIFIED | GIT_DELETED | GIT_CONFLICT
).map(entry => entry.label),
  ['Conflict', 'Deleted', 'Modified', 'Renamed', 'Added', 'Untracked'])
eq('colors match the segment order', Git.colors(
  GIT_DELETED | GIT_MODIFIED | GIT_UNTRACKED), ['red', 'yellow', 'foreground_1'])
eq('a clean primary falls back to secondary ink', Git.primaryColorKey(0), 'foreground_1')
eq('a status primary uses its own color', Git.primaryColorKey(GIT_UNTRACKED), 'foreground_1')
eq('untracked uses the dim gray alpha while other colors stay solid',
  [Git.colorAlpha('foreground_1'), Git.colorAlpha('green'), Git.colorAlpha('red')],
  [0.65, 1, 1])
eq('details tokens use conventional counters',
  Git.summary(GIT_DELETED | GIT_MODIFIED | GIT_UNTRACKED), '-1 ~1 +1')
eq('folder counts feed the per-category counters',
  Git.summary(GIT_DELETED | GIT_MODIFIED | GIT_ADDED | GIT_UNTRACKED,
    '0,1,2,0,3,4'), '-1 ~2 +3 +4')
eq('a single status token is the conventional glyph plus one',
  Git.summary(GIT_MODIFIED), '~1')
eq('the tooltip keeps readable labels with entry counts',
  Git.tooltip(GIT_ADDED | GIT_UNTRACKED, '0,0,0,0,2,3'),
  '2 Added · 3 Untracked')
eq('tokens keep per-category colors and counts',
  Git.tokens(GIT_DELETED | GIT_MODIFIED | GIT_UNTRACKED, '0,2,1,0,0,3').map(token =>
    [token.text, token.colorKey]),
  [['-2', 'red'], ['~1', 'yellow'], ['+3', 'foreground_1']])
eq('malformed counts fall back to one per category',
  Git.summary(GIT_ADDED | GIT_UNTRACKED, 'bad'), '+1 +1')
eq('staged additions are green while untracked stays gray',
  [Git.segments(GIT_ADDED), Git.segments(GIT_UNTRACKED)], [
    [{ key: 'added', label: 'Added', colorKey: 'green' }],
    [{ key: 'untracked', label: 'Untracked', colorKey: 'foreground_1' }]
  ])
eq('unknown, negative and non-finite masks are clean', [
  Git.segments(64), Git.bits(-1), Git.bits('x'), Git.summary(NaN)
], [[], 0, 0, ''])

eq('side tokens group staged before unstaged',
  Git.sideTokens(GIT_MODIFIED, GIT_DELETED | GIT_UNTRACKED,
    '0,0,2,0,0,0', '0,1,0,0,0,3', 0, '').map(token =>
    [token.text, token.staged, token.colorKey]),
  [['~2', true, 'yellow'], ['-1', false, 'red'], ['+3', false, 'foreground_1']])
eq('side summary joins both groups',
  Git.sideSummary(GIT_MODIFIED, GIT_DELETED | GIT_UNTRACKED,
    '0,0,2,0,0,0', '0,1,0,0,0,3', 0, ''), '~2 -1 +3')
eq('side tooltip names staged and unstaged entries',
  Git.sideTooltip(GIT_MODIFIED, GIT_DELETED | GIT_UNTRACKED,
    '0,0,2,0,0,0', '0,1,0,0,0,3', 0, ''),
  '2 Modified (staged) · 1 Deleted (unstaged) · 3 Untracked (unstaged)')
eq('side colors split a category present on both sides',
  Git.sideColors(GIT_MODIFIED, GIT_MODIFIED, GIT_MODIFIED),
  [{ colorKey: 'yellow', alpha: 0.45 }, { colorKey: 'yellow', alpha: 1 }])
eq('staged-only segments use a quieter alpha',
  Git.sideColors(GIT_ADDED, GIT_ADDED, 0),
  [{ colorKey: 'green', alpha: 0.45 }])
eq('side colors fall back to the combined status without side masks',
  Git.sideColors(GIT_DELETED | GIT_UNTRACKED, 0, 0),
  [{ colorKey: 'red', alpha: 1 }, { colorKey: 'foreground_1', alpha: 1 }])
eq('side summary falls back to combined tokens without side masks',
  Git.sideSummary(0, 0, '', '', GIT_MODIFIED, '0,0,1,0,0,0'), '~1')

finish()
