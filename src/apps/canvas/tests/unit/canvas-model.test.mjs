#!/usr/bin/env node
// Suite: features/apps/canvas/CanvasModel.js - the native plain-JSON document.
//
// Canvas deliberately does not read or write tldraw's `.tldr` format. These
// tests pin the replacement contract: one readable JSON object with explicit
// page-space geometry, explicit freehand points, explicit line vertices and
// explicit arrow bindings. Painting and SVG export are smoke-checked because
// they consume the same model.
import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, group, eq, is, contains, notContains, throws, finish } from '../../../../../tests/shell/lib/assert.mjs'

const SHELL = path.resolve(import.meta.dirname, '../../../../../shell')
const M = loadLib(path.join(SHELL, '../src/apps/canvas/qml/Canvas/CanvasModel.js'))
const T = loadLib(path.join(SHELL, 'common', 'image', 'CanvasTheme.js'))

suite('canvas-model', 'native Canvas JSON documents, geometry and export')

section('document defaults - explicit JSON, never a .tldr container')
group('a new document is versioned and self-describing', () => {
  const doc = M.newDrawing({ name: 'Plan' })
  eq('format marker', doc.format, 'vibranium.canvas')
  eq('format version', doc.version, 1)
  eq('document name', doc.name, 'Plan')
  eq('one initial page', doc.pages.length, 1)
  eq('current page points at it', doc.currentPage, doc.pages[0].id)
  eq('default grid', doc.gridSize, 10)
  eq('no shapes yet', Object.keys(doc.shapes).length, 0)
})

group('the serialized form is JSON and carries no encoded path', () => {
  const doc = M.newDrawing()
  doc.shapes = {}
  const geo = M.addShape(doc, 'geo', { x: 10, y: 20, w: 100, h: 50, geo: 'rectangle' })
  const text = M.stringify(doc, true)
  const raw = JSON.parse(text)
  eq('parses as ordinary JSON', raw.format, 'vibranium.canvas')
  eq('pages are an array', Array.isArray(raw.pages), true)
  eq('shapes are an array', Array.isArray(raw.shapes), true)
  eq('bindings are an array', Array.isArray(raw.bindings), true)
  eq('the shape is present', raw.shapes.length, 1)
  eq('absolute x is written', raw.shapes[0].x, 10)
  eq('absolute y is written', raw.shapes[0].y, 20)
  eq('width is written', raw.shapes[0].w, 100)
  eq('height is written', raw.shapes[0].h, 50)
  eq('geometry kind is written', raw.shapes[0].geo, 'rectangle')
  eq('the page id is written on the shape', raw.shapes[0].page, doc.currentPage)
  eq('the shape id survives', raw.shapes[0].id, geo.id)
  notContains('no tldraw container marker', text, 'tldraw')
  notContains('no .tldr extension inside the document', text, '.tldr')
})

group('the save point ignores page cameras', () => {
  const doc = M.newDrawing()
  const geo = M.addShape(doc, 'geo', { x: 10, y: 20, w: 100, h: 50 })
  const before = M.savedText(doc)
  M.cameraFor(doc, doc.currentPage).x = 400
  eq('moving the camera does not change the save point', M.savedText(doc), before)
  geo.x = 30
  eq('editing the content does change it', M.savedText(doc) === before, false)
})

