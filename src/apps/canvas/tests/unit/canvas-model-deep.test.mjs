#!/usr/bin/env node
// Suite: features/apps/canvas/CanvasModel.js - the editing, geometry, paint and
// SVG layers beyond the native-document smoke cases.
//
// CanvasModel is the app's whole durable behavior: it is the one thing a
// pointer gesture, an undo step and an export all share. This suite exercises
// the contract from both ends: malformed JSON is repaired or refused, editing
// operations are composable, and the two renderers consume the same object.
import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, group, eq, ne, is, match, contains, notContains, throws, approx, finish } from '../../../../../tests/shell/lib/assert.mjs'

const SHELL = path.resolve(import.meta.dirname, '../../../../../shell')
const M = loadLib(path.join(SHELL, '../src/apps/canvas/qml/Canvas/CanvasModel.js'))
const T = loadLib(path.join(SHELL, 'common', 'image', 'CanvasTheme.js'))
const light = T.palette(false)
const dark = T.palette(true)

suite('canvas-model-deep', 'Canvas documents: repair, transforms, hit testing, paint and SVG')

section('the exported contract is complete')
group('the public surface is present', () => {
  const api = [
    'clone', 'finite', 'uid', 'nowId', 'shapeById', 'pageById',
    'currentPage', 'sortByIndex', 'nextIndex', 'minIndex', 'newPage',
    'newDrawing', 'defaultShape', 'serializeShape', 'serializeSort', 'stringify',
    'normalizeShape', 'parse', 'clipboardEnvelope', 'parseClipboard', 'snapshot',
    'restore', 'sync', 'addPage', 'deletePage', 'renamePage', 'switchPage',
    'cameraFor', 'center', 'rotatePoint', 'localPoint', 'worldFromLocal',
    'shapeCorners', 'updatePointsBounds', 'updateArrowBounds', 'unionBounds',
    'childrenOf', 'topLevelShapes', 'descendants', 'shapeBounds',
    'selectionBounds', 'pageBounds', 'frameTitleBounds', 'exportBounds', 'boundsOfShapes', 'distanceToSegment',
    'distanceToPolyline', 'pointInRect', 'pointInShape', 'hitShapeTree',
    'hitTest', 'rectsIntersect', 'marquee', 'addShape', 'removeShape',
    'removeShapes', 'translateShape', 'translateShapes', 'scaleShape',
    'scaleShapes', 'setShapeRect', 'groupShapes', 'ungroup', 'alignShapes',
    'distributeShapes', 'reorderShapes', 'duplicateShapes', 'bindingFor',
    'normalizedAnchor', 'anchorPoint', 'arrowEndpoints', 'quadraticPoint',
    'elbowPoints', 'polylinePoint', 'arrowGeometry', 'arrowSample',
    'updateBoundArrows', 'bindArrow', 'unbindArrow', 'bindingTargets',
    'textLines', 'parseRichLine', 'richLines', 'richPlainText', 'toggleRichMark',
    'approxTextWidth', 'strokeWidth', 'fontSize', 'textFontSize', 'frameTitleSize', 'frameTitleMetrics', 'labelSize',
    'arrowLabelSize', 'arrowheadSize', 'autoSizeText', 'setText', 'viewTransform',
    'screenToWorld', 'worldToScreen', 'fontStack', 'setDash', 'roundedRectPath',
    'ellipsePath', 'starPath', 'polygonPath', 'geoPath', 'isHexColor',
    'shapeSwatch', 'strokeColor', 'fillColor', 'richFont', 'measureRichText',
    'patternTile', 'patternUrl', 'paintText', 'paintArrowhead', 'imageCropBox', 'paintShape',
    'paintChildren', 'paint', 'esc', 'num', 'svgRichLine', 'svgTextBlock',
    'svgGeoPath', 'svgDash', 'svgArrowPath', 'svgArrowheads', 'svgShape', 'toSvg',
    'minimapProjection'
  ]
  eq('all documented functions load', api.filter(n => typeof M[n] !== 'function'), [])
  eq('all document types load', M.TYPES, ['geo', 'draw', 'highlight', 'arrow', 'line', 'text', 'note', 'frame', 'image', 'group'])
  eq('format constant', M.FORMAT, 'vibranium.canvas')
  eq('clipboard format constant', M.CLIP_FORMAT, 'vibranium.canvas.clipboard')
  eq('version', M.VERSION, 1)
  eq('first index', M.FIRST_INDEX, 1)
})

section('pages and camera lifecycle')
group('add, rename, switch and cameras are explicit', () => {
  const doc = M.newDrawing()
  const first = doc.pages[0]
  eq('the first page has a generated id', /^page:/.test(first.id), true)
  eq('the first page is named', first.name, 'Page 1')
  eq('the first page is indexed zero', first.index, 0)
  eq('a blank camera is centred at one', first.camera, { x: 0, y: 0, zoom: 1 })
  const second = M.addPage(doc, 'Second')
  eq('addPage appends', doc.pages.length, 2)
  eq('addPage selects the new page', doc.currentPage, second.id)
  eq('addPage gives it an index', second.index, 1)
  eq('addPage defaults its name', M.addPage(doc).name, 'Page 3')
  eq('switchPage changes the current page', M.switchPage(doc, first.id), true)
  eq('switchPage rejects an unknown page', M.switchPage(doc, 'missing'), false)
  eq('renamePage changes a name', M.renamePage(doc, first.id, 'Cover'), true)
  eq('renamePage cannot make a name blank', (() => { M.renamePage(doc, first.id, ''); return first.name })(), 'Cover')
  eq('renamePage rejects an unknown page', M.renamePage(doc, 'missing', 'Nope'), false)
  eq('cameraFor returns the live camera', M.cameraFor(doc, first.id), first.camera)
  const missing = M.cameraFor(doc, 'missing')
  eq('cameraFor an unknown page is neutral', missing, { x: 0, y: 0, zoom: 1 })
  const noCam = M.addPage(doc, 'No camera')
  delete noCam.camera
  eq('cameraFor repairs a missing camera', M.cameraFor(doc, noCam.id), { x: 0, y: 0, zoom: 1 })
  is('and installs it on the page', noCam.camera, c => c && c.zoom === 1)
})

group('deleting a page removes its shapes and bindings, never the last page', () => {
  const doc = M.newDrawing()
  const p1 = doc.pages[0]
  const p2 = M.addPage(doc, 'Two')
  const p3 = M.addPage(doc, 'Three')
  const onTwo = M.addShape(doc, 'geo', { page: p2.id })
  M.addShape(doc, 'arrow', { page: p3.id })
  const arrow = Object.values(doc.shapes).find(s => s.page === p3.id && s.type === 'arrow')
  const bind = M.bindArrow(doc, arrow.id, 'end', onTwo.id, { x: 50, y: 50 })
  eq('the page has shapes before deletion', onTwo.page, p2.id)
  M.switchPage(doc, p2.id)
  eq('deletePage removes the page', M.deletePage(doc, p2.id), true)
  eq('only two pages remain', doc.pages.length, 2)
  eq('its shape is gone', M.shapeById(doc, onTwo.id), null)
  eq('the binding is gone with its target', bind !== null ? M.bindingFor(doc, arrow.id, 'end') : 'no binding', null)
  eq('the current page falls back to the previous page', doc.currentPage, p1.id)
  eq('deletePage rejects an unknown page', M.deletePage(doc, 'missing'), false)
  eq('deletePage removes one more', M.deletePage(doc, p3.id), true)
  eq('the last page cannot be deleted', M.deletePage(doc, p1.id), false)
  eq('one page always remains', doc.pages.length, 1)
})

section('shape construction')
group('each document type gets its own defaults', () => {
  const doc = M.newDrawing()
  const geo = M.addShape(doc, 'geo', { geo: 'ellipse', x: 4, y: 5, w: 60, h: 70 })
  eq('geo type', geo.type, 'geo')
  eq('geo name', geo.geo, 'ellipse')
  eq('geo position', { x: geo.x, y: geo.y }, { x: 4, y: 5 })
  eq('geo size', { w: geo.w, h: geo.h }, { w: 60, h: 70 })
  const draw = M.addShape(doc, 'draw')
  eq('draw starts empty', { w: draw.w, h: draw.h }, { w: 0, h: 0 })
  eq('draw is solid', draw.dash, 'solid')
  eq('draw has no fill', draw.fill, 'none')
  const arrow = M.addShape(doc, 'arrow', { x: 20, y: 30 })
  eq('arrow starts at its box origin', arrow.start, { x: 20, y: 30 })
  eq('arrow defaults to a 100px end', arrow.end, { x: 120, y: 30 })
  eq('arrow has only an end head', [arrow.headStart, arrow.headEnd], ['none', 'arrow'])
  const line = M.addShape(doc, 'line', { x: 2, y: 3 })
  eq('line has two vertices', line.linePoints.length, 2)
  eq('the first vertex is the origin', { x: line.linePoints[0].x, y: line.linePoints[0].y }, { x: 2, y: 3 })
  eq('the second vertex closes the diagonal', { x: line.linePoints[1].x, y: line.linePoints[1].y }, { x: 102, y: 103 })
  const text = M.addShape(doc, 'text')
  eq('text auto-sizes by default', text.autoSize, true)
  eq('text starts with a 1x font scale', text.fontScale, 1)
  eq('text box starts narrow', { w: text.w, h: text.h }, { w: 8, h: 32 })
  const note = M.addShape(doc, 'note')
  eq('note is 200 square', { w: note.w, h: note.h }, { w: 200, h: 200 })
  eq('note starts yellow', note.color, 'yellow')
  const frame = M.addShape(doc, 'frame')
  eq('frame has a name', frame.name, 'Frame')
  eq('frame is 480x300', { w: frame.w, h: frame.h }, { w: 480, h: 300 })
  const image = M.addShape(doc, 'image')
  eq('image is 320x240', { w: image.w, h: image.h }, { w: 320, h: 240 })
  eq('image has no asset yet', image.assetId, '')
  const group = M.addShape(doc, 'group')
  eq('group has no paint geometry', { w: group.w, h: group.h }, { w: 0, h: 0 })
})

