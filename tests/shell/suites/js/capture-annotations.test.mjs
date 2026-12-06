#!/usr/bin/env node
// Suite: the capture geometry and the annotation math.
//
// Four pure libraries, one theme: every coordinate that reaches the frame
// pixels is derived rather than stored, so the interesting behavior is not
// the happy path but the degenerate one. A drag that collapses to zero, a
// selection that starts off-screen, a DPR ratio the compositor has not
// reported yet, a font size a stroke claims is negative. Each library states
// its own contract in its header, and several of those contracts are
// deliberately surprising - a name-only screen key, an outline-only ellipse
// hit test, a grid anchored to the view rather than to the rect - so the
// surprising parts are pinned here with the reason they exist.
import fs from 'node:fs'
import path from 'node:path'
import { loadLib } from '../../lib/qmlloader.mjs'
import {
  suite, section, group, eq, is, match, notMatch, contains, notContains,
  throws, noThrow, approx, deepEqual, show, finish,
} from '../../lib/assert.mjs'

// Resolved from this file's location rather than from SHELL_DIR in
// assert.mjs: that export walks one level too far up and lands outside the
// repo, so it does not name the shell tree.
const SHELL = path.resolve(import.meta.dirname, '..', '..', '..', '..', 'shell')
const RM = loadLib(path.join(SHELL, 'common/capture/RectMath.js'))
const SL = loadLib(path.join(SHELL, 'common/capture/ShotLib.js'))
const AT = loadLib(path.join(SHELL, 'features/annotations/AnnotationTools.js'))
const AP = loadLib(path.join(SHELL, 'common/image/AnnotationPaint.js'))

suite('capture + annotations', 'RectMath, ShotLib, AnnotationTools, AnnotationPaint')

// ---------------------------------------------------------------------------
section('RectMath.finite / zeroRect - the two primitives everything guards on')

group('finite accepts a real number and nothing else', () => {
  // The guard is `typeof value === "number" && Number.isFinite(value)`, so a
  // numeric string is NOT a coordinate. The clamps built on it fold such a
  // field to 0 rather than coercing it, which is the opposite of scaleRect
  // further down and is the reason the two disagree. The two clamps that
  // reach Math.min/Math.max directly (clampRectInBox) do coerce, which is
  // pinned where they are tested.
  eq('an integer', RM.finite(1), true)
  eq('zero', RM.finite(0), true)
  eq('a negative number', RM.finite(-1), true)
  eq('a float', RM.finite(1.5), true)
  eq('NaN', RM.finite(NaN), false)
  eq('Infinity', RM.finite(Infinity), false)
  eq('-Infinity', RM.finite(-Infinity), false)
  eq('a numeric string', RM.finite('1'), false)
  eq('an empty string', RM.finite(''), false)
  eq('null', RM.finite(null), false)
  eq('undefined', RM.finite(undefined), false)
  eq('a boolean', RM.finite(true), false)
  eq('a boxed Number', RM.finite(new Number(1)), false)
  eq('a BigInt', RM.finite(1n), false)
  noThrow('no input shape throws', () => RM.finite(Symbol.iterator))
})

group('zeroRect is the canonical degenerate rect, freshly allocated', () => {
  eq('shape', RM.zeroRect(), { x: 0, y: 0, w: 0, h: 0 })
  // A fresh object per call matters: the degenerate rect is handed straight
  // back to a caller that stores it, so two results must never alias.
  const held = RM.zeroRect()
  held.x = 99
  eq('a fresh object each call', RM.zeroRect().x, 0)
  is('the key order is stable for diffing', Object.keys(RM.zeroRect()),
    (v) => v.join(',') === 'x,y,w,h', 'x,y,w,h')
})

// ---------------------------------------------------------------------------
section('RectMath.normRect - corner pair to non-negative rect')

group('orders the corners so a drag in any direction yields the same rect', () => {
  eq('down-right', RM.normRect(10, 20, 30, 50), { x: 10, y: 20, w: 20, h: 30 })
  eq('up-left', RM.normRect(30, 50, 10, 20), { x: 10, y: 20, w: 20, h: 30 })
  eq('down-left', RM.normRect(30, 20, 10, 50), { x: 10, y: 20, w: 20, h: 30 })
  eq('up-right', RM.normRect(10, 50, 30, 20), { x: 10, y: 20, w: 20, h: 30 })
  eq('x descending only', RM.normRect(10, 0, 0, 5), { x: 0, y: 0, w: 10, h: 5 })
  eq('y descending only', RM.normRect(0, 5, 5, 0), { x: 0, y: 0, w: 5, h: 5 })
})

group('a zero-length drag is a zero-size rect, not a missing one', () => {
  eq('same point', RM.normRect(5, 5, 5, 5), { x: 5, y: 5, w: 0, h: 0 })
  eq('w and h are never negative', RM.normRect(0, 0, 0, 0), { x: 0, y: 0, w: 0, h: 0 })
  // Negative coordinates are ordinary document pixels: a pan can put the
  // origin above and to the left of the view.
  eq('negative corners', RM.normRect(-10, -20, -5, -10), { x: -10, y: -20, w: 5, h: 10 })
  eq('straddling the origin', RM.normRect(-5, -5, 5, 5), { x: -5, y: -5, w: 10, h: 10 })
})

group('any non-finite corner collapses the whole rect to the origin', () => {
  eq('NaN x1', RM.normRect(NaN, 0, 10, 10), { x: 0, y: 0, w: 0, h: 0 })
  eq('NaN y1', RM.normRect(0, NaN, 10, 10), { x: 0, y: 0, w: 0, h: 0 })
  eq('NaN x2', RM.normRect(0, 0, NaN, 10), { x: 0, y: 0, w: 0, h: 0 })
  eq('NaN y2', RM.normRect(0, 0, 10, NaN), { x: 0, y: 0, w: 0, h: 0 })
  eq('Infinity', RM.normRect(Infinity, 0, 10, 10), { x: 0, y: 0, w: 0, h: 0 })
  eq('-Infinity', RM.normRect(0, 0, -Infinity, 10), { x: 0, y: 0, w: 0, h: 0 })
  eq('undefined', RM.normRect(undefined, 0, 10, 10), { x: 0, y: 0, w: 0, h: 0 })
  eq('null', RM.normRect(null, 0, 10, 10), { x: 0, y: 0, w: 0, h: 0 })
  // A numeric string fails the finite guard, so a text field that hands a
  // string to a drag collapses to the origin rather than to a parse.
  eq('a numeric string corner', RM.normRect('10', 0, 30, 10), { x: 0, y: 0, w: 0, h: 0 })
  eq('no arguments at all', RM.normRect(), { x: 0, y: 0, w: 0, h: 0 })
  noThrow('all four nullish', () => RM.normRect(null, null, null, null))
  noThrow('a Symbol corner', () => RM.normRect(Symbol(), 0, 1, 1))
})

// ---------------------------------------------------------------------------
section('RectMath.clampRect - intersect a selection with the frame')

group('a rect inside the frame is returned unchanged', () => {
  eq('origin corner', RM.clampRect({ x: 0, y: 0, w: 10, h: 10 }, 100, 100), { x: 0, y: 0, w: 10, h: 10 })
  eq('interior', RM.clampRect({ x: 10, y: 20, w: 30, h: 40 }, 100, 100), { x: 10, y: 20, w: 30, h: 40 })
  eq('touching the right edge exactly', RM.clampRect({ x: 90, y: 0, w: 10, h: 10 }, 100, 100), { x: 90, y: 0, w: 10, h: 10 })
  eq('touching the bottom edge exactly', RM.clampRect({ x: 0, y: 90, w: 10, h: 10 }, 100, 100), { x: 0, y: 90, w: 10, h: 10 })
  eq('exactly the frame', RM.clampRect({ x: 0, y: 0, w: 100, h: 100 }, 100, 100), { x: 0, y: 0, w: 100, h: 100 })
})

group('a rect that overhangs is trimmed on the overflowing side only', () => {
  eq('overhang right', RM.clampRect({ x: 80, y: 0, w: 40, h: 10 }, 100, 100), { x: 80, y: 0, w: 20, h: 10 })
  eq('overhang bottom', RM.clampRect({ x: 0, y: 80, w: 10, h: 40 }, 100, 100), { x: 0, y: 80, w: 10, h: 20 })
  eq('overhang on both axes', RM.clampRect({ x: 80, y: 70, w: 40, h: 40 }, 100, 100), { x: 80, y: 70, w: 20, h: 30 })
  // A selection dragged off the top-left keeps the size it had on the far
  // side: the right/bottom edge is what gets clamped, never the extent.
  eq('origin overhang keeps the far edge', RM.clampRect({ x: -20, y: -5, w: 30, h: 20 }, 100, 100), { x: 0, y: 0, w: 10, h: 15 })
  eq('wholly past the far edge becomes the last pixel', RM.clampRect({ x: 200, y: 200, w: 10, h: 10 }, 100, 100), { x: 99, y: 99, w: 1, h: 1 })
  eq('wholly before the origin becomes the first pixel', RM.clampRect({ x: -500, y: -500, w: 10, h: 10 }, 100, 100), { x: 0, y: 0, w: 1, h: 1 })
  eq('straddling the whole frame', RM.clampRect({ x: -20, y: -20, w: 200, h: 200 }, 100, 100), { x: 0, y: 0, w: 100, h: 100 })
})

group('w/h floor at 1, which is what stops a negative size downstream', () => {
  eq('zero size inside the frame', RM.clampRect({ x: 10, y: 10, w: 0, h: 0 }, 100, 100), { x: 10, y: 10, w: 1, h: 1 })
  eq('zero size at the origin', RM.clampRect({ x: 0, y: 0, w: 0, h: 0 }, 100, 100), { x: 0, y: 0, w: 1, h: 1 })
  // A negative extent is a caller bug, but it must not produce w < 0, which
  // drawImage would reject as an index-size error rather than draw.
  eq('negative extent', RM.clampRect({ x: 10, y: 10, w: -5, h: -5 }, 100, 100), { x: 10, y: 10, w: 1, h: 1 })
  eq('negative width only', RM.clampRect({ x: 10, y: 10, w: -5, h: 20 }, 100, 100), { x: 10, y: 10, w: 1, h: 20 })
  eq('a 1x1 frame', RM.clampRect({ x: 5, y: 5, w: 10, h: 10 }, 1, 1), { x: 0, y: 0, w: 1, h: 1 })
  eq('a frame that rounds down to 0', RM.clampRect({ x: 0, y: 0, w: 5, h: 5 }, 0.4, 0.4), { x: 0, y: 0, w: 1, h: 1 })
  eq('a negative frame', RM.clampRect({ x: 0, y: 0, w: 5, h: 5 }, -3, -3), { x: 0, y: 0, w: 1, h: 1 })
  eq('a zero frame', RM.clampRect({ x: 0, y: 0, w: 5, h: 5 }, 0, 0), { x: 0, y: 0, w: 1, h: 1 })
})

group('every field is rounded, which is the documented fix for the canvas', () => {
  // The header's reason for rounding x/y as well as w/h: x arrives scaled
  // by a DPR ratio, and a fractional x with a rounded extent can push x+w
  // one pixel past the frame edge, which drawImage rejects.
  eq('fractional x rounds up', RM.clampRect({ x: 10.6, y: 10.4, w: 10.5, h: 10.5 }, 100, 100), { x: 11, y: 10, w: 10, h: 11 })
  eq('fractional frame rounds too', RM.clampRect({ x: 1.4, y: 1.6, w: 3.3, h: 3.3 }, 100.4, 100.6), { x: 1, y: 2, w: 4, h: 3 })
  is('all four fields are integers', Object.values(RM.clampRect({ x: 0.4, y: 0.6, w: 99.5, h: 99.5 }, 100, 100)),
    (v) => v.every(Number.isInteger), 'every field an integer')
  // The rescue branch: rounding x up to the frame width with a 1px extent
  // would leave x + w > frameW, so the rect is pulled back to the last pixel.
  eq('rounding past the edge is rescued', RM.clampRect({ x: 99.7, y: 0, w: 0.2, h: 5 }, 100, 100), { x: 99, y: 0, w: 1, h: 5 })
  eq('the rescue is symmetric on y', RM.clampRect({ x: 0, y: 99.7, w: 5, h: 0.2 }, 100, 100), { x: 0, y: 99, w: 5, h: 1 })
  eq('a rect starting exactly at the frame edge', RM.clampRect({ x: 100, y: 0, w: 5, h: 5 }, 100, 100), { x: 99, y: 0, w: 1, h: 5 })
  eq('rounding x up eats the extent', RM.clampRect({ x: 0.6, y: 0, w: 99.9, h: 5 }, 100, 100), { x: 1, y: 0, w: 99, h: 5 })
  eq('rounding x down keeps it', RM.clampRect({ x: 0.4, y: 0, w: 99.9, h: 5 }, 100, 100), { x: 0, y: 0, w: 100, h: 5 })
})

group('a missing or non-finite field reads as 0 rather than NaN', () => {
  eq('null rect', RM.clampRect(null, 100, 100), { x: 0, y: 0, w: 1, h: 1 })
  eq('undefined rect', RM.clampRect(undefined, 100, 100), { x: 0, y: 0, w: 1, h: 1 })
  eq('a number is not a rect', RM.clampRect(0, 100, 100), { x: 0, y: 0, w: 1, h: 1 })
  eq('a partial rect', RM.clampRect({ x: 5 }, 100, 100), { x: 5, y: 0, w: 1, h: 1 })
  eq('NaN x', RM.clampRect({ x: NaN, y: 5, w: 10, h: 10 }, 100, 100), { x: 0, y: 5, w: 10, h: 10 })
  eq('NaN w', RM.clampRect({ x: 5, y: 5, w: NaN, h: 10 }, 100, 100), { x: 5, y: 5, w: 1, h: 10 })
  eq('Infinity x folds to 0', RM.clampRect({ x: Infinity, y: 5, w: 10, h: 10 }, 100, 100), { x: 0, y: 5, w: 10, h: 10 })
  eq('-Infinity x folds to 0', RM.clampRect({ x: -Infinity, y: 5, w: 10, h: 10 }, 100, 100), { x: 0, y: 5, w: 10, h: 10 })
  // An Infinity extent would make x + w non-finite; the raw right edge then
  // falls back to x itself, so the rect is one pixel wide rather than NaN.
  eq('Infinity w does not poison the extent', RM.clampRect({ x: 5, y: 5, w: Infinity, h: 10 }, 100, 100), { x: 5, y: 5, w: 1, h: 10 })
  eq('Infinity h does not poison the extent', RM.clampRect({ x: 5, y: 5, w: 10, h: Infinity }, 100, 100), { x: 5, y: 5, w: 10, h: 1 })
  eq('a numeric string field is not a coordinate', RM.clampRect({ x: '10', y: 0, w: '5', h: 5 }, 100, 100), { x: 0, y: 0, w: 1, h: 5 })
  eq('a non-finite frame', RM.clampRect({ x: 0, y: 0, w: 5, h: 5 }, NaN, NaN), { x: 0, y: 0, w: 1, h: 1 })
  eq('an omitted frame', RM.clampRect({ x: 0, y: 0, w: 5, h: 5 }), { x: 0, y: 0, w: 1, h: 1 })
})

group('the result always fits the frame, whatever it was handed', () => {
  const cases = [
    [{ x: 0, y: 0, w: 10, h: 10 }, 100, 50],
    [{ x: 95, y: 45, w: 50, h: 50 }, 100, 50],
    [{ x: -30, y: -30, w: 60, h: 60 }, 100, 50],
    [{ x: 0.5, y: 0.5, w: 99.9, h: 49.9 }, 100, 50],
    [{ x: 100, y: 50, w: 10, h: 10 }, 100, 50],
    [{ x: 1e6, y: 1e6, w: 1, h: 1 }, 100, 50],
  ]
  for (const [r, fw, fh] of cases) {
    const c = RM.clampRect(r, fw, fh)
    is(`x+w <= ${fw} and y+h <= ${fh} for ${show(r)}`,
      c, (v) => v.x >= 0 && v.y >= 0 && v.w >= 1 && v.h >= 1 && v.x + v.w <= fw && v.y + v.h <= fh,
      'inside the frame with w,h >= 1')
  }
  eq('the result key set is exactly x,y,w,h', Object.keys(RM.clampRect({ x: 1, y: 1, w: 1, h: 1 }, 10, 10)), ['x', 'y', 'w', 'h'])
  // A Quickshell rect is a live object with getters, so a plain field read
  // is the whole contract; a getter that yields a number is clamped like a
  // plain number.
  const live = { get x() { return 5 }, get y() { return 5 }, get width() { return 5 }, get height() { return 5 } }
  eq('a getter-backed rect reads the w,h fields', RM.clampRect(live, 10, 10), { x: 5, y: 5, w: 1, h: 1 })
  throws('a getter that throws propagates - it is the caller error it looks like', () => {
    const bad = { get x() { throw new Error('boom') } }
    return RM.clampRect(bad, 10, 10)
  }, /boom/)
})

// ---------------------------------------------------------------------------
section('RectMath.scaleRect - the one unguarded scale in the file')

group('multiplies every field, coercion included', () => {
  // The header is explicit: the factor is not validated and the fields are
  // not guarded, because a field that is a numeric string has to keep
  // scaling the way "40" * 1.25 does. This is the deliberate opposite of
  // clampRect, which folds a string field to 0.
  eq('a plain scale', RM.scaleRect({ x: 1, y: 2, w: 3, h: 4 }, 1.25), { x: 1.25, y: 2.5, w: 3.75, h: 5 })
  eq('a numeric string field coerces', RM.scaleRect({ x: '40', y: 0, w: '10', h: 0 }, 1.5), { x: 60, y: 0, w: 15, h: 0 })
  eq('a factor of 0 zeroes it', RM.scaleRect({ x: 1, y: 2, w: 3, h: 4 }, 0), { x: 0, y: 0, w: 0, h: 0 })
  eq('a negative factor flips the sign', RM.scaleRect({ x: 1, y: 2, w: 3, h: 4 }, -1.5), { x: -1.5, y: -3, w: -4.5, h: -6 })
  eq('a negative rect stays negative', RM.scaleRect({ x: -10, y: -10, w: 20, h: 20 }, 2), { x: -20, y: -20, w: 40, h: 40 })
  approx('a fractional factor is not rounded', RM.scaleRect({ x: 0, y: 0, w: 10, h: 10 }, 1.25).w, 12.5, 1e-12)
})

group('an unusable factor produces NaN rather than a guard', () => {
  is('NaN factor', RM.scaleRect({ x: 1, y: 1, w: 1, h: 1 }, NaN), (v) => Object.values(v).every(Number.isNaN), 'all fields NaN')
  is('Infinity factor', RM.scaleRect({ x: 1, y: 1, w: 1, h: 1 }, Infinity), (v) => v.x === Infinity, 'x is Infinity')
  is('a string factor that is not a number', RM.scaleRect({ x: 1, y: 1, w: 1, h: 1 }, 'wide'), (v) => Number.isNaN(v.x), 'x is NaN')
  is('an undefined factor', RM.scaleRect({ x: 1, y: 1, w: 1, h: 1 }), (v) => Number.isNaN(v.x), 'x is NaN')
  // Documented: "A null rect throws here as the inline expression did; both
  // callers guard it." The throw is the contract, not an accident.
  throws('a null rect throws', () => RM.scaleRect(null, 2), /reading 'x'/)
  throws('an undefined rect throws', () => RM.scaleRect(undefined, 2))
  eq('a rect of all zeroes survives a NaN factor as NaN, not a throw',
    RM.scaleRect({ x: 0, y: 0, w: 0, h: 0 }, NaN), { x: NaN, y: NaN, w: NaN, h: NaN })
})

