#!/usr/bin/env node
// Suite: src/apps/file-manager/qml/FileManager/FileManagerNoticeLayout.js -
// the bottom-anchored stack offsets of the operation notice pile.
//
// The geometry is pure: every card's y is derived eagerly from the entry list,
// the measured heights and the gap, so the read path stays a binding with no
// feedback loop. Cases cover anchor order, gaps, remeasurement and missing or
// malformed entries.

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import {
  suite, section, group, eq, is, finish, SHELL_DIR,
} from '../../../../../tests/shell/lib/assert.mjs'

const NL = loadLib(path.join(SHELL_DIR, '../src/apps/file-manager/qml/FileManager/FileManagerNoticeLayout.js'))

suite('file-manager-notice-layout', 'FileManagerNoticeLayout - bottom-anchored notice stack geometry')

section('stackOffsets - anchor order and spacing')
group('one card sits exactly at the bottom anchor', () => {
  eq('empty list has no offsets', NL.stackOffsets([], 6), {})
  eq('single card with no height', NL.stackOffsets([{ noticeId: 1 }], 6), { 1: 0 })
  eq('single card sits at minus its height', NL.stackOffsets([{ noticeId: 1, cardHeight: 70 }], 6), { 1: -70 })
})

group('newest card takes the bottom slot', () => {
  const entries = [
    { noticeId: 1, cardHeight: 80 },
    { noticeId: 2, cardHeight: 40 },
  ]
  eq('with no gap', NL.stackOffsets(entries, 0), { 1: -120, 2: -40 })
  eq('with a 6px gap', NL.stackOffsets(entries, 6), { 1: -126, 2: -40 })
  eq('three cards stack upward with the gap between them',
    NL.stackOffsets(entries.concat([{ noticeId: 3, cardHeight: 60 }]), 6),
    { 1: -192, 2: -106, 3: -60 })
})

section('remeasurement and resilience')
group('a height change moves only the cards above it', () => {
  const entries = [
    { noticeId: 1, cardHeight: 80 },
    { noticeId: 2, cardHeight: 45 },
    { noticeId: 3, cardHeight: 60 },
  ]
  eq('before remeasure', NL.stackOffsets(entries, 6), { 1: -197, 2: -111, 3: -60 })
  eq('after remeasure',
    NL.stackOffsets([entries[0], { noticeId: 2, cardHeight: 55 }, entries[2]], 6),
    { 1: -207, 2: -121, 3: -60 })
  eq('the bottom card never moves',
    NL.stackOffsets(entries, 6)[3], -60)
})

group('malformed inputs do not corrupt the stack', () => {
  eq('null list', NL.stackOffsets(null, 6), {})
  eq('undefined list', NL.stackOffsets(undefined, 6), {})
  eq('non-numeric gap and height', NL.stackOffsets([{ noticeId: 7, cardHeight: "bad" }], "bad"), { 7: 0 })
  eq('null holes are skipped',
    NL.stackOffsets([null, { noticeId: 4, cardHeight: 30 }, undefined, { noticeId: 5, cardHeight: 20 }], 5),
    { 4: -55, 5: -20 })
})

group('the result is a plain map keyed by noticeId', () => {
  const out = NL.stackOffsets([{ noticeId: 9, cardHeight: 10 }], 6)
  eq('prototype is plain', Object.getPrototypeOf(out), Object.prototype)
  is('new object on every call', NL.stackOffsets([], 6) !== out, v => v === true)
})

finish()
