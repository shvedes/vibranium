#!/usr/bin/env node
import { fileURLToPath } from 'node:url'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish } from '../../../../../tests/shell/lib/assert.mjs'

const viewMath = loadLib(fileURLToPath(
  new URL('../../qml/MediaPlayer/lib/ViewMath.js', import.meta.url)))
const approx = (a, b) => Math.abs(a - b) < 0.0001

suite('media-player-view-math', 'rotated fit, vector raster, cursor anchoring and zoom steps')

section('rotated footprint and fit')
eq('an unrotated box keeps its extent',
  viewMath.rotatedFootprint(800, 400, 0), { ew: 800, eh: 400 })
eq('a quarter turn swaps the axes',
  approx(viewMath.rotatedFootprint(800, 400, 90).ew, 400)
  && approx(viewMath.rotatedFootprint(800, 400, 90).eh, 800), true)
eq('an intermediate turn is widest at 45 degrees',
  approx(viewMath.rotatedFootprint(800, 400, 45).ew, 600 * Math.SQRT2), true)
eq('fit uses the rotated footprint',
  approx(viewMath.fitScale(800, 400, 600, 600, 600, 90), 600 / 800), true)
eq('fit falls back to 1.0 on unmeasured input',
  viewMath.fitScale(0, 0, 600, 600, 600, 0), 1.0)
eq('vector fit shares the same footprint rule',
  approx(viewMath.vectorFit(800, 400, 600, 600, 600, 45), 600 / (600 * Math.SQRT2)), true)

section('vector raster bucketing')
eq('an unlanded probe asks for no raster',
  viewMath.vectorRaster(0, 0, 1, 1, viewMath.bucketLong), { width: 0, height: 0 })
eq('a small vector keeps its aspect at the minimum bucket',
  viewMath.vectorRaster(120, 60, 1, 1, viewMath.bucketLong), { width: 256, height: 128 })
eq('scaling by DPR buckets the long side without changing aspect',
  viewMath.vectorRaster(120, 60, 2, 2, viewMath.bucketLong), { width: 512, height: 256 })
eq('bucket boundaries are exact powers of two',
  [128, 256, 257, 512, 513, 4096, 4097].map(viewMath.bucketLong),
  [256, 256, 512, 512, 1024, 4096, 4096])

section('cursor anchoring round-trips through rotation and scale')
const local = viewMath.anchorLocal(420, 300, 800, 380, 20, -10, 90, 2)
const pan = viewMath.anchorPan(local.x, local.y, 420, 300, 380, 800, 90, 2)
eq('the anchor lands on the same viewport point after a quarter turn',
  approx(pan.x, 20) && approx(pan.y, -10), true)
const local0 = viewMath.anchorLocal(500, 250, 1000, 400, 0, 0, 0, 1.5)
const pan0 = viewMath.anchorPan(local0.x, local0.y, 500, 250, 400, 1000, 0, 1.5)
eq('the anchor holds at zero rotation too',
  approx(pan0.x, 0) && approx(pan0.y, 0), true)

section('zoom steps and upright turns')
eq('zoom in steps by the configured factor',
  approx(viewMath.zoomTarget(0.5, 1, 1.2, 4, 0.1, 0.5), 0.6), true)
eq('zoom out stops at the nominal floor',
  viewMath.zoomTarget(0.11, -1, 1.2, 4, 0.1, 0.5), 0.1)
eq('a very large fit lowers the floor so zoom out never zooms in',
  viewMath.zoomTarget(0.05, -1, 1.2, 4, 0.1, 0.05), 0.05)
eq('the ceiling holds', viewMath.zoomTarget(3.5, 1, 1.2, 4, 0.1, 0.5), 4)
eq('resetting from 270 goes forward to 360',
  viewMath.uprightAngle(270, 270), 360)
eq('resetting from 90 goes back to 0',
  viewMath.uprightAngle(90, 90), 0)
eq('an already upright angle is untouched',
  viewMath.uprightAngle(-360, 0), -360)

finish()
