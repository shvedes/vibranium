#!/usr/bin/env node
// Suite: src/apps/audio-settings/qml/AudioSettings/EqualizerModel.js - the configurable
// ladder.
//
// The table is normative, so this suite checks the shapes a consumer relies
// on: 32 ISO centres from 16 Hz to 20 kHz as the default, any 4..32 band
// ladder covering the full range, gains that snap to half decibels inside
// -24..+24, a normalize that turns whatever the state document hands back into a ladder
// the plot can draw, a resample that keeps the curve's shape when the count
// changes, a Q derived from the spacing, and generated filter-chain text the
// daemon either accepts or rejects. A model that silently answered 31 bands
// would still draw, so the counts are pinned.
//
// The library is loaded through `node:vm` rather than `import`: it carries a
// `.pragma library` line, which is a QML directive and not valid JavaScript.
// Values that cross back out go through `host`: an array made in the vm realm
// has that realm's prototype, and a deep comparison treats the two Array types
// as different.

import { readFileSync } from 'node:fs'
import { createContext, runInContext } from 'node:vm'
import { suite, group, eq, finish } from '../../lib/assert.mjs'

const SOURCE_URL = new URL(
  '../../../../src/apps/audio-settings/qml/AudioSettings/EqualizerModel.js',
  import.meta.url
)
const source = readFileSync(SOURCE_URL, 'utf8')
const code = source.replace(/^\s*\.pragma library\s*$/m, '')

const M = runInContext(
  `${code}\n;({ frequencies, labels, count, defaultCount, counts, minCount,\n        maxCount, minimum, maximum, step, flat, clampGain, clampPreamp,
        preampLinear, preampLabel, clampLimiter, limiterAmplitude,\n        limiterLabel, normalize, isFlat,\n        labelAt, nameAt, gainLabel, chainConfig, isCount, frequenciesFor,\n        labelsFor, bandQ, resample, clampFrequency, clampQuality, autoQualities,
        normalizeFrequencies, normalizeQualities, frequencyName, sortLadder,
        isDefaultLadder, presetVersion, presetMaxNameLength, parsePreset,
        presetDocument, presetId, presetFileName, presetFromFileName,
        normalizeFavorites, sameLadder })`,
  createContext({})
)

const host = value => Array.from(value)
const rounded = value => Math.round(value * 100) / 100

suite('equalizer-model', 'the configurable ladder, its gains and its labels')

group('the default ladder is 32 ISO bands from 16 Hz to 20 kHz', () => {
  eq('32 bands', M.count, 32)
  eq('the default count', M.defaultCount, 32)
  eq('the lowest centre', M.frequencies[0], 16)
  eq('the highest centre', M.frequencies[31], 20000)
  eq('one label per band', M.labels.length, 32)
  eq('the ladder ascends', host(M.frequencies).every((f, i, all) => i === 0 || f > all[i - 1]), true)
  eq('every centre is a positive frequency',
    host(M.frequencies).every(f => typeof f === 'number' && f > 0), true)
})

group('every whole count from 4 to 32 is a ladder', () => {
  eq('the advertised range', [M.minCount, M.maxCount], [4, 32])
  eq('one option per count', M.counts.length, 29)
  eq('the ends are options', [M.counts[0], M.counts[28]], [4, 32])
  eq('4 is valid', M.isCount(4), true)
  eq('32 is valid', M.isCount(32), true)
  eq('3 is not', M.isCount(3), false)
  eq('33 is not', M.isCount(33), false)
  eq('a fraction is not', M.isCount(9.5), false)
  eq('a numeric string is valid', M.isCount('16'), true)
  eq('garbage is not', M.isCount('x'), false)

  const eight = host(M.frequenciesFor(8))
  eq('8 bands', eight.length, 8)
  eq('the low end is fixed', eight[0], 16)
  eq('the high end is fixed', eight[7], 20000)
  eq('8 generated centres ascend', eight.every((f, i) => i === 0 || f > eight[i - 1]), true)
  eq('the generated centres are printed, not float dust',
    eight.every(f => f < 100 ? f === Math.round(f * 10) / 10 : f === Math.round(f)), true)
  eq('31 drops the 16 Hz ISO band', M.frequenciesFor(31)[0], 20)
  eq('32 starts at 16', M.frequenciesFor(32)[0], 16)
  eq('every count reaches 20 kHz', M.counts.every(n => {
    const f = M.frequenciesFor(n)
    return f[f.length - 1] === 20000
  }), true)
  eq('every count is unique and ascending', M.counts.every(n => {
    const f = M.frequenciesFor(n)
    return f.length === n && f.every((v, i) => i === 0 || v > f[i - 1])
  }), true)
})