group('shape options are cloned and indexes stay per parent', () => {
  const doc = M.newDrawing()
  const options = { points: [{ x: 1, y: 2, p: 0.75 }], color: 'red' }
  const a = M.addShape(doc, 'draw', options)
  eq('options are copied', a.points, [{ x: 1, y: 2, p: 0.75 }])
  eq('the caller object is not retained', a.points === options.points, false)
  eq('the first sibling index is zero', a.index, 0)
  const b = M.addShape(doc, 'draw', { points: [{ x: 3, y: 4, p: 1 }] })
  eq('the next sibling index steps', b.index, 1)
  const c = M.addShape(doc, 'geo', { parent: 'theirs', index: 42 })
  eq('an explicit parent is honoured', c.parent, 'theirs')
  eq('an explicit index is honoured', c.index, 42)
  const other = M.addPage(doc)
  const d = M.addShape(doc, 'geo', { page: other.id })
  eq('page-local indexes restart', d.index, 0)
})

section('JSON boundary: deterministic, repairable, and strict where it matters')
group('stringify is stable and omits transient paint state', () => {
  const doc = M.newDrawing({ name: 'Stable' })
  const b = M.addShape(doc, 'geo', { id: 'shape:b', index: 2, x: 2, y: 0, w: 2, h: 2 })
  const a = M.addShape(doc, 'geo', { id: 'shape:a', index: 1, x: 1, y: 0, w: 1, h: 1 })
  b._draft = true
  b._selected = true
  b._hover = true
  const text = M.stringify(doc, false)
  const raw = JSON.parse(text)
  eq('minified output has no formatting newline', text.includes('\n'), false)
  eq('shapes are written in page order', raw.shapes.map(s => s.id), ['shape:a', 'shape:b'])
  eq('a transient draft is dropped', Object.prototype.hasOwnProperty.call(raw.shapes[0], '_draft'), false)
  eq('a transient selection is dropped', Object.prototype.hasOwnProperty.call(raw.shapes[0], '_selected'), false)
  eq('a transient hover is dropped', Object.prototype.hasOwnProperty.call(raw.shapes[0], '_hover'), false)
  eq('name survives', raw.name, 'Stable')
  eq('bindings are an array', Array.isArray(raw.bindings), true)
  eq('assets are an array', Array.isArray(raw.assets), true)
})

group('parse accepts the old format name and repairs ordinary omissions', () => {
  const old = {
    format: 'vibranium.draw', version: 0, name: 'Legacy',
    pages: [{ id: 'p', camera: { x: 5, y: 6, zoom: -1 } }],
    shapes: [
      { id: 's1', type: 'geo', page: 'p', x: '4', y: null, w: 'bad', h: 20, opacity: 7, dash: 'draw' },
      { id: 's2', type: 'draw', page: 'p', points: [{ x: '2', y: 3, p: 7 }] },
      { id: 'drop', type: 'nope', page: 'p' },
      { id: 'drop2', type: 'geo', page: 'missing' }
    ],
    bindings: [{ id: 'b', from: 's1', to: 's2' }],
    assets: [{ id: 'a', src: 'file:///x.png' }]
  }
  const doc = M.parse(JSON.stringify(old))
  eq('old format is accepted', doc.name, 'Legacy')
  eq('missing page name is filled', doc.pages[0].name, 'Page 1')
  eq('negative zoom is clamped to the minimum', doc.pages[0].camera.zoom, 0.02)
  eq('unknown shape types are dropped', M.shapeById(doc, 'drop'), null)
  eq('shapes on unknown pages are dropped', M.shapeById(doc, 'drop2'), null)
  eq('two shapes remain', Object.keys(doc.shapes).length, 2)
  const s1 = doc.shapes.s1
  eq('non-finite width falls back to zero on load', s1.w, 0)
  eq('numeric strings are numbers', s1.x, 4)
  eq('null coordinates become zero', s1.y, 0)
  eq('opacity is clamped', s1.opacity, 1)
  eq('a missing parent becomes the page', s1.parent, 'p')
  eq('the legacy Draw dash is normalized to Solid', s1.dash, 'solid')
  eq('draw point pressure is preserved as a finite number', doc.shapes.s2.points[0].p, 7)
  eq('a binding with both ids survives', Object.keys(doc.bindings).length, 1)
  eq('a missing terminal defaults to end', Object.values(doc.bindings)[0].terminal, 'end')
  eq('asset defaults are filled', doc.assets.a, { id: 'a', type: 'image', name: '', mime: '', src: 'file:///x.png', w: 0, h: 0 })
})

group('parse rejects non-documents but keeps a usable page', () => {
  throws('non-JSON text', () => M.parse('{'), /not valid JSON/)
  throws('JSON scalar is not a drawing', () => M.parse('7'), /not a drawing/)
  throws('JSON array is not a Canvas document', () => M.parse('[]'), /not a Canvas document/)
  throws('a foreign format', () => M.parse(JSON.stringify({ format: 'other', version: 1 })), /not a Canvas document/)
  throws('a newer version', () => M.parse(JSON.stringify({ format: 'vibranium.canvas', version: 2 })), /newer Canvas version/)
  const empty = M.parse(JSON.stringify({ format: 'vibranium.canvas' }))
  eq('missing pages become one default page', empty.pages.length, 1)
  eq('unknown current page becomes the first page', empty.currentPage, empty.pages[0].id)
  eq('missing grid size becomes ten', empty.gridSize, 10)
  eq('missing name becomes Untitled', empty.name, 'Untitled')
})

group('parse repairs cameras, line points, arrows, assets and duplicates', () => {
  const raw = {
    format: 'vibranium.canvas', version: 1, currentPage: 'p2',
    pages: [
      { id: 'p1', index: 1, camera: { x: 1, y: 2, zoom: 999 } },
      { id: 'p2', index: 0, name: 'Two', camera: { x: 0, y: 0, zoom: 0.001 } }
    ],
    shapes: [
      { id: 'l', type: 'line', page: 'p2', linePoints: [{ x: 0, y: 0 }], x: 99, y: 99 },
      { id: 'a', type: 'arrow', page: 'p2', start: { x: 'bad' }, end: { x: 20, y: 8 } },
      { id: 't', type: 'text', page: 'p2', autoSize: true, text: 'hi' },
      { id: 'dup', type: 'geo', page: 'p2', x: 1 },
      { id: 'dup', type: 'geo', page: 'p2', x: 2 }
    ],
    assets: [{ id: 'a1', type: 'image', src: 'u' }, null, { type: 'image' }]
  }
  const doc = M.parse(JSON.stringify(raw))
  eq('pages are sorted by index', doc.pages.map(p => p.id), ['p2', 'p1'])
  eq('current page is kept by id', doc.currentPage, 'p2')
  eq('a high zoom is clamped', doc.pages[1].camera.zoom, 64)
  eq('a low zoom is clamped', doc.pages[0].camera.zoom, 0.02)
  eq('a single line point is repaired', M.shapeById(doc, 'l').linePoints.length, 1)
  eq('line bounds are recomputed from points', { x: M.shapeById(doc, 'l').x, y: M.shapeById(doc, 'l').y }, { x: 0, y: 0 })
  const a = M.shapeById(doc, 'a')
  eq('a malformed arrow start gets zero x', a.start.x, 0)
  eq('a malformed arrow start keeps y zero', a.start.y, 0)
  eq('a valid arrow end survives', a.end, { x: 20, y: 8 })
  eq('arrow bounds follow the endpoints', { x: a.x, y: a.y }, { x: 0, y: 0 })
  eq('duplicate shape ids keep the last object', M.shapeById(doc, 'dup').x, 2)
  eq('one asset with an id survives', Object.keys(doc.assets).length, 1)
  eq('the asset source survives', doc.assets.a1.src, 'u')
})

