#!/usr/bin/env node

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const dir = path.join(SHELL_DIR, '../src/apps/file-manager/qml/FileManager')
const Grouping = loadLib(path.join(dir, 'FileManagerGrouping.js'))
const Listing = loadLib(path.join(dir, 'FileManagerListing.js'))

const now = new Date(2026, 5, 15, 12, 0, 0).getTime()
const day = 24 * 60 * 60 * 1000
const row = (name, extra) => ({ name, path: '/' + name, typeLabel: 'TXT file',
  size: 10, modified: now, ...extra })

suite('file-manager-grouping', 'File Manager display grouping projection')

section('group keys and buckets')
eq('known keys survive, unknown keys disable grouping', [
  Grouping.normalizeGroupKey('name'), Grouping.normalizeGroupKey('type'),
  Grouping.normalizeGroupKey('size'), Grouping.normalizeGroupKey('modified'),
  Grouping.normalizeGroupKey('created'), Grouping.normalizeGroupKey('none'),
  Grouping.normalizeGroupKey('later'), Grouping.normalizeGroupKey(undefined)
], ['name', 'type', 'size', 'modified', 'created', 'none', 'none', 'none'])

eq('name buckets digits, letters and symbols', [
  Grouping.groupOf(row('12.txt'), 'name').label,
  Grouping.groupOf(row('alpha.txt'), 'name').label,
  Grouping.groupOf(row('.hidden'), 'name').label,
  Grouping.groupOf(row('~note'), 'name').label
], ['1', 'A', '#', '#'])
eq('type buckets trim labels and collect missing ones as Unknown',
  [Grouping.groupOf(row('a.png', { typeLabel: 'PNG image' }), 'type').label,
    Grouping.groupOf(row('a', { typeLabel: '  ' }), 'type').label,
    Grouping.groupOf(row('b', { typeLabel: undefined }), 'type').label],
  ['PNG image', 'Unknown', 'Unknown'])
eq('missing type and literal Unknown share one deterministic unknown bucket',
  Grouping.projectDisplay([
    row('a.txt', { typeLabel: '' }),
    row('b.bin', { typeLabel: 'Unknown' }),
    row('c.dat', { typeLabel: 'Alpha' })
  ], 'type', { now, sortKey: 'name' }).groups.map(group =>
    [group.label, group.id, group.count]),
  [['Alpha', 'type:alpha', 1], ['Unknown', 'type:unknown', 2]])

eq('size buckets cover each boundary', [
  Grouping.groupOf(row('a', { size: undefined }), 'size').label,
  Grouping.groupOf(row('b', { size: 0 }), 'size').label,
  Grouping.groupOf(row('c', { size: 1023 }), 'size').label,
  Grouping.groupOf(row('d', { size: 1024 }), 'size').label,
  Grouping.groupOf(row('e', { size: 1024 * 1024 }), 'size').label,
  Grouping.groupOf(row('f', { size: 16 * 1024 * 1024 }), 'size').label,
  Grouping.groupOf(row('g', { size: 128 * 1024 * 1024 }), 'size').label,
  Grouping.groupOf(row('h', { size: 1024 * 1024 * 1024 }), 'size').label
], ['Unspecified', 'Empty', 'Less than 1 KiB', '1 KiB to 1 MiB',
  '1 MiB to 16 MiB', '16 MiB to 128 MiB', '128 MiB to 1 GiB', '1 GiB and larger'])