group('gains snap to half decibels inside the range', () => {
  eq('the range', [M.minimum, M.maximum], [-24, 24])
  eq('the step', M.step, 0.5)
  eq('a value is snapped', M.clampGain(3.26), 3.5)
  eq('the top is clamped', M.clampGain(99), 24)
  eq('the bottom is clamped', M.clampGain(-99), -24)
  eq('a non-number is the centre', M.clampGain('nope'), 0)
  eq('NaN is the centre', M.clampGain(NaN), 0)
  eq('a snapped boost prints one decimal', M.gainLabel(3.5), '+3.5')
  eq('a cut prints its sign', M.gainLabel(-2), '-2.0')
  eq('the centre prints without a sign', M.gainLabel(-0.1), '0.0')
  eq('a value off the step is labeled after snapping', M.gainLabel(3.26), '+3.5')
})

group('a flat ladder is all zeroes and anything else is not flat', () => {
  eq('flat', host(M.flat()), new Array(32).fill(0))
  eq('a short ladder', host(M.flat(4)), new Array(4).fill(0))
  eq('flat is recognized', M.isFlat(M.flat()), true)
  eq('a short flat ladder is recognized', M.isFlat(M.flat(8)), true)
  eq('explicit zeroes are flat', M.isFlat(new Array(32).fill(0)), true)
  const boosted = M.flat(8)
  boosted[7] = 1
  eq('one moved band is not flat', M.isFlat(boosted), false)
})

group('the reset predicate covers centre, Q and gain', () => {
  eq('the shipped ladder is the default',
    M.isDefaultLadder(M.flat(), M.frequencies, M.autoQualities()), true)
  eq('a missing document is the default', M.isDefaultLadder(null, null, null), true)
  const moved = M.flat()
  moved[4] = 3.5
  eq('a moved gain is not the default',
    M.isDefaultLadder(moved, M.frequencies, M.autoQualities()), false)
  const retuned = M.frequencies.slice()
  retuned[4] = 45
  eq('a retuned centre is not the default',
    M.isDefaultLadder(M.flat(), retuned, M.autoQualities()), false)
  const widened = M.autoQualities()
  widened[4] = 2
  eq('a changed Q is not the default',
    M.isDefaultLadder(M.flat(), M.frequencies, widened), false)
  eq('the reset predicate sees a shuffled default ladder as default',
    M.isDefaultLadder(M.flat(), M.frequencies.slice().reverse(), M.autoQualities()), true)
})

group('normalize repairs whatever the store hands back', () => {
  eq('a missing value is the default ladder', host(M.normalize(null)), new Array(32).fill(0))
  eq('a string is the default ladder', host(M.normalize('0,0')), new Array(32).fill(0))
  const short = M.normalize([1, 2])
  eq('an inferred unsupported length is padded to 32', short.length, 32)
  eq('the supplied bands survive', [short[0], short[1]], [1, 2])
  eq('the missing bands are flat', short[31], 0)
  const long = M.normalize(new Array(40).fill(3))
  eq('an unsupported length is cut to 32', long.length, 32)
  eq('the last kept band survives', long[31], 3)
  const four = M.normalize([1, 2], 4)
  eq('a requested count is honoured', four.length, 4)
  eq('a requested count pads the rest', [four[2], four[3]], [0, 0])
  const inferred = M.normalize(new Array(8).fill(1))
  eq('an 8-band document is read as 8 bands', inferred.length, 8)
  const rough = M.normalize([0.3, -99, 99, 'x'], 4)
  eq('entries are clamped and snapped',
    host(rough.slice(0, 4)), [0.5, -24, 24, 0])
  eq('the store round-trips through JSON',
    host(M.normalize(JSON.parse(JSON.stringify(rough)), 4)), host(rough))
})