group('clipboard envelopes carry only the selected graph', () => {
  const doc = M.newDrawing()
  const box = M.addShape(doc, 'geo', { x: 10, y: 20, w: 30, h: 40 })
  const arrow = M.addShape(doc, 'arrow', { x: 0, y: 0 })
  const bind = M.bindArrow(doc, arrow.id, 'end', box.id, { x: 20, y: 30 })
  doc.assets.pic = { id: 'pic', type: 'image', src: 'file:///pic.png', w: 100, h: 80 }
  const env = M.clipboardEnvelope({ [box.id]: box, [arrow.id]: arrow }, { [bind.id]: bind }, { pic: doc.assets.pic })
  env.shapes[box.id].x = 999
  eq('the envelope clones the shape map', box.x, 10)
  eq('the envelope names its format', env.format, 'vibranium.canvas.clipboard')
  const parsed = M.parseClipboard(JSON.stringify(env))
  eq('the box survives', parsed.shapes[box.id].x, 999)
  eq('clipboard shapes are parented to a synthetic page', parsed.shapes[box.id].parent, '__clipboard__')
  eq('the binding survives', parsed.bindings[bind.id].to, box.id)
  eq('the asset survives', parsed.assets.pic.w, 100)
  eq('the paste counter starts at zero', parsed.pastes, 0)
  eq('foreign text is refused', M.parseClipboard('hello'), null)
  eq('an empty shape set is refused', M.parseClipboard(JSON.stringify({ format: 'vibranium.canvas.clipboard', version: 1, shapes: {} })), null)
  eq('a newer envelope is refused', M.parseClipboard(JSON.stringify({ format: 'vibranium.canvas.clipboard', version: 2, shapes: { x: box } })), null)
  eq('a binding to a missing target is dropped', M.parseClipboard(JSON.stringify({
    format: 'vibranium.canvas.clipboard', version: 1,
    shapes: { only: box }, bindings: { bad: { id: 'bad', from: 'only', to: 'gone' } }
  })).bindings, {})
})

group('snapshots are independent and round-trip the document', () => {
  const doc = M.newDrawing()
  const s = M.addShape(doc, 'geo', { x: 5 })
  const before = M.snapshot(doc)
  s.x = 50
  eq('a snapshot is a string', typeof before, 'string')
  eq('a snapshot does not follow later edits', M.restore(before).shapes[s.id].x, 5)
  const restored = M.restore(M.stringify(doc, false))
  eq('restore recreates the document', restored.shapes[s.id].x, 50)
})

section('geometry and hit testing')
group('rotation and coordinate conversions round-trip', () => {
  const p = M.rotatePoint(2, 0, 0, 0, Math.PI / 2)
  approx('90 degrees rotates x to y', p.x, 0)
  approx('90 degrees rotates y to -x', p.y, 2)
  const s = { x: 10, y: 20, w: 100, h: 40, rotation: Math.PI / 4 }
  const w = { x: 90, y: 35 }
  const local = M.localPoint(s, w)
  const back = M.worldFromLocal(s, local)
  approx('local and world coordinates invert', back.x, w.x)
  approx('and the other axis too', back.y, w.y)
  const corners = M.shapeCorners(s)
  eq('a rectangle has four corners', corners.length, 4)
  is('rotated corners differ from the axis-aligned ones', corners[0], c => Math.abs(c.x - s.x) > 0.01)
})

group('point and arrow bounds are derived from geometry', () => {
  const draw = { type: 'draw', x: 1, y: 2, w: 3, h: 4, points: [{ x: 5, y: 6 }, { x: -2, y: 8 }, { x: 4, y: -1 }] }
  M.updatePointsBounds(draw)
  eq('draw bounds use the point extent', { x: draw.x, y: draw.y, w: draw.w, h: draw.h }, { x: -2, y: -1, w: 7, h: 9 })
  const line = { type: 'line', x: 0, y: 0, w: 0, h: 0, linePoints: [{ x: 4, y: 4 }, { x: 2, y: 10 }] }
  M.updatePointsBounds(line)
  eq('line bounds use the vertices', { x: line.x, y: line.y, w: line.w, h: line.h }, { x: 2, y: 4, w: 2, h: 6 })
  const empty = { type: 'draw', x: 7, y: 8, w: 9, h: 10, points: [] }
  M.updatePointsBounds(empty)
  eq('empty points do not erase the existing box', { x: empty.x, y: empty.y, w: empty.w, h: empty.h }, { x: 7, y: 8, w: 9, h: 10 })
  const arrow = { type: 'arrow', start: { x: 0, y: 0 }, end: { x: 100, y: 0 }, bend: 0.5, kind: 'arc' }
  M.updateArrowBounds(arrow)
  eq('an arc expands its box to include the control point', arrow.h > 0, true)
  const elbow = { type: 'arrow', start: { x: 0, y: 0 }, end: { x: 100, y: 40 }, bend: 2, kind: 'elbow' }
  M.updateArrowBounds(elbow)
  eq('an elbow ignores the arc bend', { x: elbow.x, y: elbow.y, w: elbow.w, h: elbow.h }, { x: 0, y: 0, w: 100, h: 40 })
})

group('trees, unions and bounds', () => {
  eq('union with null returns the other box', M.unionBounds(null, { x: 1, y: 2, w: 3, h: 4 }), { x: 1, y: 2, w: 3, h: 4 })
  eq('union with undefined returns the first box', M.unionBounds({ x: 1, y: 2, w: 3, h: 4 }, undefined), { x: 1, y: 2, w: 3, h: 4 })
  const doc = M.newDrawing()
  const a = M.addShape(doc, 'geo', { x: 100, y: 100, w: 50, h: 50 })
  const b = M.addShape(doc, 'geo', { x: 0, y: 0, w: 20, h: 20 })
  const group = M.groupShapes(doc, [a.id, b.id])
  eq('a group bounds both children', M.shapeBounds(doc, group), { x: 0, y: 0, w: 150, h: 150 })
  eq('children are returned in index order', M.childrenOf(doc, group.id).map(s => s.id), [a.id, b.id])
  eq('descendants lists both children', M.descendants(doc, group.id).sort(), [a.id, b.id].sort())
  eq('top-level shapes exclude grouped children', M.topLevelShapes(doc, doc.currentPage).map(s => s.id), [group.id])
  M.translateShape(doc, group, 10, 20)
  eq('a group translation moves children', { x: a.x, y: a.y }, { x: 110, y: 120 })
  M.ungroup(doc, group.id)
  eq('ungroup restores the page parent', a.parent, doc.currentPage)
  eq('an unknown group has no children', M.ungroup(doc, group.id), [])
})

group('hit testing follows paint order, children and locks', () => {
  const doc = M.newDrawing()
  const back = M.addShape(doc, 'geo', { x: 0, y: 0, w: 100, h: 100 })
  const front = M.addShape(doc, 'geo', { x: 20, y: 20, w: 40, h: 40 })
  eq('the topmost overlapping object wins', M.hitTest(doc, doc.currentPage, { x: 30, y: 30 }, 4), front.id)
  eq('a hollow area still hits its box', M.hitTest(doc, doc.currentPage, { x: 90, y: 90 }, 4), back.id)
  eq('outside everything misses', M.hitTest(doc, doc.currentPage, { x: 300, y: 300 }, 4), null)
  front.locked = true
  eq('a locked topmost object is skipped', M.hitTest(doc, doc.currentPage, { x: 30, y: 30 }, 4), back.id)
  front.locked = false
  const group = M.groupShapes(doc, [back.id, front.id])
  eq('hitting a group returns its child', M.hitTest(doc, doc.currentPage, { x: 30, y: 30 }, 4), front.id)
  const frame = M.addShape(doc, 'frame', { x: 300, y: 300, w: 200, h: 200 })
  const kid = M.addShape(doc, 'geo', { parent: frame.id, x: 320, y: 320, w: 40, h: 40 })
  eq('a frame child wins over the frame', M.hitTest(doc, doc.currentPage, { x: 330, y: 330 }, 4), kid.id)
  eq('empty frame space hits the frame', M.hitTest(doc, doc.currentPage, { x: 450, y: 450 }, 4), frame.id)
  eq('point in a group is never a shape hit', M.pointInShape(group, { x: 10, y: 10 }, 4), false)
  eq('a locked group is not hit', (() => { group.locked = true; const hit = M.hitTest(doc, doc.currentPage, { x: 30, y: 30 }, 4); group.locked = false; return hit })(), null)
})