// ---------------------------------------------------------------------------
section('RectMath.clampPoint - into a box, with no finite guard on purpose')

group('clamps to the box on both axes', () => {
  eq('inside', RM.clampPoint({ x: 5, y: 5 }, { x: 0, y: 0, w: 10, h: 10 }), { x: 5, y: 5 })
  eq('past the far corner', RM.clampPoint({ x: 50, y: 50 }, { x: 0, y: 0, w: 10, h: 10 }), { x: 10, y: 10 })
  eq('before the origin', RM.clampPoint({ x: -5, y: -5 }, { x: 0, y: 0, w: 10, h: 10 }), { x: 0, y: 0 })
  eq('exactly the far corner is not clamped', RM.clampPoint({ x: 10, y: 10 }, { x: 0, y: 0, w: 10, h: 10 }), { x: 10, y: 10 })
  eq('exactly the origin is not clamped', RM.clampPoint({ x: 0, y: 0 }, { x: 0, y: 0, w: 10, h: 10 }), { x: 0, y: 0 })
  // A box whose origin is negative (a panned view) clamps into that box, so
  // the result is negative too.
  eq('a negative-origin box', RM.clampPoint({ x: 0, y: 0 }, { x: -10, y: -10, w: 5, h: 5 }), { x: -5, y: -5 })
  eq('a negative-origin box, far corner', RM.clampPoint({ x: 99, y: 99 }, { x: -10, y: -10, w: 5, h: 5 }), { x: -5, y: -5 })
  eq('a zero-size box', RM.clampPoint({ x: 5, y: 5 }, { x: 0, y: 0, w: 0, h: 0 }), { x: 0, y: 0 })
  // A negative-size box has its far edge *before* its origin, so the clamp
  // collapses to the origin rather than reaching past it.
  eq('a negative-size box collapses to its origin', RM.clampPoint({ x: 5, y: 5 }, { x: 0, y: 0, w: -10, h: -10 }), { x: 0, y: 0 })
  eq('and so does a point before it', RM.clampPoint({ x: -5, y: -5 }, { x: 0, y: 0, w: -10, h: -10 }), { x: 0, y: 0 })
  eq('string fields coerce here', RM.clampPoint({ x: 5, y: 5 }, { x: '0', y: '0', w: '10', h: '10' }), { x: 5, y: 5 })
})

group('a NaN coordinate propagates so the caller can see the mapping broke', () => {
  // Documented: "No finite guard on purpose ... substituting 0 for a NaN
  // would silently place a point at the frame origin instead of letting the
  // caller see that the mapping broke."
  is('NaN x', RM.clampPoint({ x: NaN, y: 1 }, { x: 0, y: 0, w: 10, h: 10 }),
    (v) => Number.isNaN(v.x) && v.y === 1, 'x is NaN, y still clamped')
  is('NaN y', RM.clampPoint({ x: 1, y: NaN }, { x: 0, y: 0, w: 10, h: 10 }),
    (v) => Number.isNaN(v.y) && v.x === 1, 'y is NaN, x still clamped')
  is('a NaN box origin', RM.clampPoint({ x: 1, y: 1 }, { x: NaN, y: 0, w: 10, h: 10 }),
    (v) => Number.isNaN(v.x), 'x is NaN')
  is('Infinity x clamps to the far edge', RM.clampPoint({ x: Infinity, y: 1 }, { x: 0, y: 0, w: 10, h: 10 }),
    (v) => v.x === 10, 'x is 10')
  is('-Infinity x clamps to the origin', RM.clampPoint({ x: -Infinity, y: 1 }, { x: 0, y: 0, w: 10, h: 10 }),
    (v) => v.x === 0, 'x is 0')
  throws('a null point throws', () => RM.clampPoint(null, { x: 0, y: 0, w: 1, h: 1 }), /reading 'x'/)
  eq('the return shape is x,y only', Object.keys(RM.clampPoint({ x: 1, y: 1 }, { x: 0, y: 0, w: 1, h: 1 })), ['x', 'y'])
})

// ---------------------------------------------------------------------------
section('RectMath.clampRectInBox - a whole rect kept inside a box')

group('the placement order is what keeps an oversized rect inside', () => {
  // Documented: "x is placed against the old w, then w against the new x,
  // so a rect wider than the box still ends up inside it."
  eq('fits', RM.clampRectInBox({ x: 0, y: 0, w: 10, h: 10 }, 100, 100), { x: 0, y: 0, w: 10, h: 10 })
  eq('interior', RM.clampRectInBox({ x: 40, y: 40, w: 10, h: 10 }, 100, 100), { x: 40, y: 40, w: 10, h: 10 })
  eq('pushed off the far edge', RM.clampRectInBox({ x: 95, y: 95, w: 10, h: 10 }, 100, 100), { x: 90, y: 90, w: 10, h: 10 })
  eq('pushed off the origin', RM.clampRectInBox({ x: -20, y: -20, w: 10, h: 10 }, 100, 100), { x: 0, y: 0, w: 10, h: 10 })
  eq('wider than the box', RM.clampRectInBox({ x: 0, y: 0, w: 200, h: 10 }, 100, 100), { x: 0, y: 0, w: 100, h: 10 })
  eq('taller than the box', RM.clampRectInBox({ x: 0, y: 0, w: 10, h: 200 }, 100, 100), { x: 0, y: 0, w: 10, h: 100 })
  eq('both axes oversized', RM.clampRectInBox({ x: 50, y: 50, w: 200, h: 200 }, 100, 100), { x: 0, y: 0, w: 100, h: 100 })
  eq('exactly the box', RM.clampRectInBox({ x: 0, y: 0, w: 100, h: 100 }, 100, 100), { x: 0, y: 0, w: 100, h: 100 })
  eq('origin exactly on the far edge', RM.clampRectInBox({ x: 100, y: 0, w: 10, h: 10 }, 100, 100), { x: 90, y: 0, w: 10, h: 10 })
})

group('a zero-size box admits nothing but never goes negative', () => {
  eq('zero box', RM.clampRectInBox({ x: 5, y: 5, w: 10, h: 10 }, 0, 0), { x: 0, y: 0, w: 0, h: 0 })
  eq('negative box', RM.clampRectInBox({ x: 5, y: 5, w: 10, h: 10 }, -10, -10), { x: 0, y: 0, w: 0, h: 0 })
  eq('a zero-size rect keeps its position', RM.clampRectInBox({ x: 5, y: 5, w: 0, h: 0 }, 100, 100), { x: 5, y: 5, w: 0, h: 0 })
  eq('a zero-size rect is pushed off the edge', RM.clampRectInBox({ x: 100, y: 100, w: 0, h: 0 }, 100, 100), { x: 100, y: 100, w: 0, h: 0 })
  eq('a negative-size rect is floored at 0', RM.clampRectInBox({ x: 10, y: 10, w: -5, h: -5 }, 100, 100), { x: 10, y: 10, w: 0, h: 0 })
})

group('no finite guard here, so strings coerce and NaN spreads', () => {
  // The counterpart to clampRect: this clamp reaches Math.min/Math.max
  // directly, so a numeric string field coerces the way it always has and a
  // non-finite field is not repaired.
  eq('a numeric string field coerces', RM.clampRectInBox({ x: '5', y: 0, w: '10', h: 10 }, 100, 100), { x: 5, y: 0, w: 10, h: 10 })
  eq('a numeric string box coerces', RM.clampRectInBox({ x: 5, y: 5, w: 10, h: 10 }, '100', '100'), { x: 5, y: 5, w: 10, h: 10 })
  is('NaN fields spread to every output field',
    RM.clampRectInBox({ x: NaN, y: NaN, w: NaN, h: NaN }, 100, 100),
    (v) => Object.values(v).every(Number.isNaN), 'all fields NaN')
  eq('a fractional box is used as-is', RM.clampRectInBox({ x: 10.5, y: 10.5, w: 1, h: 1 }, 10.5, 10.5), { x: 9.5, y: 9.5, w: 1, h: 1 })
  eq('the return shape is x,y,w,h', Object.keys(RM.clampRectInBox({ x: 0, y: 0, w: 1, h: 1 }, 2, 2)), ['x', 'y', 'w', 'h'])
  for (const [r, bw, bh] of [
    [{ x: 0, y: 0, w: 10, h: 10 }, 100, 100],
    [{ x: 95, y: 95, w: 10, h: 10 }, 100, 100],
    [{ x: 0, y: 0, w: 200, h: 200 }, 100, 100],
    [{ x: -5, y: -5, w: 10, h: 10 }, 0, 0],
  ]) {
    const c = RM.clampRectInBox(r, bw, bh)
    is(`x+w <= ${bw} for ${show(r)} in ${bw}x${bh}`, c,
      (v) => v.x >= 0 && v.y >= 0 && v.w >= 0 && v.h >= 0 && v.x + v.w <= bw && v.y + v.h <= bh,
      'inside the box')
  }
  // A null rect is not guarded here either, the same way scaleRect's is not:
  // the guard list in this file is a finite() check, not a shape check.
  throws('a null rect throws', () => RM.clampRectInBox(null, 10, 10), /reading 'w'/)
  throws('an undefined rect throws', () => RM.clampRectInBox(undefined, 10, 10))
})

// ---------------------------------------------------------------------------
section('RectMath.placeBox - a magnifier that steps around the rect it magnifies')

const ARENA = 1000
const BOX = 120
const GAP = 4

// The rect the box is grown by before the collision test, and the test
// itself: a box is clear when it is wholly left of, right of, above or
// below that rect, and touching counts as clear. This is the same
// separating-axis form placeBox applies internally, written out so the
// invariant is asserted against the return value rather than against the
// implementation that produced it.
const clearOf = (p, r) => p.x >= r.x + r.w + GAP || p.x + BOX <= r.x - GAP
  || p.y >= r.y + r.h + GAP || p.y + BOX <= r.y - GAP

group('with nothing to dodge, the box is centered on the point', () => {
  eq('a null rect', RM.placeBox(500, 500, BOX, null, ARENA, ARENA, GAP), { x: 440, y: 440 })
  eq('an undefined rect', RM.placeBox(500, 500, BOX, undefined, ARENA, ARENA, GAP), { x: 440, y: 440 })
  // A fresh drag is a zero-area rect at the cursor: there is no interior to
  // cover, so the lens stays on the pointer and does not jump on mouse-down.
  eq('a zero-area rect', RM.placeBox(500, 500, BOX, { x: 500, y: 500, w: 0, h: 0 }, ARENA, ARENA, GAP), { x: 440, y: 440 })
  // A rect that is zero on ONE axis is a strip, not nothing: a horizontal
  // drag is a full-width line the lens must not lie along, and it dodges.
  eq('a zero-width strip still dodges', RM.placeBox(500, 500, BOX, { x: 500, y: 500, w: 0, h: 40 }, ARENA, ARENA, GAP), { x: 504, y: 440 })
  // Near an edge the centered box clamps flush against it, so the sampled
  // pixel leaves the exact center of the lens - the pre-existing behavior
  // this function has to keep.
  eq('a point at the top-left corner', RM.placeBox(0, 0, BOX, null, ARENA, ARENA, GAP), { x: 0, y: 0 })
  eq('a point at the bottom-right corner', RM.placeBox(ARENA, ARENA, BOX, null, ARENA, ARENA, GAP), { x: 880, y: 880 })
  // A rect the centered box already misses is left alone: dodging is not
  // free, and a lens that already has a clear view stays on the pointer.
  eq('a rect the centered box misses', RM.placeBox(800, 100, BOX, { x: 10, y: 400, w: 100, h: 100 }, ARENA, ARENA, GAP), { x: 740, y: 40 })
  // A negative point is a pointer that has not been placed yet, not an
  // error: it clamps to the origin instead of producing a negative origin.
  eq('a negative point clamps', RM.placeBox(-50, -50, BOX, null, ARENA, ARENA, GAP), { x: 0, y: 0 })
})

group('an overlapping box escapes through the cheapest side', () => {
  // The cursor is the far corner of each rect, as it is mid-drag, so each
  // escape lands flush with the side the cursor is nearest.
  eq('down-right drag, escape right', RM.placeBox(700, 700, BOX, { x: 500, y: 500, w: 200, h: 200 }, ARENA, ARENA, GAP), { x: 704, y: 640 })
  eq('down-left drag, escape left', RM.placeBox(300, 700, BOX, { x: 300, y: 500, w: 200, h: 200 }, ARENA, ARENA, GAP), { x: 176, y: 640 })
  eq('up-right drag, escape right', RM.placeBox(700, 300, BOX, { x: 500, y: 300, w: 200, h: 200 }, ARENA, ARENA, GAP), { x: 704, y: 240 })
  eq('up-left drag, escape left', RM.placeBox(300, 300, BOX, { x: 300, y: 300, w: 200, h: 200 }, ARENA, ARENA, GAP), { x: 176, y: 240 })
  // A pointer inside the rect - a move drag - escapes over the nearest edge.
  // Left of the rect there is no room, so the escape is vertical, and a
  // pointer centered in it ties above against below: the earlier candidate
  // wins, which is what keeps the box from swapping sides frame to frame.
  eq('a pointer centered in the left third escapes below', RM.placeBox(150, 500, BOX, { x: 100, y: 400, w: 600, h: 200 }, ARENA, ARENA, GAP), { x: 90, y: 604 })
  eq('a pointer in the right third escapes right', RM.placeBox(650, 500, BOX, { x: 100, y: 400, w: 600, h: 200 }, ARENA, ARENA, GAP), { x: 704, y: 440 })
  eq('a pointer above the middle escapes above', RM.placeBox(150, 450, BOX, { x: 100, y: 400, w: 600, h: 200 }, ARENA, ARENA, GAP), { x: 90, y: 276 })
  // A zero-height rect is a horizontal drag: the only escapes are vertical
  // unless one of the ends has room, and the near end is the cheaper.
  eq('a horizontal strip escapes left', RM.placeBox(500, 500, BOX, { x: 500, y: 500, w: 400, h: 0 }, ARENA, ARENA, GAP), { x: 376, y: 440 })
  // A rect in the corner leaves the opposite corner as the only escape.
  eq('a corner rect', RM.placeBox(50, 50, BOX, { x: 0, y: 0, w: 200, h: 200 }, ARENA, ARENA, GAP), { x: 204, y: 0 })
})

group('the escape is a fixed offset, not a chase', () => {
  // The lens is a viewport, not a crop: a growing drag must not walk the
  // box across the screen. A constant offset from the cursor across a whole
  // growth sweep is what makes the lens feel attached to the pointer.
  for (const [label, grow] of [
    ['down-right', (i) => [500 + i * 10, 500 + i * 10]],
    ['down-left', (i) => [500 - i * 10, 500 + i * 10]],
    ['up-right', (i) => [500 + i * 10, 500 - i * 10]],
    ['up-left', (i) => [500 - i * 10, 500 - i * 10]],
  ]) {
    const offsets = new Set()
    for (let i = 1; i <= 20; i++) {
      const [cx, cy] = grow(i)
      const r = { x: Math.min(500, cx), y: Math.min(500, cy), w: Math.abs(cx - 500), h: Math.abs(cy - 500) }
      const p = RM.placeBox(cx, cy, BOX, r, ARENA, ARENA, GAP)
      is(`${label} step ${i} stays clear`, p, (v) => clearOf(v, r), 'clear of the rect')
      offsets.add(`${p.x + BOX / 2 - cx},${p.y + BOX / 2 - cy}`)
    }
    eq(`${label} holds one offset for the whole sweep`, offsets.size, 1)
  }
})

group('the box never leaves the area and never covers the rect', () => {
  // A clear position is one the grid below can find, independent of how
  // placeBox picks it. Asserting against the grid rather than against the
  // four flush candidates keeps this from re-implementing the function it
  // is checking: if any clear origin exists in the area, the returned one
  // has to be clear, and a rect that leaves no clear origin at all - one
  // covering the area - is the documented fallback rather than a miss.
  const clearOriginExists = (r) => {
    for (let x = 0; x + BOX <= ARENA; x += 8) {
      for (let y = 0; y + BOX <= ARENA; y += 8) {
        if (clearOf({ x, y }, r)) return true
      }
    }
    return false
  }
  let inside = 0
  let dodged = 0
  let missed = []
  for (let x = 0; x <= ARENA; x += 53) {
    for (let y = 0; y <= ARENA; y += 59) {
      for (const r of [
        { x, y, w: 0, h: 0 },
        { x, y, w: 300, h: 200 },
        { x: x - 200, y: y - 150, w: 400, h: 300 },
        { x: 0, y: 0, w: ARENA, h: ARENA },
        { x: x - 400, y, w: 800, h: 0 },
      ]) {
        const p = RM.placeBox(x, y, BOX, r, ARENA, ARENA, GAP)
        if (p.x < 0 || p.y < 0 || p.x + BOX > ARENA || p.y + BOX > ARENA) {
          missed.push(`origin ${show(p)} left the area for ${show(r)}`)
          continue
        }
        inside++
        if (clearOf(p, r)) dodged++
        // A rect with no extent on either axis is the pointer's own point,
        // not an obstacle: the contract is that the box does not dodge it.
        else if (r.w !== 0 || r.h !== 0) {
          if (clearOriginExists(r)) missed.push(`origin ${show(p)} covers ${show(r)}`)
        }
      }
    }
  }
  is('the sweep is not empty', inside, (v) => v > 0, 'a nonzero sample')
  eq('every box is inside the area and clear of the rect where it can be', missed, [])
  is('a real share of the sweep needed an escape', dodged, (v) => v > 100, 'dodged more than 100 times')
})