// A retune used to be able to leave the saved ladder in a different order than
// the bars. Deleting the state file was the only repair, which meant every value went
// with it. The sort keeps the triple (gain, centre, Q) together instead.
group('a stored ladder is repaired into frequency order', () => {
  const shuffled = M.sortLadder([4, 1, 3, 2], [40, 16, 30, 20], [8, 2, 6, 4])
  eq('the centres ascend', host(shuffled.frequencies), [16, 20, 30, 40])
  eq('each gain follows its centre', host(shuffled.bands), [1, 2, 3, 4])
  eq('each Q follows its centre', host(shuffled.qualities), [2, 4, 6, 8])
  eq('a malformed document still gets a ladder',
    host(M.sortLadder(null, null, null).frequencies), host(M.frequencies))
  eq('the sorted ladder is already the default',
    host(M.sortLadder(M.flat(), M.frequencies, M.autoQualities()).frequencies),
    host(M.frequencies))
  const tied = M.sortLadder([1, 2, 3, 4], [25, 16, 25, 40], [1, 2, 3, 4])
  eq('equal centres keep their stored order', host(tied.frequencies), [16, 25, 25, 40])
  eq('the tie keeps the matching gains', host(tied.bands), [2, 1, 3, 4])

  const text = M.chainConfig('dev', [4, 1, 3, 2], [40, 16, 30, 20], [8, 2, 6, 4])
  const nodes = [...text.matchAll(/name = b(\d+)L label = bq_peaking control = \{ "Freq" = ([\d.]+) "Q" = ([\d.]+) "Gain" = (-?[\d.]+) \}/g)]
  eq('the chain writes ascending positions', nodes.map(n => Number(n[2])), [16, 20, 30, 40])
  eq('the chain pairs the sorted gains', nodes.map(n => Number(n[4])), [1, 2, 3, 4])
  eq('the chain pairs the sorted Qs', nodes.map(n => Number(n[3])), [2, 4, 6, 8])
})

group('resampling keeps the curve shape', () => {
  eq('a flat 8-band curve is flat at 32', host(M.resample(M.flat(8), 32)), new Array(32).fill(0))
  eq('a flat 32-band curve is flat at 4', host(M.resample(M.flat(), 4)), new Array(4).fill(0))
  const curve = M.flat()
  curve[0] = -6
  curve[31] = 12
  const small = M.resample(curve, 8)
  eq('the short ladder has 8 bands', small.length, 8)
  eq('the endpoints survive', [small[0], small[7]], [-6, 12])
  const large = M.resample(M.resample(M.flat(8), 32), 8)
  eq('the round trip keeps the endpoints', [large[0], large[7]], [0, 0])
  const moved = M.flat(8)
  moved[0] = -6
  moved[7] = 12
  eq('the round trip keeps a moved endpoint', [M.resample(moved, 32)[0], M.resample(moved, 32)[31]], [-6, 12])
})

group('labels name every band, with its unit', () => {
  eq('the bottom label', M.labelAt(0), '16')
  eq('the top label', M.labelAt(31), '20k')
  eq('a fractional centre', M.labelAt(3), '31.5')
  eq('the kilo labels', [M.labelAt(18), M.labelAt(19), M.labelAt(29)],
    ['1k', '1.25k', '12.5k'])
  eq('an unknown band has no label', M.labelAt(32), '')
  eq('every default band has a printed label',
    host(M.labels).every(l => typeof l === 'string' && l !== ''), true)
  eq('an 8-band ladder names its ends', [M.labelAt(0, 8), M.labelAt(7, 8)], ['16', '20k'])
  eq('a 31-band ladder starts at 20', M.labelAt(0, 31), '20')
  eq('the accessible names read in Hz below a kilo', M.nameAt(0), '16Hz')
  eq('the accessible names read in KHz above it', M.nameAt(18), '1KHz')
  eq('a fractional kilo name', M.nameAt(19), '1.25KHz')
  eq('an unknown band has no name', M.nameAt(32), '')
  eq('the 8-band low name', M.nameAt(0, 8), '16Hz')
  eq('the 8-band high name', M.nameAt(7, 8), '20KHz')
  eq('every supported count names every bar', M.counts.every(n => {
    const names = M.labelsFor(n)
    return names.length === n && names.every(name => name !== '')
  }), true)
})

