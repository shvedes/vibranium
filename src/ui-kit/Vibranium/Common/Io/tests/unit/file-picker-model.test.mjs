#!/usr/bin/env node
// Suite: the pure file-picker model. Request normalization, glob and size
// gates, lexical path math, GTK bookmark round-trips and sorting, with no QML
// engine and no filesystem.
import path from 'node:path'
import { loadLib } from '../../../../../../../tests/shell/lib/qmlloader.mjs'
import {
  suite, section, group, eq, is, finish, SHELL_DIR
} from '../../../../../../../tests/shell/lib/assert.mjs'

const M = loadLib(path.join(SHELL_DIR, '..', 'src/ui-kit/Vibranium/Common/Io/FilePickerModel.js'))

suite('file-picker-model', 'requests, filters, paths, bookmarks and sorting')

section('requests')
group('modes and defaults', () => {
  eq('open is the default', M.normalizeOptions({}).mode, 'open')
  eq('dir is folder', M.normalizeOptions({ mode: 'dir' }).mode, 'folder')
  eq('directory is folder', M.normalizeOptions({ mode: 'directory' }).mode, 'folder')
  eq('an unknown mode falls back to open', M.normalizeOptions({ mode: 'write' }).mode, 'open')
  eq('a save title is conventional', M.normalizeOptions({ mode: 'save' }).title, 'Save File')
  eq('a folder title is conventional', M.normalizeOptions({ mode: 'folder' }).title, 'Select Folder')
  eq('multiple is ignored for save', M.normalizeOptions({ mode: 'save', multiple: true }).multiple, false)
  eq('multiple survives an open', M.normalizeOptions({ mode: 'open', multiple: true }).multiple, true)
})

group('save names and sizes', () => {
  eq('a leaf name survives', M.normalizeOptions({ mode: 'save', name: 'note.txt' }).name, 'note.txt')
  eq('a slash is refused', M.normalizeOptions({ mode: 'save', name: 'a/b.txt' }).name, '')
  eq('a dot name is refused', M.normalizeOptions({ mode: 'save', name: '..' }).name, '')
  eq('open mode drops a name', M.normalizeOptions({ mode: 'open', name: 'x.txt' }).name, '')
  const swapped = M.normalizeOptions({ minSize: 900, maxSize: 100 })
  eq('a reversed range is swapped low', swapped.minSize, 100)
  eq('a reversed range is swapped high', swapped.maxSize, 900)
  eq('a negative bound is dropped', M.normalizeOptions({ minSize: -2 }).minSize, null)
})

section('filters')
group('glob grammar', () => {
  is('a star suffix matches', 'report.png', n => M.nameMatchesGlob(n, '*.png'))
  is('matching ignores case', 'REPORT.PNG', n => M.nameMatchesGlob(n, '*.png'))
  is('a bare extension matches', 'report.png', n => M.nameMatchesGlob(n, 'png'))
  is('a dotted extension matches', 'report.png', n => M.nameMatchesGlob(n, '.png'))
  is('a question mark is one character', 'a1.txt', n => M.nameMatchesGlob(n, 'a?.txt'))
  eq('a question mark is not two', M.nameMatchesGlob('a12.txt', 'a?.txt'), false)
  eq('a suffix must sit at the end', M.nameMatchesGlob('report.png.bak', '*.png'), false)
})

group('filter declarations', () => {
  const filters = M.normalizeFilters([{ name: 'Images', globs: ['*.png', '*.jpg'] }])
  eq('the declared filter comes first', filters[0].name, 'Images')
  eq('its globs are kept', filters[0].globs, ['*.png', '*.jpg'])
  eq('All files is appended', filters[filters.length - 1].name, 'All files')
  eq('bare globs make one unnamed filter', M.normalizeFilters(['*.txt'])[0].name, 'Filter 1')
  eq('extensions are accepted', M.normalizeFilters([{ name: 'Docs', extensions: ['md', 'txt'] }])[0].globs,
    ['md', 'txt'])
  eq('an all-files declaration collapses', M.normalizeFilters([{ name: 'All', globs: ['*'] }]).length, 1)
  eq('an empty list still has All files', M.normalizeFilters([])[0].name, 'All files')
})

