#!/usr/bin/env node
// Suite: features/apps/textEditor/TextEditorVim.js - the editor's Vim grammar.
//
// The window owns the TextEdit, undo snapshots and native insert sessions. The
// key grammar is pure, so counts, operators, visual ranges, text objects,
// search, registers and the command line are pinned here instead of through
// synthesized key events on a real window.
import path from 'node:path'
import { loadLib } from '../../lib/qmlloader.mjs'
import { suite, section, group, eq, is, finish } from '../../lib/assert.mjs'

const SHELL = path.resolve(import.meta.dirname, '..', '..', '..', '..', 'shell')
const V = loadLib(path.join(SHELL, 'features', 'apps', 'textEditor', 'TextEditorVim.js'))

suite('text-editor-vim', 'Text Editor Vim motions, operators, visual mode and commands')

function make(text, cursor = 0) {
  return V.initial(text, cursor)
}

function pressAll(state, keys) {
  let current = state
  let last = null
  for (const key of keys) {
    last = V.press(current, key)
    current = last.state
  }
  return last
}

section('motions')
group('horizontal and vertical motion follows Vim columns', () => {
  const s = make('alpha\nbeta\ngamma', 0)
  eq('l', pressAll(s, ['l']).cursor, 1)
  eq('counted l', pressAll(s, ['3', 'l']).cursor, 3)
  eq('h clamps at line start', pressAll(s, ['h']).cursor, 0)
  eq('j keeps the column', pressAll(s, ['2', 'l', 'j']).cursor, 8)
  eq('k keeps the column', pressAll(s, ['2', 'l', 'j', 'j', 'k']).cursor, 8)
  eq('j remembers the long-line column',
    pressAll(make('abcdef\nx\nabcdef', 4), ['j', 'j']).cursor, 13)
  eq('0 goes to the line start', pressAll(s, ['2', 'l', 'j', '0']).cursor, 6)
  eq('$ goes to the last character', pressAll(s, ['j', '$']).cursor, 9)
})

group('word motions', () => {
  const s = make('one two three', 0)
  eq('w', pressAll(s, ['w']).cursor, 4)
  eq('counted w', pressAll(s, ['2', 'w']).cursor, 8)
  eq('b', pressAll(s, ['w', 'w', 'b']).cursor, 4)
  eq('e', pressAll(s, ['e']).cursor, 2)
  eq('e from a word end reaches the next end',
    pressAll(make('one two three', 2), ['e']).cursor, 6)
  eq('big E from a word end reaches the next end',
    pressAll(make('one.two three', 2), ['E']).cursor, 6)
  eq('big W', pressAll(make('one.two three', 0), ['W']).cursor, 8)
})

group('file and paragraph motion', () => {
  const s = make('one\ntwo\nthree', 0)
  eq('G', pressAll(s, ['G']).cursor, 8)
  eq('count G', pressAll(s, ['2', 'G']).cursor, 4)
  eq('1G still goes to the first line', pressAll(s, ['1', 'G']).cursor, 0)
  eq('gg', pressAll(s, ['G', 'g', 'g']).cursor, 0)
  eq('count gg goes to that line', pressAll(s, ['3', 'g', 'g']).cursor, 8)
  eq(']', pressAll(make('one\n\ntwo', 0), [']']).cursor, 4)
  eq('}', pressAll(make('a(b)c', 0), ['}']).cursor, 1)
})

group('character search and bracket matching', () => {
  eq('f', pressAll(make('a(b)c', 0), ['f', '(']).cursor, 1)
  eq('counted f reaches the second match',
    pressAll(make('a,b,c,d', 0), ['2', 'f', ',']).cursor, 3)
  eq('t stops before', pressAll(make('a(b)c', 0), ['t', '(']).cursor, 0)
  eq('F backward', pressAll(make('a(b)c', 4), ['F', '(']).cursor, 1)
  eq('%', pressAll(make('a(b)c', 1), ['%']).cursor, 3)
})

