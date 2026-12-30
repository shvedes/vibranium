#!/usr/bin/env node
// Suite: features/apps/paint/PaintModel.js - the raster document's pure layer.
//
// Formats, the monitor-sized default, geometry constraints, the scanline fill,
// the appearance remap and the bounded undo stack are all decided without a
// Canvas item, so they are pinned here rather than in a window probe.
import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, group, eq, is, ne, finish } from '../../../../../tests/shell/lib/assert.mjs'

const SHELL = path.resolve(import.meta.dirname, '../../../../../shell')
const M = loadLib(path.join(SHELL, '../src/apps/paint/qml/Paint/PaintModel.js'))
const T = loadLib(path.join(SHELL, '../src/apps/paint/qml/Paint/PaintTools.js'))

suite('paint-model', 'Paint formats, geometry, pixels and history')

section('save formats')
group('the four requested formats are the whole list', () => {
  eq('ids', M.FORMATS.map(f => f.id), ['png', 'jpg', 'webp', 'ppm'])
  eq('extensions', M.FORMATS.map(f => f.ext), ['png', 'jpg', 'webp', 'ppm'])
  eq('labels', M.FORMATS.map(f => f.label), ['PNG', 'JPG', 'WebP', 'PPM'])
})

group('format lookup normalizes and falls back to png', () => {
  eq('uppercase id', M.normalizeFormat('WEBP'), 'webp')
  eq('unknown id', M.normalizeFormat('gif'), 'png')
  eq('missing id', M.normalizeFormat(undefined), 'png')
  eq('jpeg path is jpg', M.formatForPath('/tmp/a.jpeg'), 'jpg')
  eq('uppercase suffix', M.formatForPath('/tmp/a.PNG'), 'png')
  eq('no suffix', M.formatForPath('/tmp/a'), '')
  eq('unknown suffix', M.formatForPath('/tmp/a.gif'), '')
})

group('a chosen path carries exactly one chosen suffix', () => {
  eq('append', M.withExtension('/tmp/study', 'png'), '/tmp/study.png')
  eq('replace another format', M.withExtension('/tmp/study.jpg', 'webp'), '/tmp/study.webp')
  eq('replace jpeg alias', M.withExtension('/tmp/study.jpeg', 'jpg'), '/tmp/study.jpg')
  eq('already right', M.withExtension('/tmp/study.PNG', 'png'), '/tmp/study.PNG')
  eq('keep an unrelated dot name', M.withExtension('/tmp/study.v2', 'ppm'), '/tmp/study.v2.ppm')
  eq('empty stays empty', M.withExtension('', 'png'), '')
  eq('default name', M.fileNameFor('Untitled', 'jpg'), 'Untitled.jpg')
  eq('strip the old extension', M.fileNameFor('sketch.png', 'webp'), 'sketch.webp')
  eq('title', M.titleForPath('/home/u/Pictures/plan.png'), 'plan.png')
})

section('the tool rail')
group('color picking is not a drawing tool', () => {
  eq('picker is absent', T.has('picker'), false)
  eq('and resolves back to brush', T.resolve('picker'), 'brush')
  eq('spray remains a tool', T.has('spray'), true)
  eq('the catalog keeps the eight drawing tools', T.TOOLS.length, 8)
})

section('document projects')
group('a project is a versioned transparent-artwork snapshot', () => {
  const image = 'data:image/png;base64,iVBORw0KGgo='
  const project = M.projectObject(320, 200, image, 'spray', '#ff0000', 13)
  eq('format tag', project.format, 'vibranium-paint')
  eq('version', project.version, 1)
  eq('width', project.width, 320)
  eq('height', project.height, 200)
  eq('tool', project.tool, 'spray')
  eq('ink', project.ink, '#ff0000')
  eq('brush size', project.brushSize, 13)
  eq('embedded image', project.image, image)
  eq('project path', M.isProjectPath('/tmp/drawing.JSON'), true)
  eq('a png is not a project', M.isProjectPath('/tmp/drawing.png'), false)
})