eq('date buckets use local day boundaries around the injected clock', [
  Grouping.groupOf(row('today', { modified: now }), 'modified', now).label,
  Grouping.groupOf(row('yesterday', { modified: now - day }), 'modified', now).label,
  Grouping.groupOf(row('week', { modified: now - 3 * day }), 'modified', now).label,
  Grouping.groupOf(row('month', { modified: now - 10 * day }), 'modified', now).label,
  Grouping.groupOf(row('thisYear', { modified: new Date(2026, 0, 3).getTime() }),
    'modified', now).label,
  Grouping.groupOf(row('lastYear', { modified: new Date(2025, 0, 3).getTime() }),
    'modified', now).label,
  Grouping.groupOf(row('older', { modified: new Date(2020, 0, 3).getTime() }),
    'modified', now).label,
  Grouping.groupOf(row('unknown', { modified: 0 }), 'modified', now).label
], ['Today', 'Yesterday', 'Previous 7 days', 'Previous 30 days', 'This year',
  'Last year', 'Older', 'Unknown'])

section('group classes and projection')
const folderA = row('Alpha', { isDir: true, typeLabel: 'Folder' })
const fileA = row('a.txt')
const hiddenA = row('.a.txt', { hidden: true })
const folderB = row('Beta', { isDir: true, typeLabel: 'Folder' })
const fileB = row('b.png', { typeLabel: 'PNG image' })
// Sorted input order (folders first, then files, hidden last): rows inside a
// bucket keep this order, so folder/file and hidden ordering stay per-group.
const input = [folderA, folderB, fileA, fileB, hiddenA]

const details = Grouping.projectDisplay(input, 'name', {
  now, sortKey: 'name', descending: false,
  layout: { mode: 'details', slots: 1 }
})
eq('one group per bucket, with no folder/file/hidden duplicates',
  details.groups.map(g => [g.label, g.count]),
  [['#', 1], ['A', 2], ['B', 2]])
eq('only the first group suppresses the separator marker',
  details.groups.map(g => g.first), [true, false, false])
eq('details display interleaves one header per bucket',
  details.display.filter(item => item.groupHeader).map(item => item.count),
  [1, 2, 2])
eq('members keep the sorted folder/file/hidden order inside their bucket',
  details.display.filter(item => !item.groupHeader).map(item => item.name),
  ['.a.txt', 'Alpha', 'a.txt', 'Beta', 'b.png'])
eq('a header carries the first flag and no class decoration',
  details.display[0].groupHeader && details.display[0].first
    && details.display[0].folderClass === undefined
    && details.display[0].hiddenClass === undefined, true)

eq('grouping by type orders types by label',
  Grouping.projectDisplay(input, 'type', {
    now, sortKey: 'name', descending: false,
    layout: { mode: 'details', slots: 1 }
  }).groups.map(g => g.label),
  ['Folder', 'PNG image', 'TXT file'])

const desc = Grouping.projectDisplay([fileA, fileB], 'name', {
  now, sortKey: 'name', descending: true,
  layout: { mode: 'details', slots: 1 }
})
eq('direction reverses group order when grouping and sorting share a key',
  desc.groups.map(g => g.label), ['B', 'A'])
const otherKey = Grouping.projectDisplay([fileA, fileB], 'name', {
  now, sortKey: 'size', descending: true,
  layout: { mode: 'details', slots: 1 }
})
eq('direction does not reorder groups for another sort key',
  otherKey.groups.map(g => g.label), ['A', 'B'])

const none = Grouping.projectDisplay(input, 'none')
eq('disabled grouping returns the input array by reference', none.display === input, true)
eq('disabled grouping emits no groups', none.groups, [])

section('grid and section projections')
const files = Array.from({ length: 6 }, (_, i) => row('file' + i + '.txt', {
  typeLabel: i < 3 ? 'TXT file' : 'PNG image'
}))
const icons = Grouping.projectDisplay(files, 'type', {
  now, sortKey: 'name', descending: false
})
eq('grid projection is only headers and rows, with no geometry filler cells',
  icons.display.map(item => item.groupHeader ? 'H' : item.name),
  ['H', 'file3.txt', 'file4.txt', 'file5.txt',
    'H', 'file0.txt', 'file1.txt', 'file2.txt'])
eq('grid projection has no filler or duplicate header entries',
  icons.display.filter(item => item.filler).length, 0)
