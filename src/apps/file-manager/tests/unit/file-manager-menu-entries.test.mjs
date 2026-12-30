#!/usr/bin/env node

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const Menus = loadLib(path.join(SHELL_DIR,
  '../src/apps/file-manager/qml/FileManager/FileManagerMenuEntries.js'))

const labels = entries => entries.map(entry => entry.label ?? "---")
const checked = entries => entries.filter(entry => entry.checked === true)
  .map(entry => entry.payload)

suite('file-manager-menu-entries', 'File Manager sort and group menu entries')

section('sort cascade')
const asc = Menus.sortCascadeEntries('name', false, false, true, false)
eq('sort entries keep their order with separators',
  labels(asc),
  ['Name', 'Size', 'Modified', 'Type', 'Git', 'Created', '---',
    'Ascending', 'Descending', '---', 'Hidden files last', 'Folders first', 'Tree view'])
eq('the current sort key and direction are checked',
  checked(Menus.sortCascadeEntries('name', false, false, false, false)),
  ['sort:name', 'direction:asc'])
eq('ascending is selected when not descending', checked(asc).includes('direction:asc'), true)
eq('the defaults check folders first only',
  checked(Menus.sortCascadeEntries('size', true, false, true, false)),
  ['sort:size', 'direction:desc', 'foldersFirst'])
eq('stored toggles mark their entries',
  checked(Menus.sortCascadeEntries('modified', true, true, false, true)),
  ['sort:modified', 'direction:desc', 'hiddenLast', 'tree'])
eq('payloads identify every choice',
  asc.filter(entry => entry.payload).map(entry => entry.payload),
  ['sort:name', 'sort:size', 'sort:modified', 'sort:type', 'sort:git', 'sort:created',
    'direction:asc', 'direction:desc', 'hiddenLast', 'foldersFirst', 'tree'])
eq('a separator has no label or payload',
  asc.filter(entry => entry.separator === true).length, 2)

section('group cascade')
const none = Menus.groupCascadeEntries('none')
eq('group entries keep their order with a separator',
  labels(none),
  ["Don't group", '---', 'Name', 'Type', 'Size', 'Date modified', 'Date created'])
eq('only the current group key is checked', checked(none), ['group:none'])
eq('every group key maps to its payload',
  none.filter(entry => entry.payload).map(entry => entry.payload),
  ['group:none', 'group:name', 'group:type', 'group:size', 'group:modified', 'group:created'])
eq('an unknown group key checks nothing', checked(Menus.groupCascadeEntries('later')), [])
eq('group entries are radio rows',
  none.filter(entry => entry.payload).every(entry => entry.indicator === 'radio'), true)

finish()
