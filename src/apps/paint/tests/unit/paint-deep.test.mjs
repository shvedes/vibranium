#!/usr/bin/env node
// Suite: features/apps/paint - the model's edges, not just its happy path.
//
// paint-model.test.mjs pins the public contracts. This suite goes after the
// cases a raster editor actually meets: transparent regions, exact tolerance
// boundaries, fractional and fully off-canvas rectangles, packed-vs-fallback
// fill paths, plain-array CanvasImageData, project junk, and the cost of a
// blank 4K bucket. It also covers the tool ladder and the undo budget.
import path from 'node:path'
import { performance } from 'node:perf_hooks'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, group, eq, is, ne, approx, noThrow, finish } from '../../../../../tests/shell/lib/assert.mjs'

const SHELL = path.resolve(import.meta.dirname, '../../../../../shell')
const M = loadLib(path.join(SHELL, '../src/apps/paint/qml/Paint/PaintModel.js'))
const T = loadLib(path.join(SHELL, '../src/apps/paint/qml/Paint/PaintTools.js'))

suite('paint-deep', 'Paint edge cases: pixels, geometry, projects, history and speed')

// A CanvasImageData stand-in whose bytes are comfortable to inspect.
function picture(width, height, rgba) {
  const data = new Uint8ClampedArray(width * height * 4)
  for (let i = 0; i < width * height; i++) data.set(rgba, i * 4)
  return { width: width, height: height, data: data }
}

function setPixel(image, x, y, rgba) {
  image.data.set(rgba, (y * image.width + x) * 4)
}

function pixelAt(image, x, y) {
  const i = (y * image.width + x) * 4
  return [image.data[i], image.data[i + 1], image.data[i + 2], image.data[i + 3]]
}

// ------------------------------------------------------------------ formats

section('format edges')
group('extension handling is stable for awkward names', () => {
  eq('uppercase suffix is replaced', M.withExtension('/tmp/A.JPEG', 'png'), '/tmp/A.png')
  eq('a dot in the stem is not a suffix', M.withExtension('/tmp/v1.2', 'jpg'), '/tmp/v1.2.jpg')
  eq('a hidden file keeps its dot', M.withExtension('/tmp/.png', 'webp'), '/tmp/.webp')
  eq('a trailing dot is not a suffix', M.withExtension('/tmp/sketch.', 'png'), '/tmp/sketch..png')
  eq('spaces survive', M.withExtension('/tmp/my sketch', 'png'), '/tmp/my sketch.png')
  eq('unknown extension is part of the name', M.withExtension('/tmp/a.bmp', 'png'), '/tmp/a.bmp.png')
  eq('no extension', M.withExtension('/tmp/a', 'webp'), '/tmp/a.webp')
})

group('derived names do not lose their stem', () => {
  eq('strip a supported suffix', M.fileNameFor('study.png', 'jpg'), 'study.jpg')
  eq('strip a jpeg alias', M.fileNameFor('study.jpeg', 'jpg'), 'study.jpg')
  eq('a folder is not part of the name', M.fileNameFor('/a/b/study.webp', 'png'), 'study.png')
  eq('a hidden file is a name', M.fileNameFor('.plan', 'png'), '.plan.png')
  eq('an empty name is Untitled', M.fileNameFor('', 'png'), 'Untitled.png')
  eq('a path with a trailing slash is Untitled', M.fileNameFor('/a/b/', 'png'), 'Untitled.png')
  eq('title without a slash', M.titleForPath('drawing.png'), 'drawing.png')
  eq('title of a slash-terminated path is empty', M.titleForPath('/a/b/'), '')
  eq('unknown formats resolve to PNG', M.normalizeFormat('bmp'), 'png')
  eq('jpeg maps to jpg for paths', M.formatForPath('x.JPEG'), 'jpg')
  eq('a dotfile is a png path', M.formatForPath('.png'), 'png')
  eq('a trailing dot has no format', M.formatForPath('x.'), '')
})

