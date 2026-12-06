#!/usr/bin/env node
// Suite: features/apps/canvas/CanvasTheme.js - the document palette and metrics.
//
// Canvas colors travel with the document and must not depend on the shell
// theme. This suite pins every exported lookup: both palettes, every named
// swatch, custom hex swatches, the four size scales, font stacks, dash arrays
// and arrowhead sizes.
import path from 'node:path'
import { loadLib } from '../../lib/qmlloader.mjs'
import { suite, section, group, eq, is, ne, contains, match, finish } from '../../lib/assert.mjs'

const SHELL = path.resolve(import.meta.dirname, '..', '..', '..', '..', 'shell')
const T = loadLib(path.join(SHELL, 'features', 'apps', 'canvas', 'CanvasTheme.js'))

suite('canvas-theme', 'Canvas document colors, swatches and geometric metrics')

section('palette identity and completeness')
group('the palette is selected by one boolean', () => {
  eq('light is stable', T.palette(false), T.light)
  eq('dark is stable', T.palette(true), T.dark)
  eq('light is not dark', T.light.dark, false)
  eq('dark is dark', T.dark.dark, true)
  eq('an omitted argument is light', T.palette(), T.light)
  eq('a truthy non-boolean is still dark', T.palette(1), T.dark)
})

group('every named color has the same complete swatch shape', () => {
  const fields = [
    'solid', 'semi', 'pattern', 'fill', 'lined',
    'noteFill', 'noteText', 'frameStroke', 'frameFill', 'frameText', 'highlight'
  ]
  for (const name of T.colors.concat(['white'])) {
    const sw = T.light.swatches[name]
    is(`${name}: light swatch exists`, sw, s => s !== undefined && s !== null)
    is(`${name}: all swatch fields exist`, sw, s => fields.every(f => typeof s[f] === 'string' && s[f] !== ''))
    if (sw) {
      eq(`${name}: solid is a hex color`, T.isHex(sw.solid), true)
      eq(`${name}: note text has contrast`, T.isHex(sw.noteText), true)
    }
    const d = T.dark.swatches[name]
    is(`${name}: dark swatch exists`, d, s => s !== undefined && s !== null)
    is(`${name}: dark has every field`, d, s => fields.every(f => typeof s[f] === 'string' && s[f] !== ''))
  }
})

group('the color list is a unique, ordered spectrum without a white tile', () => {
  eq('the list is non-empty', T.colors.length > 0, true)
  eq('ids are unique', new Set(T.colors).size, T.colors.length)
  eq('the first color is red', T.colors[0], 'red')
  eq('the neutrals end the spectrum', T.colors.slice(-2), ['grey', 'black'])
  eq('white is not offered', T.colors.includes('white'), false)
  eq('every listed color has a swatch', T.colors.every(c => T.light.swatches[c] !== undefined), true)
})

section('swatch lookup and custom colors')
group('named and custom swatches route through one path', () => {
  eq('a named swatch is returned as-is', T.swatch(T.light, 'red'), T.light.swatches.red)
  eq('an unknown name falls back to black', T.swatch(T.light, 'does-not-exist'), T.light.swatches.black)
  eq('undefined falls back to black', T.swatch(T.light), T.light.swatches.black)
  const custom = T.swatch(T.dark, '#123456')
  eq('a custom hex is normalized', custom.solid, '#123456')
  eq('custom semi is its rgba alpha', custom.semi, 'rgba(18, 52, 86, 0.22)')
  eq('custom pattern is its rgba alpha', custom.pattern, 'rgba(18, 52, 86, 0.5)')
  eq('custom fill is the solid color', custom.fill, '#123456')
  eq('custom note text is light ink on dark ground', custom.noteText, '#ffffff')
  eq('custom frame text matches note ink', custom.frameText, '#ffffff')
})

group('custom swatch contrast chooses ink from luma', () => {
  eq('black gets white ink', T.customSwatch('#000000').noteText, '#ffffff')
  eq('dark blue gets white ink', T.customSwatch('#123456').noteText, '#ffffff')
  eq('white gets dark ink', T.customSwatch('#ffffff').noteText, '#111111')
  eq('yellow gets dark ink', T.customSwatch('#fddd00').noteText, '#111111')
  eq('a custom swatch lowercases its input', T.customSwatch('#AABBCC').solid, '#aabbcc')
  eq('the luma threshold is above mid grey', T.customSwatch('#8f8f8f').noteText, '#111111')
})

group('isHex accepts only six-digit hex colors', () => {
  eq('lowercase six', T.isHex('#abcdef'), true)
  eq('uppercase six', T.isHex('#ABCDEF'), true)
  eq('three digits are not accepted', T.isHex('#abc'), false)
  eq('a named color is not hex', T.isHex('red'), false)
  eq('no hash is not hex', T.isHex('abcdef'), false)
  eq('null is not hex', T.isHex(null), false)
  eq('undefined is not hex', T.isHex(undefined), false)
})

section('document metrics')
group('stroke widths are the four documented steps', () => {
  eq('small', T.strokeWidth('s'), 2)
  eq('medium default', T.strokeWidth('m'), 4)
  eq('large', T.strokeWidth('l'), 7)
  eq('extra large', T.strokeWidth('xl'), 13)
  eq('an unknown step is medium', T.strokeWidth('unknown'), 4)
  eq('undefined is medium', T.strokeWidth(), 4)
})