group('repeated t searches move past the last stop', () => {
  const first = pressAll(make('a,b,c,d', 0), ['t', ','])
  eq('t stops before the first comma', first.cursor, 0)
  const second = pressAll(first.state, [';'])
  eq('; stops before the next comma', second.cursor, 2)
  const third = pressAll(second.state, [';'])
  eq(';; stops before the third comma', third.cursor, 4)
  eq(', walks back one stop', pressAll(third.state, [',']).cursor, 2)
})

section('operators')
group('delete, yank and put', () => {
  let s = make('alpha\nbeta\ngamma', 0)
  const x = pressAll(s, ['x'])
  eq('x removes one character', x.text, 'lpha\nbeta\ngamma')
  eq('x leaves the cursor on the next character', x.cursor, 0)

  s = make('alpha\nbeta\n', 0)
  const dd = pressAll(s, ['d', 'd'])
  eq('dd removes the line', dd.text, 'beta\n')
  eq('dd starts on the following line', dd.cursor, 0)

  s = make('alpha\nbeta\n', 2)
  const yy = pressAll(s, ['y', 'y'])
  eq('yy leaves text alone', yy.text, 'alpha\nbeta\n')
  const p = pressAll(yy.state, ['p'])
  eq('p puts the yanked line below', p.text, 'alpha\nalpha\nbeta\n')

  s = make('one two', 0)
  eq('dw removes the word and its space', pressAll(s, ['d', 'w']).text, 'two')
  s = make('one two', 0)
  eq('de removes through the word end', pressAll(s, ['d', 'e']).text, ' two')
})

group('named registers paste their own text', () => {
  const pasted = pressAll(make('one\ntwo', 0),
    ['"', 'a', 'y', 'y', 'j', 'y', 'y', '"', 'a', 'p'])
  eq('"ap uses register a, not the latest yank', pasted.text, 'one\ntwo\none\n')
})

group('a count is consumed by the command that runs', () => {
  const pasted = pressAll(make('one\ntwo\nthree', 0), ['y', 'y', '3', 'p'])
  eq('a finished command clears the count', pasted.state.count, '')
  eq('the next motion does not inherit the count',
    pressAll(pasted.state, ['j']).cursor, 8)
})

group('yanks publish the system-clipboard serial', () => {
  const visual = pressAll(make('one two', 0), ['v', 'l', 'y'])
  eq('visual y records the selected bytes', visual.state.clipboard, 'on')
  eq('visual y bumps the yank serial', visual.state.yankSerial, 1)
  const line = pressAll(make('one\ntwo', 0), ['y', 'y'])
  eq('yy records the line', line.state.clipboard, 'one\n')
  const deleted = pressAll(make('one', 0), ['x'])
  eq('delete does not masquerade as a copy', deleted.state.yankSerial, 0)
})

group('change enters insert and leaves the right cursor', () => {
  const s = make('one two', 0)
  const cw = pressAll(s, ['c', 'w'])
  eq('cw removes the word', cw.text, 'two')
  eq('cw enters insert', cw.mode, 'insert')
  eq('cw leaves the insertion point at the change', cw.cursor, 0)
})

group('line operators and text objects', () => {
  eq('cc empties the line and inserts', pressAll(make('alpha\nbeta', 0), ['c', 'c']).text, '\nbeta')
  eq('S empties the line without swallowing the next',
    pressAll(make('one\ntwo', 0), ['S']).text, '\ntwo')
  eq('S on an empty line keeps the next line',
    pressAll(make('\ntwo', 0), ['S']).text, '\ntwo')
  eq('3S replaces three lines with one empty line',
    pressAll(make('a\nb\nc\nd', 0), ['3', 'S']).text, '\nd')
  eq('D deletes to the end of the line', pressAll(make('alpha\nbeta', 2), ['D']).text, 'al\nbeta')
  eq('C enters insert', pressAll(make('alpha\nbeta', 2), ['C']).mode, 'insert')
  eq('2D deletes through the next line end',
    pressAll(make('one\ntwo\nthree\nfour', 0), ['2', 'D']).text, '\nthree\nfour')
  eq('3D from the second line deletes to the third line end',
    pressAll(make('one\ntwo\nthree\nfour', 4), ['3', 'D']).text, 'one\n')
  const changed = pressAll(make('one\ntwo\nthree', 0), ['2', 'C'])
  eq('2C empties the range', changed.text, '\nthree')
  eq('2C enters insert', changed.mode, 'insert')
  eq('diw removes a word', pressAll(make('one two', 4), ['d', 'i', 'w']).text, 'one ')
  eq('daw removes the word and space', pressAll(make('one two three', 4), ['d', 'a', 'w']).text, 'one three')
  eq('di( removes the contents', pressAll(make('a(b)c', 2), ['d', 'i', '(']).text, 'a()c')
  eq('da( removes the brackets', pressAll(make('a(b)c', 2), ['d', 'a', '(']).text, 'ac')
})