group('the degenerate inputs stay usable', () => {
  // A box larger than the area has nowhere to go, so it pins to the origin
  // rather than reporting a negative origin.
  eq('a box wider than the area', RM.placeBox(50, 50, BOX, { x: 0, y: 0, w: 200, h: 200 }, 80, 80, GAP), { x: 0, y: 0 })
  eq('a zero area', RM.placeBox(50, 50, BOX, null, 0, 0, GAP), { x: 0, y: 0 })
  // Unlike clampRectInBox above, the point and the size are guarded: both
  // arrive from a QML binding, and a NaN there would poison the origin for
  // every frame after it.
  eq('a NaN point falls back to the origin', RM.placeBox(NaN, NaN, BOX, null, ARENA, ARENA, GAP), { x: 0, y: 0 })
  eq('an undefined point falls back to the origin', RM.placeBox(undefined, undefined, BOX, null, ARENA, ARENA, GAP), { x: 0, y: 0 })
  eq('a numeric string point is not a coordinate', RM.placeBox('500', '500', BOX, null, ARENA, ARENA, GAP), { x: 0, y: 0 })
  // An unusable size floors to 1px, so the origin is the point itself
  // rather than a NaN that would blank the lens for the rest of the drag.
  eq('a zero size still yields a point', RM.placeBox(100, 100, 0, null, ARENA, ARENA, GAP), { x: 99.5, y: 99.5 })
  eq('a NaN size still yields a point', RM.placeBox(100, 100, NaN, null, ARENA, ARENA, GAP), { x: 99.5, y: 99.5 })
  eq('a negative size still yields a point', RM.placeBox(100, 100, -50, null, ARENA, ARENA, GAP), { x: 99.5, y: 99.5 })
  // A negative gap is a missing gap, and a missing gap means the box may sit
  // flush against the rect edge.
  eq('a negative gap is no gap', RM.placeBox(700, 700, BOX, { x: 500, y: 500, w: 200, h: 200 }, ARENA, ARENA, -5), { x: 700, y: 640 })
  // A fresh object per call: the origin is stored by a QML binding, so two
  // results must never alias.
  noThrow('two results do not alias', () => {
    const a = RM.placeBox(500, 500, BOX, null, ARENA, ARENA, GAP)
    const b = RM.placeBox(500, 500, BOX, null, ARENA, ARENA, GAP)
    if (a === b) throw new Error('the same object came back twice')
  })
  eq('the return shape is x,y', Object.keys(RM.placeBox(500, 500, BOX, null, ARENA, ARENA, GAP)), ['x', 'y'])
})

// ---------------------------------------------------------------------------
section('ShotLib - device pixel ratio chain')

group('qtDpr floors anything unusable at 1', () => {
  eq('a real ratio', SL.qtDpr(2), 2)
  eq('a fractional ratio', SL.qtDpr(1.5), 1.5)
  eq('a ratio below 1 is legal', SL.qtDpr(0.5), 0.5)
  eq('a numeric string coerces', SL.qtDpr('1.5'), 1.5)
  eq('0 is unusable', SL.qtDpr(0), 1)
  eq('a negative ratio is unusable', SL.qtDpr(-1), 1)
  eq('NaN is unusable', SL.qtDpr(NaN), 1)
  eq('Infinity is unusable', SL.qtDpr(Infinity), 1)
  eq('undefined is unusable', SL.qtDpr(undefined), 1)
  eq('null coerces to 0, so 1', SL.qtDpr(null), 1)
  eq('an empty string coerces to 0, so 1', SL.qtDpr(''), 1)
  eq('a non-numeric string', SL.qtDpr('wide'), 1)
  eq('no argument', SL.qtDpr(), 1)
  noThrow('an object', () => SL.qtDpr({}))
  noThrow('an array', () => SL.qtDpr([2]))
  noThrow('a boolean', () => SL.qtDpr(true))
})

group('compositorScale lets the compositor win even at 1', () => {
  // Documented: "The compositor wins whenever it reports one, including 1 -
  // a monitor at integer scale 1 on a HiDPI Qt session still has a
  // logical-to-physical ratio of 2, and the frame a screencopy reports is
  // the compositor's."
  eq('a real scale wins', SL.compositorScale(2, 1), 2)
  eq('scale 1 still wins over a Qt ratio of 2', SL.compositorScale(1, 2), 1)
  eq('a fractional compositor scale', SL.compositorScale(1.25, 2), 1.25)
  eq('a numeric string scale coerces', SL.compositorScale('1.25', 2), 1.25)
  eq('0 falls through to Qt', SL.compositorScale(0, 2), 2)
  eq('a negative scale falls through to Qt', SL.compositorScale(-1, 2), 2)
  eq('undefined falls through to Qt', SL.compositorScale(undefined, 2), 2)
  eq('null falls through to Qt', SL.compositorScale(null, 2), 2)
  eq('NaN falls through to Qt', SL.compositorScale(NaN, 2), 2)
  eq('both unusable gives 1', SL.compositorScale(NaN, NaN), 1)
  eq('both nullish gives 1', SL.compositorScale(null, null), 1)
  // The fallback is qtDpr, so it inherits the floor rather than returning
  // the raw Qt value.
  eq('an unusable Qt ratio is floored on the way through', SL.compositorScale(null, 0), 1)
  eq('a Qt ratio of 0 through the fallback', SL.compositorScale(0, 0), 1)
  eq('no arguments at all', SL.compositorScale(), 1)
  noThrow('an object scale', () => SL.compositorScale({}, 2))
  noThrow('an array ratio', () => SL.compositorScale(1, [2]))
})

// ---------------------------------------------------------------------------
section('ShotLib - the grab size chain')

group('grabSourceSize prefers a landed frame and computes one otherwise', () => {
  eq('no frame yet, so it computes', SL.grabSourceSize(100, 50, 1.5, 0, 0), { width: 150, height: 75 })
  eq('a width only', SL.grabSourceSize(100, 50, 1.5, 300, 0), { width: 300, height: 75 })
  eq('a height only', SL.grabSourceSize(100, 50, 1.5, 0, 200), { width: 150, height: 200 })
  eq('both reported', SL.grabSourceSize(100, 50, 1.5, 300, 200), { width: 300, height: 200 })
  eq('a negative reported size is not a frame', SL.grabSourceSize(100, 50, 1, -10, -10), { width: 100, height: 50 })
  eq('rounds half up', SL.grabSourceSize(101, 1, 1.5, 0, 0), { width: 152, height: 2 })
  // Deliberately not floored at 1: this is "what the frame should be", and
  // a 0x0 here is what tells the caller no frame has landed yet.
  eq('nothing configured at all is 0x0', SL.grabSourceSize(0, 0, 0, 0, 0), { width: 0, height: 0 })
  eq('a collapsed view with no frame', SL.grabSourceSize(0, 0, 2, 0, 0), { width: 0, height: 0 })
})

group('grabItemSize is the expected size, floored at 1 so it never matches 0x0', () => {
  eq('a normal window', SL.grabItemSize(100, 50, 1.5), { width: 150, height: 75 })
  eq('a collapsed window', SL.grabItemSize(0, 0, 0), { width: 1, height: 1 })
  eq('a sub-pixel window', SL.grabItemSize(0.5, 0.5, 1), { width: 1, height: 1 })
  eq('a window smaller than the dpr', SL.grabItemSize(1, 1, 0.5), { width: 1, height: 1 })
  eq('rounds half up', SL.grabItemSize(101, 1, 1), { width: 101, height: 1 })
  eq('a 0x0 view at 1.5 still floors at 1', SL.grabItemSize(0, 0, 1.5), { width: 1, height: 1 })
  eq('the floor is the documented reason the two differ',
    [SL.grabSourceSize(0, 0, 1, 0, 0), SL.grabItemSize(0, 0, 1)],
    [{ width: 0, height: 0 }, { width: 1, height: 1 }])
  eq('a fractional size rounds', SL.grabItemSize(10, 10, 1.25), { width: 13, height: 13 })
})

group('sourceSizeMatches allows one pixel of slack on both axes', () => {
  eq('exact', SL.sourceSizeMatches(100, 100, 100, 100, 1), true)
  eq('one pixel narrow', SL.sourceSizeMatches(100, 100, 99, 100, 1), true)
  eq('one pixel wide', SL.sourceSizeMatches(100, 100, 101, 100, 1), true)
  eq('one pixel short', SL.sourceSizeMatches(100, 100, 100, 99, 1), true)
  eq('one pixel tall', SL.sourceSizeMatches(100, 100, 100, 101, 1), true)
  eq('diagonally one off', SL.sourceSizeMatches(100, 100, 101, 99, 1), true)
  eq('two pixels is a scaled-down grab', SL.sourceSizeMatches(100, 100, 102, 100, 1), false)
  eq('two pixels on the other axis too', SL.sourceSizeMatches(100, 100, 100, 102, 1), false)
  eq('the tolerance has to cover both axes', SL.sourceSizeMatches(100, 100, 102, 98, 1), false)
  eq('a 0 tolerance still admits one pixel', SL.sourceSizeMatches(100, 100, 101, 100, 0), true)
  eq('a negative tolerance is replaced by 1', SL.sourceSizeMatches(100, 100, 101, 100, -5), true)
  eq('a negative tolerance still rejects two', SL.sourceSizeMatches(100, 100, 102, 100, -5), false)
  eq('an omitted tolerance defaults to 1', SL.sourceSizeMatches(100, 100, 101, 100), true)
  eq('a numeric string tolerance coerces', SL.sourceSizeMatches(100, 100, 102, 100, '2'), true)
  eq('a NaN tolerance is replaced by 1', SL.sourceSizeMatches(100, 100, 102, 100, NaN), false)
  eq('a fractional tolerance compares against the fraction', SL.sourceSizeMatches(100, 100, 101.5, 100, 1), false)
  eq('a NaN expected size never matches', SL.sourceSizeMatches(NaN, 100, 100, 100, 1), false)
  eq('a NaN actual never matches', SL.sourceSizeMatches(100, 100, NaN, 100, 1), false)
  eq('an Infinity tolerance accepts anything finite', SL.sourceSizeMatches(100, 100, 1e6, 1, Infinity), true)
  eq('a 0x0 source against a 1x1 expectation matches', SL.sourceSizeMatches(1, 1, 0, 0, 1), true)
})

group('grabTargetSize divides the frame back down to the item', () => {
  eq('a 1:1 dpr', SL.grabTargetSize(300, 150, 1), { width: 300, height: 150 })
  eq('a 2:1 dpr', SL.grabTargetSize(300, 150, 2), { width: 150, height: 75 })
  eq('a 1.5 dpr is exact here', SL.grabTargetSize(300, 150, 1.5), { width: 200, height: 100 })
  // ceil, not round: the target must not be smaller than the source it has
  // to hold, or the last row of the frame is dropped.
  eq('ceil keeps an odd source whole', SL.grabTargetSize(301, 151, 1), { width: 301, height: 151 })
  eq('ceil rounds up a remainder', SL.grabTargetSize(5, 5, 2), { width: 3, height: 3 })
  eq('an exact division does not round up', SL.grabTargetSize(4, 4, 2), { width: 2, height: 2 })
  eq('a target of 0 is floored to 1', SL.grabTargetSize(2, 2, 2), { width: 1, height: 1 })
  eq('a 1px source at dpr 2', SL.grabTargetSize(1, 1, 2), { width: 1, height: 1 })
  eq('a 0 source', SL.grabTargetSize(0, 0, 1), { width: 1, height: 1 })
  eq('a negative source', SL.grabTargetSize(-5, -5, 1), { width: 1, height: 1 })
  eq('a NaN source', SL.grabTargetSize(NaN, NaN, 1), { width: 1, height: 1 })
  eq('a numeric string source coerces', SL.grabTargetSize('300', 150, 1), { width: 300, height: 150 })
  eq('a 0 dpr is floored to 1, so no division', SL.grabTargetSize(300, 150, 0), { width: 300, height: 150 })
  eq('a sub-pixel source rounds before it divides', SL.grabTargetSize(0.5, 0.5, 0.5), { width: 2, height: 2 })
  eq('a fractional source rounds first', SL.grabTargetSize(1.4, 1.6, 1), { width: 1, height: 2 })
  eq('no arguments', SL.grabTargetSize(), { width: 1, height: 1 })
  noThrow('an object source', () => SL.grabTargetSize({}, {}))
  noThrow('an array dpr', () => SL.grabTargetSize(10, 10, [2]))
})

group('grabResultSize is the target scaled back up by the window dpr', () => {
  // The round trip is the contract: target * dpr is the file on disk, and
  // that file is the grid a selection is mapped onto and clamped into.
  eq('a 1:1 dpr is the identity', SL.grabResultSize(300, 150, 1), { width: 300, height: 150 })
  eq('a 2:1 dpr doubles it', SL.grabResultSize(150, 75, 2), { width: 300, height: 150 })
  eq('a 1.2 dpr, the surface ratio of a 1600x900 window on a 1920x1080 frame',
    SL.grabResultSize(1600, 900, 1.2), { width: 1920, height: 1080 })
  eq('a fractional dpr rounds', SL.grabResultSize(10, 10, 1.25), { width: 13, height: 13 })
  eq('rounds half up', SL.grabResultSize(5, 5, 1.5), { width: 8, height: 8 })
  eq('a 0 dpr is floored to 1, so the target stands', SL.grabResultSize(300, 150, 0),
    { width: 300, height: 150 })
  eq('a negative dpr is floored to 1 too', SL.grabResultSize(300, 150, -2),
    { width: 300, height: 150 })
  eq('a NaN dpr is floored to 1', SL.grabResultSize(300, 150, NaN), { width: 300, height: 150 })
  eq('a 0 target is floored to 1', SL.grabResultSize(0, 0, 2), { width: 1, height: 1 })
  eq('a negative target is floored to 1', SL.grabResultSize(-5, -5, 2), { width: 1, height: 1 })
  eq('a NaN target is floored to 1', SL.grabResultSize(NaN, NaN, 2), { width: 1, height: 1 })
  eq('a numeric string target coerces', SL.grabResultSize('300', 150, 2), { width: 600, height: 300 })
  eq('a sub-pixel target rounds', SL.grabResultSize(0.5, 0.5, 2), { width: 1, height: 1 })
  eq('no arguments', SL.grabResultSize(), { width: 1, height: 1 })
  noThrow('an object target', () => SL.grabResultSize({}, {}))
  noThrow('an array dpr', () => SL.grabResultSize(10, 10, [2]))
  // The bug this exists for: the target was published as the frame, so a
  // selection was mapped and clamped onto a grid 1/dpr of the file it is
  // cut from - anchored top-left, short of the region the pointer drew.
  eq('the target is never the frame when the dpr is not 1',
    SL.grabResultSize(1600, 900, 1.2).width !== 1600, true)
})

// ---------------------------------------------------------------------------
section('ShotLib - output identity across a hotplug')

group('screenKey prefers the serial pair, and orders it candidate-first', () => {
  eq('both sides report a serial', SL.screenKey({ serialNumber: 'A1', name: 'DP-1' }, { serialNumber: 'B2', name: 'DP-2' }), 'serial:A1|B2')
  // The order is fixed, not symmetric, so a key can be produced from either
  // side of a pair and still come out the same string.
  eq('the pair is not sorted', SL.screenKey({ serialNumber: 'B', name: 'x' }, { serialNumber: 'A', name: 'y' }), 'serial:B|A')
  eq('the connector name is not in the serial key', SL.screenKey({ serialNumber: 'A1', name: 'DP-1' }, { serialNumber: 'A1', name: 'DP-2' }), 'serial:A1|A1')
  eq('a numeric serial stringifies', SL.screenKey({ serialNumber: 5 }, { serialNumber: 6 }), 'serial:5|6')
  // `?? ""` is a nullish fold, so 0 survives as the serial "0" while an
  // empty string counts as no serial at all.
  eq('serial 0 is a serial', SL.screenKey({ serialNumber: 0, name: 'n' }, { serialNumber: 'A' }), 'serial:0|A')
  eq('an empty serial is not', SL.screenKey({ serialNumber: '', name: 'n' }, { serialNumber: 'A' }), 'name:n')
  eq('a missing serial is not', SL.screenKey({ name: 'n' }, { serialNumber: 'A' }), 'name:n')
})

group('one serial on one side only falls back to the connector name', () => {
  // Documented: "one screen's serial alone would be a key the other side
  // cannot produce and a hotplug mid-capture would resolve to a stale
  // object", so the key pairs both names instead of one name and one serial.
  eq('the candidate has no serial', SL.screenKey({ name: 'DP-1' }, { serialNumber: 'B2', name: 'DP-2' }), 'name:DP-1')
  eq('the other side has no serial', SL.screenKey({ serialNumber: 'A1', name: 'DP-1' }, { name: 'DP-2' }), 'name:DP-1')
  eq('neither side has one', SL.screenKey({ name: 'DP-1' }, { name: 'DP-2' }), 'name:DP-1')
  eq('an unnamed screen with no serial is the unusable key', SL.screenKey({ name: '' }, {}), 'name:')
  eq('an unnamed screen with a serial still falls back', SL.screenKey({ serialNumber: 'A' }, { name: '' }), 'name:')
  eq('a missing name', SL.screenKey({}, {}), 'name:')
})

group('matchScreen resolves identity first, then key plus mode size', () => {
  const a = { name: 'DP-1', serialNumber: 'S1', width: 1920, height: 1080 }
  const b = { name: 'DP-2', serialNumber: 'S2', width: 1280, height: 720 }
  eq('the same object resolves to itself', SL.matchScreen(a, [b, a]) === a, true)
  eq('a reconfigured screen resolves to the live object',
    SL.matchScreen({ name: 'DP-1', serialNumber: 'S1', width: 1920, height: 1080 }, [a]) === a, true)
  // Identity is checked first, so a stale candidate that is still in the
  // list wins over a key match against another entry.
  eq('identity beats a key match', SL.matchScreen(b, [a, b]) === b, true)
  // The mode size is part of the match: a resolution change reads as a
  // different screen rather than the old one.
  eq('a width change is a different screen', SL.matchScreen({ name: 'DP-1', serialNumber: 'S1', width: 1280, height: 1080 }, [a]), null)
  eq('a height change is a different screen', SL.matchScreen({ name: 'DP-1', serialNumber: 'S1', width: 1920, height: 720 }, [a]), null)
  eq('a serial change is a different screen', SL.matchScreen({ name: 'DP-1', serialNumber: 'S9', width: 1920, height: 1080 }, [a]), null)
  eq('a connector rename with the serial kept matches', SL.matchScreen({ name: 'DP-3', serialNumber: 'S1', width: 1920, height: 1080 }, [a]) === a, true)
  // Documented: "a screen the compositor has not described yet falls back to
  // the connector name" - a candidate with no serial matches by name.
  eq('a candidate with no serial matches by name',
    SL.matchScreen({ name: 'DP-1', width: 1920, height: 1080 }, [a]) === a, true)
  eq('an unnamed candidate matches nothing', SL.matchScreen({ name: '', width: 1920, height: 1080 }, [a]), null)
  eq('an empty list', SL.matchScreen(a, []), null)
  eq('a non-array list', SL.matchScreen(a, null), null)
  eq('a null candidate', SL.matchScreen(null, [a]), null)
  eq('an undefined candidate', SL.matchScreen(undefined, [a]), null)
  eq('no arguments at all', SL.matchScreen(), null)
  noThrow('an empty object candidate', () => SL.matchScreen({}, []))
  // A hole in the screen list is a caller error, not something the contract
  // covers: screenKey dereferences both arguments.
  throws('a null entry in the list throws', () => SL.matchScreen(a, [null, a]), /reading 'serialNumber'/)
})