group('only a known, complete project is opened', () => {
  const image = 'data:image/png;base64,iVBORw0KGgo='
  const raw = M.projectObject(64, 48, image, 'fill', '#00ff00', 4)
  const project = M.normalizeProject(raw)
  ne('round trip', project, null)
  eq('format survives', project.format, undefined)
  eq('width clamps as a dimension', project.width, 64)
  eq('height', project.height, 48)
  eq('image survives', project.image, image)
  eq('null is rejected', M.normalizeProject(null), null)
  eq('another app is rejected', M.normalizeProject({ format: 'canvas', width: 1, height: 1, image: image }), null)
  eq('a missing image is rejected', M.normalizeProject({ format: 'vibranium-paint', width: 1, height: 1 }), null)
  eq('a non-data image is rejected', M.normalizeProject({ format: 'vibranium-paint', width: 1, height: 1, image: 'file.png' }), null)
})

section('canvas dimensions')
group('dimensions clamp to the supported range', () => {
  eq('clamp low', M.clampDimension(0), 1)
  eq('clamp high', M.clampDimension(99999), M.MAX_SIZE)
  eq('fraction rounds', M.clampDimension(12.5), 13)
  eq('junk is one', M.clampDimension('nope'), 1)
})

group('the default is the largest connected output', () => {
  const monitors = [
    { name: 'eDP-1', width: 1920, height: 1080 },
    { name: 'DP-1', width: 3840, height: 2160 },
    { name: 'HDMI-A-1', width: 2560, height: 1440 }
  ]
  const best = M.largestMonitorSize(monitors, 1280, 720)
  eq('width', best.width, 3840)
  eq('height', best.height, 2160)
  eq('a zero entry is skipped', M.largestMonitorSize(
    [{ width: 0, height: 0 }, { width: 1024, height: 768 }], 1, 1).width, 1024)
  eq('a missing list uses the screen fallback',
    M.largestMonitorSize([], 1600, 900), { width: 1600, height: 900 })
  eq('an empty fallback still has a usable size',
    M.largestMonitorSize(null, 0, 0), { width: 1920, height: 1080 })
})

section('geometry')
group('rectangles normalize and grow', () => {
  eq('reverse drag', M.normRect(30, 40, 10, 20), { x: 10, y: 20, w: 20, h: 20 })
  eq('a click is at least one pixel', M.normRect(5, 5, 5, 5), { x: 5, y: 5, w: 1, h: 1 })
  eq('union', M.rectUnion({ x: 0, y: 0, w: 10, h: 10 }, { x: 20, y: 5, w: 5, h: 5 }),
    { x: 0, y: 0, w: 25, h: 10 })
  eq('pad', M.expandRect({ x: 10, y: 10, w: 10, h: 10 }, 2),
    { x: 8, y: 8, w: 14, h: 14 })
  eq('clamp to the document', M.clampRect({ x: -5, y: 90, w: 30, h: 30 }, 100, 100),
    { x: 0, y: 90, w: 25, h: 10 })
})

group('shift constraints keep the pressed point', () => {
  const flat = M.constrainLine(10, 10, 90, 24)
  eq('a shallow drag snaps horizontally', flat.y, 10)
  eq('the constrained end stays on the ray', flat.x > 90 && flat.x < 92, true)
  eq('square uses the longer side', M.squareCorner(10, 10, 40, 25), { x: 40, y: 40 })
  eq('square follows a reversed drag', M.squareCorner(50, 50, 20, 40), { x: 20, y: 20 })
})

section('spray and batched segments')
group('spray dabs are deterministic and stay inside their disk', () => {
  const a = M.sprayPoints(10, 10, 10, 10, 5, 12, 123)
  const b = M.sprayPoints(10, 10, 10, 10, 5, 12, 123)
  eq('count', a.length, 12)
  eq('same seed replays', JSON.stringify(a), JSON.stringify(b))
  ne('another seed differs', JSON.stringify(a),
    JSON.stringify(M.sprayPoints(10, 10, 10, 10, 5, 12, 124)))
  let inside = true
  let validSize = true
  for (const p of a) {
    if (Math.hypot(p.x - 10, p.y - 10) > 5.0001) inside = false
    if (p.size !== 1 && p.size !== 2) validSize = false
  }
  eq('every dab is inside the radius', inside, true)
  eq('dab sizes are whole pixels', validSize, true)
  eq('zero count is empty', M.sprayPoints(1, 2, 3, 4, 5, 0, 1).length, 0)
  eq('a narrow spray still makes one dab', T.sprayCount(1, 0), 1)
  eq('a wide spray stays sparse', T.sprayCount(64, 0) <= 18, true)
  eq('travel adds a little more', T.sprayCount(16, 120) >= T.sprayCount(16, 0), true)
})

