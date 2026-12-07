#!/usr/bin/env node
// Suite: features/apps/textEditor/TextEditorModel.js - the editor's pure layer.
//
// Line geometry, cursor arithmetic, search and the font ladder are decided
// without a TextEdit, so they are pinned here rather than in a window probe.
import path from 'node:path'
import { loadLib } from '../../lib/qmlloader.mjs'
import { suite, section, group, eq, is, ne, finish } from '../../lib/assert.mjs'

const SHELL = path.resolve(import.meta.dirname, '..', '..', '..', '..', 'shell')
const M = loadLib(path.join(SHELL, 'features', 'apps', 'textEditor', 'TextEditorModel.js'))
const startsOf = value => M.analyze(value).lineStarts

suite('text-editor-model', 'Text Editor lines, cursor, search and zoom')

section('line endings')
group('every line-ending convention becomes one newline', () => {
  eq('crlf', M.normalize('a\r\nb'), 'a\nb')
  eq('bare cr', M.normalize('a\rb'), 'a\nb')
  eq('mixed', M.normalize('a\r\nb\rc\nd'), 'a\nb\nc\nd')
  eq('missing text', M.normalize(undefined), '')
  eq('numbers are text', M.normalize(12), '12')
})

section('line geometry')
group('one analysis yields the first character of every line', () => {
  eq('empty document is one line', startsOf(''), [0])
  eq('one line', startsOf('abc'), [0])
  eq('trailing newline opens an empty line', startsOf('a\n'), [0, 2])
  eq('three lines', startsOf('a\nbb\nc'), [0, 2, 5])
  eq('blank lines count', startsOf('\n\n'), [0, 1, 2])
})

group('a line maps back to its first offset', () => {
  const starts = startsOf('a\nbb\nc')
  eq('first', M.offsetForLineStarts(starts, 1), 0)
  eq('second', M.offsetForLineStarts(starts, 2), 2)
  eq('third', M.offsetForLineStarts(starts, 3), 5)
  eq('past the last line clamps', M.offsetForLineStarts(startsOf('a\nb'), 9), 2)
  eq('zero clamps to the first line', M.offsetForLineStarts(startsOf('a\nb'), 0), 0)
  eq('starts helper agrees', M.offsetForLineStarts([0, 4, 9], 2), 4)
})

group('line lookup from a cached start table', () => {
  const starts = startsOf('one\ntwo\nthree')
  eq('first line', M.lineForOffset(starts, 0), 1)
  eq('newline belongs to the line before it', M.lineForOffset(starts, 3), 1)
  eq('second line', M.lineForOffset(starts, 4), 2)
  eq('last line', M.lineForOffset(starts, 8), 3)
  eq('empty table still answers a line', M.lineForOffset([], 0), 1)
})

section('counts and names')
group('the same analysis counts words', () => {
  eq('blank', M.analyze('   \n\t ').words, 0)
  eq('words', M.analyze('  one  two\nthree ').words, 3)
  eq('punctuation stays attached', M.analyze('hello, world!').words, 2)
})

group('the status bar abbreviates bytes and home', () => {
  eq('bytes', M.formatBytes(512), '512 B')
  eq('kilobytes', M.formatBytes(1024), '1 KB')
  eq('fractional kilobytes', M.formatBytes(1536), '1.5 KB')
  eq('megabytes', M.formatBytes(1048576), '1 MB')
  eq('home becomes tilde', M.displayPath('/home/me/notes/a.md', '/home/me'), '~/notes/a.md')
  eq('home itself becomes tilde', M.displayPath('/home/me', '/home/me'), '~')
  eq('a sibling prefix is untouched', M.displayPath('/home/me2/a', '/home/me'), '/home/me2/a')
  eq('outside home is untouched', M.displayPath('/tmp/a', '/home/me'), '/tmp/a')
})

group('one pass measures lines, words and bytes', () => {
  const stats = M.analyze('one two\né中 😀')
  eq('line starts', JSON.stringify(stats.lineStarts), '[0,8]')
  eq('line count', stats.lineCount, 2)
  eq('word count', stats.words, 4)
  eq('byte size', stats.bytes, 18)
  eq('unicode whitespace separates words', M.analyze('a\u00a0b\u2003c').words, 3)
  eq('surrogate pair is four bytes', M.analyze('😀x').bytes, 5)
  eq('empty document still has one line', M.analyze('').lineCount, 1)
})