group('format metadata is the requested four', () => {
  eq('no gif', M.formatForPath('/tmp/a.gif'), '')
  eq('labels and ids agree', M.label('jpg'), 'JPG')
  eq('extension and id agree', M.extension('webp'), 'webp')
  eq('unknown label is PNG', M.label('tiff'), 'PNG')
})

// ---------------------------------------------------------------- projects

section('projects and dimensions')
group('project construction clamps instead of trusting input', () => {
  const project = M.projectObject(NaN, 0, null, null, null, NaN)
  eq('width falls back to one', project.width, 1)
  eq('height falls back to one', project.height, 1)
  eq('tool defaults to brush', project.tool, 'brush')
  eq('ink defaults to black', project.ink, '#000000')
  eq('brush width defaults to six', project.brushSize, 6)
  eq('image is an empty string', project.image, '')
  eq('version stays one', project.version, 1)
})

group('project opening rejects junk and clamps the rest', () => {
  const image = 'data:image/png;base64,AAAA'
  eq('not an object', M.normalizeProject('{}'), null)
  eq('an array is not a project', M.normalizeProject([]), null)
  eq('wrong format', M.normalizeProject({ format: 'vibranium-canvas' }), null)
  const project = M.normalizeProject({
    format: 'vibranium-paint', width: 999999, height: 0,
    image: image, brushSize: 999, tool: 7, ink: 8, paper: 9
  })
  ne('the valid envelope opens', project, null)
  eq('width is clamped to the maximum', project.width, 16384)
  eq('height is clamped to one', project.height, 1)
  eq('brush width is clamped to 64', project.brushSize, 64)
  eq('a numeric zero brush width becomes the default', M.normalizeProject({
    format: 'vibranium-paint', width: 1, height: 1, image: image, brushSize: 0
  }).brushSize, 6)
  eq('tool is stringified', project.tool, '7')
  eq('an uppercase data URL is still an image', M.normalizeProject({
    format: 'vibranium-paint', width: 1, height: 1,
    image: 'DATA:IMAGE/PNG;base64,AAAA'
  }) !== null, true)
  eq('an SVG payload is accepted as an image envelope', M.normalizeProject({
    format: 'vibranium-paint', width: 1, height: 1,
    image: 'data:image/svg+xml;base64,AAAA'
  }) !== null, true)
  eq('a bare data URL without base64 is rejected', M.normalizeProject({
    format: 'vibranium-paint', width: 1, height: 1, image: 'data:image/png,raw'
  }), null)
})

group('dimensions are clamped to the supported range', () => {
  eq('a huge value clamps', M.clampDimension('999999'), M.MAX_SIZE)
  eq('a fraction rounds', M.clampDimension(2.6), 3)
  eq('negative rounds then clamps', M.clampDimension(-8), 1)
  eq('NaN is one', M.clampDimension(NaN), 1)
  eq('infinity is one', M.clampDimension(Infinity), 1)
})

group('monitor selection is deterministic under ties and junk', () => {
  const monitors = [
    { width: 1920, height: 1080 },
    { width: 1920, height: 1080 },
    { width: 1080, height: 1920 },
    { width: 0, height: 4000 },
    null,
    { width: -10, height: 10 }
  ]
  eq('a tie prefers the wider first', M.largestMonitorSize(monitors, 1, 1),
    { width: 1920, height: 1080 })
  eq('larger area wins', M.largestMonitorSize([
    { width: 2560, height: 1440 }, { width: 1920, height: 1200 }
  ], 1, 1), { width: 2560, height: 1440 })
  eq('a monitor larger than the supported canvas clamps', M.largestMonitorSize([
    { width: 99999, height: 50000 }
  ], 1, 1), { width: M.MAX_SIZE, height: M.MAX_SIZE })
  eq('fractional pixels round', M.largestMonitorSize([{ width: 1920.4, height: 1080.6 }], 1, 1),
    { width: 1920, height: 1081 })
  eq('a non-list falls back', M.largestMonitorSize({ width: 999 }, 640, 480),
    { width: 640, height: 480 })
  eq('a missing fallback still has a usable size', M.largestMonitorSize(null, 0, 0),
    { width: 1920, height: 1080 })
  eq('a negative fallback height clamps to one', M.largestMonitorSize(null, 0, -3).height, 1)
  eq('a string dimension is numeric', M.largestMonitorSize([{ width: '1280', height: '720' }], 1, 1),
    { width: 1280, height: 720 })
})