group('pickFocusedScreen is a pure walk of the list', () => {
  const a = { name: 'DP-1', serialNumber: 'S1' }
  const b = { name: 'DP-2', serialNumber: 'S2' }
  const byName = (s) => ({ id: s.name })
  eq('the second screen', SL.pickFocusedScreen([a, b], byName, 'DP-2') === b, true)
  eq('the first screen', SL.pickFocusedScreen([a, b], byName, 'DP-1') === a, true)
  eq('an unknown id', SL.pickFocusedScreen([a, b], byName, 'DP-9'), null)
  eq('an empty list', SL.pickFocusedScreen([], byName, 'DP-1'), null)
  eq('a null id is never the focused one', SL.pickFocusedScreen([a], byName, null), null)
  eq('an undefined id is never the focused one', SL.pickFocusedScreen([a], byName, undefined), null)
  // Identity comparison, not equality: the id is whatever the caller's
  // resolver produced, and a 0 or false monitor id is a real one.
  eq('a 0 id matches', SL.pickFocusedScreen([a, b], (s) => ({ id: s.name === 'DP-1' ? 0 : 1 }), 0) === a, true)
  eq('a false id matches', SL.pickFocusedScreen([a], () => ({ id: false }), false) === a, true)
  eq('a screen the resolver cannot map is skipped', SL.pickFocusedScreen([a], () => null, 'DP-1'), null)
  eq('a monitor with no id field is skipped', SL.pickFocusedScreen([a], () => ({}), 'DP-1'), null)
  eq('a non-array list', SL.pickFocusedScreen(null, byName, 'DP-1'), null)
  eq('a non-function resolver', SL.pickFocusedScreen([a], null, 'DP-1'), null)
  eq('a string resolver', SL.pickFocusedScreen([a], 'byName', 'DP-1'), null)
  eq('no arguments at all', SL.pickFocusedScreen(), null)
  // The resolver is called unguarded, so a resolver that throws is the
  // caller's own error rather than a "no focused screen" answer.
  throws('a throwing resolver propagates', () => SL.pickFocusedScreen([a], () => { throw new Error('resolver') }, 'DP-1'), /resolver/)
})

// ---------------------------------------------------------------------------
section('ShotLib - flow sequencing guards')

group('flowLive requires a positive id equal to the live flow', () => {
  eq('live', SL.flowLive(1, 1), true)
  eq('a superseded flow', SL.flowLive(2, 1), false)
  eq('an unreleased flow of 0', SL.flowLive(0, 0), false)
  eq('a negative id is never live', SL.flowLive(-1, -1), false)
  eq('a numeric string id', SL.flowLive('1', 1), true)
  eq('a numeric string flow', SL.flowLive(1, '1'), true)
  eq('both numeric strings', SL.flowLive('2', 2), true)
  eq('NaN', SL.flowLive(NaN, NaN), false)
  eq('null', SL.flowLive(null, null), false)
  eq('undefined', SL.flowLive(undefined, undefined), false)
  eq('a live id against no flow', SL.flowLive(1, undefined), false)
  eq('no flow against a live id', SL.flowLive(undefined, 1), false)
  eq('no arguments at all', SL.flowLive(), false)
  eq('Infinity is not live', SL.flowLive(Infinity, Infinity), false)
  eq('a fractional id matches a fractional flow', SL.flowLive(1.5, 1.5), true)
  eq('a fractional id does not match a rounded flow', SL.flowLive(1.5, 1.5 + Number.EPSILON), false)
})

group('jobLive requires both ids, so a replaced job cannot answer', () => {
  eq('both live', SL.jobLive(1, 1, 1, 1), true)
  eq('a newer job replaced it', SL.jobLive(2, 1, 1, 1), false)
  eq('a newer flow replaced it', SL.jobLive(1, 1, 2, 1), false)
  eq('both replaced', SL.jobLive(2, 1, 3, 1), false)
  eq('a job id of 0 is never live', SL.jobLive(0, 0, 1, 1), false)
  eq('a flow id of 0 is never live', SL.jobLive(1, 1, 0, 0), false)
  eq('negative ids are never live', SL.jobLive(-1, -1, -1, -1), false)
  eq('numeric strings coerce', SL.jobLive('1', '1', '1', '1'), true)
  eq('a numeric string against a number', SL.jobLive('1', 1, 1, 1), true)
  eq('NaN', SL.jobLive(NaN, NaN, NaN, NaN), false)
  eq('null', SL.jobLive(null, null, null, null), false)
  eq('undefined', SL.jobLive(undefined, undefined, undefined, undefined), false)
  eq('a missing job id', SL.jobLive(undefined, 1, 1, 1), false)
  eq('a missing flow id', SL.jobLive(1, 1, undefined, 1), false)
  eq('a non-numeric job id', SL.jobLive('job-1', 'job-1', 1, 1), false)
  eq('no arguments at all', SL.jobLive(), false)
})

group('requestLive drops a released id, which resolves to 0', () => {
  eq('held', SL.requestLive(3, 3), true)
  eq('released to 0', SL.requestLive(0, 0), false)
  eq('released to 0 against a live id', SL.requestLive(0, 3), false)
  eq('a replaced request', SL.requestLive(4, 3), false)
  eq('a numeric string', SL.requestLive(3, '3'), true)
  eq('NaN', SL.requestLive(NaN, NaN), false)
  eq('null', SL.requestLive(null, null), false)
  eq('a live request against no current', SL.requestLive(3, undefined), false)
  eq('negative', SL.requestLive(-3, -3), false)
  eq('no arguments at all', SL.requestLive(), false)
})

group('liveRegionIdentity holds a grab job against the request it belongs to', () => {
  const live = { jobId: 1, flowId: 1 }
  eq('matching', SL.liveRegionIdentity(live, { jobId: 1 }, 1), true)
  eq('a different job', SL.liveRegionIdentity(live, { jobId: 2 }, 1), false)
  eq('a different flow', SL.liveRegionIdentity({ jobId: 1, flowId: 2 }, { jobId: 1 }, 1), false)
  eq('no live region', SL.liveRegionIdentity(null, { jobId: 1 }, 1), false)
  eq('an undefined live region', SL.liveRegionIdentity(undefined, { jobId: 1 }, 1), false)
  eq('no request', SL.liveRegionIdentity(live, null, 1), false)
  eq('an undefined request', SL.liveRegionIdentity(live, undefined, 1), false)
  eq('a job id of 0 is not live', SL.liveRegionIdentity({ jobId: 0, flowId: 1 }, { jobId: 0 }, 1), false)
  eq('a missing job id', SL.liveRegionIdentity({ flowId: 1 }, { jobId: 1 }, 1), false)
  eq('a request with no job id', SL.liveRegionIdentity(live, {}, 1), false)
  eq('numeric strings coerce', SL.liveRegionIdentity({ jobId: '1', flowId: '1' }, { jobId: '1' }, '1'), true)
  eq('a non-numeric job id', SL.liveRegionIdentity({ jobId: 'job-1', flowId: 1 }, { jobId: 'job-1' }, 1), false)
  eq('an unreleased flow', SL.liveRegionIdentity(live, { jobId: 1 }, undefined), false)
  eq('a NaN flow on both sides', SL.liveRegionIdentity({ jobId: 1, flowId: NaN }, { jobId: 1 }, NaN), false)
  eq('an empty object as a live region', SL.liveRegionIdentity({}, { jobId: 1 }, 1), false)
  eq('no arguments at all', SL.liveRegionIdentity(), false)
})

group('seedRegionIdentity additionally matches the seed by identity and url', () => {
  const seed = { jobId: 1, flowId: 1, url: 'file:///tmp/a.png' }
  const req = { jobId: 1, url: 'file:///tmp/a.png' }
  eq('matching', SL.seedRegionIdentity(seed, seed, req, 1), true)
  eq('a different url', SL.seedRegionIdentity(seed, seed, { jobId: 1, url: 'file:///tmp/b.png' }, 1), false)
  // Identity, not equality: an answer for a seed the service already
  // discarded must not validate against its replacement.
  eq('an equal but different seed object', SL.seedRegionIdentity(seed, { ...seed }, req, 1), false)
  eq('the current seed was cleared', SL.seedRegionIdentity(seed, null, req, 1), false)
  eq('the current seed is undefined', SL.seedRegionIdentity(seed, undefined, req, 1), false)
  eq('no seed at all', SL.seedRegionIdentity(null, null, req, 1), false)
  eq('no request', SL.seedRegionIdentity(seed, seed, null, 1), false)
  eq('a different flow', SL.seedRegionIdentity(seed, seed, req, 2), false)
  eq('a job id of 0 is not live', SL.seedRegionIdentity({ jobId: 0, flowId: 1, url: 'x' }, { jobId: 0, flowId: 1, url: 'x' }, { jobId: 0 }, 1), false)
  eq('a missing job id', SL.seedRegionIdentity({ flowId: 1, url: 'x' }, { flowId: 1, url: 'x' }, { jobId: 1 }, 1), false)
  eq('a missing seed url', SL.seedRegionIdentity({ jobId: 1, flowId: 1 }, { jobId: 1, flowId: 1 }, { jobId: 1 }, 1), false)
  eq('a request with no url', SL.seedRegionIdentity(seed, seed, { jobId: 1 }, 1), false)
  // The url is compared as a string, so a numeric one still matches - but a
  // number is not a stringified number here, because the seed side is
  // String()d and the request side is not folded the same way.
  eq('a numeric seed url against a string request url', SL.seedRegionIdentity({ jobId: 1, flowId: 1, url: 7 }, { jobId: 1, flowId: 1, url: 7 }, { jobId: 1, url: '7' }, 1), false)
  eq('a string seed url against a string request url', SL.seedRegionIdentity(seed, seed, { jobId: 1, url: 'file:///tmp/a.png' }, 1), true)
  eq('no arguments at all', SL.seedRegionIdentity(), false)
})

// ---------------------------------------------------------------------------
section('ShotLib - naming, suffixes and mimes')

group('fileStem is a bare epoch millisecond identity', () => {
  eq('the caller-supplied epoch is the whole stem', SL.fileStem(1795179127733), 'screenshot-1795179127733')
  match('a default stem is the prefix plus epoch milliseconds', SL.fileStem(), /^screenshot-\d{13}$/)
  eq('a zero epoch still yields a name', SL.fileStem(0), 'screenshot-0')
  match('null falls back to the clock', SL.fileStem(null), /^screenshot-\d{13}$/)
  notMatch('the epoch carries only digits', SL.fileStem().slice('screenshot-'.length), /[^\d]/)
})

group('the suffix is the one Canvas.save checks, and it is jpg not jpeg', () => {
  eq('jpeg', SL.suffixFor('jpeg'), 'jpg')
  eq('png', SL.suffixFor('png'), 'png')
  eq('anything else is png', SL.suffixFor('webp'), 'png')
  eq('an undefined type is png', SL.suffixFor(undefined), 'png')
  eq('null is png', SL.suffixFor(null), 'png')
  // The type string is compared exactly, so a settings value that arrived
  // capitalised silently captures a PNG.
  eq('JPEG is not jpeg', SL.suffixFor('JPEG'), 'png')
  eq('an empty type', SL.suffixFor(''), 'png')
  eq('no arguments at all', SL.suffixFor(), 'png')
})

group('ensureImageSuffix appends only when the suffix is not already an image', () => {
  eq('png kept', SL.ensureImageSuffix('/tmp/a.png'), '/tmp/a.png')
  eq('jpg kept', SL.ensureImageSuffix('/tmp/a.jpg'), '/tmp/a.jpg')
  eq('jpeg kept', SL.ensureImageSuffix('/tmp/a.jpeg'), '/tmp/a.jpeg')
  eq('webp kept', SL.ensureImageSuffix('/tmp/a.webp'), '/tmp/a.webp')
  eq('bmp kept', SL.ensureImageSuffix('/tmp/a.bmp'), '/tmp/a.bmp')
  eq('tif kept', SL.ensureImageSuffix('/tmp/a.tif'), '/tmp/a.tif')
  eq('tiff kept', SL.ensureImageSuffix('/tmp/a.tiff'), '/tmp/a.tiff')
  eq('the match is case-insensitive', SL.ensureImageSuffix('/tmp/a.PNG'), '/tmp/a.PNG')
  eq('a dot is added for a bare name', SL.ensureImageSuffix('/tmp/a', 'jpeg'), '/tmp/a.jpg')
  eq('png is the fallback suffix', SL.ensureImageSuffix('/tmp/a', 'png'), '/tmp/a.png')
  eq('an unknown preferred type is still png', SL.ensureImageSuffix('/tmp/a', 'zzz'), '/tmp/a.png')
  // A file that exists but is not an image gets a suffix appended, so the
  // canvas encoder picks a format rather than reading the bytes.
  eq('a gif is not an image suffix here', SL.ensureImageSuffix('/tmp/a.gif'), '/tmp/a.gif.png')
  eq('a text file', SL.ensureImageSuffix('/tmp/a.txt', 'jpeg'), '/tmp/a.txt.jpg')
  eq('an empty path gets a bare suffix', SL.ensureImageSuffix('', 'jpeg'), '.jpg')
  eq('a null path', SL.ensureImageSuffix(null, 'png'), '.png')
  eq('an omitted preferred type', SL.ensureImageSuffix('/tmp/a'), '/tmp/a.png')
  eq('a trailing dot is not an image suffix', SL.ensureImageSuffix('/tmp/a.'), '/tmp/a..png')
  eq('a URI keeps its extension', SL.ensureImageSuffix(SL.fileUri('/tmp/a b.png'), 'jpeg'), 'file:///tmp/a%20b.png')
  eq('no arguments at all', SL.ensureImageSuffix(), '.png')
})

group('mimeForPath reads the extension, case-insensitively, png by default', () => {
  const cases = [
    ['/tmp/a.jpg', 'image/jpeg'],
    ['/tmp/a.JPG', 'image/jpeg'],
    ['/tmp/a.jpeg', 'image/jpeg'],
    ['/tmp/a.JPEG', 'image/jpeg'],
    ['a.webp', 'image/webp'],
    ['a.bmp', 'image/bmp'],
    ['a.tif', 'image/tiff'],
    ['a.tiff', 'image/tiff'],
    ['a.TIFF', 'image/tiff'],
    ['a.svg', 'image/svg+xml'],
    ['a.png', 'image/png'],
    ['a.PNG', 'image/png'],
  ]
  for (const [p, m] of cases) {
    eq(`mimeForPath(${p})`, SL.mimeForPath(p), m)
  }
  eq('no extension', SL.mimeForPath('a'), 'image/png')
  eq('a dot mid-name is not an extension', SL.mimeForPath('a.jpg.txt'), 'image/png')
  eq('a trailing dot', SL.mimeForPath('a.'), 'image/png')
  eq('an empty string', SL.mimeForPath(''), 'image/png')
  eq('null', SL.mimeForPath(null), 'image/png')
  eq('undefined', SL.mimeForPath(undefined), 'image/png')
  eq('no arguments at all', SL.mimeForPath(), 'image/png')
  // A path carrying a percent-encoded extension is not decoded first, so it
  // does not match either.
  eq('an encoded extension', SL.mimeForPath('/tmp/a%2Ejpg'), 'image/png')
  noThrow('an object', () => SL.mimeForPath({}))
  noThrow('an array', () => SL.mimeForPath(['a.jpg']))
  noThrow('a number', () => SL.mimeForPath(7))
})

group('pathFromFileUrl decodes without treating reserved characters as separators', () => {
  eq('an absolute path', SL.pathFromFileUrl('file:///tmp/a.png'), '/tmp/a.png')
  eq('a localhost authority is dropped', SL.pathFromFileUrl('file://localhost/tmp/a.png'), '/tmp/a.png')
  eq('a percent-encoded space', SL.pathFromFileUrl('file:///tmp/a%20b.png'), '/tmp/a b.png')
  eq('a percent-encoded hash', SL.pathFromFileUrl('file:///tmp/a%23b.png'), '/tmp/a#b.png')
  eq('a plus is a literal plus, not a space', SL.pathFromFileUrl('file:///tmp/a+b.png'), '/tmp/a+b.png')
  // A bare authority is kept as the first path segment, which is what
  // "without treating reserved characters as path separators" buys: a UNC
  // host is not silently promoted to a directory.
  eq('a host authority is not dropped', SL.pathFromFileUrl('file://host/tmp/a.png'), 'host/tmp/a.png')
  eq('a query string is not stripped', SL.pathFromFileUrl('file:///tmp/a.png?x=1'), '/tmp/a.png?x=1')
  eq('the root', SL.pathFromFileUrl('file:///'), '/')
  eq('a malformed escape sequence yields nothing', SL.pathFromFileUrl('file:///tmp/100%.png'), '')
  eq('a lone percent', SL.pathFromFileUrl('file:///100%'), '')
  eq('not a file url', SL.pathFromFileUrl('/tmp/a.png'), '')
  eq('an https url', SL.pathFromFileUrl('https://x/a.png'), '')
  eq('a bare scheme', SL.pathFromFileUrl('file://'), '')
  eq('a relative url', SL.pathFromFileUrl('a.png'), '')
  eq('an empty string', SL.pathFromFileUrl(''), '')
  eq('null', SL.pathFromFileUrl(null), '')
  eq('undefined', SL.pathFromFileUrl(undefined), '')
  eq('no arguments at all', SL.pathFromFileUrl(), '')
  noThrow('a number', () => SL.pathFromFileUrl(7))
  // A decoded result is a usable path: it round-trips through fileUri.
  const decoded = SL.pathFromFileUrl('file:///tmp/a%20b.png')
  eq('the decoded path round-trips through fileUri', SL.fileUri(decoded), 'file:///tmp/a%20b.png')
  contains('a percent escape is decoded, not kept', SL.pathFromFileUrl('file:///tmp/%2Fetc'), '/etc')
})

// ---------------------------------------------------------------------------
section('ShotLib - clipboard and notification copy')

group('sq delegates to StringUtils.shellQuote', () => {
  eq('a plain word', SL.sq('abc'), "'abc'")
  eq('a word with a space', SL.sq('a b'), "'a b'")
  eq('an empty string', SL.sq(''), "''")
  eq('an embedded quote is escaped', SL.sq("it's"), "'it'\\''s'")
  // shellQuote stringifies its argument, so a nullish path becomes the shell
  // word 'undefined' rather than an empty one. The only caller passes
  // fileUri(), which is always a string, so this is a pinned sharp edge
  // rather than a live path.
  eq('no argument stringifies undefined', SL.sq(), "'undefined'")
  eq('null stringifies null', SL.sq(null), "'null'")
  eq('0 stringifies 0', SL.sq(0), "'0'")
})

group('fileUri percent-encodes each segment and keeps one scheme', () => {
  eq('an absolute path', SL.fileUri('/tmp/a.png'), 'file:///tmp/a.png')
  eq('a path with a space', SL.fileUri('/tmp/a b.png'), 'file:///tmp/a%20b.png')
  eq('a path with a quote is not shell-special to the URI', SL.fileUri("/tmp/it's.png"), "file:///tmp/it's.png")
  eq('a path with a percent sign', SL.fileUri('/tmp/100%.png'), 'file:///tmp/100%25.png')
  eq('a path with a hash', SL.fileUri('/tmp/a#b.png'), 'file:///tmp/a%23b.png')
  eq('a path with a newline', SL.fileUri('/tmp/a\nb.png'), 'file:///tmp/a%0Ab.png')
  eq('a relative path gets the root', SL.fileUri('a/b.png'), 'file:///a/b.png')
  eq('a single segment', SL.fileUri('a.png'), 'file:///a.png')
  eq('repeated separators collapse', SL.fileUri('//tmp//a.png'), 'file:///tmp/a.png')
  eq('a trailing separator is dropped', SL.fileUri('/tmp/'), 'file:///tmp')
  eq('the root', SL.fileUri('/'), 'file:///')
  eq('an empty path still names a root', SL.fileUri(''), 'file:///')
  eq('null', SL.fileUri(null), 'file:///')
  // An existing URI is passed through untouched rather than double-encoded.
  eq('an existing uri is not re-encoded', SL.fileUri('file:///tmp/a.png'), 'file:///tmp/a.png')
  eq('an existing uri with a space is left alone', SL.fileUri('file:///tmp/a%20b.png'), 'file:///tmp/a%20b.png')
  for (const p of ['/tmp/a.png', '/tmp/a b.png', "/tmp/it's.png", 'relative/x.png', '/a#b/c%d.png']) {
    is(`fileUri(${p}) has exactly one scheme separator`, SL.fileUri(p),
      (v) => v.startsWith('file://') && !v.slice(7).includes('://'), 'one file:// prefix')
  }
  is('the encoded form decodes back to the path', SL.fileUri('/tmp/a b.png'),
    (v) => decodeURIComponent(v.slice('file://'.length)) === '/tmp/a b.png', 'decodes to the input')
})

