#!/usr/bin/env node
import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const Selection = loadLib(path.join(SHELL_DIR,
  '../src/tools/file-picker-portal/qml/PickerSelectionLogic.js'))

suite('picker-selection-logic', 'portal picker selection and movement rules')

const rows = ['/a', '/b', '/c', '/d', '/e'].map(p => ({
  path: p, name: p.slice(1), isDir: false
}))
const qt = { ControlModifier: 1, ShiftModifier: 2 }

section('visual movement')
eq('Down with no selection picks the first row',
  Selection.moveIndex(rows, '', 1), 0)
eq('Up with no selection picks the last row',
  Selection.moveIndex(rows, '', -1), rows.length - 1)
eq('Down from a selected row moves one step',
  Selection.moveIndex(rows, '/b', 1), 2)
eq('Up from a selected row moves one step',
  Selection.moveIndex(rows, '/b', -1), 0)
eq('moving past the end clamps to the last row',
  Selection.moveIndex(rows, '/e', 1), rows.length - 1)
eq('moving before the start clamps to the first row',
  Selection.moveIndex(rows, '/a', -1), 0)
eq('an empty listing has no row to move to',
  Selection.moveIndex([], '', 1), -1)

section('modifier selection')
const shift = Selection.selectionForIndex(rows, 2, qt.ShiftModifier,
  { multiple: true, selectedPaths: ['/a'], anchorIndex: 0, anchorPath: '/a' }, qt)
eq('Shift selects the inclusive anchor range', shift.selectedPaths, ['/a', '/b', '/c'])
eq('Shift keeps the anchor path', shift.anchorPath, '/a')
eq('Shift keeps the anchor index', shift.anchorIndex, 0)
const ctrl = Selection.selectionForIndex(rows, 1, qt.ControlModifier,
  { multiple: true, selectedPaths: ['/a'], anchorIndex: 0, anchorPath: '/a' }, qt)
eq('Ctrl adds an unselected row', ctrl.selectedPaths, ['/a', '/b'])
eq('Ctrl moves the anchor to the clicked row', ctrl.anchorPath, '/b')
eq('Ctrl moves the anchor index too', ctrl.anchorIndex, 1)

finish()