group('the title is the final path component', () => {
  eq('file', M.titleForPath('/home/user/notes.txt'), 'notes.txt')
  eq('directory', M.titleForPath('/home/user/notes/'), 'notes')
  eq('bare name', M.titleForPath('notes.md'), 'notes.md')
  eq('empty', M.titleForPath(''), 'Untitled')
  eq('same text is not an edit', M.isModified('abc', 'abc'), false)
  eq('a changed character is an edit', M.isModified('abc', 'abd'), true)
  eq('missing saved text is an edit only with content', M.isModified('', undefined), false)
})

section('zoom ladder')
group('font size clamps to the supported range', () => {
  eq('default', M.clampFontSize(undefined), 13)
  eq('low', M.clampFontSize(4), M.MIN_FONT_SIZE)
  eq('high', M.clampFontSize(99), M.MAX_FONT_SIZE)
  eq('numeric string', M.clampFontSize('16'), 16)
})

group('stepping follows the ladder', () => {
  eq('up', M.stepFontSize(13, 1), 14)
  eq('across a gap', M.stepFontSize(17, 1), 18)
  eq('down', M.stepFontSize(13, -1), 12)
  eq('at the top', M.stepFontSize(96, 1), 96)
  eq('at the bottom', M.stepFontSize(6, -1), 6)
  eq('an off-ladder value still steps', M.stepFontSize(17, -1), 16)
  eq('the ladder reaches display sizes', M.stepFontSize(64, 1), 72)
})

group('font choices keep monospace as the fallback', () => {
  const families = ['Zed Mono', 'Fira Code', 'monospace']
  eq('the default sorts first', M.fontChoices(families).slice(0, 2),
    ['monospace', 'Fira Code'])
  eq('a saved family survives', M.resolveFontFamily('Fira Code', families), 'Fira Code')
  eq('a missing family falls back', M.resolveFontFamily('Gone Sans', families), 'monospace')
  eq('an empty choice falls back', M.resolveFontFamily('', families), 'monospace')
  eq('the generic family is always available', M.resolveFontFamily('monospace', []), 'monospace')
})

group('the selector lists monospace families', () => {
  const families = ['Adwaita Sans', 'Zed Mono', 'Fira Code', 'monospace',
    'Iosevka', 'Noto Color Emoji']
  eq('the proportional face is filtered out', M.monospaceFontChoices(families),
    ['monospace', 'Fira Code', 'Iosevka', 'Zed Mono'])
  eq('the full list still resolves a saved proportional family',
    M.fontChoices(families).indexOf('Adwaita Sans') >= 0, true)
})

group('wheel travel is clamped and scaled', () => {
  eq('one row up', M.scrollOffset(100, 1000, 500, 1, 10), 90)
  eq('down clamps to zero', M.scrollOffset(5, 1000, 500, 1, 10), 0)
  eq('down clamps to the end', M.scrollOffset(499, 1000, 500, -10, 10), 500)
  eq('a fitted view does not move', M.scrollOffset(0, 400, 500, 3, 10), 0)
})

group('the scroll tween keeps every notch of a burst', () => {
  // A burst grows the target between frames. The view must keep chasing the
  // newest target instead of settling on the one the first frame saw.
  let y = 0
  let target = 0
  for (let i = 0; i < 8; i++) {
    target += 120
    y = M.scrollStep(y, target, 0.016, 22, 480)
  }
  eq('the burst target is kept', target, 960)
  eq('the view is well past the first notch', y > 400, true)
  eq('the view never passes the target', y <= target, true)
  for (let i = 0; i < 120; i++) y = M.scrollStep(y, target, 0.016, 22, 480)
  eq('it settles exactly on the target', y, 960)
  eq('no frame goes backward', M.scrollStep(200, 100, 0.016, 22, 480) < 200, true)
  eq('a zero-length frame keeps the position', M.scrollStep(200, 900, 0, 22, 480), 200)
  eq('a sub-pixel remainder snaps', M.scrollStep(959.8, 960, 0.016, 22, 480), 960)
})

section('search')
group('forward search reports the match and whether it wrapped', () => {
  eq('from the start', M.findNext('one two one', 'one', 0, false),
    { start: 0, length: 3, wrapped: false })
  eq('after the first', M.findNext('one two one', 'one', 1, false),
    { start: 8, length: 3, wrapped: false })
  eq('wraps to the top', M.findNext('one two one', 'one', 9, false),
    { start: 0, length: 3, wrapped: true })
  eq('no match', M.findNext('one', 'three', 0, false), null)
  eq('empty query', M.findNext('one', '', 0, false), null)
})