section('paths')
group('lexical math', () => {
  eq('dot segments fold', M.normalizePath('/a/./b'), '/a/b')
  eq('dot-dot pops a real segment', M.normalizePath('/a/b/../c'), '/a/c')
  eq('a relative path takes its base', M.normalizePath('b/c', '/a'), '/a/b/c')
  eq('a NUL is refused', M.normalizePath('/a\u0000b'), '')
  eq('joining a root keeps one slash', M.joinPath('/', 'x'), '/x')
  eq('joining an empty name keeps the folder', M.joinPath('/tmp', ''), '/tmp')
  eq('the parent of a top folder is root', M.parentPath('/a'), '/')
  eq('root is its own parent', M.parentPath('/'), '/')
  eq('home expands', M.expandHome('~/Pictures', '/home/u'), '/home/u/Pictures')
  eq('a bare tilde expands', M.expandHome('~', '/home/u'), '/home/u')
  eq('a leading dot is not an extension', M.leafExtension('.bashrc'), '')
  eq('an extension is lowercased', M.leafExtension('A.TXT'), 'txt')
})

group('start resolution', () => {
  eq('a home path expands', M.resolveStart({ path: '~/Pictures' }, '/tmp', '/home/u').dir,
    '/home/u/Pictures')
  eq('a relative path falls back', M.resolveStart({ path: 'Pictures' }, '/tmp', '/home/u').dir, '/tmp')
  eq('an empty path falls back', M.resolveStart({}, '/tmp', '/home/u').dir, '/tmp')
  eq('save keeps the name', M.resolveStart({ mode: 'save', name: 'new.txt' }, '/tmp', '/home/u').name,
    'new.txt')
  eq('open drops the name', M.resolveStart({ mode: 'open', name: 'new.txt' }, '/tmp', '/home/u').name,
    '')
})

section('size gate')
group('bounds', () => {
  eq('an unset gate admits the row', M.sizeAllowed(500, null, null), true)
  eq('the minimum is inclusive', M.sizeAllowed(100, 100, null), true)
  eq('below the minimum is refused', M.sizeAllowed(99, 100, null), false)
  eq('the maximum is inclusive', M.sizeAllowed(200, null, 200), true)
  eq('above the maximum is refused', M.sizeAllowed(201, null, 200), false)
})

section('bookmarks')
group('GTK round-trip', () => {
  const text = 'file:///tmp/a%20b Photos\nsmb://host/share Work\n# comment\n'
  const rows = M.parseBookmarks(text)
  eq('two entries parse', rows.length, 2)
  eq('a local URI decodes', rows[0].path, '/tmp/a b')
  eq('its label is kept', rows[0].label, 'Photos')
  eq('a remote entry is not local', rows[1].local, false)
  const written = M.serializeBookmarks(rows)
  is('the remote line survives', written, s => s.includes('smb://host/share Work'))
  is('the local line is encoded', written, s => s.includes('file:///tmp/a%20b Photos'))
  eq('a root bookmark is refused', M.bookmarkFor('/', 'root'), null)
})