group('marquee is a box intersection over unlocked top-level shapes', () => {
  const doc = M.newDrawing()
  const a = M.addShape(doc, 'geo', { x: 0, y: 0, w: 20, h: 20 })
  const b = M.addShape(doc, 'geo', { x: 100, y: 100, w: 20, h: 20 })
  const c = M.addShape(doc, 'geo', { x: 200, y: 200, w: 20, h: 20 })
  c.locked = true
  eq('a marquee selects intersecting unlocked shapes', M.marquee(doc, doc.currentPage, { x: -10, y: -10, w: 40, h: 40 }).sort(), [a.id])
  eq('a zero-size marquee on an edge still intersects', M.marquee(doc, doc.currentPage, { x: 20, y: 20, w: 0, h: 0 }).sort(), [a.id])
  eq('locked shapes are excluded', M.marquee(doc, doc.currentPage, { x: 190, y: 190, w: 40, h: 40 }), [])
  eq('a far marquee is empty', M.marquee(doc, doc.currentPage, { x: 500, y: 500, w: 10, h: 10 }), [])
  eq('rects touching an edge intersect', M.rectsIntersect({ x: 0, y: 0, w: 10, h: 10 }, { x: 10, y: 10, w: 10, h: 10 }), true)
  eq('rects separated on x do not intersect', M.rectsIntersect({ x: 0, y: 0, w: 10, h: 10 }, { x: 11, y: 0, w: 10, h: 10 }), false)
})

section('editing transforms')
group('translate covers freehand, lines, arrows, groups and frames', () => {
  const doc = M.newDrawing()
  const draw = M.addShape(doc, 'draw', { points: [{ x: 0, y: 0 }, { x: 10, y: 10 }] })
  M.translateShape(doc, draw, 5, 7)
  eq('freehand points translate', draw.points[1], { x: 15, y: 17 })
  const line = M.addShape(doc, 'line', { linePoints: [{ id: 'a', index: 0, x: 0, y: 0 }, { id: 'b', index: 1, x: 10, y: 10 }] })
  M.translateShape(doc, line, -2, 3)
  eq('line points translate', line.linePoints[0], { id: 'a', index: 0, x: -2, y: 3 })
  const arrow = M.addShape(doc, 'arrow', { x: 0, y: 0 })
  M.translateShape(doc, arrow, 10, 10)
  eq('arrow start and end translate', [arrow.start, arrow.end], [{ x: 10, y: 10 }, { x: 110, y: 10 }])
  const frame = M.addShape(doc, 'frame')
  const kid = M.addShape(doc, 'geo', { parent: frame.id, x: 10, y: 10 })
  M.translateShape(doc, frame, 20, 20)
  eq('a frame child follows its frame', { x: kid.x, y: kid.y }, { x: 30, y: 30 })
  eq('a missing shape is a no-op', (() => { M.translateShape(doc, null, 1, 1); return true })(), true)
})

group('scale is signed and mirrors only when the handle crosses', () => {
  const doc = M.newDrawing()
  const geo = M.addShape(doc, 'geo', { x: 10, y: 20, w: 100, h: 50 })
  M.scaleShape(doc, geo, { x: 0, y: 0 }, 2, 3)
  eq('ordinary scale changes position', { x: geo.x, y: geo.y }, { x: 20, y: 60 })
  eq('ordinary scale changes size', { w: geo.w, h: geo.h }, { w: 200, h: 150 })
  M.scaleShape(doc, geo, { x: 0, y: 0 }, -1, 1)
  eq('a negative x scale mirrors the box', { x: geo.x, w: geo.w }, { x: -220, w: 200 })
  eq('the y axis is untouched', { y: geo.y, h: geo.h }, { y: 60, h: 150 })
  const draw = M.addShape(doc, 'draw', { points: [{ x: 0, y: 0 }, { x: 10, y: 20 }] })
  M.scaleShape(doc, draw, { x: 0, y: 0 }, 2, 0.5)
  eq('freehand points scale', draw.points[1], { x: 20, y: 10 })
  const line = M.addShape(doc, 'line', { linePoints: [{ id: 'a', index: 0, x: 0, y: 0 }, { id: 'b', index: 1, x: 10, y: 20 }] })
  M.scaleShape(doc, line, { x: 0, y: 0 }, 3, 3)
  eq('line points scale', line.linePoints[1], { id: 'b', index: 1, x: 30, y: 60 })
  const arrow = M.addShape(doc, 'arrow', { x: 10, y: 10 })
  M.scaleShape(doc, arrow, { x: 0, y: 0 }, 2, 2)
  eq('arrow endpoints scale', [arrow.start, arrow.end], [{ x: 20, y: 20 }, { x: 220, y: 20 }])
})

group('setShapeRect moves every geometry kind to the requested box', () => {
  const doc = M.newDrawing()
  const draw = M.addShape(doc, 'draw', { x: 0, y: 0, w: 10, h: 10, points: [{ x: 0, y: 0 }, { x: 10, y: 10 }] })
  M.setShapeRect(doc, draw, 20, 30, 40, 40)
  eq('draw origin moves', { x: draw.x, y: draw.y }, { x: 20, y: 30 })
  eq('draw size is written', { w: draw.w, h: draw.h }, { w: 40, h: 40 })
  eq('draw points scale from the old origin', draw.points[1], { x: 60, y: 70 })
  const line = M.addShape(doc, 'line', { x: 0, y: 0, w: 100, h: 100, linePoints: [{ id: 'a', index: 0, x: 0, y: 0 }, { id: 'b', index: 1, x: 100, y: 100 }] })
  M.setShapeRect(doc, line, 100, 100, 20, 20)
  eq('line vertices follow the box', line.linePoints[1], { id: 'b', index: 1, x: 120, y: 120 })
  const arrow = M.addShape(doc, 'arrow', { x: 10, y: 10 })
  M.setShapeRect(doc, arrow, 0, 0, 200, 100)
  eq('arrow start follows the box', arrow.start, { x: 0, y: 0 })
  eq('arrow end follows the scale', arrow.end, { x: 200, y: 0 })
})

group('align handles all six edges and centres', () => {
  const modes = {
    left: 'x', center: 'center', right: 'right',
    top: 'y', middle: 'middle', bottom: 'bottom'
  }
  for (const [mode, axis] of Object.entries(modes)) {
    const doc = M.newDrawing()
    const a = M.addShape(doc, 'geo', { x: 0, y: 0, w: 100, h: 100 })
    const b = M.addShape(doc, 'geo', { x: 50, y: 60, w: 20, h: 20 })
    M.alignShapes(doc, [a.id, b.id], mode)
    const bounds = M.selectionBounds(doc, [a.id, b.id])
    const sb = M.shapeBounds(doc, b)
    const value = axis === 'x' ? sb.x : axis === 'y' ? sb.y
      : axis === 'center' ? sb.x + sb.w / 2
        : axis === 'middle' ? sb.y + sb.h / 2
          : axis === 'right' ? sb.x + sb.w : sb.y + sb.h
    const want = axis === 'x' ? bounds.x : axis === 'y' ? bounds.y
      : axis === 'center' ? bounds.x + bounds.w / 2
        : axis === 'middle' ? bounds.y + bounds.h / 2
          : axis === 'right' ? bounds.x + bounds.w : bounds.y + bounds.h
    eq(`${mode}: the child edge lands on the group edge`, value, want)
  }
  eq('one shape cannot align', M.alignShapes(M.newDrawing(), ['missing'], 'left'), false)
})

group('distribution equalises gaps on both axes', () => {
  const doc = M.newDrawing()
  const a = M.addShape(doc, 'geo', { x: 0, y: 0, w: 10, h: 10 })
  const b = M.addShape(doc, 'geo', { x: 50, y: 20, w: 20, h: 10 })
  const c = M.addShape(doc, 'geo', { x: 100, y: 80, w: 10, h: 10 })
  M.distributeShapes(doc, [a.id, b.id, c.id], 'x')
  eq('the first box stays put', a.x, 0)
  eq('the middle box lands on the equal gap', b.x, 45)
  eq('the last box stays put', c.x, 100)
  M.distributeShapes(doc, [a.id, b.id, c.id], 'y')
  eq('the y sort uses the current positions', [a.y, b.y, c.y], [0, 40, 80])
  eq('two shapes cannot distribute', M.distributeShapes(doc, [a.id, b.id], 'x'), false)
})