// ---------------------------------------------------------------- geometry

section('geometry edges')
group('rectangles keep the document contract', () => {
  eq('a reverse drag normalizes', M.normRect(10, 20, 3, 4),
    { x: 3, y: 4, w: 7, h: 16 })
  const fractional = M.normRect(10.7, 20.2, 3.1, 4.9)
  eq('a fractional drag starts at the lower corner', [fractional.x, fractional.y], [3.1, 4.9])
  approx('a fractional drag keeps its width', fractional.w, 7.6, 0.0001)
  approx('a fractional drag keeps its height', fractional.h, 15.3, 0.0001)
  eq('a tiny drag still has one pixel', M.normRect(2, 2, 2.01, 2.01),
    { x: 2, y: 2, w: 1, h: 1 })
  eq('union with nothing', M.rectUnion(null, { x: 1, y: 2, w: 3, h: 4 }),
    { x: 1, y: 2, w: 3, h: 4 })
  eq('negative union', M.rectUnion({ x: -5, y: -5, w: 2, h: 2 }, { x: -1, y: -1, w: 2, h: 2 }),
    { x: -5, y: -5, w: 6, h: 6 })
  eq('a negative pad does not shrink', M.expandRect({ x: 1, y: 1, w: 2, h: 2 }, -4),
    { x: 1, y: 1, w: 2, h: 2 })
  eq('a fractional pad', M.expandRect({ x: 1, y: 1, w: 2, h: 2 }, 0.5),
    { x: 0.5, y: 0.5, w: 3, h: 3 })
})

group('clipping rejects a rectangle with no pixels in the document', () => {
  eq('fully left', M.clampRect({ x: -50, y: 10, w: 10, h: 10 }, 100, 100), null)
  eq('fully above', M.clampRect({ x: 10, y: -50, w: 10, h: 10 }, 100, 100), null)
  eq('fully right', M.clampRect({ x: 100, y: 10, w: 10, h: 10 }, 100, 100), null)
  eq('fully below', M.clampRect({ x: 10, y: 100, w: 10, h: 10 }, 100, 100), null)
  eq('touching the right edge', M.clampRect({ x: 99, y: 10, w: 1, h: 10 }, 100, 100),
    { x: 99, y: 10, w: 1, h: 10 })
  eq('fractional edges floor and ceiling', M.clampRect({ x: 1.2, y: 1.8, w: 10.2, h: 9.4 }, 100, 100),
    { x: 1, y: 1, w: 11, h: 11 })
  eq('a zero-width rect has no pixels', M.clampRect({ x: 5, y: 5, w: 0, h: 3 }, 100, 100), null)
  eq('a negative size has no pixels', M.clampRect({ x: 5, y: 5, w: -2, h: 3 }, 100, 100), null)
})

group('shift constraints cover every direction', () => {
  const vertical = M.constrainLine(10, 10, 12, 90)
  approx('a steep drag snaps vertically', vertical.x, 10, 0.0001)
  is('and keeps the projected end on the same row target', vertical.y,
    v => v > 89.9 && v < 90.1)
  const diagonal = M.constrainLine(0, 0, 40, 41)
  approx('a 45 degree drag keeps its diagonal x', diagonal.x, diagonal.y, 0.0001)
  eq('a zero drag stays at the pointer', M.constrainLine(4, 5, 4, 5), { x: 4, y: 5 })
  const reversed = M.constrainLine(50, 50, 10, 50)
  eq('a reversed drag points backwards x', reversed.x, 10)
  approx('and stays on the same row', reversed.y, 50, 0.0001)
  eq('square down-right', M.squareCorner(0, 0, 10, 20), { x: 20, y: 20 })
  eq('square up-left', M.squareCorner(20, 20, 10, 0), { x: 0, y: 0 })
  eq('square mixed direction uses the longer axis', M.squareCorner(0, 0, -20, 10), { x: -20, y: 20 })
  eq('a zero square is the pressed point', M.squareCorner(3, 4, 3, 4), { x: 3, y: 4 })
})