group('round trip preserves pages, geometry, points and vertices', () => {
  const doc = M.newDrawing()
  const geo = M.addShape(doc, 'geo', { x: 10, y: 20, w: 100, h: 50, geo: 'ellipse' })
  const ink = M.addShape(doc, 'draw', { x: 0, y: 0, w: 50, h: 40 })
  ink.points = [
    { x: 5, y: 6, p: 0.5 },
    { x: 20, y: 12, p: 0.75 },
    { x: 31, y: 30, p: 1 }
  ]
  const line = M.addShape(doc, 'line', { x: 0, y: 0, w: 40, h: 30 })
  line.linePoints = [
    { id: 'v1', index: 0, x: 0, y: 0 },
    { id: 'v2', index: 1, x: 20, y: 15 },
    { id: 'v3', index: 2, x: 40, y: 30 }
  ]
  const page = M.addPage(doc, 'Second')
  const pageId = page.id
  M.switchPage(doc, pageId)
  const round = M.parse(M.stringify(doc, true))
  eq('current page round trips', round.currentPage, pageId)
  eq('both pages survive', round.pages.length, 2)
  eq('all shapes survive', Object.keys(round.shapes).length, 3)
  eq('geo position survives', round.shapes[geo.id].x, 10)
  eq('geo kind survives', round.shapes[geo.id].geo, 'ellipse')
  eq('freehand point count survives', round.shapes[ink.id].points.length, 3)
  eq('freehand point pressure survives', round.shapes[ink.id].points[1].p, 0.75)
  eq('line vertex count survives', round.shapes[line.id].linePoints.length, 3)
  eq('line vertex coordinates survive', round.shapes[line.id].linePoints[2].x, 40)
  eq('the first shape stays on the first page', round.shapes[geo.id].page, doc.pages[0].id)
})

section('hit testing and bounds')
group('hit testing uses page-space geometry', () => {
  const doc = M.newDrawing()
  const geo = M.addShape(doc, 'geo', { x: 10, y: 20, w: 100, h: 50, geo: 'rectangle' })
  eq('center hits', M.hitTest(doc, doc.currentPage, { x: 50, y: 40 }, 4), geo.id)
  eq('outside misses', M.hitTest(doc, doc.currentPage, { x: 300, y: 300 }, 4), null)
  eq('a locked shape is skipped', (() => {
    geo.locked = true
    const hit = M.hitTest(doc, doc.currentPage, { x: 50, y: 40 }, 4)
    geo.locked = false
    return hit
  })(), null)
})

group('selection and page bounds are explicit unions', () => {
  const doc = M.newDrawing()
  const a = M.addShape(doc, 'geo', { x: 10, y: 20, w: 100, h: 50 })
  const b = M.addShape(doc, 'note', { x: 200, y: 0, w: 50, h: 50 })
  eq('selection bounds', M.selectionBounds(doc, [a.id, b.id]), { x: 10, y: 0, w: 240, h: 70 })
  eq('page bounds', M.pageBounds(doc, doc.currentPage), { x: 10, y: 0, w: 240, h: 70 })
  eq('marquee intersection', M.marquee(doc, doc.currentPage, { x: 0, y: 0, w: 70, h: 100 }), [a.id])
})

section('editing operations')
group('translate, resize, group and ungroup stay in page space', () => {
  const doc = M.newDrawing()
  const a = M.addShape(doc, 'geo', { x: 0, y: 0, w: 100, h: 50 })
  const b = M.addShape(doc, 'geo', { x: 200, y: 0, w: 100, h: 50 })
  M.translateShapes(doc, [a.id], 25, 15)
  eq('translate moves x', a.x, 25)
  eq('translate moves y', a.y, 15)
  M.setShapeRect(doc, a, 0, 0, 200, 100)
  eq('resize writes width', a.w, 200)
  eq('resize writes height', a.h, 100)
  const group = M.groupShapes(doc, [a.id, b.id])
  is('group created', group, g => g !== null && g.type === 'group')
  eq('children point at the group', a.parent, group.id)
  eq('group bounds cover both', M.shapeBounds(doc, group), { x: 0, y: 0, w: 300, h: 100 })
  const kids = M.ungroup(doc, group.id)
  eq('ungroup returns both children', kids.sort(), [a.id, b.id].sort())
  eq('children return to the page', a.parent, doc.currentPage)
  eq('group is gone', M.shapeById(doc, group.id), null)
})

