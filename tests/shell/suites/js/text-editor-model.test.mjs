#!/usr/bin/env node
// Suite: features/apps/textEditor/TextEditorModel.mjs - the editor's pure layer.
//
// Line geometry, cursor arithmetic, search and the font ladder are decided
// without a TextEdit, so they are pinned here rather than in a window probe.
import * as M from '../../../../src/apps/text-editor/qml/TextEditor/TextEditorModel.mjs'
import { LineIndex, TextBuffer } from '../../../../src/apps/text-editor/qml/TextEditor/TextEditorBuffer.mjs'
import { suite, section, group, eq, is, ne, finish } from '../../lib/assert.mjs'

const startsOf = value => M.lineStartsOf(value)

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
group('block edits preserve content and line offsets across boundaries', () => {
  let text = 'wide 😀 tab\t line\n'.repeat(2400)
  const buffer = new TextBuffer(text)
  let index = new LineIndex(M.lineStartsOf(text))
  const edits = [
    [0, 0, 'header\n'],
    [511 * 18, 514 * 18, 'first\nsecond\n'],
    [16380, 16398, '😀'],
    [32768, 32768, '\n'],
    [15, 32001, ''],
    [0, null, ''],
    [0, 0, '\nlast\n']
  ]
  for (const [start, maybeEnd, added] of edits) {
    const end = maybeEnd ?? text.length
    eq('range slice', buffer.slice(start, end), text.slice(start, end))
    buffer.replace(start, end, added)
    index = index.replace(start, end, added)
    text = text.slice(0, start) + added + text.slice(end)
    eq('document text', buffer.text(), text)
    eq('document length', buffer.length, text.length)
    eq('line starts', Array.from({ length: index.length }, (_, i) => index.at(i)), M.lineStartsOf(text))
    eq('lookup at end', M.lineForOffset(index, text.length), index.length)
  }
})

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
  eq('blank', M.countWords('   \n\t '), 0)
  eq('words', M.countWords('  one  two\nthree '), 3)
  eq('punctuation stays attached', M.countWords('hello, world!'), 2)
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
  eq('line starts', JSON.stringify(M.lineStartsOf('one two\né中 😀')), '[0,8]')
  eq('word count', M.countWords('one two\né中 😀'), 4)
  eq('byte size', M.byteLength('one two\né中 😀'), 18)
  eq('unicode whitespace separates words', M.countWords('a\u00a0b\u2003c'), 3)
  eq('surrogate pair is four bytes', M.byteLength('😀x'), 5)
  eq('empty document still has one line', M.lineStartsOf('').length, 1)
})

group('the title is the final path component', () => {
  eq('file', M.titleForPath('/home/user/notes.txt'), 'notes.txt')
  eq('directory', M.titleForPath('/home/user/notes/'), 'notes')
  eq('bare name', M.titleForPath('notes.md'), 'notes.md')
  eq('empty', M.titleForPath(''), 'Untitled')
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

section('diff marks')
group('pending marks follow changed rows before the saved diff arrives', () => {
  function project(text, runs, start, end, added) {
    const before = new LineIndex(startsOf(text))
    const after = before.replace(start, end, added)
    return M.projectDiffRuns(runs, before, after, [start, text.slice(start, end), added],
      text.length - (end - start) + added.length)
  }
  eq('a first keystroke marks its row', project('ab\ncd', [], 1, 1, '!'),
    [[0, 1, 'modified']])
  const runs = [[1, 2, 'added'], [2, 4, 'modified']]
  eq('typing on an added row reuses the marks',
    project('a\nb\nc\nd', runs, 3, 3, '!') === runs, true)
  eq('inserting at line start shifts an intact marked row', project('a\nb\nc\nd', runs, 2, 2, 'x\n'),
    [[1, 3, 'added'], [3, 5, 'modified']])
  eq('appending after the last row leaves it intact', project('ab', [], 2, 2, '\ncd'),
    [[1, 2, 'added']])
  eq('deleting a full row marks the retained boundary', project('a\nb\nc\nd', [[3, 4, 'modified']], 2, 4, ''),
    [[1, 2, 'deleted'], [2, 3, 'modified']])
  eq('merging rows splits a run around the deletion boundary', project('ab\ncd\nef\ngh', [[0, 4, 'added']], 1, 5, ''),
    [[0, 1, 'modified'], [1, 3, 'added']])
})

group('the line index and byte count stand alone', () => {
  const text = 'one\ntwo\nthree'
  eq('the same line starts', M.lineStartsOf(text), [0, 4, 8])
  eq('the same byte count', M.byteLength(text), 13)
  eq('the same words', M.countWords(text), 3)
  eq('non-ASCII bytes are counted', M.byteLength('a\u00e9'), 3)
  eq('an astral character is four bytes', M.byteLength('\ud83d\ude00'), 4)
})

finish()