eq('repeated projections have stable synthetic identities',
  Listing.pathModelEdits(icons.display,
    Grouping.projectDisplay(files, 'type', { now, sortKey: 'name' }).display), [])

const sections = Grouping.projectSections(files, 'type', {
  now, sortKey: 'name', descending: false
})
eq('details projection reorders rows into group blocks with placeholders',
  sections.rows.map(item => item.collapsedPlaceholder ? '_' : item.name),
  ['_', 'file3.txt', 'file4.txt', 'file5.txt',
    '_', 'file0.txt', 'file1.txt', 'file2.txt'])
eq('details projection carries a parallel section label per row',
  sections.labels,
  ['PNG image', 'PNG image', 'PNG image', 'PNG image',
    'TXT file', 'TXT file', 'TXT file', 'TXT file'])
eq('details groups summarize row ranges and first-group marker',
  sections.groups.map(group =>
    [group.label, group.count, group.first, group.collapsed,
      group.firstRowIndex, group.lastRowIndex]),
  [['PNG image', 3, true, false, 0, 3],
    ['TXT file', 3, false, false, 4, 7]])
eq('disabled section projection returns the input rows by reference',
  Grouping.projectSections(files, 'none').rows === files, true)

const foldedSections = Grouping.projectSections(files, 'type', {
  now, sortKey: 'name', descending: false,
  collapsed: { 'type:png image': true }
})
eq('a collapsed details group keeps its section placeholder and hides rows',
  foldedSections.rows.map(item => item.collapsedPlaceholder ? '_' : item.name),
  ['_', '_', 'file0.txt', 'file1.txt', 'file2.txt'])
eq('collapsed state survives in the details groups summary',
  foldedSections.groups.map(group => [group.label, group.collapsed]),
  [['PNG image', true], ['TXT file', false]])

const foldedGrid = Grouping.projectDisplay(files, 'type', {
  now, sortKey: 'name', descending: false,
  collapsed: { 'type:png image': true }
})
eq('a collapsed grid group keeps only its header tile',
  foldedGrid.display.map(item => item.groupHeader
    ? (item.collapsed ? 'H!' : 'H') : item.name),
  ['H!', 'H', 'file0.txt', 'file1.txt', 'file2.txt'])
eq('grid group summaries expose collapsed state',
  foldedGrid.groups.map(group => [group.label, group.collapsed]),
  [['PNG image', true], ['TXT file', false]])

section('grouped grid chunks')
const chunks = Grouping.projectChunks(files, 'type', {
  now, sortKey: 'name', descending: false
})
eq('chunks carry group metadata and flat display offsets',
  chunks.map(chunk => [chunk.path, chunk.label, chunk.count, chunk.first,
    chunk.showHeader, chunk.chunkCount, chunk.firstDisplayIndex]),
  [['chunk:type:png image:0', 'PNG image', 3, true, true, 3, 1],
    ['chunk:type:txt file:0', 'TXT file', 3, false, true, 3, 5]])
const many = Array.from({ length: 130 }, (_, i) => row('file' + i + '.txt'))
const manyChunks = Grouping.projectChunks(many, 'type', {
  now, sortKey: 'name', descending: false
})
eq('large groups split into bounded chunks',
  manyChunks.map(chunk => [chunk.chunkCount, chunk.showHeader, chunk.firstDisplayIndex]),
  [[128, true, 1], [2, false, 129]])
const foldedChunks = Grouping.projectChunks(files, 'type', {
  now, sortKey: 'name', descending: false,
  collapsed: { 'type:png image': true }
})
eq('collapsed groups keep one header-only chunk',
  foldedChunks.map(chunk => [chunk.label, chunk.collapsed, chunk.chunkCount,
    chunk.showHeader, chunk.firstDisplayIndex]),
  [['PNG image', true, 0, true, 0], ['TXT file', false, 3, true, 2]])
eq('disabled chunk projection is empty', Grouping.projectChunks(files, 'none'), [])

finish()