group('reorder and duplicate preserve the sibling contract', () => {
  const doc = M.newDrawing()
  const a = M.addShape(doc, 'geo', { x: 0 })
  const b = M.addShape(doc, 'geo', { x: 50 })
  M.reorderShapes(doc, [a.id], true)
  is('bring to front moves the shape above its siblings', a.index, i => i > b.index)
  M.reorderShapes(doc, [a.id], false)
  is('send to back moves it below', a.index, i => i < b.index)
  const copies = M.duplicateShapes(doc, [a.id, b.id], 5, 5)
  eq('two copies are created', copies.length, 2)
  eq('copies have fresh ids', copies.includes(a.id) || copies.includes(b.id), false)
  eq('copies are offset', doc.shapes[copies[0]].x, a.x + 5)
  eq('the originals are unchanged', a.x, 0)
  const frame = M.addShape(doc, 'frame', { x: 300, y: 300, w: 100, h: 100 })
  const kid = M.addShape(doc, 'geo', { parent: frame.id, x: 320, y: 320, w: 10, h: 10 })
  const frameCopies = M.duplicateShapes(doc, [frame.id], 10, 10)
  eq('a duplicated frame is a new frame', M.shapeById(doc, frameCopies[0]).type, 'frame')
  const copiedKid = Object.values(doc.shapes).find(s => s.parent === frameCopies[0])
  is('its child follows into the copied parent', copiedKid, s => s !== undefined && s.id !== kid.id)
  eq('the original child stays with the original frame', M.shapeById(doc, kid.id).parent, frame.id)
  const container = M.addShape(doc, 'group', { parent: frame.id })
  const grandchild = M.addShape(doc, 'geo', { parent: container.id, x: 340, y: 340 })
  const nestedCopies = M.duplicateShapes(doc, [frame.id, grandchild.id], 12, 12)
  eq('a selected descendant is duplicated only with its parent tree', nestedCopies.length, 4)
  const copyGroup = M.childrenOf(doc, nestedCopies[0]).find(s => s.type === 'group')
  const copyGrandchild = M.childrenOf(doc, copyGroup.id)[0]
  eq('the grandchild preserves its copied parent and offset', copyGrandchild.x, grandchild.x + 12)
  eq('the duplicated tree is one selection root', M.rootShapeIds(doc, nestedCopies), [nestedCopies[0]])
})

group('grouping and removal cascade', () => {
  const doc = M.newDrawing()
  const a = M.addShape(doc, 'geo')
  eq('one shape cannot group', M.groupShapes(doc, [a.id]), null)
  const b = M.addShape(doc, 'geo')
  const group = M.groupShapes(doc, [a.id, b.id])
  eq('the group appears', group.type, 'group')
  eq('children point at the group', [a.parent, b.parent], [group.id, group.id])
  M.removeShape(doc, group.id)
  eq('removing a group removes descendants', [M.shapeById(doc, a.id), M.shapeById(doc, b.id)], [null, null])
  eq('removing a missing shape is false', M.removeShape(doc, 'missing'), false)
  const c = M.addShape(doc, 'geo')
  const d = M.addShape(doc, 'geo')
  M.removeShapes(doc, [c.id, d.id])
  eq('removeShapes removes both', [M.shapeById(doc, c.id), M.shapeById(doc, d.id)], [null, null])
})

section('arrows and bindings')
group('anchors are normalized and clamped, and rotate with the target', () => {
  const doc = M.newDrawing()
  const target = M.addShape(doc, 'geo', { x: 100, y: 100, w: 100, h: 100 })
  eq('the centre becomes the centre anchor', M.normalizedAnchor(target, { x: 150, y: 150 }), { x: 0.5, y: 0.5 })
  eq('the top-left is the zero anchor', M.normalizedAnchor(target, { x: 100, y: 100 }), { x: 0, y: 0 })
  eq('outside points clamp to one', M.normalizedAnchor(target, { x: 500, y: 500 }), { x: 1, y: 1 })
  eq('the anchor maps back to a world point', M.anchorPoint(target, { x: 0.5, y: 0.5 }), { x: 150, y: 150 })
  target.rotation = Math.PI / 2
  const anchor = { x: 0.5, y: 0 }
  const point = M.anchorPoint(target, anchor)
  const normalized = M.normalizedAnchor(target, point)
  approx('a rotated anchor still round-trips', normalized.x, anchor.x)
  approx('on the other axis too', normalized.y, anchor.y)
})

group('binding gives one relationship per terminal', () => {
  const doc = M.newDrawing()
  const target = M.addShape(doc, 'geo', { x: 100, y: 100, w: 100, h: 100 })
  const other = M.addShape(doc, 'geo', { x: 300, y: 100, w: 100, h: 100 })
  const arrow = M.addShape(doc, 'arrow', { x: 0, y: 0 })
  const first = M.bindArrow(doc, arrow.id, 'end', target.id, { x: 150, y: 150 })
  eq('the binding starts at the target anchor', arrow.end, { x: 150, y: 150 })
  const replacement = M.bindArrow(doc, arrow.id, 'end', other.id, { x: 350, y: 150 })
  eq('a second end binding replaces the first', Object.keys(doc.bindings).length, 1)
  eq('the new relationship wins', M.bindingFor(doc, arrow.id, 'end').to, other.id)
  eq('the old binding is gone', doc.bindings[first.id], undefined)
  eq('the replacement is addressable', M.bindingTargets(doc, arrow), [other.id])
  eq('the wrong arrow type is refused', M.bindArrow(doc, target.id, 'end', other.id, { x: 300, y: 300 }), null)
  eq('a target cannot bind to itself', M.bindArrow(doc, arrow.id, 'end', arrow.id, { x: 0, y: 0 }), null)
  eq('an unknown target is refused', M.bindArrow(doc, arrow.id, 'end', 'missing', { x: 0, y: 0 }), null)
  eq('unbinding removes the relationship', M.unbindArrow(doc, arrow.id, 'end'), true)
  eq('a second unbind is false', M.unbindArrow(doc, arrow.id, 'end'), false)
  eq('no targets remain', M.bindingTargets(doc, arrow), [])
})

group('arrow geometry supports arcs and elbows', () => {
  const doc = M.newDrawing()
  const arrow = M.addShape(doc, 'arrow', { x: 0, y: 0 })
  arrow.end = { x: 100, y: 0 }
  arrow.bend = 0.5
  const arc = M.arrowGeometry(doc, arrow)
  eq('an arc has a control point', { x: arc.control.x, y: arc.control.y }, { x: 50, y: 50 })
  eq('the label starts at the middle', arc.label, { x: 50, y: 25 })
  arrow.kind = 'elbow'
  const elbow = M.arrowGeometry(doc, arrow)
  eq('a horizontal elbow has four points', elbow.points.length, 4)
  eq('its middle runs across x first', elbow.points[1].y, 0)
  arrow.end = { x: 0, y: 100 }
  const vertical = M.elbowPoints(arrow.start, arrow.end, 0.5)
  eq('a vertical elbow splits on y', vertical[1], { x: 0, y: 50 })
  eq('elbow mid is clamped near the endpoints', M.elbowPoints({ x: 0, y: 0 }, { x: 10, y: 0 }, 99)[1].x, 9.5)
})

group('sampling returns usable endpoints and interpolates', () => {
  eq('quadratic at zero is the start', M.quadraticPoint({ x: 0, y: 0 }, { x: 5, y: 10 }, { x: 10, y: 0 }, 0), { x: 0, y: 0 })
  eq('quadratic at one is the end', M.quadraticPoint({ x: 0, y: 0 }, { x: 5, y: 10 }, { x: 10, y: 0 }, 1), { x: 10, y: 0 })
  eq('a single point polyline stays put', M.polylinePoint([{ x: 4, y: 5 }], 0.7), { x: 4, y: 5 })
  eq('a polyline midpoint splits by length', M.polylinePoint([{ x: 0, y: 0 }, { x: 10, y: 0 }, { x: 10, y: 10 }], 0.5), { x: 10, y: 0 })
  const arrow = { start: { x: 0, y: 0 }, end: { x: 100, y: 0 }, kind: 'arc', bend: 0 }
  eq('arc sampling has steps plus one samples', M.arrowSample(arrow, 4).length, 5)
  eq('the first sample is the start', M.arrowSample(arrow, 4)[0], { x: 0, y: 0 })
  eq('the last sample is the end', M.arrowSample(arrow, 4)[4], { x: 100, y: 0 })
  const elbow = { start: { x: 0, y: 0 }, end: { x: 100, y: 20 }, kind: 'elbow' }
  eq('elbow sampling returns its four corners', M.arrowSample(elbow, 20).length, 4)
})

section('text and rich source')
group('rich parsing keeps unpaired markup literal', () => {
  eq('null is one empty line', M.textLines(null), [''])
  eq('newlines split lines', M.textLines('a\nb'), ['a', 'b'])
  eq('unpaired stars stay stars', M.richPlainText('2 * 3'), '2 * 3')
  eq('escaped markers stay literal', M.richPlainText('\\*literal\\*'), '*literal*')
  eq('bold and italic and underline parse', M.richLines('**b** *i* __u__')[0].map(r => [r.text, r.bold, r.italic, r.underline]), [
    ['b', true, false, false], [' ', false, false, false],
    ['i', false, true, false], [' ', false, false, false],
    ['u', false, false, true]
  ])
  eq('nested bold and italic parse as overlapping runs', M.richLines('**a *b* c**')[0].map(r => [r.text, r.bold, r.italic]), [
    ['a ', true, false], ['b', true, true], [' c', true, false]
  ])
  eq('empty lines produce no runs', M.richLines('')[0], [])
  eq('multiline rich text keeps line breaks in the plain projection', M.richPlainText('**a**\n*b*'), 'a\nb')
})

