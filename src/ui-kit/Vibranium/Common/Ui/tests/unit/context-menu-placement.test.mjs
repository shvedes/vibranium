#!/usr/bin/env node
// Suite: the shared context-menu placement engine.
//
// ContextMenuPlace.js is pure geometry, so point placement, anchor sides,
// flips, cross-axis clamps and undersized bounds are asserted directly. The
// menu QML and the surface host consume this result without doing their own
// arithmetic.

import path from 'node:path'
import { loadLib } from '../../../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, group, eq, finish, SHELL_DIR } from '../../../../../../../tests/shell/lib/assert.mjs'

const P = loadLib(path.join(SHELL_DIR, '../src/ui-kit/Vibranium/Common/Ui/ContextMenuPlace.js'))

const BOUNDS = { width: 800, height: 600 }
const SIZE = { width: 100, height: 30 }

function anchor(x, y, width = 40, height = 20) {
  return { x, y, width, height }
}

function point(x, y) {
  return { x, y }
}

function place(overrides) {
  return P.place(Object.assign({
    mode: 'point',
    point: point(300, 100),
    anchor: anchor(300, 100),
    bounds: BOUNDS,
    size: SIZE,
    preferred: 'bottom',
    align: 'center',
    gap: 6,
    edge: 10,
  }, overrides))
}

suite('context-menu-placement', 'point and anchor placement for one shared card')

section('a point menu starts at the pointer and clamps')
group('away from every edge', () => {
  const r = place({ mode: 'point', point: point(300, 100) })
  eq('starts at the pointer x', r.x, 300)
  eq('starts at the pointer y', r.y, 100)
  eq('reports point mode', r.side, 'point')
})

group('near the bottom-right corner', () => {
  const r = place({ mode: 'point', point: point(900, 700) })
  eq('pulls the card inside the right edge', r.x, 690)
  eq('pulls the card inside the bottom edge', r.y, 560)
})

group('outside the top-left corner', () => {
  const r = place({ mode: 'point', point: point(-50, -50) })
  eq('clamps to the edge', r.x, 10)
  eq('clamps to the edge vertically', r.y, 10)
})

group('bounds smaller than the card', () => {
  const r = place({
    mode: 'point',
    point: point(20, 20),
    bounds: { width: 80, height: 40 },
  })
  eq('keeps the card at the edge', r.x, 10)
  eq('and at the edge vertically', r.y, 10)
})

section('an anchored menu prefers the requested side')
group('below the anchor', () => {
  const r = place({ mode: 'anchor' })
  eq('side', r.side, 'bottom')
  eq('centred under the anchor', r.x, 270)
  eq('one gap below it', r.y, 126)
})

group('above the anchor', () => {
  const r = place({ mode: 'anchor', preferred: 'top', anchor: anchor(300, 200) })
  eq('side', r.side, 'top')
  eq('one gap above it', r.y, 164)
  eq('and still centred', r.x, 270)
})

group('left of the anchor', () => {
  const r = place({ mode: 'anchor', preferred: 'left', anchor: anchor(400, 200) })
  eq('side', r.side, 'left')
  eq('one gap to the left', r.x, 294)
  eq('vertically centred', r.y, 195)
})

group('right of the anchor', () => {
  const r = place({ mode: 'anchor', preferred: 'right', anchor: anchor(200, 200) })
  eq('side', r.side, 'right')
  eq('one gap to the right', r.x, 246)
  eq('vertically centred', r.y, 195)
})

section('an anchored menu flips when the preferred side has no room')
group('below a bottom-edge anchor opens above', () => {
  const r = place({ mode: 'anchor', anchor: anchor(300, 560) })
  eq('side', r.side, 'top')
  eq('above the anchor', r.y, 524)
  eq('and still centred', r.x, 270)
})

group('above a top-edge anchor opens below', () => {
  const r = place({ mode: 'anchor', preferred: 'top', anchor: anchor(300, 5) })
  eq('side', r.side, 'bottom')
  eq('below the anchor', r.y, 31)
})