group('a whole stroke has clamped undo bounds', () => {
  eq('a click is a one-pixel box', M.pointsBounds([[4, 7]]),
    { x: 4, y: 7, w: 1, h: 1 })
  eq('the polyline box spans every point', M.pointsBounds([[4, 7], [1, 2], [9, 5]]),
    { x: 1, y: 2, w: 8, h: 5 })
  eq('an empty path has no box', M.pointsBounds([]), null)
  eq('bad points are skipped', M.pointsBounds([null, [2, 3]]), { x: 2, y: 3, w: 1, h: 1 })
})

section('pixels')
group('the flood fill stops at a contrasting boundary', () => {
  // 5x5: a 1px black frame around a white interior.
  const w = 5
  const h = 5
  const data = new Uint8ClampedArray(w * h * 4)
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const i = (y * w + x) * 4
      const edge = x === 0 || y === 0 || x === w - 1 || y === h - 1
      const v = edge ? 0 : 255
      data[i] = v
      data[i + 1] = v
      data[i + 2] = v
      data[i + 3] = 255
    }
  }
  const image = { width: w, height: h, data: data }
  const result = M.floodFill(image, 2, 2, '#ff0000', 0)
  eq('interior pixels changed', result.changed, 9)
  eq('bounds', result.bounds, { x: 1, y: 1, w: 3, h: 3 })
  eq('the center is red', [data[(2 * w + 2) * 4], data[(2 * w + 2) * 4 + 1], data[(2 * w + 2) * 4 + 2]],
    [255, 0, 0])
  eq('the frame is untouched', data[0], 0)
  eq('an outside seed changes nothing', M.floodFill(image, -1, 2, '#0000ff', 0).changed, 0)
  eq('a same-color fill is a no-op', M.floodFill(image, 2, 2, '#ff0000', 0).changed, 0)
})

group('tolerance includes near colors', () => {
  const data = new Uint8ClampedArray([
    255, 255, 255, 255, 250, 250, 250, 255,
    250, 250, 250, 255, 0, 0, 0, 255
  ])
  const image = { width: 2, height: 2, data: data }
  eq('zero tolerance stops at the first difference',
    M.floodFill({ width: 2, height: 2, data: data.slice() }, 0, 0, '#00ff00', 0).changed, 1)
  eq('tolerance reaches 250', M.floodFill(image, 0, 0, '#00ff00', 6).changed, 3)

  // A one-pixel antialiased rim: grow closes the seam, but two growth
  // passes would cross the rim and leak into the paper outside.
  const paper = [249, 250, 251, 255]
  const rim = [0, 0, 0, 255]
  const pixels = new Uint8ClampedArray(7 * 7 * 4)
  for (let i = 0; i < 7 * 7; i++) pixels.set(paper, i * 4)
  for (let y = 1; y <= 5; y++) {
    for (let x = 1; x <= 5; x++) {
      if (x === 1 || x === 5 || y === 1 || y === 5) pixels.set(rim, (y * 7 + x) * 4)
    }
  }
  const noGrow = { width: 7, height: 7, data: pixels.slice() }
  const exactly = M.floodFill(noGrow, 3, 3, '#00ff00', 0)
  eq('without growth only the interior changes', exactly.changed, 9)
  const grown = { width: 7, height: 7, data: pixels.slice() }
  const seam = M.floodFill(grown, 3, 3, '#00ff00', 0, 1)
  eq('growth closes the cardinal one-pixel rim', seam.changed, 21)
  eq('growth does not cross the rim', grown.data[(0 * 7 + 0) * 4 + 1], 250)
})

section('history')
group('the stack is bounded by count and memory', () => {
  const stack = []
  const tile = (n) => ({ before: { data: new Array(n).fill(0) } })
  M.pushHistory(stack, { tiles: [tile(4)] }, 2, 1000)
  M.pushHistory(stack, { tiles: [tile(4)] }, 2, 1000)
  eq('two entries fit', stack.length, 2)
  M.pushHistory(stack, { tiles: [tile(4)] }, 2, 1000)
  eq('the oldest is dropped', stack.length, 2)
  eq('the newest survives', M.entryBytes(stack[1]), 4)
  const memory = []
  M.pushHistory(memory, { tiles: [tile(100)] }, 10, 150)
  M.pushHistory(memory, { tiles: [tile(100)] }, 10, 150)
  eq('a byte budget drops old entries', memory.length, 1)
  eq('the newest operation is never dropped', M.entryBytes(memory[0]), 100)
})

finish()