group('toggling rich markers is reversible, including blank lines', () => {
  eq('a single line wraps', M.toggleRichMark('one', '**'), '**one**')
  eq('wrapping twice restores the source', M.toggleRichMark(M.toggleRichMark('one', '**'), '**'), 'one')
  eq('multiple lines wrap independently', M.toggleRichMark('a\nb', '*'), '*a*\n*b*')
  eq('blank lines are preserved', M.toggleRichMark('a\n\nb', '__'), '__a__\n\n__b__')
  eq('an empty token is a no-op', M.toggleRichMark('x', ''), 'x')
  eq('bold and italic stack without eating stars', M.toggleRichMark('**x**', '*'), '***x***')
  eq('and unwrap the layer they added', M.toggleRichMark('***x***', '*'), '**x**')
})

group('text measurement is finite and box-aware', () => {
  const doc = M.newDrawing()
  const text = M.addShape(doc, 'text', { text: 'hello', font: 'mono' })
  const baseW = text.w
  M.autoSizeText(text)
  is('auto-sizing gives a positive box', text.w, w => w > 8)
  eq('the box is at least the old width for a non-empty string', text.w >= 8, true)
  text.size = 'xl'
  M.autoSizeText(text)
  is('a larger size grows the box', text.w, w => w > baseW)
  const fixed = M.addShape(doc, 'text', { autoSize: false, w: 4, h: 4, text: 'hello' })
  M.autoSizeText(fixed)
  is('fixed text also re-hugs its glyphs', fixed.w, w => w > 4)
  is('and grows its height to the line box', fixed.h, h => h > 4)
  const note = M.addShape(doc, 'note', { w: 1, h: 1, text: 'x' })
  M.autoSizeText(note)
  eq('a note is not auto-sized', { w: note.w, h: note.h }, { w: 1, h: 1 })
  const plain = M.addShape(doc, 'text', { text: 'hello', autoSize: true })
  M.autoSizeText(plain)
  const bold = M.addShape(doc, 'text', { text: '**hello**', autoSize: true })
  M.autoSizeText(bold)
  is('bold text is at least as wide as plain text', bold.w, w => w >= plain.w)
  eq('font scale is clamped upward', M.textFontSize({ size: 'm', fontScale: 99 }), 440)
  eq('font scale is clamped downward', M.textFontSize({ size: 'm', fontScale: -1 }), 1.1)
  eq('missing font scale defaults to one', M.textFontSize({ size: 's' }), 14)
  eq('a default frame title is 13px', M.frameTitleSize({ w: 480 }), 13)
  eq('a doubled frame doubles its title', M.frameTitleSize({ w: 960 }), 26)
  eq('small frames keep a legible floor', M.frameTitleSize({ w: 40 }), 9)
  eq('arbitrary widths round to a canvas-safe integer', M.frameTitleSize({ w: 500 }), 14)
  eq('huge frames cap the title', M.frameTitleSize({ w: 10000 }), 64)
  eq('missing geometry uses the default frame', M.frameTitleSize({}), 13)
  const title = M.frameTitleMetrics({ w: 480 })
  eq('the default title size is shared with paint', title.size, 13)
  eq('its baseline lift is shared too', title.lift, 6)
  eq('and the popup clears the whole glyph box', title.top, 19)
})

group('setText updates text and respects measured or automatic boxes', () => {
  const doc = M.newDrawing()
  const text = M.addShape(doc, 'text', { text: 'a', w: 50, h: 50, autoSize: false })
  eq('setText rejects a missing shape', M.setText(doc, 'missing', 'x'), false)
  eq('setText writes source', M.setText(doc, text.id, '**hello**'), true)
  eq('the source is literal', text.text, '**hello**')
  M.setText(doc, text.id, 'measured', { w: 1, h: 2 })
  eq('a measured box is floored at a visible width', { w: text.w, h: text.h }, { w: 8, h: 2 })
  const auto = M.addShape(doc, 'text', { text: '', autoSize: true })
  M.setText(doc, auto.id, 'hello')
  is('auto text re-hugs the source', auto.w, w => w > 8)
  const note = M.addShape(doc, 'note', { text: '', w: 200, h: 200 })
  M.setText(doc, note.id, 'note')
  eq('a note keeps its box', { w: note.w, h: note.h }, { w: 200, h: 200 })
  eq('null becomes an empty source', M.setText(doc, note.id, null), true)
  eq('and the text is empty', note.text, '')
})

section('view transforms, colors and paint')
group('screen and world transforms are inverses', () => {
  const view = { width: 800, height: 600, camX: 20, camY: -10, zoom: 2 }
  eq('world to screen', M.worldToScreen(view, 30, 40), { x: 420, y: 400 })
  eq('screen to world', M.screenToWorld(view, 420, 400), { x: 30, y: 40 })
  const p = M.screenToWorld(view, 123, 456)
  eq('an arbitrary point round-trips', M.worldToScreen(view, p.x, p.y), { x: 123, y: 456 })
  eq('a missing view defaults to one-to-one', M.screenToWorld({}, 0, 0), { x: -0.5, y: -0.5 })
  eq('view transform centre', M.viewTransform({ width: 100, height: 80, camX: 10, camY: 20, zoom: 2 }), { zoom: 2, ox: 30, oy: 0 })
})

group('swatches and fill modes', () => {
  eq('a named swatch wins', M.shapeSwatch(light, 'red'), light.swatches.red)
  eq('an unknown name falls back to black', M.shapeSwatch(light, 'unknown'), light.swatches.black)
  eq('a custom hex uses the custom swatch', M.shapeSwatch(dark, '#112233').solid, '#112233')
  eq('stroke colour is the swatch solid', M.strokeColor({ color: 'blue' }, light), light.swatches.blue.solid)
  const s = { color: 'red' }
  eq('none is transparent', M.fillColor(s, light), 'transparent')
  eq('semi uses the swatch semi', M.fillColor({ color: 'red', fill: 'semi' }, light), light.swatches.red.semi)
  eq('solid uses the swatch solid', M.fillColor({ color: 'red', fill: 'solid' }, light), light.swatches.red.solid)
  eq('pattern uses the swatch pattern', M.fillColor({ color: 'red', fill: 'pattern' }, light), light.swatches.red.pattern)
  eq('fill uses the swatch fill', M.fillColor({ color: 'red', fill: 'fill' }, light), light.swatches.red.fill)
  eq('isHexColor accepts a six-digit value', M.isHexColor('#a1b2c3'), true)
  eq('isHexColor rejects a named value', M.isHexColor('red'), false)
  const url = M.patternUrl('#ff0000')
  eq('pattern URLs are cached', M.patternUrl('#ff0000'), url)
  contains('the pattern is an SVG data URL', url, 'data:image/svg+xml')
  contains('the pattern encodes its color', url, 'ff0000')
  eq('the hatch follows the short edge', M.patternTile(120, 80), 7)
  eq('a tiny shape keeps a legible floor', M.patternTile(10, 10), 6)
  eq('a huge shape caps the tile', M.patternTile(2000, 1200), 36)
  ne('different tiles are separate patterns', M.patternUrl('#ff0000', 6), M.patternUrl('#ff0000', 24))
  const decode = u => decodeURIComponent(u.slice(u.indexOf(',') + 1))
  contains('the small tile is six units wide', decode(M.patternUrl('#ff0000', 6)), "width='6'")
  contains('the hatch stroke scales with the tile', decode(M.patternUrl('#ff0000', 6)), "stroke-width='0.80'")
})