group('a bottom bar anchor opens above', () => {
  const r = place({
    mode: 'anchor',
    preferred: 'top',
    anchor: { x: 300, y: 570, width: 40, height: 30 },
  })
  eq('side', r.side, 'top')
  eq('above the bar', r.y, 534)
})

section('the cross axis clamps to the bounds')
group('an anchor near the right edge', () => {
  const r = place({ mode: 'anchor', anchor: anchor(780, 100) })
  eq('pulls the card inside the right edge', r.x, 690)
  eq('keeps the requested side', r.side, 'bottom')
})

group('an anchor near the left edge', () => {
  const r = place({ mode: 'anchor', anchor: anchor(0, 100) })
  eq('pulls the card inside the left edge', r.x, 10)
})

group('alignment start and end', () => {
  const start = place({ mode: 'anchor', align: 'start' })
  const end = place({ mode: 'anchor', align: 'end' })
  eq('start aligns to the anchor left', start.x, 300)
  eq('end aligns to the anchor right', end.x, 240)
})

section('an impossible fit still lands on screen')
group('a card taller than the bounds', () => {
  const r = place({
    mode: 'anchor',
    size: { width: 100, height: 590 },
    anchor: anchor(300, 300),
  })
  eq('clamps to the top edge', r.y, 10)
  eq('reports the preferred side', r.side, 'bottom')
})

group('a missing spec is inert', () => {
  const r = P.place(null)
  eq('x', r.x, 0)
  eq('y', r.y, 0)
})

function cascade(overrides = {}) {
  return P.cascadePlace({
    parent: { x: 100, y: 100, width: 140, height: 100 },
    rowY: 130,
    size: { width: 100, height: 50 },
    bounds: BOUNDS,
    edge: 8,
    gap: 6,
    ...overrides,
  })
}

section('a cascade stays outside its parent card')
group('there is room on the right', () => {
  const r = cascade()
  eq('opens on the right', r.side, 'right')
  eq('one gap past the whole card', r.x, 246)
  eq('top-aligned with the row', r.y, 130)
})

group('the right side would leave the bounds', () => {
  const r = cascade({ parent: { x: 150, y: 100, width: 140, height: 100 },
    bounds: { width: 300, height: 300 } })
  eq('flips to the left', r.side, 'left')
  eq('ends one gap before the whole card', r.x + r.width, 144)
})

group('neither side fits horizontally', () => {
  const r = cascade({ bounds: { width: 300, height: 350 } })
  eq('opens below', r.side, 'bottom')
  eq('one gap below the card', r.y, 206)
  eq('keeps its full width', r.width, 100)
})

group('only a partial fit is possible', () => {
  const r = cascade({ parent: { x: 60, y: 10, width: 100, height: 220 },
    bounds: { width: 220, height: 240 } })
  eq('uses the available space beside the parent', r.x, 166)
  eq('caps the width at the window edge', r.width, 46)
})

group('the bottom would leave the bounds', () => {
  const r = cascade({ rowY: 580 })
  eq('clamps vertically', r.y, BOUNDS.height - 50 - 8)
})

group('entryInset aligns first entries, not card tops', () => {
  const r = cascade({ entryInset: 9 })
  eq('card sits one inset above the owner row', r.y, 130 - 9)
  const clamped = cascade({ rowY: 10, entryInset: 9 })
  eq('bounds still clamp the alignment', clamped.y, 8)
  const below = cascade({ bounds: { width: 300, height: 350 }, entryInset: 9 })
  eq('bottom placement ignores the inset', below.y, 206)
})

group('flipping the next level would cover an ancestor', () => {
  const r = cascade({ parent: { x: 246, y: 100, width: 100, height: 50 },
    ancestors: { left: 100, top: 100, right: 240, bottom: 200 },
    bounds: { width: 360, height: 350 } })
  eq('opens below the occupied rectangle', r.side, 'bottom')
  eq('keeps clear of both ancestors', r.y, 206)
})

group('a missing spec is inert', () => {
  const r = P.cascadePlace(null)
  eq('x', r.x, 0)
  eq('y', r.y, 0)
})

finish()