group('duplicate creates new ids and offsets every kind of geometry', () => {
  const doc = M.newDrawing()
  const a = M.addShape(doc, 'geo', { x: 10, y: 10, w: 40, h: 40 })
  const ink = M.addShape(doc, 'draw', { x: 0, y: 0 })
  ink.points = [{ x: 5, y: 5, p: 1 }]
  const made = M.duplicateShapes(doc, [a.id, ink.id], 20, 30)
  eq('two copies', made.length, 2)
  is('copy id is new', made[0], id => id !== a.id && id !== ink.id)
  eq('geo copy offset x', doc.shapes[made[0]].x, 30)
  eq('geo copy offset y', doc.shapes[made[0]].y, 40)
  eq('freehand point offset x', doc.shapes[made[1]].points[0].x, 25)
  eq('freehand point offset y', doc.shapes[made[1]].points[0].y, 35)
  eq('original stays put', a.x, 10)
})

section('arrows and bindings')
group('a bound arrow follows its target after a move', () => {
  const doc = M.newDrawing()
  const box = M.addShape(doc, 'geo', { x: 100, y: 100, w: 100, h: 100 })
  const arrow = M.addShape(doc, 'arrow', { x: 0, y: 0 })
  const bind = M.bindArrow(doc, arrow.id, 'end', box.id, { x: 150, y: 150 })
  is('binding exists', bind, b => b !== null && b.to === box.id && b.terminal === 'end')
  M.sync(doc)
  eq('end starts at the target anchor', arrow.end, { x: 150, y: 150 })
  M.translateShapes(doc, [box.id], 50, 0)
  M.sync(doc)
  eq('end follows the moved target', arrow.end, { x: 200, y: 150 })
  eq('the arrow bounds follow too', M.shapeBounds(doc, arrow).x, 0)
  const round = M.parse(M.stringify(doc, true))
  eq('the binding survives JSON', Object.keys(round.bindings).length, 1)
  eq('the binding target survives', Object.values(round.bindings)[0].to, box.id)
})

group('arrow geometry supports arc and elbow forms', () => {
  const doc = M.newDrawing()
  const arrow = M.addShape(doc, 'arrow', { x: 0, y: 0 })
  arrow.end = { x: 200, y: 0 }
  const arc = M.arrowGeometry(doc, arrow)
  eq('arc is the default', arc.kind, 'arc')
  is('arc has a control point', arc.control, c => c !== null && typeof c.x === 'number')
  arrow.kind = 'elbow'
  const elbow = M.arrowGeometry(doc, arrow)
  eq('elbow form', elbow.kind, 'elbow')
  eq('elbow has four vertices', elbow.points.length, 4)
})

section('history snapshots')
group('snapshot and restore are the same JSON contract', () => {
  const doc = M.newDrawing()
  const a = M.addShape(doc, 'geo', { x: 1, y: 2, w: 3, h: 4 })
  const before = M.snapshot(doc)
  a.x = 999
  const after = M.snapshot(doc)
  eq('snapshot changed after the edit', before === after, false)
  const restored = M.restore(before)
  eq('restore brings the old value back', restored.shapes[a.id].x, 1)
  eq('restore keeps the shape count', Object.keys(restored.shapes).length, 1)
})

section('export')
group('SVG export uses the same document', () => {
  const doc = M.newDrawing()
  M.addShape(doc, 'geo', { x: 10, y: 20, w: 100, h: 50 })
  const svg = M.toSvg(doc, doc.currentPage, [], T.palette(false), { padding: 10 })
  contains('is an svg root', svg, '<svg xmlns="http://www.w3.org/2000/svg"')
  contains('has a viewBox', svg, 'viewBox="')
  contains('draws the rectangle', svg, '<rect')
  notContains('does not leak a tldraw format', svg, '.tldr')
  eq('the authored x is reflected in the viewBox', svg.includes('viewBox="0 10 120 70"'), true)
})