section('sorting')
group('folders first, then the key', () => {
  const rows = [
    { name: 'b.txt', size: 2, modified: 20, typeLabel: 'TXT file', isDir: false },
    { name: 'a-dir', size: 0, modified: 5, typeLabel: 'Folder', isDir: true },
    { name: 'a.txt', size: 1, modified: 10, typeLabel: 'TXT file', isDir: false }
  ]
  const byName = M.sortRows(rows, 'name', false).map(r => r.name)
  eq('folders lead and names sort', byName, ['a-dir', 'a.txt', 'b.txt'])
  const bySize = M.sortRows(rows, 'size', true).map(r => r.name)
  eq('descending reverses files but not folders', bySize, ['a-dir', 'b.txt', 'a.txt'])
  const byModified = M.sortRows(rows, 'modified', false).map(r => r.name)
  eq('modified sorts oldest first', byModified, ['a-dir', 'a.txt', 'b.txt'])
  eq('created sorts oldest first and breaks ties by name',
    M.sortRows([
      { name: 'z.txt', isDir: false, created: 7 },
      { name: 'a.txt', isDir: false, created: 7 },
      { name: 'b.txt', isDir: false, created: 3 }
    ], 'created', false).map(r => r.name), ['b.txt', 'a.txt', 'z.txt'])
  eq('equal timestamps fall back to the name',
    M.sortRows([
      { name: 'z.txt', isDir: false, modified: 7, size: 1 },
      { name: 'a.txt', isDir: false, modified: 7, size: 1 },
      { name: 'm.txt', isDir: false, modified: 7, size: 1 }
    ], 'modified', false).map(r => r.name), ['a.txt', 'm.txt', 'z.txt'])
})

group('sort options', () => {
  const rows = [
    { name: '.hidden', isDir: false, size: 0, modified: 0, typeLabel: 'File' },
    { name: 'b.txt', isDir: false, size: 2, modified: 20, typeLabel: 'TXT file' },
    { name: 'a-dir', isDir: true, size: 0, modified: 5, typeLabel: 'Folder' },
    { name: '.secret-dir', isDir: true, size: 0, modified: 4, typeLabel: 'Folder' },
    { name: 'a.txt', isDir: false, size: 1, modified: 10, typeLabel: 'TXT file' }
  ]
  eq('folders lead by default', M.sortRows(rows, 'name', false).map(r => r.name),
    ['.secret-dir', 'a-dir', '.hidden', 'a.txt', 'b.txt'])
  eq('folders can be mixed in', M.sortRows(rows, 'name', false, { foldersFirst: false })
    .map(r => r.name), ['.hidden', '.secret-dir', 'a-dir', 'a.txt', 'b.txt'])
  eq('hidden names go last', M.sortRows(rows, 'name', false, { hiddenLast: true })
    .map(r => r.name), ['a-dir', 'a.txt', 'b.txt', '.secret-dir', '.hidden'])
  eq('hidden keeps to the end when descending too',
    M.sortRows(rows, 'name', true, { hiddenLast: true }).map(r => r.name),
    ['a-dir', 'b.txt', 'a.txt', '.secret-dir', '.hidden'])
  eq('a non-dot name is visible', M.isHiddenName('plain'), false)
  eq('a dot name is hidden', M.isHiddenName('.bashrc'), true)
})

group('type sorting ignores folders-first', () => {
  const rows = [
    { name: 'a-dir', isDir: true, size: 0, modified: 0, typeLabel: 'TXT file' },
    { name: 'b.txt', isDir: false, size: 1, modified: 0, typeLabel: 'TXT file' },
    { name: 'c.png', isDir: false, size: 1, modified: 0, typeLabel: 'PNG' }
  ]
  eq('the folder joins its type group',
    M.sortRows(rows, 'type', false, { foldersFirst: true }).map(r => r.name),
    ['c.png', 'a-dir', 'b.txt'])
  eq('descending reverses type groups, not names',
    M.sortRows(rows, 'type', true, { foldersFirst: true }).map(r => r.name),
    ['a-dir', 'b.txt', 'c.png'])
  eq('the explicit mixed mode agrees',
    M.sortRows(rows, 'type', false, { foldersFirst: false }).map(r => r.name),
    ['c.png', 'a-dir', 'b.txt'])
  eq('name sorting still leads with folders',
    M.sortRows(rows, 'name', false, { foldersFirst: true }).map(r => r.name),
    ['a-dir', 'b.txt', 'c.png'])
})