group('indent, join and case', () => {
  eq('>> indents', pressAll(make('alpha', 0), ['>', '>']).text, '  alpha')
  eq('J joins with a space', pressAll(make('one\ntwo', 0), ['J']).text, 'one two')
  eq('J creates an undo snapshot', pressAll(make('one\ntwo', 0), ['J']).snapshot, true)
  eq('3J joins three lines', pressAll(make('a\nb\nc\nd', 0), ['3', 'J']).text, 'a b c\nd')
  eq('4J joins the file', pressAll(make('a\nb\nc\nd', 0), ['4', 'J']).text, 'a b c d')
  eq('3gJ joins without spaces', pressAll(make('a\nb\nc\nd', 0), ['3', 'g', 'J']).text, 'abc\nd')
  eq('~ toggles the character under the cursor', pressAll(make('aBc', 1), ['~']).text, 'abc')
  const lower = pressAll(make('ONE\nTWO', 0), ['g', 'u', 'u'])
  eq('guu lowercases the line', lower.text, 'one\nTWO')
  eq('guu creates an undo snapshot', lower.snapshot, true)
  eq('gUU uppercases the line', pressAll(make('one\ntwo', 0), ['g', 'U', 'U']).text, 'ONE\ntwo')
  eq('r replaces one character', pressAll(make('abc', 1), ['r', 'Z']).text, 'aZc')
  const countedReplace = pressAll(make('abc', 1), ['5', 'r', 'X'])
  eq('counted r replaces to the line end', countedReplace.text, 'aXX')
  eq('counted r leaves the cursor on the last replacement', countedReplace.cursor, 2)
})

section('visual mode')
group('visual selections operate on the highlighted range', () => {
  let s = make('one two', 0)
  const d = pressAll(s, ['v', 'l', 'l', 'd'])
  eq('vll d removes the selection', d.text, ' two')
  eq('visual ends in normal mode', d.mode, 'normal')

  s = make('one\ntwo\nthree', 0)
  eq('visual y then p', pressAll(s, ['V', 'j', 'y', 'p']).text, 'one\none\ntwo\ntwo\nthree')

  s = make('one two', 4)
  eq('visual U uppercases', pressAll(s, ['v', 'l', 'U']).text, 'one TWo')
  eq('visual J joins the selected lines',
    pressAll(make('one\ntwo', 0), ['V', 'j', 'J']).text, 'one two')
  eq('visual J creates an undo snapshot',
    pressAll(make('one\ntwo', 0), ['V', 'j', 'J']).snapshot, true)
})

group('visual bracket and paragraph jumps extend the selection', () => {
  const s = make('a(b)c[d]e', 0)
  eq('} reaches the next bracket', pressAll(s, ['v', '}']).cursor, 1)
  eq('} again reaches the following bracket', pressAll(s, ['v', '}', '}']).cursor, 3)
  eq('counted } walks a pair at a time', pressAll(s, ['v', '2', '}']).cursor, 3)
  eq('{ walks back to a bracket', pressAll(s, ['v', '}', '}', '{']).cursor, 1)
  const selected = pressAll(make('a(b)c', 0), ['v', '}'])
  eq('the jump includes the bracket in the selection', selected.selectionEnd, 2)
  eq('] extends by paragraph', pressAll(make('one\n\ntwo', 0), ['v', ']']).cursor, 4)
  eq('[ walks the selection back', pressAll(make('one\n\ntwo', 5), ['v', '[']).cursor, 0)
})