group('copyImageCmd offers image/png to every paste target', () => {
  eq('a png path is offered directly', SL.copyImageCmd('/tmp/a.png'), ['sh', '-c', "wl-copy --type image/png < '/tmp/a.png'"])
  eq('a jpeg path is transcoded to png', SL.copyImageCmd('/tmp/a.jpeg')[2], "magick '/tmp/a.jpeg' png:- | wl-copy --type image/png")
  eq('a jpg path is transcoded to png', SL.copyImageCmd('/tmp/a.jpg')[2], "magick '/tmp/a.jpg' png:- | wl-copy --type image/png")
  eq('a webp path is transcoded to png', SL.copyImageCmd('/tmp/a.webp')[2], "magick '/tmp/a.webp' png:- | wl-copy --type image/png")
  eq('a path with a space is quoted', SL.copyImageCmd('/tmp/a b.png')[2], "wl-copy --type image/png < '/tmp/a b.png'")
  eq('a quote in the path is escaped for the shell', SL.copyImageCmd("/tmp/it's.png")[2], "wl-copy --type image/png < '/tmp/it'\\''s.png'")
  eq('a quote in a transcoded path is escaped', SL.copyImageCmd("/tmp/it's.jpg")[2], "magick '/tmp/it'\\''s.jpg' png:- | wl-copy --type image/png")
  eq('exactly three argv entries', SL.copyImageCmd('/tmp/a.png').length, 3)
  eq('it runs through sh -c', SL.copyImageCmd('/tmp/a.png').slice(0, 2), ['sh', '-c'])
  contains('the media type is always png', SL.copyImageCmd('/tmp/a.jpg')[2], 'wl-copy --type image/png')
  contains('a png file is redirected into wl-copy', SL.copyImageCmd('/tmp/a.png')[2], " < '/tmp/a.png'")
  // The path reaches the shell as one single-quoted word, so the
  // metacharacters stay literal arguments rather than shell syntax.
  const nasty = SL.copyImageCmd("/tmp/a'b\"c;d`e$f.png")[2]
  eq('shell metacharacters stay inside single quotes', nasty, "wl-copy --type image/png < '/tmp/a'\\''b\"c;d`e$f.png'")
  eq('no pipe is used for a png', nasty.split('|').length - 1, 0)
  eq('one pipe is used for a transcode', SL.copyImageCmd('/tmp/a.jpg')[2].split('|').length - 1, 1)
  eq('an empty path still yields a command', SL.copyImageCmd('').length, 3)
  eq('a null path still yields a command', SL.copyImageCmd(null).length, 3)
})

group('copyFileUriCmd offers the saved file as a file:// URI', () => {
  eq('a png path becomes one uri-list payload', SL.copyFileUriCmd('/tmp/a.png'),
    ['sh', '-c', "printf %s 'file:///tmp/a.png' | wl-copy --type text/uri-list"])
  eq('a path with a space is percent-encoded inside the quoted word', SL.copyFileUriCmd('/tmp/a b.png')[2],
    "printf %s 'file:///tmp/a%20b.png' | wl-copy --type text/uri-list")
  eq('a quote in the path stays and is shell-escaped', SL.copyFileUriCmd("/tmp/it's.png")[2],
    "printf %s 'file:///tmp/it'\\''s.png' | wl-copy --type text/uri-list")
  eq('a hash is encoded', SL.copyFileUriCmd('/tmp/a#b.png')[2],
    "printf %s 'file:///tmp/a%23b.png' | wl-copy --type text/uri-list")
  eq('exactly three argv entries', SL.copyFileUriCmd('/tmp/a.png').length, 3)
  eq('it runs through sh -c', SL.copyFileUriCmd('/tmp/a.png').slice(0, 2), ['sh', '-c'])
  contains('the offer is a uri-list', SL.copyFileUriCmd('/tmp/a.png')[2], '--type text/uri-list')
  contains('the payload is a file uri', SL.copyFileUriCmd('/tmp/a.png')[2], 'file:///tmp/a.png')
  eq('one pipe carries the payload', SL.copyFileUriCmd('/tmp/a.png')[2].split('|').length - 1, 1)
  eq('an empty path still yields a command', SL.copyFileUriCmd('').length, 3)
})

group('notifyBody produces the published label strings', () => {
  // The header calls this the bash tool's notify() case list. That bash list
  // is no longer in the tree, so the strings are pinned here as the shell's
  // own contract rather than as a cross-file equality.
  eq('a saved region', SL.notifyBody('region', true), 'Selected region saved to disk')
  eq('an unsaved region', SL.notifyBody('region', false), 'Selected region captured')
  eq('a saved screen', SL.notifyBody('screen', true), 'Active screen saved to disk')
  eq('an unsaved screen', SL.notifyBody('screen', false), 'Active screen captured')
  // A window is labelled as a window: the capture picker offers the mode,
  // and a toast that calls it an active screen would be the wrong noun.
  eq('a saved window', SL.notifyBody('window', true), 'Window saved to disk')
  eq('an unsaved window', SL.notifyBody('window', false), 'Window captured')
  // Every mode the capture tool does not offer is still the screen label.
  eq('an unknown mode falls back to the screen label', SL.notifyBody('area', true), 'Active screen saved to disk')
  eq('an undefined mode', SL.notifyBody(undefined, true), 'Active screen saved to disk')
  eq('an empty mode', SL.notifyBody('', true), 'Active screen saved to disk')
  // A truthy `saved` is a truthy `saved`, so the settings field drives it
  // directly rather than being compared to true.
  eq('1 saves', SL.notifyBody('region', 1), 'Selected region saved to disk')
  eq('0 captures', SL.notifyBody('region', 0), 'Selected region captured')
  eq('an empty string captures', SL.notifyBody('region', ''), 'Selected region captured')
  eq('an omitted saved flag captures', SL.notifyBody('region'), 'Selected region captured')
  eq('no arguments at all', SL.notifyBody(), 'Active screen captured')
  for (const mode of ['region', 'screen', 'window', '']) {
    for (const saved of [true, false]) {
      is(`notifyBody(${show(mode)}, ${saved}) is one of the exact strings`,
        SL.notifyBody(mode, saved),
        (v) => v === 'Selected region saved to disk' || v === 'Selected region captured'
          || v === 'Active screen saved to disk' || v === 'Active screen captured'
          || v === 'Window saved to disk' || v === 'Window captured',
        'a published label string')
    }
  }
})

// ---------------------------------------------------------------------------
section('ShotLib.windowRects - Hyprland toplevels onto output-local rects')
//
// The window picker extracts plain records from HyprlandToplevel (its
// lastIpcObject `at`/`size` are global layout pixels) and this projection
// turns them into the same output-local logical rects the region selector
// emits. The pure half is pinned here: the filters, the origin subtraction
// and the clamp to the output.

const win = (over = {}) => Object.assign({
  monitor: 1, workspaceId: 2, mapped: true, hidden: false,
  atX: 2000, atY: 120, sizeW: 800, sizeH: 600,
      className: 'firefox', address: '0xabc',
}, over)

group('a window on this monitor and workspace becomes one rect', () => {
  eq('the monitor origin is subtracted and the labels pass through',
    SL.windowRects([win()], 1920, 0, 1, 2, 2560, 1440),
    [{ x: 80, y: 120, w: 800, h: 600, className: 'firefox', address: '0xabc', fullscreen: false }])
  eq('a negative monitor origin is subtracted as it is',
    SL.windowRects([win({ atX: -1900, atY: 50, sizeW: 100, sizeH: 80 })], -1920, 0, 1, 2, 1920, 1080),
    [{ x: 20, y: 50, w: 100, h: 80, className: 'firefox', address: '0xabc', fullscreen: false }])
  eq('a missing label is an empty string',
    SL.windowRects([win({ className: null, address: undefined })], 1920, 0, 1, 2, 2560, 1440),
    [{ x: 80, y: 120, w: 800, h: 600, className: '', address: '', fullscreen: false }])
  eq('a missing mapped field is treated as mapped',
    SL.windowRects([win({ mapped: undefined })], 1920, 0, 1, 2, 2560, 1440).length, 1)
  eq('the input order is preserved',
    SL.windowRects([win({ atX: 0 }), win({ atX: 20 })], 0, 0, 1, 2, 500, 500).map(w => w.x),
    [0, 20])
})

group('the window border grows the rect only when the caller asks', () => {
  eq('no border leaves at/size alone',
    SL.windowRects([win()], 1920, 0, 1, 2, 2560, 1440, 0),
    [{ x: 80, y: 120, w: 800, h: 600, className: 'firefox', address: '0xabc', fullscreen: false }])
  eq('a 1px border grows every side',
    SL.windowRects([win()], 1920, 0, 1, 2, 2560, 1440, 1),
    [{ x: 79, y: 119, w: 802, h: 602, className: 'firefox', address: '0xabc', fullscreen: false }])
  eq('a negative border is ignored',
    SL.windowRects([win()], 1920, 0, 1, 2, 2560, 1440, -4)[0],
    { x: 80, y: 120, w: 800, h: 600, className: 'firefox', address: '0xabc', fullscreen: false })
  eq('the grown rect is still clamped to the output',
    SL.windowRects([win({ atX: 0, atY: 0, sizeW: 100, sizeH: 100 })], 0, 0, 1, 2, 500, 500, 3),
    [{ x: 0, y: 0, w: 103, h: 103, className: 'firefox', address: '0xabc', fullscreen: false }])
})

group('only the capturable windows on this output and workspace survive', () => {
  const local = (over = {}) => win({ atX: 10, atY: 10, sizeW: 100, sizeH: 100, ...over })
  eq('another monitor is dropped', SL.windowRects([local({ monitor: 2 })], 0, 0, 1, 2, 500, 500), [])
  eq('another workspace is dropped', SL.windowRects([local({ workspaceId: 3 })], 0, 0, 1, 2, 500, 500), [])
  eq('an unreported workspace is dropped when one is wanted',
    SL.windowRects([local({ workspaceId: null })], 0, 0, 1, 2, 500, 500), [])
  eq('an unmapped window is dropped', SL.windowRects([local({ mapped: false })], 0, 0, 1, 2, 500, 500), [])
  eq('a hidden window is dropped', SL.windowRects([local({ hidden: true })], 0, 0, 1, 2, 500, 500), [])
  eq('a zero-width window is dropped', SL.windowRects([local({ sizeW: 0 })], 0, 0, 1, 2, 500, 500), [])
  eq('a negative height is dropped', SL.windowRects([local({ sizeH: -1 })], 0, 0, 1, 2, 500, 500), [])
  eq('a null workspace disables the workspace check',
    SL.windowRects([local({ workspaceId: null })], 0, 0, 1, null, 500, 500).length, 1)
})

group('a rect is clamped to the output, and one with no overlap is dropped', () => {
  const local = (over = {}) => win({ atX: 10, atY: 10, sizeW: 100, sizeH: 100, ...over })
  eq('overhanging the right edge is trimmed',
    SL.windowRects([local({ atX: 450 })], 0, 0, 1, 2, 500, 500),
    [{ x: 450, y: 10, w: 50, h: 100, className: 'firefox', address: '0xabc', fullscreen: false }])
  eq('overhanging the bottom edge is trimmed',
    SL.windowRects([local({ atY: 480 })], 0, 0, 1, 2, 500, 500)[0].h, 20)
  eq('overhanging the top-left is clipped to the output',
    SL.windowRects([local({ atX: -20, atY: -10 })], 0, 0, 1, 2, 500, 500),
    [{ x: 0, y: 0, w: 80, h: 90, className: 'firefox', address: '0xabc', fullscreen: false }])
  eq('entirely to the right of the output is dropped',
    SL.windowRects([local({ atX: 600 })], 0, 0, 1, 2, 500, 500), [])
  eq('entirely above the output is dropped',
    SL.windowRects([local({ atY: -200 })], 0, 0, 1, 2, 500, 500), [])
  eq('a 0 output size disables the clamp',
    SL.windowRects([local({ atX: -50, sizeW: 10 })], 0, 0, 1, 2, 0, 0)[0].x, -50)
})

group('invalid records are skipped and the result is always fresh', () => {
  eq('null, non-object and array entries are skipped',
    SL.windowRects([null, 5, 'x', [], win()], 1920, 0, 1, 2, 2560, 1440).length, 1)
  eq('a non-array list', SL.windowRects(null, 0, 0, 1, 2, 500, 500), [])
  eq('no arguments at all', SL.windowRects(), [])
  const first = SL.windowRects([win()], 1920, 0, 1, 2, 2560, 1440)
  first[0].x = 999
  eq('a later call does not see an earlier mutation',
    SL.windowRects([win()], 1920, 0, 1, 2, 2560, 1440)[0].x, 80)
})

group('an array-like QML list is read by index', () => {
  // Hyprland.toplevels.values is a list property, not a JS array: the
  // projection must not fold a populated model to an empty one.
  const t = {
    class: 'foot', address: '0x1',
    lastIpcObject: {
      monitor: 1, workspace: { id: 2 }, mapped: true,
      at: [10, 10], size: [100, 100], fullscreen: 0
    }
  }
  const model = { length: 1, 0: t }
  eq('windowRecords reads a list property', SL.windowRecords(model).length, 1)
  eq('the record is flattened', SL.windowRecords(model)[0].address, '0x1')
  eq('windowRects accepts the list directly',
    SL.windowRects({ length: 1, 0: win({ atX: 10, atY: 10 }) }, 0, 0, 1, 2, 500, 500).length, 1)
  eq('windowChoices sees the window',
    SL.windowChoices({ length: 1, 0: { monitor: 1, workspaceId: 2, mapped: true,
      atX: 10, atY: 10, sizeW: 100, sizeH: 100 } },
      0, 0, 1, 2, 500, 500).state, 'select')
  eq('a value without a length is empty', SL.windowRecords({ 0: t }).length, 0)
  eq('a string is not a list', SL.windowRects('abc', 0, 0, 1, 2, 500, 500), [])
})

group('fullscreen is carried as a rect fact', () => {
  // Hyprland's `fullscreen` is 0..3: 2 is fullscreen, 3 is maximize plus
  // fullscreen, and 1 is maximize, which stays an ordinary window.
  eq('a fullscreen window',
    SL.windowRects([win({ fullscreen: true })], 1920, 0, 1, 2, 2560, 1440)[0].fullscreen, true)
  eq('an ordinary window',
    SL.windowRects([win()], 1920, 0, 1, 2, 2560, 1440)[0].fullscreen, false)
  eq('an unreported flag is not fullscreen',
    SL.windowRects([win({ fullscreen: undefined })], 1920, 0, 1, 2, 2560, 1440)[0].fullscreen, false)
})

group('windowRecord flattens a HyprlandToplevel', () => {
  const t = {
    address: '0x1', workspace: { id: 4 },
    lastIpcObject: {
      monitor: 1, workspace: { id: 4 }, mapped: true, hidden: false,
      at: [50, 60], size: [300, 200], class: 'foot', fullscreen: 2
    }
  }
  eq('geometry, identity and the fullscreen state', SL.windowRecord(t), {
    monitor: 1, workspaceId: 4, mapped: true, hidden: false,
    atX: 50, atY: 60, sizeW: 300, sizeH: 200, fullscreen: true,
    floating: false, pinned: false, className: 'foot', address: '0x1'
  })
  eq('maximize is not fullscreen', SL.windowRecord({ lastIpcObject: { fullscreen: 1 } }).fullscreen, false)
  eq('fullscreen 3 is fullscreen', SL.windowRecord({ lastIpcObject: { fullscreen: 3 } }).fullscreen, true)
  eq('a null toplevel', SL.windowRecord(null), null)
  eq('invalid entries are dropped rather than null-filled', SL.windowRecords([null, t]).length, 1)
})

group('windowChoices decides the whole window mode', () => {
  const stacked = SL.windowChoices([
    win({ address: 'lower-float', floating: true, focusRank: 4 }),
    win({ address: 'pinned', floating: true, pinned: true }),
    win({ address: 'tile', floating: false }),
    win({ address: 'upper-float', floating: true, focusRank: 5 }),
  ], 1920, 0, 1, 2, 2560, 1440)
  eq('floating windows preserve compositor order above tiles and below pinned windows',
    stacked.rects.map(rect => rect.address), ['tile', 'lower-float', 'upper-float', 'pinned'])
  const one = [win({ atX: 10, atY: 10, sizeW: 100, sizeH: 100 })]
  const two = [one[0], win({ atX: 200, atY: 10, sizeW: 100, sizeH: 100 })]
  eq('an empty workspace is disabled', SL.windowChoices([], 0, 0, 1, 2, 500, 500), {
    rects: [], count: 0, fullscreen: false, state: 'none'
  })
  eq('one ordinary window opens the selector',
    SL.windowChoices(one, 0, 0, 1, 2, 500, 500).state, 'select')
  eq('the only rect is available to the selector',
    SL.windowChoices(one, 0, 0, 1, 2, 500, 500).rects[0].w, 100)
  eq('a fullscreen window blocks a single window',
    SL.windowChoices([win({ atX: 0, atY: 0, sizeW: 500, sizeH: 500, fullscreen: true })],
      0, 0, 1, 2, 500, 500).state, 'blocked')
  eq('a fullscreen window blocks a populated workspace too',
    SL.windowChoices([two[0], win({ atX: 0, atY: 0, sizeW: 500, sizeH: 500, fullscreen: true })],
      0, 0, 1, 2, 500, 500).state, 'blocked')
  eq('two ordinary windows open the selector',
    SL.windowChoices(two, 0, 0, 1, 2, 500, 500).state, 'select')
  eq('the count follows the rects', SL.windowChoices(two, 0, 0, 1, 2, 500, 500).count, 2)
  eq('the summary flags the fullscreen window',
    SL.windowChoices([win({ atX: 0, atY: 0, sizeW: 500, sizeH: 500, fullscreen: true })],
      0, 0, 1, 2, 500, 500).fullscreen, true)
  eq('an ordinary summary is not fullscreen',
    SL.windowChoices(one, 0, 0, 1, 2, 500, 500).fullscreen, false)
})