group('polyline bounds skip malformed points', () => {
  eq('a single point', M.pointsBounds([[1.5, 2.5]]), { x: 1.5, y: 2.5, w: 1, h: 1 })
  eq('null entries are skipped', M.pointsBounds([null, [2, 3], undefined, [8, 9]]),
    { x: 2, y: 3, w: 6, h: 6 })
  eq('a one-coordinate point is skipped', M.pointsBounds([[5]]), null)
  eq('extra coordinates use the first two', M.pointsBounds([[1, 2, 3]]),
    { x: 1, y: 2, w: 1, h: 1 })
  eq('a non-array is empty', M.pointsBounds('x'), null)
})

// ------------------------------------------------------------ spray / queue

section('spray and batching edges')
group('spray clamps its inputs and stays deterministic', () => {
  eq('a negative count is empty', M.sprayPoints(1, 1, 2, 2, 5, -3, 1).length, 0)
  eq('the count caps at one thousand', M.sprayPoints(1, 1, 2, 2, 5, 5000, 1).length, 1000)
  eq('a zero radius still reaches half a pixel', M.sprayPoints(10, 10, 10, 10, 0, 5, 1)
    .every(p => Math.abs(p.x - 10) <= 0.51 && Math.abs(p.y - 10) <= 0.51), true)
  const a = M.sprayPoints(0, 0, 100, 100, 8, 60, 0)
  const b = M.sprayPoints(0, 0, 100, 100, 8, 60, 0)
  eq('seed zero replays', JSON.stringify(a), JSON.stringify(b))
  let finite = true
  let onSegment = true
  for (const p of a) {
    if (!isFinite(p.x) || !isFinite(p.y)) finite = false
    const vx = 100
    const vy = 100
    const t = Math.max(0, Math.min(1, ((p.x) * vx + (p.y) * vy) / (vx * vx + vy * vy)))
    if (Math.hypot(p.x - vx * t, p.y - vy * t) > 8.0001) onSegment = false
  }
  eq('every dab is finite', finite, true)
  eq('every dab is inside the moving disk', onSegment, true)
  eq('a bad count is empty', M.sprayPoints(0, 0, 1, 1, 2, 'x', 1).length, 0)
})

group('spray density is bounded and travel-aware', () => {
  eq('the narrowest brush still deposits one dab', T.sprayCount(1, 0), 1)
  eq('a negative width is measured by magnitude', T.sprayCount(-64, 0), T.sprayCount(64, 0))
  eq('a negative distance adds nothing', T.sprayCount(16, -100), T.sprayCount(16, 0))
  eq('a huge distance caps at eighteen', T.sprayCount(64, 1e9), 18)
  eq('a non-number is one dab', T.sprayCount('x', 'y'), 1)
})

// ------------------------------------------------------------------ pixels

section('pixel helpers')
group('hex parsing accepts what a picker emits and defaults safely', () => {
  eq('a short hex expands', M.hexToRgba('#abc'), [170, 187, 204, 255])
  eq('a short hex with alpha still expands', M.hexToRgba('#abcd'), [170, 187, 204, 255])
  eq('six digits', M.hexToRgba('112233'), [17, 34, 51, 255])
  eq('eight digits ignore alpha', M.hexToRgba('#11223344'), [17, 34, 51, 255])
  eq('a name is not a color', M.hexToRgba('red'), [0, 0, 0, 255])
  eq('empty is black', M.hexToRgba(''), [0, 0, 0, 255])
  eq('null is black', M.hexToRgba(null), [0, 0, 0, 255])
})

group('hex output clamps and rounds', () => {
  eq('over-range channels clamp', M.rgbaToHex(300, -1, 12.6), '#ff000d')
  eq('NaN is zero', M.rgbaToHex(NaN, undefined, null), '#000000')
  eq('a byte is two digits', M.rgbaToHex(0, 5, 255), '#0005ff')
})

