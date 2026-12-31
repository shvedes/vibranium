#!/usr/bin/env node
// Suite: the shared tooltip placement engine.
//
// ToolTip.js is pure geometry, so every flip, clamp and size cap is asserted
// directly: no QML, no window, no compositor. The suite is deliberately a
// table of edge cases - an anchor at each window edge, a bubble larger than
// its bounds, and both cross-axis alignments - because those are exactly the
// cases the old per-surface offsets got wrong.

import path from 'node:path'
import { loadLib } from '../../../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, group, eq, finish, SHELL_DIR } from '../../../../../../../tests/shell/lib/assert.mjs'

const P = loadLib(path.join(SHELL_DIR, '../src/ui-kit/Vibranium/Common/Ui/ToolTip.js'))

const BOUNDS = { width: 800, height: 600 }
const SIZE = { width: 100, height: 30 }

function anchor(x, y, width = 40, height = 20) {
  return { x, y, width, height }
}

function place(overrides) {
  return P.place(Object.assign({
    anchor: anchor(300, 100),
    bounds: BOUNDS,
    size: SIZE,
    preferred: 'bottom',
    align: 'center',
    gap: 6,
    edge: 10,
  }, overrides))
}

suite('tooltip-placement', 'side selection, flips, clamps and size caps for one bubble')

section('the preferred side wins while it has room')
group('below an anchor', () => {
  const r = place()
  eq('side', r.side, 'bottom')
  eq('centred under the anchor', r.x, 270)
  eq('one gap below it', r.y, 126)
  eq('fitted width', r.width, 100)
  eq('fitted height', r.height, 30)
})

group('above an anchor', () => {
  const r = place({ preferred: 'top', anchor: anchor(300, 200) })
  eq('side', r.side, 'top')
  eq('one gap above it', r.y, 164)
  eq('and still centred', r.x, 270)
})

group('left of an anchor', () => {
  const r = place({ preferred: 'left', anchor: anchor(400, 200) })
  eq('side', r.side, 'left')
  eq('one gap to the left', r.x, 294)
  eq('vertically centred', r.y, 195)
})

group('right of an anchor', () => {
  const r = place({ preferred: 'right', anchor: anchor(200, 200) })
  eq('side', r.side, 'right')
  eq('one gap to the right', r.x, 246)
  eq('vertically centred', r.y, 195)
})

section('insufficient room flips to the opposite side')
group('a bottom hint at the window floor opens above', () => {
  const r = place({ anchor: anchor(300, 560) })
  eq('side', r.side, 'top')
  eq('above the anchor', r.y, 524)
})

group('a top hint at the window ceiling opens below', () => {
  const r = place({ preferred: 'top', anchor: anchor(300, 4) })
  eq('side', r.side, 'bottom')
  eq('below the anchor', r.y, 30)
})

group('a left hint at the window edge opens right', () => {
  const r = place({ preferred: 'left', anchor: anchor(20, 200) })
  eq('side', r.side, 'right')
  eq('right of the anchor', r.x, 66)
})

group('a right hint at the window edge opens left', () => {
  const r = place({ preferred: 'right', anchor: anchor(760, 200) })
  eq('side', r.side, 'left')
  eq('left of the anchor', r.x, 654)
})

group('when neither vertical side fits, a perpendicular one does', () => {
  // Seven rows of 80px leave no 30px band above or below the anchor.
  const r = place({
    anchor: anchor(300, 250, 40, 60),
    bounds: { width: 800, height: 130 },
    preferred: 'bottom',
  })
  eq('falls to a horizontal side', r.side === 'left' || r.side === 'right', true)
  eq('and stays inside', r.x >= 10 && r.x + r.width <= 790, true)
})

section('the cross axis is clamped, never clipped')
group('an anchor at the left edge', () => {
  const r = place({ anchor: anchor(0, 100) })
  eq('keeps the border inset', r.x, 10)
  eq('still below', r.y, 126)
})

group('an anchor at the right edge', () => {
  const r = place({ anchor: anchor(760, 100) })
  eq('ends at the border inset', r.x, 690)
  eq('and the right edge is whole', r.x + r.width, 790)
})