section('search and commands')
group('Enter accepts a search and then cycles matches', () => {
  const s = make('one two one', 0)
  const found = pressAll(s, ['/', 'o', 'n', 'e', 'Enter'])
  eq('search starts after the cursor', found.cursor, 8)
  eq('Enter accepts and closes the prompt', found.mode, 'normal')
  const next = pressAll(found.state, ['Enter'])
  eq('another Enter wraps to the next match', next.cursor, 0)
  eq('cycling stays in normal mode', next.mode, 'normal')
  const previous = pressAll(next.state, ['S-Enter'])
  eq('Shift+Enter walks backward', previous.cursor, 8)
  eq('backward cycling stays in normal mode', previous.mode, 'normal')
  eq('n still uses the remembered query', pressAll(previous.state, ['n']).cursor, 0)
  const many = pressAll(make('one one one one one', 0),
    ['/', 'o', 'n', 'e', 'Enter'])
  eq('the search starts on the second match', many.cursor, 4)
  const later = pressAll(many.state, ['3', 'n'])
  eq('3n walks three matches', later.cursor, 16)
  eq('2N walks back two matches', pressAll(later.state, ['2', 'N']).cursor, 8)
  eq('2 Enter walks two matches', pressAll(many.state, ['2', 'Enter']).cursor, 12)
  eq('a counted search repeat clears its count', later.state.count, '')
  eq('3* lands on the third following match',
    pressAll(make('one x one x one x one', 0), ['3', '*']).cursor, 18)
  eq('case folding does not shift the match index',
    pressAll(make('İ x one', 0), ['/', 'o', 'n', 'e', 'Enter']).cursor, 4)
})

group('the accepted search stays highlighted until it is cleared', () => {
  const found = pressAll(make('one two one', 0), ['/', 'o', 'n', 'e', 'Enter'])
  eq('accepting keeps the highlight pattern', found.state.highlightSearch, 'one')
  eq('n keeps the highlight', pressAll(found.state, ['n']).state.highlightSearch, 'one')
  const nohl = pressAll(found.state, [':', 'n', 'o', 'h', 'Enter'])
  eq(':noh clears the highlight', nohl.state.highlightSearch, '')
  eq(':noh keeps the pattern for n', nohl.state.lastSearch, 'one')
  eq('n still works after :noh', pressAll(nohl.state, ['n']).state.lastSearch, 'one')
  eq('Escape clears the highlight',
    pressAll(found.state, ['Escape']).state.highlightSearch, '')
  eq('insert clears the highlight',
    pressAll(found.state, ['i']).state.highlightSearch, '')
  eq('a failed search is not highlighted',
    pressAll(make('one', 0), ['/', 'z', 'z', 'Enter']).state.highlightSearch, '')
})

group('command line routes file operations', () => {
  const save = pressAll(make('text', 0), [':', 'w', 'Enter'])
  eq('w asks the window to save', save.action, { type: 'save' })
  eq('the command line closes', save.mode, 'normal')

  const saveAs = pressAll(make('text', 0), [':', 'w', ' ', '/', 't', 'm', 'p', '/', 'x', 'Enter'])
  eq('w path asks for save-as', saveAs.action, { type: 'saveAs', path: '/tmp/x' })

  const line = pressAll(make('one\ntwo\nthree', 0), [':', '3', 'Enter'])
  eq('a line number moves the cursor', line.cursor, 8)

  const option = pressAll(make('text', 0), [':', 's', 'e', 't', ' ', 'n', 'o', 'w', 'r', 'a', 'p', 'Enter'])
  eq('set nowrap reaches the window', option.action, { type: 'option', name: 'wrap', value: false })
  const scrolloff = pressAll(make('text', 0),
    [':', 's', 'e', 't', ' ', 's', 'c', 'r', 'o', 'l', 'l', 'o', 'f', 'f', '=', '5', 'Enter'])
  eq('set scrolloff reaches the window', scrolloff.action,
    { type: 'option', name: 'scrolloff', value: 5 })
  const undolevels = pressAll(make('text', 0),
    [':', 's', 'e', 't', ' ', 'u', 'l', '=', '8', '0', 'Enter'])
  eq('set ul reaches the window', undolevels.action,
    { type: 'option', name: 'undolevels', value: 80 })

  const quitAll = pressAll(make('text', 0), [':', 'q', 'a', '!', 'Enter'])
  eq('qa! asks for a forced quit', quitAll.action, { type: 'quit', force: true })
  const zq = pressAll(make('text', 0), ['Z', 'Q'])
  eq('ZQ asks for a forced quit', zq.action, { type: 'quit', force: true })
})