group('a recording 2D context proves paint reads the model', () => {
  function fakeCtx() {
    const calls = []
    const ctx = {
      calls,
      globalAlpha: 1,
      font: '',
      fillStyle: '',
      strokeStyle: '',
      lineWidth: 0,
      lineCap: '',
      lineJoin: '',
      textAlign: '',
      textBaseline: '',
      shadowColor: '',
      shadowBlur: 0,
      shadowOffsetY: 0,
      measureText(text) { calls.push(['measureText', text]); return { width: String(text).length * 8 } },
      save() { calls.push(['save']); return this },
      restore() { calls.push(['restore']); return this },
      setTransform() { calls.push(['setTransform']); return this },
      clearRect() { calls.push(['clearRect']); return this },
      fillRect() { calls.push(['fillRect']); return this },
      strokeRect() { calls.push(['strokeRect']); return this },
      beginPath() { calls.push(['beginPath']); return this },
      closePath() { calls.push(['closePath']); return this },
      moveTo() { calls.push(['moveTo']); return this },
      lineTo() { calls.push(['lineTo']); return this },
      quadraticCurveTo() { calls.push(['quadraticCurveTo']); return this },
      bezierCurveTo() { calls.push(['bezierCurveTo']); return this },
      arc() { calls.push(['arc']); return this },
      rect() { calls.push(['rect']); return this },
      fill() { calls.push(['fill']); return this },
      stroke() { calls.push(['stroke']); return this },
      clip() { calls.push(['clip']); return this },
      translate() { calls.push(['translate']); return this },
      rotate() { calls.push(['rotate']); return this },
      scale() { calls.push(['scale']); return this },
      fillText(text) { calls.push(['fillText', text]); return this },
      drawImage() { calls.push(['drawImage']); return this },
      setLineDash(arr) { calls.push(['setLineDash', arr]); return this },
      createPattern() { return { pattern: true } }
    }
    return ctx
  }
  const doc = M.newDrawing()
  const geo = M.addShape(doc, 'geo', { x: 10, y: 10, w: 100, h: 50, text: 'inside', fill: 'semi' })
  geo.rotation = 0.2
  geo.flipX = true
  const draw = M.addShape(doc, 'draw', { points: [{ x: 0, y: 0 }, { x: 20, y: 10 }, { x: 40, y: 20 }] })
  const line = M.addShape(doc, 'line', { linePoints: [{ id: 'a', index: 0, x: 0, y: 0 }, { id: 'b', index: 1, x: 10, y: 10 }] })
  const arrow = M.addShape(doc, 'arrow', { x: 20, y: 20 })
  arrow.headEnd = 'triangle'
  arrow.text = 'go'
  const text = M.addShape(doc, 'text', { x: 0, y: 0, w: 80, h: 40, text: 'hello', autoSize: true })
  const note = M.addShape(doc, 'note', { x: 300, y: 300, text: 'note' })
  const frame = M.addShape(doc, 'frame', { x: 400, y: 0, w: 100, h: 100 })
  M.addShape(doc, 'geo', { parent: frame.id, x: 420, y: 20, w: 20, h: 20 })
  const image = M.addShape(doc, 'image', { x: 600, y: 0, w: 100, h: 100, altText: 'pic' })
  doc.assets.image = { id: 'image', type: 'image', src: 'file:///pic.png', w: 100, h: 100 }
  image.assetId = 'image'
  const ctx = fakeCtx()
  const view = { width: 800, height: 600, camX: 0, camY: 0, zoom: 1 }
  const snapshot = M.savedText(doc)
  M.paint(ctx, doc, doc.currentPage, view, light, {
    drawFamily: 'Patrick Hand',
    imageLoaded: src => src === 'file:///pic.png',
    loadImage: () => {}
  })
  is('paint recorded drawing commands', ctx.calls.length, n => n > 30)
  contains('paint filled the page background', ctx.calls.map(c => c[0]), 'fillRect')
  is('paint drew the image', ctx.calls, calls => calls.some(c => c[0] === 'drawImage'))
  is('paint measured text', ctx.calls, calls => calls.some(c => c[0] === 'measureText'))
  eq('painting leaves the document and its text bounds unchanged', M.savedText(doc), snapshot)
  const selected = fakeCtx()
  M.paint(selected, doc, doc.currentPage, view, light, {
    ids: [text.id],
    imageLoaded: () => true
  })
  eq('selection export paints only the requested text', selected.calls.filter(c => c[0] === 'fillText'), [['fillText', 'hello']])
  is('selection export skips unselected images inside the page', selected.calls,
    calls => !calls.some(c => c[0] === 'drawImage'))
  const missing = fakeCtx()
  M.paintShape(missing, doc, image, light, 'Patrick Hand', {})
  contains('an unloaded image draws its alt text', missing.calls.filter(c => c[0] === 'fillText').map(c => c[1]), 'pic')
})

group('paint suppression and panel hooks', () => {
  const doc = M.newDrawing()
  const text = M.addShape(doc, 'text', { x: 0, y: 0, w: 100, h: 30, text: 'hello' })
  const ctx = {
    globalAlpha: 1, font: '', fillStyle: '', strokeStyle: '', lineWidth: 0,
    lineCap: '', lineJoin: '', textAlign: '', textBaseline: '', shadowColor: '', shadowBlur: 0, shadowOffsetY: 0,
    save() {}, restore() {}, translate() {}, rotate() {}, scale() {},
    measureText(t) { return { width: String(t).length * 8 } }, fillText() {},
    beginPath() {}, closePath() {}, moveTo() {}, lineTo() {}, quadraticCurveTo() {},
    bezierCurveTo() {}, arc() {}, rect() {}, fill() {}, stroke() {}, clip() {}
  }
  M.paintShape(ctx, doc, text, light, 'Patrick Hand', { editingId: text.id })
  eq('editing text is not painted twice', text.w, 100)
  const geo = M.addShape(doc, 'geo', { x: 0, y: 0, w: 100, h: 100, fill: 'pattern', text: 'label' })
  let patternAsked = 0
  let patternTileArg = -1
  const patternCtx = {
    globalAlpha: 1, font: '', fillStyle: '', strokeStyle: '', lineWidth: 0,
    lineCap: '', lineJoin: '', textAlign: '', textBaseline: '', shadowColor: '', shadowBlur: 0, shadowOffsetY: 0,
    save() {}, restore() {}, translate() {}, rotate() {}, scale() {},
    measureText(t) { return { width: String(t).length * 8 } }, fillText() {},
    beginPath() {}, closePath() {}, moveTo() {}, lineTo() {}, quadraticCurveTo() {},
    bezierCurveTo() {}, arc() {}, rect() {}, fill() {}, stroke() {}, clip() {}, setLineDash() {}
  }
  M.paintShape(patternCtx, doc, geo, light, 'Patrick Hand', {
    patternFor: (hex, tile) => { patternAsked++; patternTileArg = tile; return { pattern: true } }
  })
  eq('a pattern fill asks the host for a pattern', patternAsked > 0, true)
  eq('the fill asks for the shape-scaled tile', patternTileArg, M.patternTile(geo.w, geo.h))
  eq('the shape has a label to paint', geo.text, 'label')
})

group('a curved line still reaches its last vertex', () => {
  const doc = M.newDrawing()
  const line = M.addShape(doc, 'line', {
    linePoints: [{ id: 'a', index: 0, x: 0, y: 0 }, { id: 'b', index: 1, x: 100, y: 50 }]
  })
  line.spline = 'cubic'
  const canvasCalls = []
  const ctx = {
    globalAlpha: 1, font: '', fillStyle: '', strokeStyle: '', lineWidth: 0,
    lineCap: '', lineJoin: '', textAlign: '', textBaseline: '', shadowColor: '', shadowBlur: 0, shadowOffsetY: 0,
    save() {}, restore() {}, translate() {}, rotate() {}, scale() {},
    measureText(t) { return { width: String(t).length * 8 } }, fillText() {},
    beginPath() {}, closePath() {},
    moveTo(x, y) { canvasCalls.push(['moveTo', x, y]) },
    lineTo(x, y) { canvasCalls.push(['lineTo', x, y]) },
    quadraticCurveTo() { canvasCalls.push(['quadraticCurveTo']) },
    bezierCurveTo() {}, arc() {}, rect() {}, fill() {}, stroke() {}, clip() {}, setLineDash() {}
  }
  M.paintShape(ctx, doc, line, light, 'Patrick Hand', {})
  is('a two-point cubic line draws a segment to the last point', canvasCalls,
    calls => calls.some(c => c[0] === 'lineTo' && c[1] === 100 && c[2] === 50))
  const svg = M.toSvg(doc, doc.currentPage, [], light, { padding: 0 })
  contains('the SVG closes the same curve', svg, 'd="M 0 0 L 100 50"')
})

group('image crop geometry clamps and falls back to the full image', () => {
  eq('no crop is full', M.imageCropBox({ crop: null }, 400, 200), { x: 0, y: 0, w: 400, h: 200, full: true })
  const crop = M.imageCropBox({ crop: { topLeft: { x: 0.25, y: 0.5 }, bottomRight: { x: 0.75, y: 1 } } }, 400, 200)
  eq('a crop maps fractions to source pixels', crop, { x: 100, y: 100, w: 200, h: 100, full: false })
  const inverted = M.imageCropBox({ crop: { topLeft: { x: 0.75, y: 0.8 }, bottomRight: { x: 0.25, y: 0.2 } } }, 100, 100)
  eq('an inverted crop starts at the normalized top-left', { x: inverted.x, y: inverted.y }, { x: 25, y: 20 })
  approx('an inverted crop has a normalized width', inverted.w, 50)
  approx('an inverted crop has a normalized height', inverted.h, 60)
  eq('an inverted crop is not full', inverted.full, false)
  eq('a degenerate crop becomes full', M.imageCropBox({ crop: { topLeft: { x: 0.2, y: 0.2 }, bottomRight: { x: 0.2, y: 0.8 } } }, 100, 100), { x: 0, y: 0, w: 100, h: 100, full: true })
  eq('a full crop is marked full', M.imageCropBox({ crop: { topLeft: { x: 0, y: 0 }, bottomRight: { x: 1, y: 1 } } }, 100, 100).full, true)
})