group('a bubble wider than the bounds', () => {
  const r = place({
    anchor: anchor(20, 100),
    bounds: { width: 120, height: 300 },
    size: { width: 400, height: 30 },
  })
  eq('capped to the inset bounds', r.width, 100)
  eq('and parked at the inset', r.x, 10)
  eq('so the right edge is still inside', r.x + r.width, 110)
})

group('a bubble taller than the bounds', () => {
  const r = place({
    anchor: anchor(100, 10),
    bounds: { width: 300, height: 40 },
    size: { width: 100, height: 200 },
  })
  eq('capped to the inset bounds', r.height, 20)
  eq('and parked at the inset', r.y, 10)
  eq('so the bottom edge is still inside', r.y + r.height, 30)
})

section('alignment')
group('start and end line the bubble up with the anchor edges', () => {
  eq('start', place({ align: 'start' }).x, 300)
  eq('end', place({ align: 'end' }).x, 240)
  eq('centre', place({ align: 'center' }).x, 270)
})

group('the cross-axis alignment applies to horizontal sides', () => {
  eq('start above', place({ preferred: 'left', anchor: anchor(400, 200), align: 'start' }).y, 200)
  eq('end above', place({ preferred: 'left', anchor: anchor(400, 200), align: 'end' }).y, 190)
})

group('an unknown alignment falls back to centre', () => {
  eq('unknown', place({ align: 'diagonal' }).x, 270)
})

section('defaults and malformed input')
group('defaults are the shell tokens', () => {
  const r = P.place({
    anchor: anchor(300, 100),
    bounds: BOUNDS,
    size: SIZE,
  })
  eq('bottom', r.side, 'bottom')
  eq('centre', r.x, 270)
  eq('six-pixel gap', r.y, 126)
})

group('unknown sides fall back to bottom', () => {
  eq('unknown', place({ preferred: 'sideways' }).side, 'bottom')
})

group('missing and non-numeric fields are safe', () => {
  const r = P.place({})
  eq('x is a number', Number.isFinite(r.x), true)
  eq('y is a number', Number.isFinite(r.y), true)
  eq('width is a number', Number.isFinite(r.width), true)
  eq('height is a number', Number.isFinite(r.height), true)
})

group('negative sizes and gaps are treated as zero', () => {
  const r = place({ size: { width: -20, height: -5 }, gap: -4, edge: -9 })
  eq('width', r.width, 0)
  eq('height', r.height, 0)
  eq('x', r.x, 320)
  eq('y', r.y, 120)
})

group('a zero bounds is not a reason to divide by it', () => {
  const r = P.place({ bounds: { width: 0, height: 0 }, size: SIZE })
  eq('falls back to the preferred side', r.side, 'bottom')
  eq('with finite coordinates', Number.isFinite(r.x) && Number.isFinite(r.y), true)
})

section('available space helpers')
eq('width inside the insets', P.availableWidth(BOUNDS, 10), 780)
eq('height inside the insets', P.availableHeight(BOUNDS, 10), 580)
eq('a bounds smaller than two insets has no room', P.availableWidth({ width: 8 }, 10), 0)
eq('the default inset is ten', P.availableWidth(BOUNDS), 780)

section('determinism and purity')
group('every coordinate is an integer', () => {
  const r = place({ anchor: anchor(300.4, 100.6) })
  eq('x', r.x, Math.round(r.x))
  eq('y', r.y, Math.round(r.y))
})

group('the inputs are not mutated', () => {
  const a = anchor(300, 100)
  const b = { width: 800, height: 600 }
  const s = { width: 100, height: 30 }
  place({ anchor: a, bounds: b, size: s })
  eq('anchor', a, anchor(300, 100))
  eq('bounds', b, { width: 800, height: 600 })
  eq('size', s, { width: 100, height: 30 })
})

group('the same request produces the same answer', () => {
  eq('repeatable', place({ anchor: anchor(12.5, 41.2) }), place({ anchor: anchor(12.5, 41.2) }))
})

finish()