group('Q follows the band spacing', () => {
  eq('the default 32-band Q', rounded(M.bandQ(32)), 4.34)
  eq('the ISO 31-band Q', rounded(M.bandQ(31)), 4.2)
  eq('a 10-band Q', rounded(M.bandQ(10)), 1.23)
  eq('an 8-band Q', rounded(M.bandQ(8)), 0.94)
  eq('fewer bands are broader filters',
    M.bandQ(4) < M.bandQ(8) && M.bandQ(8) < M.bandQ(16) && M.bandQ(16) < M.bandQ(32), true)
})

group('individual bands can be retuned and widened', () => {
  eq('a frequency is held to the audible range',
    [M.clampFrequency(5), M.clampFrequency(30000)], [16, 20000])
  eq('a frequency is rounded to its print', M.clampFrequency(44.337), 44.34)
  eq('a missing frequency falls to the low edge', M.clampFrequency('x'), 16)
  eq('Q is held to a sane filter width',
    [M.clampQuality(0.01), M.clampQuality(99)], [0.2, 10])
  eq('Q is rounded to two places', M.clampQuality(1.234), 1.23)
  eq('a missing Q is the default spacing', M.clampQuality('x'), 4.34)
  eq('the spacing Q is the default for every band',
    host(M.autoQualities(8)), new Array(8).fill(0.94))
  eq('the stored ladder is used when it fits',
    host(M.normalizeFrequencies([30, 40, 50, 60], 4)), [30, 40, 50, 60])
  eq('a frequency is clamped in the stored ladder',
    host(M.normalizeFrequencies([5, 30000, 50, 60], 4)), [16, 20000, 50, 60])
  eq('a ladder of the wrong length is the generated one',
    host(M.normalizeFrequencies([1, 2], 4)), host(M.frequenciesFor(4)))
  eq('the stored Q list is used when it fits',
    host(M.normalizeQualities([1, 2, 3, 4], 4)), [1, 2, 3, 4])
  eq('a Q is clamped in the stored list',
    host(M.normalizeQualities([0.01, 99, 1, 2], 4)), [0.2, 10, 1, 2])
  eq('the generated Q fills a wrong-length list',
    host(M.normalizeQualities([1], 4)), new Array(4).fill(rounded(M.bandQ(4))))
  eq('a frequency prints with its unit, without a space', M.frequencyName(44.3), '44.3Hz')
  eq('a kilo frequency prints in KHz', M.frequencyName(1250), '1.25KHz')
})

group('the limiter is a clamped peak ceiling', () => {
  eq('an absent value is neutral', M.clampLimiter(undefined), 0)
  eq('a non-number is neutral', M.clampLimiter('loud'), 0)
  eq('the quiet ceiling is bounded', M.clampLimiter(-99), -24)
  eq('full scale is the loud ceiling', M.clampLimiter(99), 0)
  eq('an off-step value is snapped', M.clampLimiter(-3.26), -3.5)
  eq('neutral is full scale', M.limiterAmplitude(0), 1)
  eq('-6 dB is the clamp amplitude', rounded(M.limiterAmplitude(-6)), 0.5)
  eq('a positive label is impossible', M.limiterLabel(3), '0.0')
  eq('a negative label keeps its sign', M.limiterLabel(-2), '-2.0')
  eq('neutral prints without a sign', M.limiterLabel(0), '0.0')
})