group('git status sorting ignores folders-first', () => {
  const rows = [
    { name: 'clean.txt', isDir: false, gitStatus: 0 },
    { name: 'untracked.txt', isDir: false, gitStatus: 32 },
    { name: 'added-dir', isDir: true, gitStatus: 16 },
    { name: 'modified.txt', isDir: false, gitStatus: 4 },
    { name: 'deleted.txt', isDir: false, gitStatus: 2 },
    { name: 'conflict.txt', isDir: false, gitStatus: 1 }
  ]
  eq('severity leads and clean entries trail',
    M.sortRows(rows, 'git', false, { foldersFirst: true }).map(r => r.name),
    ['conflict.txt', 'deleted.txt', 'modified.txt', 'added-dir', 'untracked.txt', 'clean.txt'])
  eq('descending reverses statuses while ties stay by name',
    M.sortRows(rows, 'git', true, { foldersFirst: true }).map(r => r.name),
    ['clean.txt', 'untracked.txt', 'added-dir', 'modified.txt', 'deleted.txt', 'conflict.txt'])
  eq('equal statuses break ties by name',
    M.sortRows([
      { name: 'z.txt', isDir: false, gitStatus: 4 },
      { name: 'a.txt', isDir: false, gitStatus: 4 }
    ], 'git', false).map(r => r.name), ['a.txt', 'z.txt'])
})

group('streamed batches merge in place', () => {
  const existing = M.sortRows([
    { name: 'b.txt', isDir: false, size: 2, modified: 20, typeLabel: 'TXT file' },
    { name: 'd-dir', isDir: true, size: 0, modified: 4, typeLabel: 'Folder' }
  ], 'name', false)
  const incoming = [
    { name: 'a.txt', isDir: false, size: 1, modified: 10, typeLabel: 'TXT file' },
    { name: 'c-dir', isDir: true, size: 0, modified: 3, typeLabel: 'Folder' }
  ]
  const merged = M.mergeRows(existing, incoming, 'name', false)
  eq('a later batch inserts in sort order', merged.map(r => r.name),
    ['c-dir', 'd-dir', 'a.txt', 'b.txt'])
  eq('already painted row objects survive', merged[0] === existing[0], false)
  eq('the existing b.txt object is the same one', merged[3] === existing[1], true)
  eq('an empty batch leaves the list alone', M.mergeRows(existing, [], 'name', false).length, 2)
})

group('sparse batches preserve the full sort order and stable ties', () => {
  const rows = Array.from({ length: 256 }, (_, i) => ({
    name: 'file-' + String(i * 2).padStart(3, '0'), modified: i % 16, id: i
  }))
  const incoming = [
    { name: 'file-300', modified: 6, id: 'tie-a' },
    { name: 'file-001', modified: 0, id: 'insert' },
    { name: 'file-300', modified: 6, id: 'tie-b' }
  ]
  for (const [key, descending] of [['name', false], ['modified', true]]) {
    const existing = M.sortRows(rows, key, descending)
    const expected = M.sortRows(existing.concat(incoming), key, descending)
    eq(`sparse merge matches a stable full sort for ${key}`,
      M.mergeRows(existing, incoming, key, descending).map(row => row.id),
      expected.map(row => row.id))
  }
})

group('already sorted batches keep their order and array ownership', () => {
  const rows = [{ name: 'a' }, { name: 'b' }, { name: 'c' }]
  const sorted = M.sortRows(rows, 'name', false)
  eq('ordered rows preserve identity and order', sorted.every((row, i) => row === rows[i]), true)
  eq('the ordered fast path still returns a separate array', sorted === rows, false)
  eq('an inversion at the end still triggers sorting',
    M.sortRows(rows.concat({ name: 'aa' }), 'name', false).map(row => row.name),
    ['a', 'aa', 'b', 'c'])
})

