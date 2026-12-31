#!/usr/bin/env node

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const K = loadLib(path.join(SHELL_DIR,
  '../src/apps/text-editor/qml/TextEditor/TextEditorKeys.js'))

// Qt 6 key and modifier constants (QKeyCombination / Qt::KeyboardModifier).
const Qt = {
  ControlModifier: 0x04000000,
  MetaModifier: 0x08000000,
  ShiftModifier: 0x02000000,
  AltModifier: 0x01000000,
  Key_Escape: 0x01000000,
  Key_Tab: 0x01000001,
  Key_Backspace: 0x01000003,
  Key_Return: 0x01000004,
  Key_Enter: 0x01000005,
  Key_Delete: 0x01000007,
  Key_Home: 0x01000010,
  Key_End: 0x01000011,
  Key_Left: 0x01000012,
  Key_Up: 0x01000013,
  Key_Right: 0x01000014,
  Key_Down: 0x01000015,
  Key_PageUp: 0x01000016,
  Key_PageDown: 0x01000017,
  Key_A: 0x41,
  Key_B: 0x42,
  Key_C: 0x43,
  Key_D: 0x44,
  Key_E: 0x45,
  Key_F: 0x46,
  Key_R: 0x52,
  Key_V: 0x56,
  Key_W: 0x57
}

const event = (key, modifiers = 0, text = '') => ({ key, modifiers, text })
const normal = { mode: 'normal', replace: false }
const insert = { mode: 'insert', replace: false }
const replacing = { mode: 'insert', replace: true }
const command = { mode: 'command', replace: false }

suite('text-editor-keys', 'Text Editor pure Vim key translation')

section('modifier classification')
eq('control and meta both count as ctrl',
  K.modifiersOf(event(Qt.Key_W, Qt.ControlModifier | Qt.MetaModifier), Qt).ctrl, true)
eq('shift is independent of ctrl',
  K.modifiersOf(event(Qt.Key_V, Qt.ControlModifier | Qt.ShiftModifier), Qt).shift, true)
eq('alt is not ctrl',
  K.modifiersOf(event(Qt.Key_B, Qt.AltModifier), Qt).alt, true)

section('normal mode')
eq('plain character comes from event text',
  K.normalKeyForEvent(event(Qt.Key_A, 0, 'a'), Qt), 'a')
eq('empty text is swallowed',
  K.normalKeyForEvent(event(Qt.Key_A, 0, ''), Qt), '')
eq('Backspace maps to h', K.normalKeyForEvent(event(Qt.Key_Backspace), Qt), 'h')
eq('Delete maps to x', K.normalKeyForEvent(event(Qt.Key_Delete), Qt), 'x')
eq('shifted Enter maps to S-Enter',
  K.normalKeyForEvent(event(Qt.Key_Return, Qt.ShiftModifier), Qt), 'S-Enter')
eq('Ctrl+R maps to C-r',
  K.normalKeyForEvent(event(Qt.Key_R, Qt.ControlModifier), Qt), 'C-r')
eq('unsupported Ctrl key is swallowed',
  K.normalKeyForEvent(event(Qt.Key_A, Qt.ControlModifier, 'a'), Qt), '')
eq('motion keys are named',
  [Qt.Key_Left, Qt.Key_Up, Qt.Key_Right, Qt.Key_Down, Qt.Key_Home,
    Qt.Key_End, Qt.Key_PageUp, Qt.Key_PageDown, Qt.Key_Tab]
    .map(key => K.normalKeyForEvent(event(key), Qt)),
  ['Left', 'Up', 'Right', 'Down', 'Home', 'End', 'PageUp', 'PageDown', 'Tab'])

section('command mode')
eq('Enter submits', K.commandKeyForEvent(event(Qt.Key_Return), Qt), 'Enter')
eq('shifted Enter accepts search',
  K.commandKeyForEvent(event(Qt.Key_Enter, Qt.ShiftModifier), Qt), 'S-Enter')
eq('Escape cancels', K.commandKeyForEvent(event(Qt.Key_Escape), Qt), 'Escape')
eq('Ctrl+W edits a word',
  K.commandKeyForEvent(event(Qt.Key_W, Qt.ControlModifier), Qt), 'C-w')
eq('Alt+B moves a word',
  K.commandKeyForEvent(event(Qt.Key_B, Qt.AltModifier), Qt), 'A-b')
eq('Alt+A and Alt+F both move forward',
  [K.commandKeyForEvent(event(Qt.Key_A, Qt.AltModifier), Qt),
    K.commandKeyForEvent(event(Qt.Key_F, Qt.AltModifier), Qt)], ['A-f', 'A-f'])
eq('Ctrl+A maps to C-a',
  K.commandKeyForEvent(event(Qt.Key_A, Qt.ControlModifier, 'a'), Qt), 'C-a')
eq('unmapped modifier key is swallowed',
  K.commandKeyForEvent(event(Qt.Key_V, Qt.ControlModifier, 'v'), Qt), '')

section('insert and replace modes')
eq('insert passes text to the editor',
  K.vimKeyForEvent(event(Qt.Key_A, 0, 'a'), insert, Qt),
  { handled: false, key: '', paste: false })
eq('insert Escape leaves the mode',
  K.vimKeyForEvent(event(Qt.Key_Escape), insert, Qt),
  { handled: true, key: 'Escape', paste: false })
eq('insert Ctrl+W deletes a word',
  K.vimKeyForEvent(event(Qt.Key_W, Qt.ControlModifier), insert, Qt),
  { handled: true, key: 'C-w', paste: false })
eq('replace mode sends text',
  K.vimKeyForEvent(event(Qt.Key_A, 0, 'a'), replacing, Qt),
  { handled: true, key: 'a', paste: false })
eq('replace mode swallows unmapped keys',
  K.vimKeyForEvent(event(Qt.Key_A, 0, ''), replacing, Qt),
  { handled: false, key: '', paste: false })
eq('replace Backspace deletes one character',
  K.replaceKeyForEvent(event(Qt.Key_Backspace), Qt), 'Backspace')

section('clipboard routing')
eq('Ctrl+Shift+V pastes the system clipboard',
  K.vimKeyForEvent(event(Qt.Key_V, Qt.ControlModifier | Qt.ShiftModifier), normal, Qt),
  { handled: true, key: '', paste: true })
eq('plain Ctrl+V is swallowed, not pasted',
  K.vimKeyForEvent(event(Qt.Key_V, Qt.ControlModifier), normal, Qt),
  { handled: true, key: '', paste: false })

section('mode dispatch')
eq('normal mode uses the normal table',
  K.vimKeyForEvent(event(Qt.Key_Delete), normal, Qt),
  { handled: true, key: 'x', paste: false })
eq('unmapped Ctrl chord falls through to native bindings',
  K.vimKeyForEvent(event(Qt.Key_A, Qt.ControlModifier, 'a'), normal, Qt),
  { handled: false, key: '', paste: false })
eq('empty plain text is swallowed',
  K.vimKeyForEvent(event(Qt.Key_A, 0, ''), normal, Qt),
  { handled: true, key: '', paste: false })
eq('command mode uses the command table',
  K.vimKeyForEvent(event(Qt.Key_Backspace), command, Qt),
  { handled: true, key: 'Backspace', paste: false })

eq('non-object event does not throw',
  K.vimKeyForEvent({}, normal, Qt).handled, true)

finish()