group('the preamp is a clamped whole-chain trim', () => {
  eq('an absent value is neutral', M.clampPreamp(undefined), 0)
  eq('a non-number is neutral', M.clampPreamp('loud'), 0)
  eq('the quiet end is bounded', M.clampPreamp(-99), -24)
  eq('the loud end is bounded', M.clampPreamp(99), 24)
  eq('an off-step value is snapped', M.clampPreamp(3.26), 3.5)
  eq('neutral is unity gain', M.preampLinear(0), 1)
  eq('-6 dB halves the amplitude', rounded(M.preampLinear(-6)), 0.5)
  eq('+6 dB doubles it', rounded(M.preampLinear(6)), 2)
  eq('a positive label carries its sign', M.preampLabel(3), '+3.0')
  eq('a negative label keeps its sign', M.preampLabel(-2), '-2.0')
  eq('neutral prints without a sign', M.preampLabel(0), '0.0')
})

group('preset documents are validated as whole curves', () => {
  eq('the schema version', M.presetVersion, 1)
  const text = M.presetDocument(M.flat(), M.frequencies, M.autoQualities())
  const parsed = M.parsePreset(text)
  eq('a written preset parses', parsed.ok, true)
  eq('the parsed ladder is flat', host(parsed.bands), new Array(32).fill(0))
  eq('the parsed centres are the ISO table', host(parsed.frequencies), host(M.frequencies))
  eq('a preset without a limiter or preamp is neutral',
    [parsed.limiter, parsed.preamp], [0, 0])
  eq('a written document carries its version', JSON.parse(text).version, 1)
  eq('a written document carries the neutral stages',
    [JSON.parse(text).limiter, JSON.parse(text).preamp], [0, 0])
  eq('a written document ends with a newline', text.endsWith('\n'), true)
  eq('a limiter survives the round trip', M.parsePreset(M.presetDocument(
    M.flat(), M.frequencies, M.autoQualities(), -3.5, 0)).limiter, -3.5)
  eq('a preamp survives the round trip', M.parsePreset(M.presetDocument(
    M.flat(), M.frequencies, M.autoQualities(), 0, -3.5)).preamp, -3.5)
  eq('both stages survive together', (() => {
    const preset = M.parsePreset(M.presetDocument(M.flat(), M.frequencies,
      M.autoQualities(), -6, -3.5))
    return [preset.limiter, preset.preamp]
  })(), [-6, -3.5])
  eq('an older document without these stages still loads',
    M.parsePreset(JSON.stringify({ version: 1, bands: M.flat(),
      frequencies: M.frequencies, qualities: M.autoQualities() })).preamp, 0)
  eq('a non-number limiter is invalid', M.parsePreset(JSON.stringify({
    version: 1, limiter: 'quiet', bands: M.flat(), frequencies: M.frequencies,
    qualities: M.autoQualities() })).reason, 'limiter is out of range')
  eq('a limiter outside the range is invalid', M.parsePreset(JSON.stringify({
    version: 1, limiter: 6, bands: M.flat(), frequencies: M.frequencies,
    qualities: M.autoQualities() })).reason, 'limiter is out of range')
  eq('a non-number preamp is invalid', M.parsePreset(JSON.stringify({
    version: 1, preamp: 'quiet', bands: M.flat(), frequencies: M.frequencies,
    qualities: M.autoQualities() })).reason, 'preamp is out of range')
  eq('a preamp outside the range is invalid', M.parsePreset(JSON.stringify({
    version: 1, preamp: 30, bands: M.flat(), frequencies: M.frequencies,
    qualities: M.autoQualities() })).reason, 'preamp is out of range')

  eq('a missing document is invalid', M.parsePreset('').ok, false)
  eq('broken JSON is invalid', M.parsePreset('{').reason, 'not valid JSON')
  eq('null is not a preset', M.parsePreset('null').reason, 'not a JSON object')
  eq('an array is not a preset', M.parsePreset('[]').reason, 'not a JSON object')
  eq('an object with no fields is incomplete', M.parsePreset('{}').reason,
    'missing bands')
  eq('a future version is refused',
    M.parsePreset(JSON.stringify({ version: 2, bands: [], frequencies: [], qualities: [] })).reason,
    'unsupported version')
  eq('bands are required',
    M.parsePreset(JSON.stringify({ version: 1, frequencies: [], qualities: [] })).reason,
    'missing bands')
  eq('frequencies are required',
    M.parsePreset(JSON.stringify({ version: 1, bands: [], qualities: [] })).reason,
    'missing frequencies')
  eq('qualities are required',
    M.parsePreset(JSON.stringify({ version: 1, bands: [], frequencies: [] })).reason,
    'missing qualities')
  eq('a short ladder is incomplete',
    M.parsePreset(JSON.stringify({ bands: new Array(31).fill(0),
      frequencies: M.frequencies, qualities: M.autoQualities() })).reason,
    'needs exactly 32 bands')
  eq('a long ladder is not this topology',
    M.parsePreset(JSON.stringify({ bands: new Array(33).fill(0),
      frequencies: M.frequencies, qualities: M.autoQualities() })).reason,
    'needs exactly 32 bands')
  eq('a non-number frequency is invalid', (() => {
    const frequencies = M.frequencies.slice()
    frequencies[3] = '40'
    return M.parsePreset(JSON.stringify({ bands: M.flat(), frequencies,
      qualities: M.autoQualities() })).reason
  })(), 'band 4 frequency is out of range')
  eq('a non-number Q is invalid', (() => {
    const qualities = M.autoQualities()
    qualities[5] = null
    return M.parsePreset(JSON.stringify({ bands: M.flat(), frequencies: M.frequencies,
      qualities })).reason
  })(), 'band 6 Q is out of range')
  eq('a non-number gain is invalid',
    M.parsePreset(JSON.stringify({ bands: M.flat().concat([]).fill(0).map((v, i) => i === 0 ? '0' : v),
      frequencies: M.frequencies, qualities: M.autoQualities() })).reason,
    'band 1 gain is out of range')
  eq('a gain outside the range is invalid', (() => {
    const bands = M.flat()
    bands[0] = 99
    return M.parsePreset(JSON.stringify({ bands, frequencies: M.frequencies,
      qualities: M.autoQualities() })).reason
  })(), 'band 1 gain is out of range')
  eq('a frequency outside the range is invalid', (() => {
    const frequencies = M.frequencies.slice()
    frequencies[0] = 5
    return M.parsePreset(JSON.stringify({ bands: M.flat(), frequencies,
      qualities: M.autoQualities() })).reason
  })(), 'band 1 frequency is out of range')
  eq('a Q outside the range is invalid', (() => {
    const qualities = M.autoQualities()
    qualities[0] = 0
    return M.parsePreset(JSON.stringify({ bands: M.flat(), frequencies: M.frequencies,
      qualities })).reason
  })(), 'band 1 Q is out of range')

  const shuffled = JSON.stringify({ bands: [4, 1], frequencies: [40, 16],
    qualities: [8, 2] })
  eq('a short but sorted-style document still needs 32 bands',
    M.parsePreset(shuffled).ok, false)
  const moved = M.flat()
  moved[0] = 3.26
  const normalized = M.parsePreset(JSON.stringify({ bands: moved,
    frequencies: M.frequencies, qualities: M.autoQualities() }))
  eq('a valid off-step gain is snapped', normalized.bands[0], 3.5)

  eq('two equal curves compare equal',
    M.sameLadder(M.flat(), M.frequencies, M.autoQualities(),
      M.flat(), M.frequencies, M.autoQualities()), true)
  const changed = M.flat()
  changed[2] = 1
  eq('a moved band is a different curve',
    M.sameLadder(changed, M.frequencies, M.autoQualities(),
      M.flat(), M.frequencies, M.autoQualities()), false)
  const retuned = M.frequencies.slice()
  retuned[2] = 26
  eq('a retuned band makes the preset dirty',
    M.sameLadder(M.flat(), retuned, M.autoQualities(),
      M.flat(), M.frequencies, M.autoQualities()), false)
  const widened = M.autoQualities()
  widened[2] = 2
  eq('a changed Q makes the preset dirty',
    M.sameLadder(M.flat(), M.frequencies, widened,
      M.flat(), M.frequencies, M.autoQualities()), false)
})

