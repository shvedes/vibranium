#!/usr/bin/env node
// Suite: MenuAction.js - pure decision rules for the menu's shared row actions.
//
// These tests never load QML. They pin the tokenization, numeric parsing and
// stepping, staged-flow backtrack and delete-confirmation rules that
// MenuRowActions.qml delegates to, so a UI path and an IPC path cannot drift
// apart or regress into shell-injection / wrong-stage answers.

import path from 'node:path'
import { loadLib } from '../../../../../../../tests/shell/lib/qmlloader.mjs'
import {
  suite, section, group, eq, is, finish, SHELL_DIR,
} from '../../../../../../../tests/shell/lib/assert.mjs'

suite('menu-action')

const A = loadLib(path.join(SHELL_DIR, '../src/ui-kit/Vibranium/Common/Menu/MenuAction.js'))

section('call specs')
group('a valid spec splits into target, method and args', () => {
  const c = A.callSpec('fontPicker pick %v a%v')
  eq('target', 'fontPicker', c.target)
  eq('method', 'pick', c.method)
  eq('args', ['%v', 'a%v'], c.args)
  eq('extra whitespace is ignored', 1, A.callSpec('  a   b  c ').args.length)
})

group('a spec with fewer than two tokens is not a call', () => {
  eq('empty', null, A.callSpec(''))
  eq('undefined', null, A.callSpec(undefined))
  eq('one token', null, A.callSpec('fontPicker'))
  eq('whitespace', null, A.callSpec('   '))
})

group('standalone app routing consults one owned id table', () => {
  const ids = { audioSettings: true, mediaPlayer: true }
  eq('standalone target', true, A.isStandalone('audioSettings', ids))
  eq('shell registry target', false, A.isStandalone('fontPicker', ids))
  eq('missing table', false, A.isStandalone('audioSettings', null))
  eq('prototype key is not an app', false, A.isStandalone('toString', ids))
})

section('numeric decisions')
group('numericSeed falls back from live value to row value to min', () => {
  eq('live value wins', 12, A.numericSeed({ value: 4, min: 1 }, 12))
  eq('row value when live is null', 4, A.numericSeed({ value: 4, min: 1 }, null))
  eq('min when neither exists', 1, A.numericSeed({ min: 1 }, undefined))
  eq('non-numeric fallback uses min', 3, A.numericSeed({ min: 3 }, 'garbage'))
  eq('zero is a valid live value', 0, A.numericSeed({ min: 3 }, 0))
  eq('no item', 0, A.numericSeed(null, 7))
})

group('stepValue clamps and quantizes', () => {
  eq('one step up', 6, A.stepValue(5, 1, 1, 0, 10))
  eq('one step down', 4, A.stepValue(5, -1, 1, 0, 10))
  eq('fractional step', 1.05, A.stepValue(1, 1, 0.05, 0, 10))
  eq('clamped at hi', 10, A.stepValue(9.9, 1, 1, 0, 10))
  eq('clamped at lo', 0, A.stepValue(0.1, -1, 1, 0, 10))
  eq('float drift is quantized', 0.3, A.stepValue(0.1, 1, 0.2, 0, 1))
})

group('commitNumeric parses a leading decimal then clamps', () => {
  eq('plain integer', 7, A.commitNumeric('7', 0, 10))
  eq('leading number in text', 7, A.commitNumeric('7px', 0, 10))
  eq('clamped high', 10, A.commitNumeric('99', 0, 10))
  eq('clamped low', 0, A.commitNumeric('-5', 0, 10))
  eq('quantized to step precision', 1.25, A.commitNumeric('1.2504', 0, 10))
  eq('empty is not a commit', null, A.commitNumeric('', 0, 10))
  eq('non-numeric is not a commit', null, A.commitNumeric('abc', 0, 10))
})

section('flow backtrack')
group('revisiting a stage clears its own and later answers', () => {
  const flow = { index: 2, values: { 0: 'a', 1: 'b', 2: 'c' }, visited: [0, 1, 2] }
  const back = A.flowBacktrack(flow, 2)
  eq('index moves back one', 1, back.index)
  eq('earlier answer kept', 'a', back.values[0])
  eq('revisited answer dropped', undefined, back.values[1])
  eq('later answer dropped', undefined, back.values[2])
  eq('visited truncated and retipped', [0, 1], back.visited)
  eq('source flow untouched', 2, flow.index)
  eq('source values untouched', 'c', flow.values[2])
})

group('a backtrack over skipped stages lands on the last visited step', () => {
  const flow = { index: 3, values: { 0: 'a', 2: 'c' }, visited: [0, 2, 3] }
  const back = A.flowBacktrack(flow, 3)
  eq('lands on visited predecessor', 2, back.index)
  eq('skipped stage 1 stays absent', undefined, back.values[1])
  eq('visited excludes the abandoned tip', [0, 2], back.visited)
})

group('a flow with no usable history falls back one index', () => {
  const back = A.flowBacktrack({ values: { 0: 'a' }, visited: [2] }, 2)
  eq('index', 1, back.index)
  eq('values below the new index survive', 'a', back.values[0])
  eq('visited', [1], back.visited)
  eq('empty flow is safe', [0], A.flowBacktrack(null, 1).visited)
})

section('delete confirmation')
group('only a row with delCommand has a delete confirmation', () => {
  eq('no command', null, A.deleteConfirm({ label: 'Item' }))
  eq('empty command', null, A.deleteConfirm({ label: 'Item', delCommand: '' }))
  const d = A.deleteConfirm({ label: 'Font', delCommand: '@forget' })
  eq('two stages', 2, d.stages)
  eq('hint names the row', 'Press Delete again to remove Font', d.hint)
  eq('armed markup', '<b><u>Press Delete again to confirm removal</u></b>', d.armed)
  eq('label', 'Remove Font', d.label)
  eq('missing label falls back', 'Press Delete again to remove this item',
    A.deleteConfirm({ delCommand: 'rm %v' }).hint)
})

finish()