// ---------------------------------------------------------------------------
section('ShotLib.echoGuard - one trigger delivered twice')
group('a press inside the window is an echo', () => {
  eq('just after the last press', SL.echoGuard(1050, 1000, 100), true)
  eq('at the boundary the window has closed', SL.echoGuard(1100, 1000, 100), false)
  eq('well past the window', SL.echoGuard(2000, 1000, 100), false)
  eq('a first press has no earlier one', SL.echoGuard(1000, 0, 100), false)
  eq('a clock that went backwards is not an echo', SL.echoGuard(900, 1000, 100), false)
  eq('a zero window accepts every press', SL.echoGuard(1000, 1000, 0), false)
  eq('a negative window falls back to 100ms', SL.echoGuard(1050, 1000, -1), true)
  eq('a non-numeric clock is refused as an echo', SL.echoGuard('x', 1000, 100), true)
  eq('a non-numeric last press is no echo', SL.echoGuard(1000, 'x', 100), false)
  eq('a non-numeric window falls back to 100ms', SL.echoGuard(1050, 1000, 'x'), true)
})

// ---------------------------------------------------------------------------
section('Screenshots._debounced - one echo window per verb (SVC-6)')
//
// Screenshots is a Singleton whose entry points fork capture processes, so the
// guard is driven from the shipped source: lift the real _debounced body out
// of the QML and run it against the real ShotLib.echoGuard with a stubbed
// clock. openPicker() -> openRegionSelect() -> capture() in one 100 ms burst
// are three intents; only a repeat of the same verb inside its window is an
// echo.

const SHOTS_QML = fs.readFileSync(
  path.join(SHELL, 'services/screenshots/Screenshots.qml'), 'utf8')
const CAPTURE_PICKER_QML = fs.readFileSync(
  path.join(SHELL, 'features/annotations/CapturePicker.qml'), 'utf8')
const WINDOW_SELECTION_QML = fs.readFileSync(
  path.join(SHELL, 'features/annotations/WindowSelection.qml'), 'utf8')

function bracedBody(src, marker, label) {
  const at = src.indexOf(marker)
  if (at < 0) throw new Error(`${label} has no body: ${marker}`)
  let depth = 0
  for (let j = at + marker.length - 1; j < src.length; j++) {
    if (src[j] === '{') depth++
    if (src[j] === '}') {
      depth--
      if (depth === 0) return src.slice(at + marker.length, j)
    }
  }
  throw new Error(`${label} body never closes`)
}

const debouncedBody = bracedBody(SHOTS_QML, 'function _debounced(what) {', '_debounced')
const captureBridgeBody = bracedBody(SHOTS_QML,
  '"screenshots.capture": function (a) {', 'screenshots.capture')

function captureBridge(ipc, a) {
  return new Function('ipc', 'a', captureBridgeBody)(ipc, a)
}

function debounced(root, at, what) {
  return new Function('Date', 'ShotLib', 'root', 'what', debouncedBody)(
    { now: () => at }, SL, root, what)
}

group('a picker -> region -> capture burst is three intents', () => {
  const root = { _lastStartMs: {} }
  eq('the picker press is accepted', debounced(root, 1000, 'picker'), false)
  eq('region right after is not the picker echo', debounced(root, 1050, 'region'), false)
  eq('capture right after is not a region echo', debounced(root, 1080, 'capture'), false)
  eq('a repeat picker press inside its window is still an echo', debounced(root, 1090, 'picker'), true)
  eq('each verb owns one stamp', Object.keys(root._lastStartMs).sort(), ['capture', 'picker', 'region'])
})

group('the three entry points pass their own verb', () => {
  contains('the picker', SHOTS_QML, '_debounced("picker")')
  contains('the region selector', SHOTS_QML, '_debounced("region")')
  contains('the screen capture', SHOTS_QML, '_debounced("capture")')
})

section('Screenshots completion toast - actions after a non-deferred save')
//
// The toast is a waiting notify-send, not a fire-and-forget daemon call: the
// action keys are the contract with that child, and the two callbacks are the
// only thing that makes the buttons do anything. A clipboard-only shot keeps
// its runtime temp until the child answers, then cleans it on expiry. A second
// capture is a second notification, so neither call carries a replace id and
// every waiter lives until its own card is answered.
group('the toast offers Annotate and Open on the shot it names', () => {
  contains('both action keys are passed to notify-send', SHOTS_QML,
    '"-A", "annotate=Annotate", "-A", "open=Open"')
  contains('the card is asked to draw the shot itself', SHOTS_QML,
    '"string:x-vb-preview:" + path')
  contains('the deadline is the daemon\'s, not the waiter\'s', SHOTS_QML,
    '"int:x-vb-timeout:" + root.toastTimeoutMs')
  contains('the toast lifetime is stated once', SHOTS_QML,
    'readonly property int toastTimeoutMs: 3000')
  contains('annotate opens the viewer on that path', SHOTS_QML,
    'if (!root.annotate(path, SU.isUnder(path, root.runtimeDir)))')
  contains('the annotation handoff uses the viewer facade', SHOTS_QML,
    'Registry.call("mediaPlayer", "annotatePath"')
  notContains('no separate editor request is opened', SHOTS_QML,
    'AnnotationActions.request("editor"')
  contains('open hands that path to the default viewer', SHOTS_QML,
    'Exec.run(["xdg-open", path])')
  contains('a clipboard-only temp outlives the copy for the toast', SHOTS_QML,
    'const keepForToast = job.config.showNotification === true')
  contains('an unanswered toast removes the temp', SHOTS_QML,
    'else root._discardToastTemp(path)')
  notContains('a second capture does not replace the first toast', SHOTS_QML,
    '"-r", "3"')
  contains('each toast keeps its own waiter', SHOTS_QML,
    'root._toastProcesses = root._toastProcesses.concat([proc])')
  contains('a finished waiter leaves the live set', SHOTS_QML,
    'root._toastProcesses = root._toastProcesses.filter(p => p !== proc)')
})

section('annotation document lifetime')

function annotationHarness(onOpen) {
  const events = []
  const root = {
    _annotation: null,
    _annotationHandoff: null,
    _activeFlow: 1,
    lastPath: '/saved/previous.png',
    _releaseFlow(id) {
      events.push(['released', id])
      if (root._activeFlow === id) root._activeFlow = 0
    },
    captured(path) { events.push(['captured', path]) },
  }
  const Exec = { rm(path) { events.push(['deleted', path]) } }
  const Registry = {
    call(unit, method, ...args) {
      events.push(['registry', unit, method, ...args])
      if (method === 'annotatePath') return onOpen(root, ...args)
      return true
    },
  }
  for (const [name, params] of [
    ['_openAnnotation', 'id, path, savePath, temp'],
    ['_cancelAnnotation', ''],
    ['_takeAnnotation', 'id'],
    ['_retireAnnotation', 'session, output'],
    ['noteSaved', 'uid, path'],
    ['noteCancelled', 'uid'],
  ]) {
    const body = bracedBody(SHOTS_QML, `function ${name}(${params}) {`, name)
    const fn = new Function('root', 'Exec', 'Registry', params, body)
    root[name] = (...args) => fn(root, Exec, Registry, ...args)
  }
  return { root, events }
}

group('a successful handoff transfers the source and frees the capture', () => {
  const { root, events } = annotationHarness(() => ({ state: 'accepted' }))
  eq('accepted', root._openAnnotation(1, '/temp/shot.png', '/saved/shot.png', '/temp/shot.png'), true)
  eq('releases the claim before presenting the viewer', events[0], ['released', 1])
  eq('holds the source for the viewer', root._annotation.temp, '/temp/shot.png')
  root._activeFlow = 2
  eq('saved annotation publishes while another capture runs', root.noteSaved(1, '/saved/shot.png'), true)
  eq('keeps the active capture', root._activeFlow, 2)
  eq('consumes the source and publishes the completed output', events.slice(-2),
    [['deleted', '/temp/shot.png'], ['captured', '/saved/shot.png']])
  eq('duplicate answer is inert', root.noteCancelled(1), false)
})

group('a failed replacement keeps the previous annotation', () => {
  const { root, events } = annotationHarness((_, path) =>
    path === '/temp/failed.png' ? { error: 'refused' } : { state: 'accepted' })
  root._openAnnotation(1, '/temp/previous.png', '/saved/previous.png', '/temp/previous.png')
  root._activeFlow = 2
  eq('refused', root._openAnnotation(2, '/temp/failed.png', '/saved/failed.png', '/temp/failed.png'), false)
  eq('spares the previous annotation', root._annotation.id, 1)
  eq('cleans the refused source', events.at(-1), ['deleted', '/temp/failed.png'])
  root.lastPath = '/saved/newer.png'
  eq('previous annotation can still cancel', root.noteCancelled(1), true)
  eq('cancel never undoes a newer capture', root.lastPath, '/saved/newer.png')
})

group('Save As publishes the chosen output', () => {
  const { root, events } = annotationHarness(() => ({ state: 'accepted' }))
  root._openAnnotation(1, '/temp/shot.png', '/saved/default.png', '/temp/shot.png')
  eq('matched document accepts explicit file choice', root.noteSaved(1, '/saved/chosen.png'), true)
  eq('last path follows the actual output', root.lastPath, '/saved/chosen.png')
  eq('only the disposable source is removed', events.slice(-2),
    [['deleted', '/temp/shot.png'], ['captured', '/saved/chosen.png']])
})

group('a replacement can answer synchronously without deleting its current source', () => {
  const { root, events } = annotationHarness((owner, path, _, id) => {
    if (id === 2) owner.noteCancelled(1)
    if (id === 3) owner.noteCancelled(id)
    return { state: 'accepted' }
  })
  root._openAnnotation(1, '/temp/shot.png', '/saved/shot.png', '/temp/shot.png')
  root._activeFlow = 2
  root._openAnnotation(2, '/temp/shot.png', '', '')
  eq('reopening the same source transfers it', root._annotation.temp, '/temp/shot.png')
  eq('prior completion did not delete the live source', events.filter(e => e[0] === 'deleted'), [])
  root._activeFlow = 3
  root._openAnnotation(3, '/temp/gone.png', '', '/temp/gone.png')
  eq('synchronous cancellation does not resurrect the handoff', root._annotation.id, 2)
  eq('cancellation cleans the incoming source', events.at(-1), ['deleted', '/temp/gone.png'])
  root._cancelAnnotation()
  eq('teardown addresses the document ID', events.at(-2), ['registry', 'mediaPlayer', 'cancelAnnotation', 2])
})

section('Screenshots IPC - the optional subtarget is always a string')
group('screen and region receive an empty sub, not undefined', () => {
  let seen = null
  const ipc = { capture: (target, flags, sub) => { seen = [target, flags, sub]; return 'ok' } }
  eq('screen is accepted', captureBridge(ipc, { TARGET: 'screen', flags: [] }), 'ok')
  eq('screen target', seen[0], 'screen')
  eq('screen flags', seen[1], '')
  eq('screen sub is an empty string', seen[2], '')
  eq('region is accepted', captureBridge(ipc, { TARGET: 'region', flags: [] }), 'ok')
  eq('region sub is an empty string', seen[2], '')
  eq('window current keeps its sub',
    captureBridge(ipc, { TARGET: 'window', flags: [], SUBTARGET: 'current' }), 'ok')
  eq('window flags', seen[1], '')
  eq('window sub', seen[2], 'current')
  contains('the capture handler still checks the empty value safely', SHOTS_QML,
    'if (sub !== undefined && sub !== null && sub !== "" && target !== "window")')
})

group('focused window resolves from the model or hyprctl', () => {
  contains('the model fallback reads the activated entry', SHOTS_QML,
    't.activated === true')
  contains('a missing monitor falls back to the focused output', SHOTS_QML,
    'record.monitor = Number(focused.id)')
  contains('the probe asks hyprctl for the active window', SHOTS_QML,
    '["hyprctl", "activewindow", "-j"]')
  contains('the IPC record uses the shared window record', SHOTS_QML,
    'ShotLib.windowRecord({')
  contains('the probe is single-flight', SHOTS_QML,
    'if (root._focusProbe !== null) return false')
  contains('the direct path probes when the model has no target', SHOTS_QML,
    'return root._probeFocusedWindow(flags)')
  contains('a retired focused-window process cannot claim the flow',
    SHOTS_QML, 'if (root._focusProbe !== proc) return')
})

section('CapturePicker - keyboard input during a region drag')

group('a live drag consumes picker shortcuts until release', () => {
  const body = bracedBody(CAPTURE_PICKER_QML, 'Keys.onPressed: event => {', 'picker keys')
  const press = new Function('picker', 'region', 'event', 'Qt', body)
  const release = new Function('region', 'event', 'Qt',
    bracedBody(CAPTURE_PICKER_QML, 'Keys.onReleased: event => {', 'picker key release'))
  let confirmed = 0
  let cancelled = 0
  const picker = {
    regionActive: true,
    _confirm: () => { confirmed++ },
    cancelled: () => { cancelled++ },
  }
  const qt = { Key_Tab: 1, Key_Space: 2, Key_Return: 3, Key_Escape: 4, Key_Shift: 5 }
  const region = { dragMode: 'new', shiftDown: false }

  for (const [mode, key] of [['new', 'Key_Tab'], ['move', 'Key_Space'],
    ['resize', 'Key_Return']]) {
    region.dragMode = mode
    const event = { key: qt[key], accepted: false }
    press(picker, region, event, qt)
    eq(`${key} is consumed during a ${mode} drag`, event.accepted, true)
  }
  eq('Enter did not confirm the unfinished selection', confirmed, 0)
  const escape = { key: qt.Key_Escape, accepted: false }
  press(picker, region, escape, qt)
  eq('Escape cancels the picker during a drag', cancelled, 1)
  eq('Escape is consumed during the drag', escape.accepted, true)
  press(picker, region, { key: qt.Key_Shift, accepted: false }, qt)
  eq('Shift opens the magnifier even during a drag', region.shiftDown, true)
  release(region, { key: qt.Key_Shift, accepted: false }, qt)
  eq('releasing Shift closes the magnifier', region.shiftDown, false)
  region.dragMode = ''
  press(picker, region, { key: qt.Key_Return, accepted: false }, qt)
  eq('Enter confirms again after release', confirmed, 1)
})

section('CapturePicker - a frozen region owns its bar offset')

group('the region offset is latched and window mode follows live', () => {
  const setMode = new Function('picker', 'mode',
    bracedBody(CAPTURE_PICKER_QML, 'function _setMode(mode) {', '_setMode'))
  const activate = new Function('picker', 'i',
    bracedBody(CAPTURE_PICKER_QML, 'function _activate(i) {', '_activate'))
  const chosen = []
  const picker = {
    _entranceStarted: true,
    activeMode: 'region',
    modes: ['region', 'window', 'screen'],
    focusIndex: 0,
    _frozenBarTop: 28,
    liveBarRevealTop: 0,
    modeEnabledAt() { return true },
    chosen(mode) { chosen.push(mode) },
    _setMode: null,
  }
  picker._setMode = mode => setMode(picker, mode)
  const top = () => picker.activeMode === 'region'
    ? picker._frozenBarTop : picker.liveBarRevealTop

  activate(picker, 0)
  eq('clicking the active region mode does not relatch it', picker._frozenBarTop, 28)

  activate(picker, 1)
  eq('window mode becomes active', picker.activeMode, 'window')
  eq('window mode drops the frozen offset', top(), 0)
  picker.liveBarRevealTop = 40
  eq('window mode follows a live bar change', top(), 40)

  activate(picker, 0)
  eq('returning to region latches the live offset', picker._frozenBarTop, 40)
  eq('region shows the latched offset', top(), 40)
  picker.liveBarRevealTop = 0
  eq('a bar change while frozen does not move the chrome', top(), 40)

  activate(picker, 1)
  eq('window mode animates to the pending live offset', top(), 0)
  activate(picker, 2)
  eq('screen mode still resolves immediately', chosen, ['screen'])
})

group('the freeze is mode-scoped, not picker-scoped', () => {
  contains('window active does not wait for a region frame', CAPTURE_PICKER_QML,
    'readonly property bool windowActive: picker.activeMode === "window"')
  contains('the region holds its frame only in region mode', CAPTURE_PICKER_QML,
    'frameActive: picker.activeMode === "region"')
  contains('the picker entrance is one-shot', CAPTURE_PICKER_QML,
    'if (picker._entranceStarted) return')
  contains('a refreeze hides the picker chrome it would photograph',
    CAPTURE_PICKER_QML, 'visible: picker._slide > 0 && !picker._refreezing')
})

section('WindowPicker - pointer hover and IJKL selection')

group('the overlap follows the front window in both selection states', () => {
  const rear = { x: 28, y: 77, w: 1248, h: 702, address: 'rear' }
  const front = { x: 634, y: 320, w: 1248, h: 702, address: 'front' }
  const windowRects = [rear, front]
  const picker = { _indexOfAddress: address => windowRects.findIndex(w => w.address === address) }
  const clips = []
  const holeVeil = {
    width: 1920, height: 1080, cutRadius: 0, windowRects,
    _roundedRect: (_ctx, x, y, w, h) => clips.push({ x, y, w, h }),
  }
  const ctx = {
    beginPath() {}, moveTo() {}, lineTo() {}, closePath() {}, clip() {},
  }
  const clip = new Function('picker', 'holeVeil', 'ctx', 'target',
    bracedBody(WINDOW_SELECTION_QML,
      'function _clipForegroundWindows(ctx, target) {', 'foreground window clip'))

  clip(picker, holeVeil, ctx, rear)
  eq('selecting the rear leaves the foreground overlap dimmed',
    clips, [{ x: front.x, y: front.y, w: front.w, h: front.h }])
  clips.length = 0
  clip(picker, holeVeil, ctx, front)
  eq('selecting the front clears its overlap as well', clips, [])
})