group('preset names are safe filenames', () => {
  eq('a plain name', M.presetId('Bass Boost'), 'Bass Boost')
  eq('surrounding space is trimmed', M.presetId('  Bass  '), 'Bass')
  eq('a typed extension is not doubled', M.presetId('Bass.json'), 'Bass')
  eq('the filename is the name plus the extension', M.presetFileName('Bass'), 'Bass.json')
  eq('a filename yields its name', M.presetFromFileName('Bass.json'), 'Bass')
  eq('an empty name is refused', M.presetId('   '), '')
  eq('a dot name is refused', M.presetId('.'), '')
  eq('a hidden name is refused', M.presetId('.state'), '')
  eq('a path separator is refused', M.presetId('a/b'), '')
  eq('a backslash is refused', M.presetId('a\\b'), '')
  eq('a control character is refused', M.presetId('a\u0000b'), '')
  eq('an overlong name is refused', M.presetId('x'.repeat(M.presetMaxNameLength + 1)), '')
  eq('the longest acceptable name is accepted',
    M.presetId('x'.repeat(M.presetMaxNameLength)).length, M.presetMaxNameLength)
  eq('an unrelated extension is not a preset filename', M.presetFromFileName('Bass.txt'), '')
})

group('favorites are unique preset names in order', () => {
  eq('a missing list is empty', host(M.normalizeFavorites(undefined)), [])
  eq('a string is not a list', host(M.normalizeFavorites('Main')), [])
  eq('valid names are sorted',
    host(M.normalizeFavorites(['Rock', 'Acoustic', 'Main'])),
    ['Acoustic', 'Main', 'Rock'])
  eq('duplicates are kept once',
    host(M.normalizeFavorites(['Main', 'Main', 'Rock'])),
    ['Main', 'Rock'])
  eq('an unsafe name is dropped',
    host(M.normalizeFavorites(['../Main', 'Rock'])), ['Rock'])
  eq('an empty name is dropped',
    host(M.normalizeFavorites(['', '.', 'Rock'])), ['Rock'])
  eq('a numeric name is not a filename',
    host(M.normalizeFavorites([12, 'Rock'])), ['Rock'])
})