section('SVG export')
group('the SVG shell carries bounds, background and selection', () => {
  const doc = M.newDrawing()
  const a = M.addShape(doc, 'geo', { x: 10, y: 20, w: 100, h: 50 })
  const b = M.addShape(doc, 'geo', { x: 300, y: 400, w: 10, h: 10 })
  const empty = M.toSvg(M.newDrawing(), M.newDrawing().currentPage, [], light, { padding: 0 })
  contains('an empty page gets a default canvas', empty, 'viewBox="0 0 800 600"')
  contains('the background is painted by default', empty, 'fill="' + light.background + '"')
  const noBackground = M.toSvg(doc, doc.currentPage, [], light, { background: false })
  notContains('background can be disabled', noBackground, '<rect x="' + doc.pages[0].camera.x)
  const all = M.toSvg(doc, doc.currentPage, [], light, { padding: 10 })
  contains('all content determines the viewBox', all, 'viewBox="0 10 320 410"')
  const selected = M.toSvg(doc, doc.currentPage, [a.id], light, { padding: 0 })
  contains('a selection export uses only its bounds', selected, 'viewBox="10 20 100 50"')
  notContains('the unselected shape is absent', selected, 'x="300"')
  eq('selection export draws one path', (selected.match(/<path/g) || []).length, 1)
  contains('the selected shape id is not leaked into the file', all, '<path')
  eq('the document id is not exported as data', all.includes(a.id), false)
})

group('frame title glyphs are hit targets above the frame box', () => {
  const doc = M.newDrawing()
  const frame = M.addShape(doc, 'frame', { x: 200, y: 200, w: 480, h: 300, name: 'Frame' })
  const title = M.frameTitleBounds(frame)
  eq('the title box starts above the frame', title.y, 181)
  eq('the title is narrower than the frame', title.w < frame.w, true)
  eq('a point on the title hits the frame', M.hitTest(doc, doc.currentPage, { x: 210, y: 190 }, 0), frame.id)
  eq('a point past the title does not', M.hitTest(doc, doc.currentPage, { x: 210 + title.w + 20, y: 190 }, 0), null)
  eq('the frame body still hits', M.hitTest(doc, doc.currentPage, { x: 300, y: 300 }, 0), frame.id)
})

group('export bounds keep scaled frame titles inside the image', () => {
  const doc = M.newDrawing()
  const frame = M.addShape(doc, 'frame', { x: 0, y: 0, w: 960, h: 300, name: 'Frame' })
  const b = M.exportBounds(doc, doc.currentPage, [])
  eq('the title rises above the frame bounds', b.y, -38)
  eq('and adds its height to the export', b.h, 338)
  eq('the width still covers the frame', b.w, 960)
  const svg = M.toSvg(doc, doc.currentPage, [], light, { padding: 0 })
  contains('the SVG viewBox starts above the title', svg, 'viewBox="0 -38 960 338"')
  const selected = M.exportBounds(doc, doc.currentPage, [frame.id])
  eq('a selected frame carries its title too', selected.y, -38)
})

group('SVG serializes every shape kind and every stroke', () => {
  const doc = M.newDrawing()
  const note = M.addShape(doc, 'note', { x: 0, y: 0, w: 100, h: 100, text: 'a & b < c' })
  const frame = M.addShape(doc, 'frame', { x: 200, y: 0, w: 100, h: 100, name: 'F < 1' })
  M.addShape(doc, 'geo', { parent: frame.id, x: 210, y: 10, w: 10, h: 10 })
  const draw = M.addShape(doc, 'draw', { points: [{ x: 0, y: 200 }, { x: 20, y: 220 }, { x: 40, y: 200 }] })
  const hi = M.addShape(doc, 'highlight', { points: [{ x: 50, y: 200 }, { x: 80, y: 210 }] })
  const line = M.addShape(doc, 'line', { linePoints: [{ id: 'a', index: 0, x: 0, y: 300 }, { id: 'b', index: 1, x: 100, y: 350 }] })
  const arrow = M.addShape(doc, 'arrow', { x: 0, y: 400 })
  arrow.headStart = 'dot'
  arrow.headEnd = 'diamond'
  arrow.kind = 'elbow'
  arrow.text = 'go'
  const text = M.addShape(doc, 'text', { x: 300, y: 300, w: 100, h: 40, text: '**bold**' })
  const image = M.addShape(doc, 'image', { x: 400, y: 300, w: 100, h: 100 })
  doc.assets.p = { id: 'p', type: 'image', src: 'file:///p.png', w: 400, h: 200 }
  image.assetId = 'p'
  image.crop = { topLeft: { x: 0.25, y: 0.25 }, bottomRight: { x: 0.75, y: 0.75 } }
  const svg = M.toSvg(doc, doc.currentPage, [], light, { padding: 0 })
  contains('a note is a rounded rect', svg, '<rect x="0" y="0" width="100" height="100" rx="8"')
  contains('note text is escaped', svg, 'a &amp; b &lt; c')
  contains('frame labels are escaped', svg, 'F &lt; 1')
  contains('a frame title carries its scaled size', svg, 'font-size="9"')
  contains('a frame clip is emitted', svg, '<clipPath id="clip1">')
  contains('frame children are clipped', svg, 'clip-path="url(#clip1)"')
  contains('draw is a path', svg, 'stroke-linecap="round"')
  contains('highlight is translucent', svg, 'stroke-opacity="0.35"')
  contains('line vertices produce a path', svg, 'M 0 300 L 100 350')
  contains('a dot arrowhead is a circle', svg, '<circle')
  contains('a diamond arrowhead is a path', svg, 'L -')
  contains('the arrow label is rendered', svg, '>go</tspan>')
  contains('bold text becomes a span', svg, 'font-weight="700"')
  contains('a cropped image is a nested SVG', svg, '<svg x="400" y="300" width="100" height="100" viewBox="100 50 200 100"')
  contains('the source image is referenced', svg, 'href="file:///p.png"')
  const dashedDoc = M.newDrawing()
  const dashedShape = M.addShape(dashedDoc, 'geo', { x: 0, y: 0, w: 10, h: 10 })
  dashedShape.dash = 'dashed'
  contains('dashed strokes serialize', M.toSvg(dashedDoc, dashedDoc.currentPage, [], light), 'stroke-dasharray=')
})

group('every geo kind has an SVG path', () => {
  for (const geo of T.geos) {
    const doc = M.newDrawing()
    const s = M.addShape(doc, 'geo', { geo, x: 0, y: 0, w: 100, h: 100 })
    const svg = M.toSvg(doc, doc.currentPage, [], light, { padding: 0 })
    contains(`${geo}: has a path`, svg, '<path')
    eq(`${geo}: the authored geo is not in the SVG`, svg.includes('data-geo'), false)
    eq(`${geo}: width is preserved`, M.shapeById(doc, s.id).geo, geo)
  }
})

group('SVG closes every element and emits no NaN', () => {
  const doc = M.newDrawing()
  M.addShape(doc, 'geo', { x: 0, y: 0, w: 100, h: 100 })
  const svg = M.toSvg(doc, doc.currentPage, [], dark, { padding: 5 })
  match('the document is well-formed enough to parse', svg, /^<\?xml[\s\S]*<svg[\s\S]*<\/svg>\n$/)
  notContains('no NaN is emitted', svg, 'NaN')
  contains('the dark page color is used', svg, dark.background)
})

section('minimap projection')
group('the projection is centred and finite for empty and full pages', () => {
  const empty = M.minimapProjection(M.newDrawing(), M.newDrawing().currentPage, 240, 120, 8)
  eq('empty page horizontal origin', empty.x, 120)
  eq('empty page vertical origin', empty.y, 60)
  is('empty page scale is positive', empty.scale, s => s > 0 && Number.isFinite(s))
  const doc = M.newDrawing()
  M.addShape(doc, 'geo', { x: -100, y: 0, w: 200, h: 100 })
  const full = M.minimapProjection(doc, doc.currentPage, 240, 120, 8)
  eq('the full page fits inside the padding', full.scale * 200 <= 224 + 1e-9, true)
  is('the projection is finite', full.x, x => Number.isFinite(x))
  eq('a missing page falls back to the empty box', M.minimapProjection(doc, 'missing', 240, 120, 8), empty)
})

group('live canvas zoom scales the map around the camera', () => {
  const doc = M.newDrawing()
  M.addShape(doc, 'geo', { x: -100, y: 0, w: 200, h: 100 })
  const one = M.minimapProjection(doc, doc.currentPage, 240, 120, 8, 1, 0, 0)
  const two = M.minimapProjection(doc, doc.currentPage, 240, 120, 8, 2, 0, 0)
  eq('doubling the canvas zoom doubles the map scale', two.scale, one.scale * 2)
  eq('and keeps the camera at the map centre', two.x, 120)
  eq('and the same on the other axis', two.y, 60)
  const panned = M.minimapProjection(doc, doc.currentPage, 240, 120, 8, 2, 20, 10)
  eq('a panned camera moves the map under the viewport', panned.x, 120 - 20 * two.scale)
  eq('on the other axis too', panned.y, 60 - 10 * two.scale)
  const overview = M.minimapProjection(doc, doc.currentPage, 240, 120, 8, 1, 20, 10)
  const overviewBase = M.minimapProjection(doc, doc.currentPage, 240, 120, 8, 1, 0, 0)
  eq('at 100% the full page stays centred while panning', overview.x, overviewBase.x)
  eq('on the other axis too', overview.y, overviewBase.y)
})

finish()
