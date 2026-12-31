#!/usr/bin/env node
// Suite: the shared dropdown placement engine.
//
// DropdownPlace.js is pure geometry: the side choice, the height cap on each
// side, the cross-axis clamp and the last-resort fallback are asserted
// directly, so a dropdown cannot flip over its own trigger or spill past the
// surface without a test noticing.

import path from 'node:path'
import { loadLib } from '../../../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, group, eq, is, finish, SHELL_DIR } from '../../../../../../../tests/shell/lib/assert.mjs'

const P = loadLib(path.join(SHELL_DIR, '../src/ui-kit/Vibranium/Common/Ui/DropdownPlace.js'))

const BOUNDS = { width: 800, height: 600 }
const EDGE = 12
const GAP = 6
const ANCHOR = { x: 80, y: 0, width: 220, height: 36 }

function anchor(y, extra) {
  return Object.assign({}, ANCHOR, { y }, extra ?? {})
}

function place(overrides) {
  return P.place(Object.assign({
    anchor: anchor(100),
    bounds: BOUNDS,
    size: { width: 220, height: 150 },
    gap: GAP,
    edge: EDGE,
    minHeight: 50,
  }, overrides))
}

function clearOf(r, a) {
  return r.side === 'top'
    ? r.y + r.height <= a.y - GAP
    : r.y >= a.y + a.height + GAP
}

suite('dropdown-placement', 'one placement decision for every dropdown')

section('the lower side is the normal direction')
group('ample room below', () => {
  const a = anchor(100)
  const r = place({ anchor: a })
  eq('unfolds below the trigger', r.side, 'bottom')
  eq('keeps its full height', r.height, 150)
  eq('starts one gap below the trigger', r.y, a.y + a.height + GAP)
  is('does not touch the trigger', clearOf(r, a), (v) => v === true)
})

group('both sides fit', () => {
  const a = anchor(200)
  const r = place({ anchor: a })
  eq('still prefers below', r.side, 'bottom')
  is('does not touch the trigger', clearOf(r, a), (v) => v === true)
})

group('an exact fit below', () => {
  const a = anchor(BOUNDS.height - EDGE - GAP - 150 - 36)
  const r = place({ anchor: a })
  eq('stays below', r.side, 'bottom')
  eq('uses the whole side', r.height, 150)
  eq('lands on the bottom inset', r.y + r.height, BOUNDS.height - EDGE)
})

section('the upper side is the exception')
group('no room below', () => {
  const a = anchor(520)
  const r = place({ anchor: a })
  eq('flips above', r.side, 'top')
  eq('keeps its full height', r.height, 150)
  eq('ends one gap above the trigger', r.y + r.height, a.y - GAP)
  is('does not touch the trigger', clearOf(r, a), (v) => v === true)
})

group('a tall list on a short side', () => {
  const a = anchor(300)
  const r = place({ anchor: a, size: { width: 220, height: 400 } })
  eq('takes the roomier side', r.side, 'top')
  eq('caps its height to that side', r.height, 282)
  is('does not touch the trigger', clearOf(r, a), (v) => v === true)
})

group('a short upper side with room below', () => {
  const a = anchor(40)
  const r = place({ anchor: a, size: { width: 220, height: 560 } })
  eq('refuses a side that cannot hold a row', r.side, 'bottom')
  eq('caps its height to the lower side', r.height, 506)
  is('does not touch the trigger', clearOf(r, a), (v) => v === true)
})

group('neither side holds a row', () => {
  const a = { x: 80, y: 0, width: 220, height: 600 }
  const r = place({ anchor: a, size: { width: 220, height: 300 } })
  eq('uses the larger side', r.side, 'bottom')
  eq('fits inside the surface', r.y + r.height, BOUNDS.height - EDGE)
})

group('a trigger that fills the surface', () => {
  const a = { x: 80, y: 0, width: 220, height: 600 }
  const r = place({ anchor: a })
  eq('falls back inside the surface', r.y, 438)
  eq('keeps a usable height', r.height, 150)
})

section('the cross axis')
group('near the right edge', () => {
  const r = place({ anchor: anchor(100, { x: 700 }), size: { width: 300, height: 150 } })
  eq('clamps inside the right inset', r.x, 488)
  eq('keeps the requested width', r.width, 300)
})

group('wider than the surface', () => {
  const r = place({ size: { width: 900, height: 150 } })
  eq('caps the width at the surface', r.width, 776)
  eq('starts on the left inset', r.x, EDGE)
})

group('a missing spec', () => {
  const r = P.place({})
  eq('has no size', r.height, 0)
  eq('stays at the inset', r.x, 8)
})

finish()