group('case sensitivity is a choice', () => {
  eq('insensitive by default', M.findNext('One two', 'one', 0, false),
    { start: 0, length: 3, wrapped: false })
  eq('sensitive refuses a mismatch', M.findNext('One two', 'one', 0, true), null)
  eq('sensitive finds its spelling', M.findNext('One two', 'One', 0, true),
    { start: 0, length: 3, wrapped: false })
  eq('case folding never shifts later match indices',
    M.findNext('İ x one', 'one', 0, false),
    { start: 4, length: 3, wrapped: false })
  eq('regular-expression metacharacters are literal',
    M.findNext('a.b*c', '.b*', 0, false),
    { start: 1, length: 3, wrapped: false })
})

group('backward search starts before the cursor', () => {
  eq('previous', M.findPrevious('one two one', 'one', 11, false),
    { start: 8, length: 3, wrapped: false })
  eq('before the first', M.findPrevious('one two one', 'one', 8, false),
    { start: 0, length: 3, wrapped: false })
  eq('wraps to the end', M.findPrevious('one two one', 'one', 0, false),
    { start: 8, length: 3, wrapped: true })
  eq('no match', M.findPrevious('one', 'three', 3, false), null)
})

group('replace-all gets every non-overlapping match', () => {
  eq('two of four', M.findAll('aaaa', 'aa', false).map(m => m.start), [0, 2])
  eq('repeated words', M.findAll('one two one', 'one', false).map(m => m.start), [0, 8])
  eq('case-insensitive', M.findAll('One one', 'one', false).map(m => m.start), [0, 4])
  eq('case-sensitive', M.findAll('One one', 'one', true).map(m => m.start), [4])
  eq('a cap bounds the work', M.findAll('aaaa', 'a', false, 2).length, 2)
  eq('empty query', M.findAll('one', '', false), [])
  eq('case folding never shifts later matches',
    M.findAll('İ x İ x one', 'one', false).map(m => m.start), [8])
  eq('metacharacters are literal',
    M.findAll('a.b a+b', '.', false).map(m => m.start), [1])
})

group('a byte-order mark is not document text', () => {
  eq('bom stripped', M.normalize('\uFEFFhello'), 'hello')
  eq('bom after content is kept', M.normalize('a\uFEFFb'), 'a\uFEFFb')
})

section('undo snapshots')
group('the persisted form drops unusable rows', () => {
  const clean = M.undoSnapshots([
    { text: 'a', cursor: 3 },
    { text: 7, cursor: 1 },
    null,
    { text: 'b', cursor: -4 }
  ], 10)
  eq('two rows survive', clean.length, 2)
  eq('text is kept', clean[0].text, 'a')
  eq('a negative cursor clamps', clean[1].cursor, 0)
  eq('the newest entries survive the cap',
    M.undoSnapshots([{ text: 'a' }, { text: 'b' }, { text: 'c' }], 2)
      .map(s => s.text), ['b', 'c'])
  eq('a missing list is empty', M.undoSnapshots(undefined, 5), [])
})

section('diff marks')
group('an unchanged document has no marks', () => {
  eq('identical', M.lineDiff('a\nb', 'a\nb'), ['', ''])
  eq('both empty', M.lineDiff('', ''), [''])
})

group('an added line is marked', () => {
  eq('inserted in the middle', M.lineDiff('a\nb', 'a\nx\nb'), ['', 'added', ''])
  eq('appended', M.lineDiff('a', 'a\nb\nc'), ['', 'added', 'added'])
  eq('first line of a fresh document', M.lineDiff('', 'hello'), ['added'])
})

group('an edited line is marked', () => {
  eq('changed', M.lineDiff('a\nb', 'a\nB'), ['', 'modified'])
  eq('replaced block', M.lineDiff('a\nb\nc\nd', 'a\nX\nY\nd'),
    ['', 'modified', 'modified', ''])
})

group('a deleted line leaves a red boundary', () => {
  eq('removed in the middle', M.lineDiff('a\nb\nc', 'a\nc'), ['', 'deleted'])
  eq('removed block', M.lineDiff('a\nb\nc\nd', 'a\nd'), ['', 'deleted'])
  eq('removed at the end', M.lineDiff('a\nb', 'a'), ['deletedEnd'])
})

group('only the changing middle is aligned', () => {
  const before = Array.from({ length: 40 }, (_, i) => 'line ' + i).join('\n')
  const after = before.replace('line 20', 'line twenty')
  const marks = M.lineDiff(before, after)
  eq('one edit among many', marks.filter(m => m === 'modified').length, 1)
  eq('its position', marks[20], 'modified')
})

finish()