group('text sizes are distinct and ascending', () => {
  eq('small', T.fontSize('s'), 14)
  eq('medium', T.fontSize('m'), 22)
  eq('large', T.fontSize('l'), 34)
  eq('extra large', T.fontSize('xl'), 52)
  is('the scale ascends', ['s', 'm', 'l', 'xl'].map(T.fontSize),
    xs => xs.every((x, i) => i === 0 || x > xs[i - 1]))
})

group('labels have their own size scale', () => {
  eq('small', T.labelSize('s'), 14)
  eq('medium', T.labelSize('m'), 22)
  eq('large', T.labelSize('l'), 30)
  eq('extra large', T.labelSize('xl'), 44)
  eq('unknown', T.labelSize('unknown'), 22)
  eq('arrow small', T.arrowLabelSize('s'), 14)
  eq('arrow medium', T.arrowLabelSize('m'), 20)
  eq('arrow large', T.arrowLabelSize('l'), 28)
  eq('arrow extra large', T.arrowLabelSize('xl'), 38)
})

group('arrowheads and note dimensions are stable', () => {
  eq('small head', T.arrowheadSize('s'), 8)
  eq('medium head', T.arrowheadSize('m'), 15)
  eq('large head', T.arrowheadSize('l'), 24)
  eq('extra large head', T.arrowheadSize('xl'), 36)
  eq('a note is square', T.noteSize(), 200)
})

group('font stacks map the four document fonts', () => {
  eq('draw uses the loaded family', T.fontFamily('draw', 'My Hand'), 'My Hand')
  eq('draw without a family is sans-serif', T.fontFamily('draw', ''), 'sans-serif')
  eq('serif', T.fontFamily('serif', 'ignored'), 'serif')
  eq('mono', T.fontFamily('mono', 'ignored'), 'monospace')
  eq('sans', T.fontFamily('sans', 'ignored'), 'sans-serif')
  eq('unknown falls back to sans', T.fontFamily('unknown', 'ignored'), 'sans-serif')
})

group('dash pattern scales with the stroke instead of exploding', () => {
  eq('draw is solid', T.dashArray('draw', 4), [])
  eq('solid is solid', T.dashArray('solid', 4), [])
  eq('dashed has two segments', T.dashArray('dashed', 4).length, 2)
  eq('dashed segment follows width', T.dashArray('dashed', 10)[0], 16)
  eq('dashed gap keeps a 1.5-width lead after the round cap', T.dashArray('dashed', 10)[1], 25)
  eq('dotted is a zero-ish first segment', T.dashArray('dotted', 4)[0], 0.001)
  eq('dotted gap tracks the dot instead of the old per-width floor', T.dashArray('dotted', 4)[1], 10)
  eq('XL dotted gap is the same ratio, not a sparse trail', T.dashArray('dotted', 13)[1], 32.5)
  is('XL dots remain separated by at least their own diameter',
    T.dashArray('dotted', 13)[1], gap => gap >= 13)
  eq('the gap is exactly 2.5 dots at every size', [2, 4, 7, 13].map(w => T.dashArray('dotted', w)[1] / w),
    [2.5, 2.5, 2.5, 2.5])
  is('every segment is finite and non-negative',
    ['dashed', 'dotted'].flatMap(d => T.dashArray(d, 7)),
    xs => xs.every(x => Number.isFinite(x) && x >= 0))
})

section('the option catalogs are coherent')
group('fonts', () => {
  eq('four fonts', T.fonts.length, 4)
  eq('ids', T.fonts.map(f => f.id), ['draw', 'sans', 'serif', 'mono'])
  eq('labels are unique', new Set(T.fonts.map(f => f.label)).size, 4)
})

group('sizes, fills, dashes and arrowheads', () => {
  eq('four sizes', T.sizes.length, 4)
  eq('size ids', T.sizes.map(s => s.id), ['s', 'm', 'l', 'xl'])
  eq('four fills', T.fills.length, 4)
  eq('fill ids', T.fills.map(f => f.id), ['none', 'semi', 'solid', 'pattern'])
  eq('the legacy fill alias is not offered twice', T.fills.some(f => f.id === 'fill'), false)
  eq('three dashes', T.dashes.length, 3)
  eq('dash ids', T.dashes.map(d => d.id), ['solid', 'dashed', 'dotted'])
  eq('the duplicate Draw style is gone', T.dashes.some(d => d.id === 'draw'), false)
  eq('eight arrowheads', T.arrowheads.length, 8)
  eq('every arrowhead has an id and label',
    T.arrowheads.every(h => typeof h.id === 'string' && typeof h.label === 'string'), true)
  eq('no duplicate ids across each catalog',
    [T.sizes, T.fills, T.dashes, T.arrowheads].every(list => new Set(list.map(x => x.id)).size === list.length), true)
})

group('every geo the picker offers has a distinct id', () => {
  eq('twenty shapes', T.geos.length, 20)
  eq('all are strings', T.geos.every(g => typeof g === 'string'), true)
  eq('no duplicates', new Set(T.geos).size, T.geos.length)
  for (const required of ['rectangle', 'ellipse', 'diamond', 'star', 'arrow-left', 'heart', 'cross']) {
    contains('the catalog contains ' + required, T.geos, required)
  }
  eq('five display sections', T.geoSections.length, 5)
  eq('section labels are unique', new Set(T.geoSections.map(s => s.label)).size, T.geoSections.length)
  eq('the flat catalog is the section catalog in order',
    T.geoSections.flatMap(s => s.geos), T.geos)
  eq('every section is non-empty', T.geoSections.every(s => s.geos.length > 0), true)
})

finish()