group('flip flags are serialized and exported', () => {
  const doc = M.newDrawing()
  const s = M.addShape(doc, 'geo', { x: 10, y: 20, w: 100, h: 50 })
  s.flipX = true
  const svg = M.toSvg(doc, doc.currentPage, [], T.palette(false), { padding: 10 })
  contains('the SVG mirrors the shape', svg, 'scale(-1 1)')
  const round = M.parse(M.stringify(doc, true))
  eq('the flip flag round trips', round.shapes[s.id].flipX, true)
  eq('the other axis stays off', round.shapes[s.id].flipY, false)
})

group('clipboard payloads carry selection assets and reject foreign text', () => {
  const doc = M.newDrawing()
  const box = M.addShape(doc, 'geo', { x: 10, y: 20, w: 100, h: 50 })
  const arrow = M.addShape(doc, 'arrow', { x: 0, y: 0 })
  const bind = M.bindArrow(doc, arrow.id, 'end', box.id, { x: 50, y: 40 })
  const shapes = {}
  shapes[box.id] = box
  shapes[arrow.id] = arrow
  const bindings = {}
  bindings[bind.id] = bind
  const assets = { asset1: { id: 'asset1', type: 'image', src: 'file:///picture.png', w: 400, h: 200 } }
  const env = M.clipboardEnvelope(shapes, bindings, assets)
  eq('the envelope names itself', env.format, 'vibranium.canvas.clipboard')
  const round = M.parseClipboard(JSON.stringify(env))
  eq('shapes survive', Object.keys(round.shapes).length, 2)
  eq('the geometry survives', round.shapes[box.id].x, 10)
  eq('bindings survive', Object.keys(round.bindings).length, 1)
  eq('the binding target survives', round.bindings[bind.id].to, box.id)
  eq('assets survive', round.assets.asset1.w, 400)
  eq('foreign text is refused', M.parseClipboard('hello'), null)
  eq('an unrelated JSON object is refused', M.parseClipboard(JSON.stringify({ format: 'vibranium.canvas' })), null)
  eq('a newer clipboard version is refused', M.parseClipboard(JSON.stringify({
    format: 'vibranium.canvas.clipboard', version: 99, shapes: {}
  })), null)
})

group('cropped images export their source window, not the whole picture', () => {
  const doc = M.newDrawing()
  doc.assets.asset1 = {
    id: 'asset1', type: 'image', name: 'picture.png', mime: 'image/png',
    src: 'file:///picture.png', w: 400, h: 200
  }
  const s = M.addShape(doc, 'image', {
    x: 0, y: 0, w: 200, h: 100, assetId: 'asset1',
    crop: { topLeft: { x: 0.25, y: 0.25 }, bottomRight: { x: 0.75, y: 0.75 } }
  })
  const svg = M.toSvg(doc, doc.currentPage, [], T.palette(false), { padding: 0 })
  contains('the crop is a nested SVG viewport', svg, '<svg x="0" y="0" width="200" height="100" viewBox="100 50 200 100"')
  contains('the image is scaled inside it', svg, '<image href="file:///picture.png" x="0" y="0" width="400" height="200"')
  const round = M.parse(M.stringify(doc, true))
  eq('the crop rectangle round trips', round.shapes[s.id].crop.topLeft.x, 0.25)
  eq('the crop bottom survives', round.shapes[s.id].crop.bottomRight.y, 0.75)
})