group('large unordered batches agree with direct row comparison', () => {
  const rows = Array.from({ length: 330 }, (_, id) => ({
    id,
    name: ['zeta', 'Île', 'delta', 'île', '.hidden', 'DELTA'][id % 6],
    typeLabel: ['Text', 'PNG', 'text', 'Folder'][id % 4],
    size: id % 9,
    modified: 13 - id % 7,
    created: 21 - id % 5,
    isDir: id % 5 === 0
  }))
  const ids = result => result.map(row => row?.id)
  for (const key of ['name', 'size', 'modified', 'created', 'type']) {
    for (const descending of [false, true]) {
      for (const options of [{}, { foldersFirst: false, hiddenLast: true }, { hiddenLast: true }]) {
        const label = `${key} ${descending ? 'descending' : 'ascending'} ${JSON.stringify(options)}`
        const compare = M.rowComparator(key, descending, options)
        const expected = rows.slice().sort(compare)
        eq(`prepared keys match direct sorting for ${label}`,
          ids(M.sortRows(rows, key, descending, options)), ids(expected))
        const existing = rows.slice(0, 160).sort(compare)
        eq(`merged batches keep the same order and ties for ${label}`,
          ids(M.mergeRows(existing, rows.slice(160), key, descending, options)), ids(expected))
      }
    }
  }
  eq('undefined entries still follow JavaScript sort rules',
    ids(M.sortRows(rows.concat(undefined), 'name', false)),
    ids(rows.concat(undefined).sort(M.rowComparator('name', false))))
})

section('portal filters')
group('exact glob and MIME semantics', () => {
  const images = { name: 'Images', patterns: [
    { type: 0, pattern: '*.png' }, { type: 1, pattern: 'image/*' }] }
  const png = { name: 'a.png', mime: 'image/png', isDir: false }
  const gif = { name: 'a.gif', mime: 'image/gif', isDir: false }
  const text = { name: 'a.txt', mime: 'text/plain', isDir: false }
  const folder = { name: 'sub', mime: 'inode/directory', isDir: true }
  eq('a glob match admits the file', M.portalFilterMatches(png, images), true)
  eq('a MIME wildcard admits by type, not name', M.portalFilterMatches(gif, images), true)
  eq('a non-matching file is refused', M.portalFilterMatches(text, images), false)
  eq('directories always stay navigable', M.portalFilterMatches(folder, images), true)
  eq('portal globs are case-sensitive', M.portalFilterMatches(
    { name: 'A.PNG', mime: 'application/octet-stream', isDir: false }, images), false)
  eq('character classes work as spelled', M.portalFilterMatches(
    { name: 'a.ICO', mime: 'image/x-icon', isDir: false },
    { name: 'Ico', patterns: [{ type: 0, pattern: '*.[iI][cC][oO]' }] }), true)
  eq('exact MIME patterns must match', M.mimeMatchesPattern('image/png', 'image/png'), true)
  eq('exact MIME patterns refuse other subtypes', M.mimeMatchesPattern('image/gif', 'image/png'), false)
  eq('a bare star MIME pattern accepts all', M.mimeMatchesPattern('text/plain', '*'), true)
  eq('an empty filter accepts everything', M.portalFilterMatches(text, null), true)
  eq('mnemonics strip for display', M.stripMnemonic('_Open'), 'Open')
  eq('a doubled underscore is literal', M.stripMnemonic('Save__As'), 'Save_As')
})

section('JSON requests')
group('parsing', () => {
  eq('empty opens the default request', M.requestFromJson('', '/home/u').options.mode, 'open')
  eq('invalid JSON is an error', M.requestFromJson('{"mode":', '/home/u').error,
    'invalid JSON request')
  eq('an array is not an object', M.requestFromJson('[]', '/home/u').error,
    'request must be a JSON object')
  eq('a broken array is invalid JSON', M.requestFromJson('[', '/home/u').error,
    'invalid JSON request')
  eq('a plain path is a start folder', M.requestFromJson('~/Pictures', '/home/u').options.path,
    '/home/u/Pictures')
  eq('a JSON mode survives', M.requestFromJson('{"mode":"folder"}', '/home/u').options.mode,
    'folder')
})

finish()