group('substitute edits the requested lines', () => {
  const line = pressAll(make('one two one\nthree', 0),
    [':', 's', '/', 'o', 'n', 'e', '/', 'X', '/', 'g', 'Enter'])
  eq('the current line changes', line.text, 'X two X\nthree')
  const all = pressAll(make('one\ntwo\none', 0),
    [':', '%', 's', '/', 'o', 'n', 'e', '/', 'X', '/', 'g', 'Enter'])
  eq('the file range changes every line', all.text, 'X\ntwo\nX')
  const missing = pressAll(make('one', 0),
    [':', 's', '/', 'z', '/', 'x', '/', 'Enter'])
  eq('a miss is reported, not edited', missing.message, 'E486: Pattern not found: z')
  eq('a miss leaves the text alone', missing.text, 'one')
})

group('the command line has a real caret and readline motions', () => {
  let s = pressAll(make('text', 0), [':', 's', 'e', 't', ' ', 'w', 'r', 'a', 'p'])
  eq('typing builds the command', s.state.command, 'set wrap')
  s = pressAll(s.state, ['C-a'])
  eq('Ctrl+A goes to the start', s.state.commandCursor, 0)
  s = pressAll(s.state, ['C-e'])
  eq('Ctrl+E goes to the end', s.state.commandCursor, 8)
  s = pressAll(s.state, ['A-b'])
  eq('Alt+B jumps a word back', s.state.commandCursor, 4)
  s = pressAll(s.state, ['C-w'])
  eq('Ctrl+W erases the previous word', s.state.command, 'wrap')
  let b = pressAll(make('text', 0), [':', 'b', 'e', 'Backspace'])
  eq('Backspace erases at the caret', b.state.command, 'b')
  eq('Backspace moves the caret', b.state.commandCursor, 1)
  let d = pressAll(make('text', 0), [':', 'a', 'b', ' ', 'c', 'd'])
  d = pressAll(d.state, ['C-d'])
  eq('Ctrl+D erases the previous word too', d.state.command, 'ab ')
})

group('undo and redo are actions for the window', () => {
  eq('u asks for undo', pressAll(make('text', 0), ['u']).action.type, 'undo')
  eq('Ctrl+R asks for redo', pressAll(make('text', 0), ['C-r']).action.type, 'redo')
})

section('insert transitions')
group('insert commands set a mode and the right position', () => {
  eq('i stays put', pressAll(make('abc', 1), ['i']).mode, 'insert')
  eq('a moves after the cursor', pressAll(make('abc', 1), ['a']).cursor, 2)
  eq('A appends at line end', pressAll(make('abc', 0), ['A']).cursor, 3)
  eq('I goes to the first nonblank', pressAll(make('  abc', 4), ['I']).cursor, 2)
  const o = pressAll(make('abc', 0), ['o'])
  eq('o opens a line below', o.text, 'abc\n')
  eq('o inserts on the new line', o.cursor, 4)
  const oMid = pressAll(make('one\ntwo', 0), ['o'])
  eq('o opens a real line mid-document', oMid.text, 'one\n\ntwo')
  eq('o leaves the cursor on the new line', oMid.cursor, 4)
  const bigO = pressAll(make('one\ntwo', 5), ['O'])
  eq('O opens a line above', bigO.text, 'one\n\ntwo')
  eq('O leaves the cursor on the new line', bigO.cursor, 4)
  eq('escape returns to normal', pressAll(o.state, ['Escape']).mode, 'normal')
  eq('escape keeps the insertion position', pressAll(make('abc', 1), ['i', 'Escape']).cursor, 1)
  eq('escape clamps a caret past the end', pressAll(make('abc', 0), ['A', 'Escape']).cursor, 2)
})

finish()