group('rich text markers render, export and toggle as plain source', () => {
  const doc = M.newDrawing()
  const s = M.addShape(doc, 'text', { x: 0, y: 0, w: 200, h: 40 })
  s.text = '**bold** and *italic* and __under__'
  const runs = M.richLines(s.text)[0]
  eq('five runs are produced', runs.length, 5)
  eq('bold run text', runs[0].text, 'bold')
  eq('bold flag', runs[0].bold, true)
  eq('italic run text', runs[2].text, 'italic')
  eq('italic flag', runs[2].italic, true)
  eq('underline run text', runs[4].text, 'under')
  eq('underline flag', runs[4].underline, true)
  eq('markers are absent from the plain projection', M.richPlainText(s.text), 'bold and italic and under')
  const svg = M.toSvg(doc, doc.currentPage, [], T.palette(false), { padding: 0 })
  contains('bold is exported', svg, 'font-weight="700"')
  contains('italic is exported', svg, 'font-style="italic"')
  contains('underline is exported', svg, 'text-decoration="underline"')
  contains('rich text is escaped without markers', svg, '>bold</tspan>')
  eq('wrapping a multiline block marks every line', M.toggleRichMark('one\ntwo', '**'), '**one**\n**two**')
  eq('toggling again unwraps every line', M.toggleRichMark('**one**\n**two**', '**'), 'one\ntwo')
  eq('italic wraps a bold run without eating its stars', M.toggleRichMark('**hello**', '*'), '***hello***')
  eq('italic unwraps a stacked run', M.toggleRichMark('***hello***', '*'), '**hello**')
  eq('bold wraps italic without eating its stars', M.toggleRichMark('*hello*', '**'), '***hello***')
  eq('bold unwraps a stacked run', M.toggleRichMark('***hello***', '**'), '*hello*')
  eq('escaped markers stay literal', M.richPlainText('\\*literal\\*'), '*literal*')
  M.autoSizeText(s)
  is('auto size measures the visible text', s.w, w => w > 100 && w < 400)
})

group('new freehand strokes default to Solid without a dash pattern', () => {
  const doc = M.newDrawing()
  const s = M.addShape(doc, 'draw', { points: [{ x: 0, y: 0, p: 0.5 }, { x: 10, y: 10, p: 0.5 }] })
  eq('the Solid style is selected', s.dash, 'solid')
  const svg = M.toSvg(doc, doc.currentPage, [], T.palette(false), { padding: 0 })
  eq('the Solid style paints solid, not dashed', svg.includes('stroke-dasharray'), false)
})

group('custom hex colors render and round-trip', () => {
  const doc = M.newDrawing()
  const s = M.addShape(doc, 'geo', { x: 10, y: 20, w: 100, h: 80 })
  s.color = '#123456'
  s.fill = 'semi'
  const svg = M.toSvg(doc, doc.currentPage, [], T.palette(false), { padding: 0 })
  contains('the custom stroke color is used', svg, 'stroke="#123456"')
  contains('the custom fill derives from it', svg, 'fill="rgba(18, 52, 86, 0.22)"')
  const reparsed = M.parse(M.stringify(doc))
  eq('the custom color stays in the JSON document', reparsed.shapes[s.id].color, '#123456')
  const note = M.addShape(doc, 'note', { x: 0, y: 0, w: 200, h: 200 })
  note.color = '#eeeeee'
  note.text = 'note'
  const noteSvg = M.toSvg(doc, doc.currentPage, [], T.palette(false), { padding: 0 })
  contains('a light custom note gets dark ink', noteSvg, 'fill="#111111"')
})

group('minimap projection is finite', () => {
  const doc = M.newDrawing()
  M.addShape(doc, 'geo', { x: -100, y: -50, w: 200, h: 100 })
  const p = M.minimapProjection(doc, doc.currentPage, 240, 120, 8)
  is('scale is positive', p.scale, s => s > 0 && Number.isFinite(s))
  is('x is finite', p.x, Number.isFinite)
  is('y is finite', p.y, Number.isFinite)
})

section('rejection')
group('only the native format is accepted', () => {
  throws('bad JSON', () => M.parse('{'), /not valid JSON/)
  throws('a foreign format', () => M.parse('{"format":"tldraw","version":1}'), /not a Canvas document/)
  throws('a newer native version', () => M.parse('{"format":"vibranium.canvas","version":99}'), /newer Canvas version/)
})

finish()