// ---------------------------------------------------------------- flood fill

section('flood fill')
group('transparent artwork is one connected region', () => {
  const image = picture(3, 1, [0, 0, 0, 0])
  setPixel(image, 2, 0, [255, 0, 0, 255])
  const result = M.floodFill(image, 0, 0, '#00ff00', 0, 0)
  eq('the connected transparent pixels fill', result.changed, 2)
  eq('the bounds stop at the ink', result.bounds, { x: 0, y: 0, w: 2, h: 1 })
  eq('the ink pixel is untouched', pixelAt(image, 2, 0), [255, 0, 0, 255])
  eq('the first transparent pixel is green', pixelAt(image, 0, 0), [0, 255, 0, 255])
})

group('tolerance is a per-channel boundary', () => {
  const image = picture(3, 1, [100, 100, 100, 255])
  setPixel(image, 1, 0, [124, 124, 124, 255])
  setPixel(image, 2, 0, [125, 125, 125, 255])
  eq('exactly 24 away is included', M.floodFill(image, 0, 0, '#ff0000', 24, 0).changed, 2)
  const stricter = picture(3, 1, [100, 100, 100, 255])
  setPixel(stricter, 1, 0, [123, 123, 123, 255])
  setPixel(stricter, 2, 0, [124, 124, 124, 255])
  eq('one below the boundary is excluded', M.floodFill(stricter, 0, 0, '#ff0000', 23, 0).changed, 2)
})

group('degenerate and out-of-range seeds are harmless', () => {
  const one = picture(1, 1, [0, 0, 0, 0])
  eq('a one-pixel fill', M.floodFill(one, 0, 0, '#ffffff', 0, 0).changed, 1)
  eq('the only pixel is white', pixelAt(one, 0, 0), [255, 255, 255, 255])
  eq('negative x', M.floodFill(one, -1, 0, '#000000', 0, 0).changed, 0)
  eq('x at the width', M.floodFill(one, 1, 0, '#000000', 0, 0).changed, 0)
  eq('negative y', M.floodFill(one, 0, -1, '#000000', 0, 0).changed, 0)
  const corner = picture(2, 2, [255, 0, 0, 255])
  setPixel(corner, 1, 1, [0, 0, 0, 0])
  eq('fractional coordinates floor into the pixel', M.floodFill(
    corner, 1.9, 1.9, '#ffffff', 0, 0).changed, 1)
  eq('zero dimensions', M.floodFill({ width: 0, height: 0, data: [] }, 0, 0, '#fff', 0, 0).changed, 0)
  eq('short data', M.floodFill({ width: 4, height: 4, data: new Uint8ClampedArray(4) },
    0, 0, '#fff', 0, 0).changed, 0)
  eq('null image', M.floodFill(null, 0, 0, '#fff', 0, 0).changed, 0)
})

group('same-color and alpha-only fills are deliberate', () => {
  const same = picture(2, 1, [10, 20, 30, 255])
  eq('an opaque same-color bucket is a no-op', M.floodFill(same, 0, 0, '#0a141e', 0, 0).changed, 0)
  const transparent = picture(2, 1, [10, 20, 30, 0])
  eq('the same RGB with alpha zero is not a no-op', M.floodFill(
    transparent, 0, 0, '#0a141e', 0, 0).changed, 2)
  eq('and it becomes opaque', pixelAt(transparent, 0, 0), [10, 20, 30, 255])
})