group('the chain config is two full channels of the chosen size', () => {
  const flat = M.chainConfig('alsa_output.x', M.flat())
  eq('one biquad per band per channel',
    (flat.match(/label = bq_peaking/g) || []).length, 64)
  eq('one limiter per channel', (flat.match(/label = clamp/g) || []).length, 2)
  eq('the neutral limiter clamps full scale in both channels',
    (flat.match(/"Min" = -1 "Max" = 1 }/g) || []).length, 2)
  eq('one preamp stage per channel', (flat.match(/label = linear/g) || []).length, 2)
  eq('the neutral preamp is unity in both channels',
    (flat.match(/"Mult" = 1 }/g) || []).length, 2)
  eq('the linear stage names no control it does not have',
    flat.includes('"Add"'), false)
  eq('the sink is the mixer\'s own', flat.includes('node.name = "vibranium_eq"'), true)
  eq('the chain is a smart filter', flat.includes('filter.smart = true'), true)
  eq('the graph is marked as carrying a limiter',
    flat.includes('filter.smart.limiter = true'), true)
  eq('the graph is marked as carrying preamp stages',
    flat.includes('filter.smart.preamp = true'), true)
  eq('the smart filter has a stable name',
    flat.includes('filter.smart.name = "vibranium_eq"'), true)
  eq('the smart filter targets the chosen device',
    flat.includes('filter.smart.target = { node.name = "alsa_output.x" }'), true)
  eq('the chain is not the default sink', flat.includes('priority.session = -1'), true)
  eq('the chain cannot be targeted directly', flat.includes('filter.smart.targetable = false'), true)
  eq('the playback leg has no forced target', flat.includes('target.object'), false)
  eq('the playback leg may not fall back', flat.includes('node.dont-fallback'), false)
  eq('an enabled chain has no disabled marker', flat.includes('filter.smart.disabled'), false)
  eq('the default Q is written into every filter',
    (flat.match(/"Q" = 4\.34/g) || []).length, 64)

  const customFreqs = M.frequenciesFor(8)
  customFreqs[0] = 30
  const customQs = M.autoQualities(8)
  customQs[0] = 1.5
  const custom = M.chainConfig('dev', M.flat(8), customFreqs, customQs)
  eq('a retuned band writes its centre into both channels',
    (custom.match(/"Freq" = 30/g) || []).length, 2)
  eq('a chosen Q replaces the spacing default on that band',
    (custom.match(/"Q" = 1\.50/g) || []).length, 2)
  eq('the untouched bands keep the spacing default',
    (custom.match(/"Q" = 0\.94/g) || []).length, 14)
  eq('each channel links 31 bands, its limiter and the preamp',
    (flat.match(/Out" input = /g) || []).length, 66)
  eq('the last biquad feeds the limiter',
    flat.includes('output = "b31L:Out" input = "lL:In"'), true)
  eq('the limiter feeds the preamp',
    flat.includes('output = "lL:Out" input = "pL:In"'), true)
  eq('the two chain inputs', flat.includes('inputs = [ "b0L:In" "b0R:In" ]'), true)
  eq('the two chain outputs', flat.includes('outputs = [ "pL:Out" "pR:Out" ]'), true)
  eq('64 unique biquad names', new Set(flat.match(/name = b\d+[LR]/g)).size, 64)
  eq('both limiter nodes are named', new Set(flat.match(/name = l[LR]/g)).size, 2)
  eq('both preamp nodes are named', new Set(flat.match(/name = p[LR]/g)).size, 2)

  const trimmed = M.chainConfig('dev', M.flat(), null, null, true, 0, -6)
  eq('-6 dB is converted to amplitude in both channels',
    (trimmed.match(/"Mult" = 0\.501187/g) || []).length, 2)
  const boosted = M.chainConfig('dev', M.flat(), null, null, true, 0, 6)
  eq('+6 dB is the reciprocal amplitude',
    (boosted.match(/"Mult" = 1\.995262/g) || []).length, 2)
  const limited = M.chainConfig('dev', M.flat(), null, null, true, -6, 0)
  eq('-6 dB is the clamp amplitude in both channels',
    (limited.match(/"Min" = -0\.501187 "Max" = 0\.501187/g) || []).length, 2)

  const lifted = M.flat()
  lifted[3] = 6.5
  const moved = M.chainConfig('dev', lifted)
  eq('the saved gain is baked into both channels',
    (moved.match(/Gain" = 6\.50/g) || []).length, 2)
  eq('the moved band is the one named',
    moved.includes('name = b3L') && moved.includes('name = b3R'), true)

  const off = M.chainConfig('alsa_output.x', M.flat(), null, null, false)
  eq('a chain started off marks the smart filter disabled',
    off.includes('filter.smart.disabled = true'), true)

  eq('a malformed ladder still writes the default count',
    (M.chainConfig('dev', 'nope').match(/label = bq_peaking/g) || []).length, 64)

  const eight = M.chainConfig('dev', M.flat(8))
  eq('an 8-band chain has 16 biquads',
    (eight.match(/label = bq_peaking/g) || []).length, 16)
  eq('an 8-band chain has 18 links', (eight.match(/Out" input = /g) || []).length, 18)
  eq('an 8-band chain ends at its preamp',
    eight.includes('outputs = [ "pL:Out" "pR:Out" ]'), true)
  eq('an 8-band limiter follows b7',
    eight.includes('output = "b7L:Out" input = "lL:In"'), true)
  eq('an 8-band preamp follows its limiter',
    eight.includes('output = "lL:Out" input = "pL:In"'), true)
  eq('an 8-band chain uses its wider Q', eight.includes('"Q" = 0.94'), true)
  eq('the count can come from the gains array', eight.includes('name = b7L'), true)

  const four = M.chainConfig('dev', M.flat(4))
  eq('a 4-band chain has 8 biquads',
    (four.match(/label = bq_peaking/g) || []).length, 8)
  eq('a 4-band chain has 10 links', (four.match(/Out" input = /g) || []).length, 10)
  eq('a 4-band chain ends at its preamp',
    four.includes('outputs = [ "pL:Out" "pR:Out" ]'), true)
})

finish()
