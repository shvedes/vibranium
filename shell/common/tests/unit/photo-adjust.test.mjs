#!/usr/bin/env node
// Suite: the photo grade's shared math.
//
// The viewer previews a grade with MultiEffect and writes it with ImageMagick,
// so the matrix and offset here are the one place both paths agree. The
// interesting cases are the endpoints and the degenerate inputs: a slider
// value of NaN, saturation at -1, contrast at its pivot, and the empty
// modifier list that must leave a file's pixels alone.
import path from 'node:path'
import { loadLib } from '../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, group, eq, deepEqual, approx, finish } from '../../../../tests/shell/lib/assert.mjs'

const SHELL = path.resolve(import.meta.dirname, '../../..')
const PA = loadLib(path.join(SHELL, 'common/image/PhotoAdjust.js'))

suite('photo adjust', 'PhotoAdjust matrix, offset and magick argv')

section('defaults / clamp / normalize')

group('a neutral grade is exactly neutral', () => {
  eq('defaults', PA.defaults(), { brightness: 0, contrast: 0, saturation: 0 })
  eq('null is neutral', PA.isDefault(null), true)
  eq('undefined is neutral', PA.isDefault(undefined), true)
  eq('an empty record is neutral', PA.isDefault({}), true)
  eq('any active key', PA.active({ saturation: 0.01 }), true)
  eq('zero exactly', PA.active({ saturation: 0 }), false)
})

group('clamp folds bad input to neutral instead of throwing', () => {
  eq('NaN', PA.clamp('brightness', NaN), 0)
  eq('Infinity', PA.clamp('brightness', Infinity), 0)
  eq('a numeric string', PA.clamp('brightness', '0.5'), 0.5)
  eq('above the range', PA.clamp('contrast', 9), 1)
  eq('below the range', PA.clamp('contrast', -9), -1)
  eq('a missing key', PA.clamp('nope', 0.5), 0.5)
  deepEqual('normalize fills every key and clamps each', PA.normalize({
    brightness: 2, contrast: NaN, saturation: -3
  }), { brightness: 1, contrast: 0, saturation: -1 })
})

section('matrix and offset')

group('the neutral grade is the identity with no offset', () => {
  deepEqual('identity', PA.matrix({}), [1, 0, 0, 0, 1, 0, 0, 0, 1])
  eq('no offset', PA.offset({}), 0)
})

group('brightness is an additive offset and nothing else', () => {
  deepEqual('matrix', PA.matrix({ brightness: 0.1 }), [1, 0, 0, 0, 1, 0, 0, 0, 1])
  approx('offset', PA.offset({ brightness: 0.1 }), 0.1)
})

group('contrast scales around the 0.5 pivot', () => {
  // out = (1 + c) v - 0.5 c: the mid-grey stays put, which is what the
  // preview's pivot does.
  deepEqual('matrix at +0.2', PA.matrix({ contrast: 0.2 }),
    [1.2, 0, 0, 0, 1.2, 0, 0, 0, 1.2])
  approx('offset at +0.2', PA.offset({ contrast: 0.2 }), -0.1)
  deepEqual('matrix at -1', PA.matrix({ contrast: -1 }), [0, 0, 0, 0, 0, 0, 0, 0, 0])
  approx('offset at -1 is the pivot', PA.offset({ contrast: -1 }), 0.5)
})

group('saturation -1 matches MultiEffect luma on every row', () => {
  const m = PA.matrix({ saturation: -1 })
  deepEqual('one row per channel', m, [
    0.299, 0.587, 0.114,
    0.299, 0.587, 0.114,
    0.299, 0.587, 0.114
  ])
  // A grey input is a fixed point of the luma matrix; pin the row sum so a
  // mistyped weight is caught even if the rows stay symmetric.
  approx('row sum', m[0] + m[1] + m[2], 1)
})

group('contrast composes on top of saturation', () => {
  const m = PA.matrix({ contrast: 1, saturation: -1 })
  approx('the matrix is doubled', m[0], 0.598)
  approx('the offset belongs to contrast', PA.offset({ contrast: 1 }), -0.5)
})

section('magick argv')

group('a neutral grade asks magick for nothing', () => {
  deepEqual('matrixArgs', PA.matrixArgs({}), [])
  deepEqual('magickArgs', PA.magickArgs({ brightness: 0, contrast: 0, saturation: 0 }), [])
})

group('an active grade scopes the offset to RGB and adds a percentage', () => {
  const args = PA.magickArgs({ brightness: 0.1 })
  eq('channel scope opens', args[0], '-channel')
  eq('channel value', args[1], 'RGB')
  eq('matrix flag', args[2], '-color-matrix')
  eq('nine values', args[3].split(' ').length, 9)
  eq('evaluate', args[4], '-evaluate')
  eq('operation', args[5], 'add')
  eq('percentage', args[6], '10%')
  eq('channel scope closes', args[7], '+channel')
  eq('alpha is untouched', args.includes('-channel') && args[7] === '+channel', true)
  eq('argv stays 8 words', args.length, 8)
})

group('the readout is signed and rounds to whole percent', () => {
  eq('positive', PA.valueText({ brightness: 0.25 }, 'brightness'), '+25%')
  eq('negative', PA.valueText({ brightness: -0.25 }, 'brightness'), '-25%')
  eq('zero', PA.valueText({}, 'brightness'), '0%')
  eq('saturation', PA.valueText({ saturation: 0.5 }, 'saturation'), '+50%')
  eq('an unknown key', PA.valueText({}, 'nope'), '')
  eq('a missing key', PA.valueText({}), '')
})

finish()