group('the seam grow expands one ring at a time', () => {
  // 7x7 paper with a 3x3 ink block: 40 paper pixels, an 8-pixel ink rim and
  // one ink center.
  function paperWithBlock() {
    const image = picture(7, 7, [249, 250, 251, 255])
    for (let y = 2; y <= 4; y++) {
      for (let x = 2; x <= 4; x++) setPixel(image, x, y, [0, 0, 0, 255])
    }
    return image
  }
  const none = paperWithBlock()
  eq('without grow the paper is filled', M.floodFill(none, 0, 0, '#00ff00', 0, 0).changed, 40)
  eq('the ink block is still black', pixelAt(none, 3, 3), [0, 0, 0, 255])
  const one = paperWithBlock()
  eq('one ring claims the ink rim', M.floodFill(one, 0, 0, '#00ff00', 0, 1).changed, 48)
  eq('the rim is painted', pixelAt(one, 2, 2), [0, 255, 0, 255])
  eq('the center is untouched', pixelAt(one, 3, 3), [0, 0, 0, 255])
  const two = paperWithBlock()
  eq('two rings claim the center as well', M.floodFill(two, 0, 0, '#00ff00', 0, 2).changed, 49)
  eq('the center is painted', pixelAt(two, 3, 3), [0, 255, 0, 255])
  const clamped = paperWithBlock()
  eq('grow is capped at two', M.floodFill(clamped, 0, 0, '#00ff00', 0, 99).changed, 49)
  const negative = paperWithBlock()
  eq('negative grow is no grow', M.floodFill(negative, 0, 0, '#00ff00', 0, -2).changed, 40)
})

group('packed and fallback paths agree', () => {
  let seed = 0x12345678
  function random() {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0
    return seed
  }
  const width = 17
  const height = 13
  const source = new Uint8ClampedArray(width * height * 4)
  for (let i = 0; i < source.length; i++) source[i] = random() & 0xff
  const packed = { width: width, height: height, data: source.slice() }
  const plain = { width: width, height: height, data: Array.from(source) }
  const offsetBuffer = new ArrayBuffer(source.length + 32)
  const offset = new Uint8ClampedArray(offsetBuffer, 16, source.length)
  offset.set(source)
  const offsetImage = { width: width, height: height, data: offset }
  const packedResult = M.floodFill(packed, 8, 6, '#12ab34', 10, 1)
  const plainResult = M.floodFill(plain, 8, 6, '#12ab34', 10, 1)
  const offsetResult = M.floodFill(offsetImage, 8, 6, '#12ab34', 10, 1)
  eq('plain-array result', plainResult, packedResult)
  eq('offset-buffer result', offsetResult, packedResult)
  eq('plain-array pixels', Array.from(plain.data), Array.from(packed.data))
  eq('offset-buffer pixels', Array.from(offset), Array.from(packed.data))
  is('the packed path actually filled something', packedResult.changed, v => v > 0)
})

group('a 4K blank bucket does not go quadratic', () => {
  const width = 3840
  const height = 2160
  const image = { width: width, height: height, data: new Uint8ClampedArray(width * height * 4) }
  const started = performance.now()
  const result = M.floodFill(image, 10, 10, '#ff0000', 24, 1)
  const elapsed = performance.now() - started
  eq('every pixel fills', result.changed, width * height)
  eq('the bounds are the document', result.bounds, { x: 0, y: 0, w: width, h: height })
  is(`a blank 4K fill stays under 3s (took ${Math.round(elapsed)}ms)`, elapsed,
    v => v < 3000, 'under 3000ms')
})

group('a half-filled 4K bucket stays linear', () => {
  const width = 1920
  const height = 1080
  const data = new Uint8ClampedArray(width * height * 4)
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width / 2; x++) {
      const i = (y * width + x) * 4
      data[i] = 30
      data[i + 1] = 30
      data[i + 2] = 30
      data[i + 3] = 255
    }
  }
  const started = performance.now()
  const result = M.floodFill({ width: width, height: height, data: data },
    width - 10, 10, '#00ff00', 24, 0)
  const elapsed = performance.now() - started
  eq('the right half fills', result.changed, width * height / 2)
  eq('with a right-half bound', result.bounds, { x: width / 2, y: 0, w: width / 2, h: height })
  is(`a half 1080p fill stays under 2s (took ${Math.round(elapsed)}ms)`, elapsed,
    v => v < 2000, 'under 2000ms')
})

// ------------------------------------------------------------------- tools