group('crossing a window edge can change the selection inside an overlap', () => {
  const contains = bracedBody(WINDOW_SELECTION_QML,
    'function _containsPoint(w, px, py) {', 'window containment')
  const hit = bracedBody(WINDOW_SELECTION_QML, 'function _windowIndexAt(px, py) {', 'window hit test')
  const windows = [
    { x: 28, y: 77, w: 1248, h: 702 },
    { x: 634, y: 320, w: 1248, h: 702 },
  ]
  const picker = {
    windows, selected: windows[0], selectedIndex: 0,
    _containsPoint: new Function('w', 'px', 'py', contains),
  }
  const hitAt = new Function('picker', 'px', 'py', hit)
  picker._windowIndexAt = (x, y) => hitAt(picker, x, y)
  const hover = new Function('picker', 'px', 'py', 'previousX', 'previousY',
    bracedBody(WINDOW_SELECTION_QML,
      'function _hoverIndexAt(px, py, previousX, previousY) {', 'window hover hit test'))
  eq('hover can select the exposed left window', hover(picker, 600, 450, -1, -1), 0)
  eq('the right window takes over as the pointer crosses its edge',
    hover(picker, 650, 450, 600, 450), 1)
  picker.selected = windows[1]
  picker.selectedIndex = 1
  eq('movement inside the overlap keeps the selection', hover(picker, 680, 460, 650, 450), 1)
  let chosen = null
  picker._choose = window => { chosen = window }
  const chooseAt = new Function('picker', 'px', 'py',
    bracedBody(WINDOW_SELECTION_QML, 'function _chooseAt(px, py) {', 'window click'))
  chooseAt(picker, 680, 460)
  eq('clicking the overlap chooses the highlighted window', chosen, windows[1])
  eq('crossing the left window edge from the right works too', hover(picker, 900, 450, 1300, 450), 0)
  eq('leaving the right window for exposed left selects the left window',
    hover(picker, 600, 450, 650, 450), 0)
  eq('the desktop does not select a window', hitAt(picker, 1900, 450), -1)
})
//
// Pointer movement selects the window under the cursor, while a stationary
// pointer cannot undo a keyboard move: the selection follows
// `onPositionChanged`, not an entry event or a binding. IJKL mirrors the
// compositor's focus cluster - J left, L right, I up, K down.
group('pointer movement selects without choosing', () => {
  contains('position changes hit-test the live rects', WINDOW_SELECTION_QML,
    'onPositionChanged: mouse => {')
  contains('hit-testing finds the hovered window', WINDOW_SELECTION_QML,
    'const i = picker._hoverIndexAt(mouse.x, mouse.y, pointer.previousX, pointer.previousY)')
  contains('and makes it the selection', WINDOW_SELECTION_QML,
    'if (i >= 0) picker._selectIndex(i)')
  const hoverBody = WINDOW_SELECTION_QML.slice(
    WINDOW_SELECTION_QML.indexOf('onPositionChanged'),
    WINDOW_SELECTION_QML.indexOf('onClicked'))
  notContains('hover does not choose', hoverBody, '_choose')
  contains('a click still chooses the window under it', WINDOW_SELECTION_QML,
    'picker._chooseAt(mouse.x, mouse.y)')
  contains('the initial selection is the topmost window', WINDOW_SELECTION_QML,
    'picker._selectIndex(picker.windows.length - 1)')
  contains('tab still moves the selection', WINDOW_SELECTION_QML, 'picker._moveStep(')
  contains('spatial movement is shared by arrows and IJKL', WINDOW_SELECTION_QML,
    'picker._moveSpatial(')
})

group('IJKL matches the compositor focus cluster', () => {
  match('J and Left move left', WINDOW_SELECTION_QML,
    /case Qt\.Key_Left:\n\s*case Qt\.Key_J:\n\s*picker\._moveSpatial\(-1, 0\)/)
  match('L and Right move right', WINDOW_SELECTION_QML,
    /case Qt\.Key_Right:\n\s*case Qt\.Key_L:\n\s*picker\._moveSpatial\(1, 0\)/)
  match('I and Up move up', WINDOW_SELECTION_QML,
    /case Qt\.Key_Up:\n\s*case Qt\.Key_I:\n\s*picker\._moveSpatial\(0, -1\)/)
  match('K and Down move down', WINDOW_SELECTION_QML,
    /case Qt\.Key_Down:\n\s*case Qt\.Key_K:\n\s*picker\._moveSpatial\(0, 1\)/)
})


// ---------------------------------------------------------------------------
section('AnnotationTools - the region geometry the overlay consumes')

group('normRect is the RectMath primitive, not a copy', () => {
  eq('orders the corners', AT.normRect(10, 20, 4, 6), { x: 4, y: 6, w: 6, h: 14 })
  eq('collapses a NaN corner', AT.normRect(NaN, 0, 1, 1), { x: 0, y: 0, w: 0, h: 0 })
})

group('mapRectToFrame scales each axis by its own frame/view ratio', () => {
  eq('1:1', AT.mapRectToFrame({ x: 10, y: 20, w: 30, h: 40 }, 100, 100, 100, 100), { x: 10, y: 20, w: 30, h: 40 })
  eq('2x on both axes', AT.mapRectToFrame({ x: 10, y: 20, w: 30, h: 40 }, 200, 200, 100, 100), { x: 20, y: 40, w: 60, h: 80 })
  eq('a non-uniform ratio keeps the axes independent', AT.mapRectToFrame({ x: 10, y: 20, w: 30, h: 40 }, 200, 100, 100, 100), { x: 20, y: 20, w: 60, h: 40 })
  approx('a fractional ratio is not rounded', AT.mapRectToFrame({ x: 0, y: 0, w: 10, h: 10 }, 125, 125, 100, 100).w, 12.5, 1e-12)
})

group('mapRectToFrame treats a zero ratio as 1 rather than dividing by zero', () => {
  eq('a zero-size view', AT.mapRectToFrame({ x: 10, y: 20, w: 30, h: 40 }, 200, 200, 0, 0), { x: 10, y: 20, w: 30, h: 40 })
  eq('a zero-size frame', AT.mapRectToFrame({ x: 10, y: 20, w: 30, h: 40 }, 0, 0, 100, 100), { x: 10, y: 20, w: 30, h: 40 })
  eq('a null rect', AT.mapRectToFrame(null, 100, 100, 100, 100), { x: 0, y: 0, w: 0, h: 0 })
  eq('a NaN field folds to 0', AT.mapRectToFrame({ x: NaN, y: 2, w: 3, h: NaN }, 100, 100, 100, 100), { x: 0, y: 2, w: 3, h: 0 })
  is('every field is finite for an overflowing ratio', AT.mapRectToFrame({ x: 1e308, y: 1e308, w: 1e308, h: 1e308 }, 1e308, 1e308, 1, 1),
    (v) => Object.values(v).every(Number.isFinite), 'all fields finite')
})

// ---------------------------------------------------------------------------
section('AnnotationPaint - segment distance and hit geometry')

group('pointToSegmentDist is the clamped projection distance', () => {
  eq('on the segment', AP.pointToSegmentDist(5, 0, 0, 0, 10, 0), 0)
  eq('perpendicular off a horizontal segment', AP.pointToSegmentDist(5, 5, 0, 0, 10, 0), 5)
  eq('past the far end clamps to the endpoint', AP.pointToSegmentDist(20, 0, 0, 0, 10, 0), 10)
  eq('before the near end clamps to the endpoint', AP.pointToSegmentDist(-5, 0, 0, 0, 10, 0), 5)
  eq('a vertical segment', AP.pointToSegmentDist(0, 5, 0, 0, 0, 10), 0)
  eq('on a diagonal', AP.pointToSegmentDist(5, 5, 0, 0, 10, 10), 0)
  approx('off a diagonal', AP.pointToSegmentDist(5, 0, 0, 0, 10, 10), Math.sqrt(12.5), 1e-12)
  // A degenerate segment has no direction, so the distance is the point
  // distance - which is what makes a single-point brush hittable.
  eq('a degenerate segment', AP.pointToSegmentDist(5, 0, 0, 0, 0, 0), 5)
  eq('on a degenerate segment', AP.pointToSegmentDist(0, 0, 0, 0, 0, 0), 0)
  eq('_segDist2 is the squared form', AP._segDist2(5, 5, 0, 0, 10, 0), 25)
  eq('_segDist2 of zero', AP._segDist2(5, 0, 0, 0, 10, 0), 0)
})

group('a non-finite coordinate makes the distance unusable, not zero', () => {
  eq('a NaN point', AP._segDist2(NaN, 0, 0, 0, 10, 0), Infinity)
  eq('a NaN endpoint', AP._segDist2(5, 0, 0, 0, NaN, 0), Infinity)
  eq('an Infinity coordinate', AP._segDist2(Infinity, 0, 0, 0, 10, 0), Infinity)
  eq('the sqrt of that is still Infinity', AP.pointToSegmentDist(NaN, 0, 0, 0, 10, 0), Infinity)
  eq('so nothing within a tolerance matches it', AP.pointToSegmentDist(NaN, 0, 0, 0, 10, 0) <= 1e9, false)
  noThrow('a string coordinate', () => AP.pointToSegmentDist('1', 0, 0, 0, 10, 0))
  noThrow('no arguments at all', () => AP.pointToSegmentDist())
})

group('elbowMid turns at the dominant drag axis', () => {
  eq('x-dominant: the corner sits under the end point', AP.elbowMid({ x: 0, y: 0 }, { x: 100, y: 20 }), { x: 100, y: 0 })
  eq('y-dominant: the corner sits beside the start point', AP.elbowMid({ x: 0, y: 0 }, { x: 20, y: 100 }), { x: 0, y: 100 })
  // The tie goes to the x branch, so an exactly 45 degree drag bends
  // horizontally and the shape never depends on rounding.
  eq('an exact tie is x-dominant', AP.elbowMid({ x: 0, y: 0 }, { x: 10, y: 10 }), { x: 10, y: 0 })
  eq('an exact tie with negative deltas', AP.elbowMid({ x: 0, y: 0 }, { x: -10, y: -10 }), { x: -10, y: 0 })
  eq('a backwards x-dominant drag', AP.elbowMid({ x: 100, y: 0 }, { x: 0, y: 20 }), { x: 0, y: 0 })
  eq('a backwards y-dominant drag', AP.elbowMid({ x: 0, y: 100 }, { x: 20, y: 0 }), { x: 0, y: 0 })
  eq('the same point is its own elbow', AP.elbowMid({ x: 5, y: 5 }, { x: 5, y: 5 }), { x: 5, y: 5 })
  eq('a null endpoint', AP.elbowMid(null, { x: 1, y: 1 }), { x: 0, y: 0 })
  eq('a partial endpoint is not a point', AP.elbowMid({ x: 1 }, { x: 1, y: 1 }), { x: 0, y: 0 })
  eq('both null', AP.elbowMid(null, null), { x: 0, y: 0 })
  eq('a NaN coordinate is not a point', AP.elbowMid({ x: NaN, y: 0 }, { x: 1, y: 1 }), { x: 0, y: 0 })
  eq('no arguments at all', AP.elbowMid(), { x: 0, y: 0 })
  noThrow('a string coordinate', () => AP.elbowMid({ x: '1', y: 0 }, { x: 1, y: 1 }))
})

group('arrowHead splays two lines at 25 degrees from the shaft', () => {
  const head = AP.arrowHead(0, 0, 100, 0, 10)
  eq('two endpoints', head.length, 2)
  // The angle is measured from the shaft, so both lines sit 10 * cos(25)
  // behind the tip and 10 * sin(25) to either side.
  approx('x is the tip minus the projection', head[0].x, 100 - 10 * Math.cos(25 * Math.PI / 180), 1e-9)
  approx('the first line splays up', head[0].y, 10 * Math.sin(25 * Math.PI / 180), 1e-9)
  approx('the second line splays down', head[1].y, -10 * Math.sin(25 * Math.PI / 180), 1e-9)
  approx('both lines share the x', head[1].x, head[0].x, 1e-12)
  eq('the spread is symmetric', head[0].y, -head[1].y)
  const down = AP.arrowHead(0, 0, 0, 100, 10)
  approx('a downward arrow splays left', down[0].x, -10 * Math.sin(25 * Math.PI / 180), 1e-9)
  approx('a downward arrow points back up the shaft', down[0].y, 100 - 10 * Math.cos(25 * Math.PI / 180), 1e-9)
  // A zero head length collapses the head onto the tip. The editor derives
  // headLen as max(14 * scale, width * 5), so this is the degenerate-input
  // answer rather than a live path - pinned so the fallback is visible.
  eq('a head length of 0 sits on the tip', AP.arrowHead(0, 0, 100, 0, 0), [{ x: 100, y: 0 }, { x: 100, y: 0 }])
  eq('an undefined head length sits on the tip', AP.arrowHead(0, 0, 100, 0, undefined), [{ x: 100, y: 0 }, { x: 100, y: 0 }])
  eq('a NaN head length sits on the tip', AP.arrowHead(0, 0, 100, 0, NaN), [{ x: 100, y: 0 }, { x: 100, y: 0 }])
  eq('a non-finite coordinate gives two origins', AP.arrowHead(NaN, 0, 100, 0, 10), [{ x: 0, y: 0 }, { x: 0, y: 0 }])
  eq('a non-finite end gives two origins', AP.arrowHead(0, 0, Infinity, 0, 10), [{ x: 0, y: 0 }, { x: 0, y: 0 }])
  // A zero-length shaft has no direction, and atan2(0, 0) is 0, so the head
  // still splays around the +x axis. Pinned because a zero-length arrow is
  // what a click without a drag produces.
  approx('a zero-length shaft points along +x', AP.arrowHead(5, 5, 5, 5, 10)[0].x, 5 - 10 * Math.cos(25 * Math.PI / 180), 1e-9)
  eq('and both lines are still distinct', AP.arrowHead(5, 5, 5, 5, 10)[0].y, 10 * Math.sin(25 * Math.PI / 180) + 5)
  eq('no arguments at all', AP.arrowHead(), [{ x: 0, y: 0 }, { x: 0, y: 0 }])
  is('every head point is finite for a real shaft', AP.arrowHead(0, 0, 100, 40, 12),
    (v) => v.every((p) => Number.isFinite(p.x) && Number.isFinite(p.y)), 'finite points')
})

// ---------------------------------------------------------------------------
section('AnnotationPaint.hitStroke - the eraser hit test')

group('a brush hit test covers the stroke plus half its width', () => {
  const line = { tool: 'brush', width: 4, points: [{ x: 0, y: 0 }, { x: 10, y: 0 }] }
  eq('on the line', AP.hitStroke(line, 5, 0, 0), true)
  eq('inside the half-width', AP.hitStroke(line, 5, 1.9, 0), true)
  eq('exactly the half-width', AP.hitStroke(line, 5, 2, 0), true)
  eq('just outside the half-width', AP.hitStroke(line, 5, 2.1, 0), false)
  eq('a tolerance widens it', AP.hitStroke(line, 5, 5, 3), true)
  eq('a tolerance that is still too small', AP.hitStroke(line, 5, 5.1, 3), false)
  // An absent or non-positive width reads as the 3px default, so a stroke
  // saved before widths existed is still erasable.
  eq('the default width is 3', AP.hitStroke({ tool: 'brush', points: [{ x: 0, y: 0 }, { x: 10, y: 0 }] }, 5, 1.4, 0), true)
  eq('just outside the default width', AP.hitStroke({ tool: 'brush', points: [{ x: 0, y: 0 }, { x: 10, y: 0 }] }, 5, 1.6, 0), false)
  eq('a zero width is the default', AP.hitStroke({ tool: 'brush', width: 0, points: [{ x: 0, y: 0 }, { x: 10, y: 0 }] }, 5, 1.4, 0), true)
  eq('a negative width is the default', AP.hitStroke({ tool: 'brush', width: -4, points: [{ x: 0, y: 0 }, { x: 10, y: 0 }] }, 5, 1.4, 0), true)
  eq('a NaN width is the default', AP.hitStroke({ tool: 'brush', width: NaN, points: [{ x: 0, y: 0 }, { x: 10, y: 0 }] }, 5, 1.4, 0), true)
})

group('every segment of a polyline is tested', () => {
  const poly = { tool: 'brush', width: 2, points: [{ x: 0, y: 0 }, { x: 10, y: 0 }, { x: 10, y: 10 }] }
  eq('the first segment', AP.hitStroke(poly, 5, 0, 0), true)
  eq('the corner', AP.hitStroke(poly, 10, 0, 0), true)
  eq('the second segment', AP.hitStroke(poly, 10, 5, 0), true)
  eq('inside the corner, away from both', AP.hitStroke(poly, 7, 3, 0), false)
  eq('a three-point V', AP.hitStroke({ tool: 'arrow', width: 2, points: [{ x: 0, y: 0 }, { x: 50, y: 50 }, { x: 100, y: 0 }] }, 50, 50, 0), true)
  eq('an unknown tool falls through to the polyline test', AP.hitStroke({ tool: 'mystery', points: [{ x: 0, y: 0 }, { x: 10, y: 0 }] }, 5, 0, 0), true)
  eq('no tool at all', AP.hitStroke({ points: [{ x: 0, y: 0 }, { x: 10, y: 0 }] }, 5, 0, 0), true)
})

group('a one-point stroke is a dot, and it uses the same half-width', () => {
  eq('on the dot', AP.hitStroke({ tool: 'brush', points: [{ x: 5, y: 5 }] }, 5, 5, 0), true)
  eq('inside the default half-width', AP.hitStroke({ tool: 'brush', points: [{ x: 5, y: 5 }] }, 5, 6, 0), true)
  eq('just outside the default half-width', AP.hitStroke({ tool: 'brush', points: [{ x: 5, y: 5 }] }, 5, 7, 0), false)
  eq('inside a width-4 half-width', AP.hitStroke({ tool: 'brush', width: 4, points: [{ x: 5, y: 5 }] }, 5, 6.9, 0), true)
  eq('just outside a width-4 half-width', AP.hitStroke({ tool: 'brush', width: 4, points: [{ x: 5, y: 5 }] }, 5, 7.1, 0), false)
})

group('a rect hit test is outline proximity, not containment', () => {
  // Documented: "rect/ellipse test outline proximity". The interior of a
  // box is deliberately not a hit, so a filled-looking rect is erased by its
  // edge like every other stroke.
  const rect = { tool: 'rect', points: [{ x: 10, y: 10 }, { x: 30, y: 40 }] }
  eq('on the top edge', AP.hitStroke(rect, 20, 10, 0), true)
  eq('on the bottom edge', AP.hitStroke(rect, 20, 40, 0), true)
  eq('on the left edge', AP.hitStroke(rect, 10, 25, 0), true)
  eq('on the right edge', AP.hitStroke(rect, 30, 25, 0), true)
  eq('exactly the top-left corner', AP.hitStroke(rect, 10, 10, 0), true)
  eq('exactly the bottom-right corner', AP.hitStroke(rect, 30, 40, 0), true)
  eq('the interior is not a hit', AP.hitStroke(rect, 20, 20, 0), false)
  eq('the interior is not a hit even with a tolerance', AP.hitStroke(rect, 20, 20, 5), false)
  eq('a tolerance reaches off the edge', AP.hitStroke(rect, 20, 12, 2), true)
  eq('just past the tolerance', AP.hitStroke(rect, 20, 12.1, 2), false)
  eq('a corner distance counts for the tolerance', AP.hitStroke(rect, 9, 10, 1), true)
  eq('just past the corner tolerance', AP.hitStroke(rect, 8.9, 10, 1), false)
  eq('the corner order does not matter', AP.hitStroke({ tool: 'rect', points: [{ x: 30, y: 40 }, { x: 10, y: 10 }] }, 20, 10, 0), true)
  // A rect needs two corners: one point is a dot, not a box.
  eq('one point is not a rect', AP.hitStroke({ tool: 'rect', points: [{ x: 10, y: 10 }] }, 10, 10, 0), false)
  // A zero-size rect degenerates to a point, which is still hittable.
  eq('a zero-size rect is hittable at its corner', AP.hitStroke({ tool: 'rect', points: [{ x: 10, y: 10 }, { x: 10, y: 10 }] }, 10, 10, 0), true)
  eq('a zero-size rect is not hittable beside it', AP.hitStroke({ tool: 'rect', points: [{ x: 10, y: 10 }, { x: 10, y: 10 }] }, 10, 11, 0), false)
})

