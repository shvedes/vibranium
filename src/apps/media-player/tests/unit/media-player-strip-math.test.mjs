#!/usr/bin/env node
import { fileURLToPath } from 'node:url'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish } from '../../../../../tests/shell/lib/assert.mjs'

const stripMath = loadLib(fileURLToPath(
  new URL('../../qml/MediaPlayer/lib/StripMath.js', import.meta.url)))
const filePath = loadLib(fileURLToPath(
  new URL('../../qml/MediaPlayer/lib/FilePath.js', import.meta.url)))

suite('media-player-strip-math', 'filmstrip centering, clamping and wheel offsets')

section('centering is uniform cell arithmetic')
eq('row zero is half a cell left of centre',
  stripMath.centerX(0, 108, 8, 600), 54 - 300)
eq('a later row advances by cell plus gap',
  stripMath.centerX(3, 108, 8, 600), 3 * 116 + 54 - 300)
eq('a viewport of zero width is inert', stripMath.centerX(2, 108, 8, 0), 0)
eq('an invalid index is inert', stripMath.centerX(NaN, 108, 8, 600), 0)

section('clamping keeps the row inside its live extent')
eq('a normal offset is left alone',
  stripMath.clampState(120, 0, 800), { x: 120, badX: false, badY: false })
eq('a negative offset snaps to zero',
  stripMath.clampState(-12, 0, 800), { x: 0, badX: true, badY: false })
eq('an offset past a shrunk extent snaps to the end',
  stripMath.clampState(900, 0, 500), { x: 500, badX: true, badY: false })
eq('a stray vertical offset is reported',
  stripMath.clampState(10, 4, 800), { x: 10, badX: false, badY: true })
eq('an empty row clamps to zero',
  stripMath.clampState(30, 0, 0), { x: 0, badX: true, badY: false })

section('wheel offsets clamp to the live extent')
eq('a positive delta browses toward earlier rows',
  stripMath.wheelTarget(200, 120, 800), 80)
eq('a negative delta browses toward later rows',
  stripMath.wheelTarget(200, -120, 800), 320)
eq('the start never goes negative', stripMath.wheelTarget(10, 120, 800), 0)
eq('the end never exceeds the extent', stripMath.wheelTarget(780, -120, 800), 800)

section('shared path decoding keeps raw escapes when invalid')
eq('an empty input is empty', filePath.pathOf(''), '')
eq('a bare path passes through', filePath.pathOf('/home/user/a b.png'),
  '/home/user/a b.png')
eq('a file URL decodes its percent escapes',
  filePath.pathOf('file:///home/user/a%20b%23c.png'), '/home/user/a b#c.png')
eq('a scheme-bearing URL drops its authority prefix',
  filePath.pathOf('file:///home/user/image.jpg'), '/home/user/image.jpg')
eq('a malformed escape falls back to the raw remainder',
  filePath.pathOf('file:///home/user/100%.png'), '/home/user/100%.png')

finish()