section('the tool ladder')
group('brush widths clamp and step monotonically', () => {
  eq('a string width', T.clampSize('12'), 12)
  eq('a negative width is one', T.clampSize(-4), 1)
  eq('a huge width is 64', T.clampSize(1000), 64)
  eq('a fraction rounds', T.clampSize(7.6), 8)
  eq('NaN is the default six', T.clampSize(NaN), 6)
  eq('undefined is the default six', T.clampSize(), 6)
  eq('one cannot step down', T.stepSize(1, -1), 1)
  eq('64 cannot step up', T.stepSize(64, 1), 64)
  eq('6 steps up to 8', T.stepSize(6, 1), 8)
  eq('7 steps down to 5', T.stepSize(7, -1), 5)
  eq('a value between stops steps up to the next', T.stepSize(9, 1), 12)
  eq('zero clamps before stepping', T.stepSize(0, 1), 2)
  const up = []
  let value = 1
  for (let i = 0; i < 20; i++) {
    const next = T.stepSize(value, 1)
    up.push(next)
    value = next
  }
  eq('the ladder is monotonic', up.every((v, i) => i === 0 || v >= up[i - 1]), true)
})

group('shortcut lookup is case-insensitive and exact', () => {
  eq('lowercase', T.toolForShortcut('b'), 'brush')
  eq('uppercase', T.toolForShortcut('S'), 'spray')
  eq('a word is not a shortcut', T.toolForShortcut('brush'), '')
  eq('an unknown letter is empty', T.toolForShortcut('z'), '')
  eq('empty is empty', T.toolForShortcut(''), '')
  eq('null is empty', T.toolForShortcut(null), '')
  eq('an unknown tool resolves to brush metadata', T.meta('nope').id, 'brush')
  eq('the tool list has unique ids', new Set(T.TOOLS.map(t => t.id)).size, T.TOOLS.length)
  eq('and unique shortcuts', new Set(T.TOOLS.map(t => t.key)).size, T.TOOLS.length)
})

// ----------------------------------------------------------------- history

section('history accounting')
group('tile bytes count both snapshots', () => {
  eq('before only', M.tileBytes({ before: { data: new Uint8Array(8) } }), 8)
  eq('before and after', M.tileBytes({
    before: { data: new Uint8Array(4) }, after: { data: new Uint8Array(6) }
  }), 10)
  eq('null tile', M.tileBytes(null), 0)
  eq('a tile without images', M.tileBytes({ x: 1 }), 0)
  eq('an entry sums its tiles', M.entryBytes({ tiles: [
    { before: { data: new Uint8Array(2) } },
    { before: { data: new Uint8Array(3) } }
  ] }), 5)
  eq('an entry without tiles', M.entryBytes({}), 0)
  eq('an entry counts its after snapshot', M.entryBytes({ after: { data: new Uint8Array(6) } }), 6)
  eq('before tiles and after both count', M.entryBytes({
    tiles: [{ before: { data: new Uint8Array(8) } }],
    after: { data: new Uint8Array(6) }
  }), 14)
  eq('null entry', M.entryBytes(null), 0)
})

group('the undo stack keeps the newest and respects both budgets', () => {
  const stack = []
  const entry = (bytes) => ({ tiles: [{ before: { data: new Uint8Array(bytes) } }] })
  M.pushHistory(stack, entry(10), 5, 1000)
  M.pushHistory(stack, entry(20), 5, 1000)
  eq('both fit', stack.length, 2)
  eq('the newest is last', M.entryBytes(stack[1]), 20)
  const tiny = []
  M.pushHistory(tiny, entry(100), 5, 50)
  eq('the newest is never dropped even when it alone exceeds the budget', tiny.length, 1)
  M.pushHistory(tiny, entry(1), 5, 50)
  eq('a newer small entry evicts the oversized old one', tiny.length, 1)
  eq('and the new one survives', M.entryBytes(tiny[0]), 1)
  const one = []
  M.pushHistory(one, entry(1), 1, 1000)
  M.pushHistory(one, entry(1), 1, 1000)
  eq('a one-entry count keeps one', one.length, 1)
  const all = []
  noThrow('a NaN limit does not throw', () => M.pushHistory(all, entry(1), NaN, NaN))
})

finish()