group('an ellipse hit test is proximity to the curve, not containment', () => {
  const ell = { tool: 'ellipse', points: [{ x: 0, y: 0 }, { x: 100, y: 50 }] }
  eq('the top of the curve', AP.hitStroke(ell, 50, 0, 0), true)
  eq('the left of the curve', AP.hitStroke(ell, 0, 25, 0), true)
  eq('the right of the curve', AP.hitStroke(ell, 100, 25, 0), true)
  eq('the bottom of the curve', AP.hitStroke(ell, 50, 50, 0), true)
  // The bounding-box corner is outside the curve, so it is not a hit.
  eq('the bounding-box corner is not a hit', AP.hitStroke(ell, 0, 0, 0), false)
  eq('the centre is not a hit', AP.hitStroke(ell, 50, 25, 0), false)
  eq('just inside the top is not a hit', AP.hitStroke(ell, 50, 1, 0), false)
  eq('further inside is not a hit', AP.hitStroke(ell, 50, 2, 0), false)
  eq('a tolerance reaches inside', AP.hitStroke(ell, 50, 1.2, 2), true)
  eq('a tolerance that is still too small', AP.hitStroke(ell, 50, 2.5, 2), false)
  eq('a larger tolerance reaches further in', AP.hitStroke(ell, 50, 3, 4), true)
  eq('and stops again', AP.hitStroke(ell, 50, 4, 4), false)
  eq('a generous tolerance reaches it', AP.hitStroke(ell, 50, 5, 6), true)
  eq('the point order does not matter', AP.hitStroke({ tool: 'ellipse', points: [{ x: 100, y: 50 }, { x: 0, y: 0 }] }, 50, 0, 0), true)
  // The radius measure is scaled by the short semi-axis, so it approximates
  // rather than computes a true distance; a point on the curve at 45
  // degrees is still a hit, which is the invariant that matters.
  const c = Math.SQRT1_2
  eq('on the curve at 45 degrees', AP.hitStroke(ell, 50 + 50 * c, 25 + 25 * c, 0), true)
  eq('a tolerance around it', AP.hitStroke(ell, 50 + 50 * c, 25 + 25 * c, 1), true)
  // A zero-size ellipse still has a 1px radius from the max(1, ..) guard, so
  // it is hittable within about 0.41px of its point.
  const dot = { tool: 'ellipse', points: [{ x: 0, y: 0 }, { x: 0, y: 0 }] }
  eq('a zero-size ellipse is not hittable with no tolerance', AP.hitStroke(dot, 0, 0, 0), false)
  eq('a zero-size ellipse is hittable with a 0.5px tolerance', AP.hitStroke(dot, 0, 0, 0.5), true)
  eq('but not with 0.3px', AP.hitStroke(dot, 0, 0, 0.3), false)
  eq('and the guard radius applies on the x axis too', AP.hitStroke(dot, 0.5, 0, 0.5), true)
  eq('a zero-size ellipse off its point', AP.hitStroke(dot, 0, 3, 0), false)
  eq('an ellipse needs two corners', AP.hitStroke({ tool: 'ellipse', points: [{ x: 10, y: 10 }] }, 10, 10, 0), false)
})

group('a text hit test is its estimated line box', () => {
  // The box is widest-line * fontSize * 0.6 by lines * fontSize * 1.2,
  // grown by the tolerance on the near sides and by twice it on the far
  // ones.
  const txt = { tool: 'text', text: 'ab', fontSize: 10, points: [{ x: 100, y: 100 }] }
  eq('inside', AP.hitStroke(txt, 105, 105, 0), true)
  eq('the anchor itself', AP.hitStroke(txt, 100, 100, 0), true)
  eq('the far edge with no tolerance', AP.hitStroke(txt, 112, 100, 0), true)
  eq('just past the far edge', AP.hitStroke(txt, 112.1, 100, 0), false)
  eq('the near edge with a tolerance', AP.hitStroke(txt, 98, 100, 2), true)
  eq('just before the near edge', AP.hitStroke(txt, 97.9, 100, 2), false)
  eq('the far edge with a tolerance', AP.hitStroke(txt, 114, 100, 2), true)
  eq('just past the far edge with a tolerance', AP.hitStroke(txt, 114.1, 100, 2), false)
  eq('the bottom edge with a tolerance', AP.hitStroke(txt, 100, 114, 2), true)
  eq('just past the bottom edge with a tolerance', AP.hitStroke(txt, 100, 114.1, 2), false)
  eq('the widest line decides the width', AP.hitStroke({ tool: 'text', text: 'a\nbbb', fontSize: 10, points: [{ x: 0, y: 0 }] }, 17.9, 0, 0), true)
  eq('and the narrowest line does not', AP.hitStroke({ tool: 'text', text: 'a\nbbb', fontSize: 10, points: [{ x: 0, y: 0 }] }, 18.1, 0, 0), false)
  eq('the line count decides the height', AP.hitStroke({ tool: 'text', text: 'a\nbb', fontSize: 10, points: [{ x: 0, y: 0 }] }, 0, 23, 0), true)
  eq('and one more line does not', AP.hitStroke({ tool: 'text', text: 'a\nbb', fontSize: 10, points: [{ x: 0, y: 0 }] }, 0, 25, 0), false)
  eq('an absent font size reads as 24', AP.hitStroke({ tool: 'text', text: 'a', points: [{ x: 0, y: 0 }] }, 14, 28, 0), true)
  eq('and not one pixel more', AP.hitStroke({ tool: 'text', text: 'a', points: [{ x: 0, y: 0 }] }, 14, 29, 0), false)
  // An empty text is still a box: the caret has to be erasable.
  eq('an empty text is a one-line box', AP.hitStroke({ tool: 'text', text: '', fontSize: 10, points: [{ x: 0, y: 0 }] }, 0, 0, 0), true)
  eq('and it ends where a one-line box ends', AP.hitStroke({ tool: 'text', text: '', fontSize: 10, points: [{ x: 0, y: 0 }] }, 0, 12, 0), true)
  eq('a missing text field is the same as empty', AP.hitStroke({ tool: 'text', fontSize: 10, points: [{ x: 0, y: 0 }] }, 0, 0, 0), true)
  // Documented divergence: hitStroke guards the font size, so a negative one
  // reads as the 24px default rather than collapsing the box.
  eq('a negative font size uses the 24px default', AP.hitStroke({ tool: 'text', text: 'abc', fontSize: -10, points: [{ x: 0, y: 0 }] }, 0, 0, 0), true)
  eq('and the default box is 28.8px tall', AP.hitStroke({ tool: 'text', text: 'abc', fontSize: -10, points: [{ x: 0, y: 0 }] }, 0, 28.7, 0), true)
  eq('but not 29', AP.hitStroke({ tool: 'text', text: 'abc', fontSize: -10, points: [{ x: 0, y: 0 }] }, 0, 29, 0), false)
  eq('only the first point is the anchor', AP.hitStroke({ tool: 'text', text: 'a', fontSize: 10, points: [{ x: 0, y: 0 }, { x: 500, y: 500 }] }, 0, 0, 0), true)
  eq('a second point does not extend the box', AP.hitStroke({ tool: 'text', text: 'a', fontSize: 10, points: [{ x: 0, y: 0 }, { x: 500, y: 500 }] }, 500, 500, 0), false)
})

group('a corner arrow tests the two elbow segments between the endpoints', () => {
  const corner = { tool: 'arrowCorner', width: 2, points: [{ x: 0, y: 0 }, { x: 100, y: 20 }] }
  eq('the first segment', AP.hitStroke(corner, 50, 0, 0), true)
  eq('the elbow itself', AP.hitStroke(corner, 100, 0, 0), true)
  eq('the second segment', AP.hitStroke(corner, 100, 10, 0), true)
  eq('the end point', AP.hitStroke(corner, 100, 20, 0), true)
  eq('inside the elbow, away from both legs', AP.hitStroke(corner, 50, 20, 0), false)
  eq('inside the elbow with a tolerance', AP.hitStroke(corner, 50, 0.9, 0), true)
  eq('still inside the elbow with a bigger one', AP.hitStroke(corner, 50, 1.1, 0), false)
  // Only the first and last points matter, so a recorded mid-point cannot
  // change what the eraser matches.
  const poly = { tool: 'arrowCorner', width: 2, points: [{ x: 0, y: 0 }, { x: 50, y: 50 }, { x: 100, y: 0 }] }
  eq('the start point', AP.hitStroke(poly, 0, 0, 0), true)
  eq('the end point', AP.hitStroke(poly, 100, 0, 0), true)
  eq('the elbow of the endpoints', AP.hitStroke(poly, 100, 50, 0), false)
  eq('the recorded mid point is ignored', AP.hitStroke(poly, 50, 50, 0), false)
  eq('a one-point corner arrow is a dot', AP.hitStroke({ tool: 'arrowCorner', points: [{ x: 5, y: 5 }] }, 5, 5, 0), true)
  eq('inside the default half-width', AP.hitStroke({ tool: 'arrowCorner', points: [{ x: 5, y: 5 }] }, 5, 6.4, 0), true)
  eq('just outside it', AP.hitStroke({ tool: 'arrowCorner', points: [{ x: 5, y: 5 }] }, 5, 6.6, 0), false)
  eq('with a width of 4', AP.hitStroke({ tool: 'arrowCorner', width: 4, points: [{ x: 5, y: 5 }] }, 5, 6.9, 0), true)
  eq('and just outside that', AP.hitStroke({ tool: 'arrowCorner', width: 4, points: [{ x: 5, y: 5 }] }, 5, 7.1, 0), false)
})

group('a corrupt stroke is never partially erasable', () => {
  // Every point is validated before any segment is tested, so a stroke with
  // one bad point cannot have half of it removed.
  const line = { tool: 'brush', width: 4, points: [{ x: 0, y: 0 }, { x: 10, y: 0 }] }
  eq('a NaN point in the middle', AP.hitStroke({ tool: 'brush', points: [{ x: 0, y: 0 }, { x: NaN, y: 0 }, { x: 5, y: 0 }] }, 0, 0, 0), false)
  eq('a NaN last point', AP.hitStroke({ tool: 'brush', points: [{ x: 0, y: 0 }, { x: 1, y: NaN }] }, 0, 0, 0), false)
  eq('a null point', AP.hitStroke({ tool: 'brush', points: [{ x: 0, y: 0 }, null] }, 0, 0, 0), false)
  eq('a point missing its y', AP.hitStroke({ tool: 'brush', points: [{ x: 0, y: 0 }, { x: 1 }] }, 0, 0, 0), false)
  eq('a string point', AP.hitStroke({ tool: 'brush', points: [{ x: 0, y: 0 }, { x: '5', y: 0 }] }, 0, 0, 0), false)
  eq('an empty point list', AP.hitStroke({ tool: 'brush', points: [] }, 0, 0, 0), false)
  eq('no points key at all', AP.hitStroke({ tool: 'brush' }, 0, 0, 0), false)
  eq('points that are not an array', AP.hitStroke({ tool: 'brush', points: 'x' }, 0, 0, 0), false)
  eq('a null stroke', AP.hitStroke(null, 0, 0, 0), false)
  eq('an undefined stroke', AP.hitStroke(undefined, 0, 0, 0), false)
  eq('no arguments at all', AP.hitStroke(), false)
})

group('a non-finite pointer or tolerance is inert, and the call never throws', () => {
  const line = { tool: 'brush', width: 4, points: [{ x: 0, y: 0 }, { x: 10, y: 0 }] }
  eq('a NaN pointer x', AP.hitStroke(line, NaN, 0, 0), false)
  eq('a NaN pointer y', AP.hitStroke(line, 0, NaN, 0), false)
  eq('an Infinity pointer clamps out of reach', AP.hitStroke(line, Infinity, 0, 0), false)
  // A non-positive or non-finite tolerance reads as 0 rather than as the
  // caller's default, so a missing zoom scale narrows the eraser instead of
  // widening it.
  eq('a negative tolerance', AP.hitStroke(line, 5, 0, -3), true)
  eq('a NaN tolerance', AP.hitStroke(line, 5, 0, NaN), true)
  eq('a zero tolerance', AP.hitStroke(line, 5, 0, 0), true)
  eq('a string tolerance does not widen', AP.hitStroke(line, 5, 3, '9'), false)
  // The per-keystroke purity contract: a throw here is a UI defect.
  for (const s of [null, undefined, {}, { tool: 'brush' }, line, { tool: 'rect', points: [{ x: 0, y: 0 }] },
    { tool: 'text', points: [{ x: 0, y: 0 }] }, { tool: 'ellipse', points: [{ x: 0, y: 0 }, { x: 0, y: 0 }] }]) {
    noThrow(`no throw for ${show(s)}`, () => AP.hitStroke(s, 0, 0, 0))
    noThrow(`no throw for ${show(s)} at NaN`, () => AP.hitStroke(s, NaN, NaN, NaN))
    noThrow(`no throw for ${show(s)} with no pointer`, () => AP.hitStroke(s))
  }
  is('the return value is always a boolean', [AP.hitStroke(line, 5, 0, 0), AP.hitStroke(line, 5, 9, 0), AP.hitStroke(null, 0, 0, 0)],
    (v) => v.every((x) => typeof x === 'boolean'), 'boolean results')
})


section('AnnotationTools - selection resize')
group('resizeFromHandle moves the dragged side and flips past the fixed one', () => {
  const O = { x: 0, y: 0, w: 100, h: 50 }
  // spot is a handleSpots entry, so fx and fy are 0, 0.5 or 1.
  eq('the top-left corner', AT.resizeFromHandle(O, { fx: 0, fy: 0 }, 20, 10), { x: 20, y: 10, w: 80, h: 40 })
  eq('the top-right corner', AT.resizeFromHandle(O, { fx: 1, fy: 0 }, 80, 10), { x: 0, y: 10, w: 80, h: 40 })
  eq('the bottom-right corner', AT.resizeFromHandle(O, { fx: 1, fy: 1 }, 80, 40), { x: 0, y: 0, w: 80, h: 40 })
  eq('the bottom-left corner', AT.resizeFromHandle(O, { fx: 0, fy: 1 }, 20, 40), { x: 20, y: 0, w: 80, h: 40 })
  eq('the top edge midpoint moves y only', AT.resizeFromHandle(O, { fx: 0.5, fy: 0 }, 50, 10), { x: 0, y: 10, w: 100, h: 40 })
  eq('the right edge midpoint moves x only', AT.resizeFromHandle(O, { fx: 1, fy: 0.5 }, 80, 25), { x: 0, y: 0, w: 80, h: 50 })
  eq('the bottom edge midpoint', AT.resizeFromHandle(O, { fx: 0.5, fy: 1 }, 50, 40), { x: 0, y: 0, w: 100, h: 40 })
  eq('the left edge midpoint', AT.resizeFromHandle(O, { fx: 0, fy: 0.5 }, 20, 25), { x: 20, y: 0, w: 80, h: 50 })
  eq('the centre handle moves nothing', AT.resizeFromHandle(O, { fx: 0.5, fy: 0.5 }, 500, 500), O)
  eq('a spot with no fx moves nothing', AT.resizeFromHandle(O, {}, 5, 5), O)
  eq('an fx that is not a handle fraction moves nothing', AT.resizeFromHandle(O, { fx: 0.25, fy: 0.25 }, 5, 5), O)
  eq('an x-only handle ignores my', AT.resizeFromHandle(O, { fx: 0, fy: 0.5 }, 5, 500), { x: 5, y: 0, w: 95, h: 50 })
  eq('a y-only handle ignores mx', AT.resizeFromHandle(O, { fx: 0.5, fy: 0 }, 500, 5), { x: 0, y: 5, w: 100, h: 45 })
})

group('dragging past the fixed side flips the rect through min/max', () => {
  const O = { x: 0, y: 0, w: 100, h: 50 }
  // Documented: "dragging past it flips the rect through min/max", so the
  // box grows the other way rather than inverting.
  eq('past the left edge', AT.resizeFromHandle(O, { fx: 0, fy: 0 }, -20, 10), { x: -20, y: 10, w: 120, h: 40 })
  eq('past the right edge', AT.resizeFromHandle(O, { fx: 1, fy: 0 }, 130, 10), { x: 0, y: 10, w: 130, h: 40 })
  eq('past the top edge', AT.resizeFromHandle(O, { fx: 0.5, fy: 0 }, 50, -20), { x: 0, y: -20, w: 100, h: 70 })
  eq('past the bottom edge', AT.resizeFromHandle(O, { fx: 0.5, fy: 1 }, 50, 80), { x: 0, y: 0, w: 100, h: 80 })
  eq('past both edges', AT.resizeFromHandle(O, { fx: 0, fy: 0 }, -30, -30), { x: -30, y: -30, w: 130, h: 80 })
  // Exactly onto the fixed side collapses the axis to zero rather than
  // inverting it, so the caller gets a degenerate rect it can discard.
  eq('onto the opposite corner', AT.resizeFromHandle(O, { fx: 0, fy: 0 }, 100, 50), { x: 100, y: 50, w: 0, h: 0 })
  eq('onto the fixed x only', AT.resizeFromHandle(O, { fx: 0, fy: 0 }, 100, 0), { x: 100, y: 0, w: 0, h: 50 })
  eq('dragging back to the original corner is a no-op', AT.resizeFromHandle(O, { fx: 0, fy: 0 }, 0, 0), O)
  eq('a zero-size original grows from its point', AT.resizeFromHandle({ x: 5, y: 5, w: 0, h: 0 }, { fx: 1, fy: 1 }, 10, 10), { x: 5, y: 5, w: 5, h: 5 })
  eq('a zero-size original dragged back collapses', AT.resizeFromHandle({ x: 5, y: 5, w: 0, h: 0 }, { fx: 0, fy: 0 }, 5, 5), { x: 5, y: 5, w: 0, h: 0 })
  eq('a negative original', AT.resizeFromHandle({ x: -10, y: -10, w: 20, h: 20 }, { fx: 0, fy: 0 }, -20, -20), { x: -20, y: -20, w: 30, h: 30 })
  throws('no arguments at all throws - the original rect is required', () => AT.resizeFromHandle(), /reading 'x'/)
  for (const [o, spot, mx, my] of [
    [O, { fx: 0, fy: 0 }, 20, 10], [O, { fx: 1, fy: 1 }, -50, -50], [O, { fx: 0, fy: 0 }, 100, 50],
    [{ x: -10, y: -10, w: 20, h: 20 }, { fx: 0.5, fy: 1 }, 0, -30],
  ]) {
    const r = AT.resizeFromHandle(o, spot, mx, my)
    is(`w,h >= 0 for ${show(spot)} at (${mx}, ${my})`, r, (v) => v.w >= 0 && v.h >= 0 && Number.isFinite(v.x), 'non-negative size')
  }
  // The original rect and the handle spot are both required arguments; a
  // missing spot moves nothing rather than throwing, but a null one does.
  throws('a null original throws', () => AT.resizeFromHandle(null, { fx: 0, fy: 0 }, 0, 0), /reading 'x'/)
  throws('a null spot throws', () => AT.resizeFromHandle(O, null, 0, 0), /reading 'fx'/)
  noThrow('an empty spot moves nothing', () => AT.resizeFromHandle(O, {}, 0, 0))
  noThrow('a NaN pointer', () => AT.resizeFromHandle(O, { fx: 0, fy: 0 }, NaN, NaN))
  eq('the return shape is x,y,w,h', Object.keys(AT.resizeFromHandle(O, { fx: 0, fy: 0 }, 5, 5)), ['x', 'y', 'w', 'h'])
})

finish()
