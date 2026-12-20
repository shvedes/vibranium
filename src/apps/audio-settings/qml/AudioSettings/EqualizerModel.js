.pragma library

// The mixer's graphic equalizer, as data.
//
// The default ladder is the ISO 1/3-octave series from 16 Hz to 20 kHz, which
// is exactly 32 centres. That series is written out rather than interpolated:
// a logarithmic formula answers 25.1 and 31.7 for bands every implementation
// calls 25 and 31.5, and a printed frequency that disagrees with the label on
// the hardware is a worse lie than a table that has to be typed once.
//
// The mixer runs the 32-band table. The generator still accepts a count because
// the ladder spacing and the resampler are tested at other resolutions, but the
// tab and the live filter graph never ask for one: 32 is the topology.
var frequencies = [
  16, 20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500,
  630, 800, 1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000,
  10000, 12500, 16000, 20000
]

// The short print under the plot for the default ladder. One per band, so a
// band's label is looked up rather than formatted at the call site and "1.6k"
// cannot become "1.60k" in one place and "1600" in another.
var labels = [
  "16", "20", "25", "31.5", "40", "50", "63", "80", "100", "125", "160", "200",
  "250", "315", "400", "500", "630", "800", "1k", "1.25k", "1.6k", "2k", "2.5k",
  "3.15k", "4k", "5k", "6.3k", "8k", "10k", "12.5k", "16k", "20k"
]

var count = frequencies.length
var defaultCount = 32
// The model's internal range. The UI no longer exposes it; the resampler and
// the table tests still exercise other counts. Every count is spread across
// the full 16 Hz..20 kHz range; 31 and 32 are the ISO 1/3-octave series, and
// the smaller ladders are log-spaced so no count silently truncates the top
// octave.
var minCount = 4
var maxCount = 32
var counts = (function() {
  const out = []
  for (let i = 4; i <= 32; i++) out.push(i)
  return out
})()
var lowFrequency = 16
var highFrequency = 20000
// A band's centre may be moved off the generated ladder. The bounds are the
// audible span the plot draws; the Q bounds stop a typo from becoming a filter
// that rings for seconds or one so broad it swallows the whole curve.
var minQ = 0.2
var maxQ = 10

// Gains are half decibels from -24 to +24. The step is the pointer's own
// resolution on a plot a few hundred pixels tall, so a stored value can always
// be reached again by moving the pointer, and a wheel notch is the same move a
// key makes.
var minimum = -24
var maximum = 24
var step = 0.5
// The preamp is a whole-chain trim after the limiter, separate from the
// curve. It shares the gain range and half-decibel ladder so one typed value
// means the same amount whether it lands on a band or on the chain's output.
var preampMinimum = -24
var preampMaximum = 24
var preampStep = step
// The limiter is a peak ceiling, so 0 dB is full scale and only attenuation
// is useful. It clips the post-EQ peaks before the preamp trim; a ceiling below
// 0 leaves that much headroom for the trim that follows.
var limiterMinimum = -24
var limiterMaximum = 0
var limiterStep = step

function isCount(value) {
  const n = Number(value)
  return isFinite(n) && n === Math.round(n) && n >= minCount && n <= maxCount
}

function _total(value) {
  return isCount(value) ? Number(value) : defaultCount
}

// A printed centre has one decimal below 100 Hz, a whole number below a
// kilo, and a ten-hertz tick above it. 16.000000000000004 is not a frequency
// anybody reads as exact, and a label that shows the float's dust is worse
// than a rounded one.
function _rounded(f) {
  if (f < 100) return Math.round(f * 10) / 10
  if (f < 1000) return Math.round(f)
  return Math.round(f / 10) * 10
}

function frequenciesFor(value) {
  const total = _total(value)
  if (total === 32) return frequencies.slice()
  if (total === 31) return frequencies.slice(1)
  const out = []
  const ratio = Math.pow(highFrequency / lowFrequency, 1 / (total - 1))
  for (let i = 0; i < total; i++) out.push(_rounded(lowFrequency * Math.pow(ratio, i)))
  out[0] = lowFrequency
  out[total - 1] = highFrequency
  return out
}

// A bare number for the under-plot print. The unit is printed too, because a
// row of "16 20 25" over a row of faders is a quiz rather than a scale.
function _number(value) {
  const v = Number(value)
  if (v < 10) return String(Math.round(v * 100) / 100)
  if (v < 100) return String(Math.round(v * 10) / 10)
  return String(Math.round(v))
}

function _label(f) {
  if (f < 1000) return _number(f)
  return _number(f / 1000) + "k"
}

// The compact form the under-plot axis and the accessibility names use: no
// space before the unit, and a capital K. "12.5KHz" fits one 32-band cell;
// with a space it steals the neighbouring cell.
function _name(f) {
  if (f < 1000) return _number(f) + "Hz"
  return _number(f / 1000) + "KHz"
}

function labelsFor(value) {
  const total = _total(value)
  if (total === 32) return labels.slice()
  if (total === 31) return labels.slice(1)
  const freqs = frequenciesFor(total)
  const out = []
  for (let i = 0; i < total; i++) out.push(_label(freqs[i]))
  return out
}

function flat(value) {
  const total = _total(value)
  const out = []
  for (let i = 0; i < total; i++) out.push(0)
  return out
}

// The ladder's only writer of a value: snap to the step, then hold inside the
// range. Non-numbers land on 0 rather than propagating NaN into the store,
// which JSON would then save as null and read back as a cut to the floor.
function clampGain(value) {
  const v = Number(value)
  if (!isFinite(v)) return 0
  const bounded = Math.max(minimum, Math.min(maximum, v))
  return Math.round(bounded / step) * step
}

function clampPreamp(value) {
  const v = Number(value)
  if (!isFinite(v)) return 0
  const bounded = Math.max(preampMinimum, Math.min(preampMaximum, v))
  return Math.round(bounded / preampStep) * preampStep
}

// The filter graph's linear node takes amplitude, not decibels. Keeping the
// conversion here means the config writer and the live the backend writer cannot
// disagree about what -6 dB means.
function preampLinear(value) {
  return Math.pow(10, clampPreamp(value) / 20)
}

function preampLabel(value) {
  const v = clampPreamp(value)
  const shown = Math.abs(v) < preampStep / 2 ? 0 : v
  return (shown > 0 ? "+" : "") + shown.toFixed(1)
}

function clampLimiter(value) {
  const v = Number(value)
  if (!isFinite(v)) return 0
  const bounded = Math.max(limiterMinimum, Math.min(limiterMaximum, v))
  return Math.round(bounded / limiterStep) * limiterStep
}

// The clamp node's Min/Max are amplitudes, not decibels. A ceiling of -6 dB
// is 0.501187, so the graph and the live write share this conversion.
function limiterAmplitude(value) {
  return Math.pow(10, clampLimiter(value) / 20)
}

function limiterLabel(value) {
  const v = clampLimiter(value)
  const shown = Math.abs(v) < limiterStep / 2 ? 0 : v
  return (shown > 0 ? "+" : "") + shown.toFixed(1)
}

// Whatever the store hands back, as a ladder this app can draw. The count is
// the requested one when valid, otherwise the stored array's length when that
// is a supported size, otherwise the default. A missing, short, long or
// non-array value pads, cuts or resets rather than refusing: the window must
// always have a ladder to show.
function normalize(value, requested) {
  let total = defaultCount
  if (isCount(requested)) total = Number(requested)
  else if (Array.isArray(value) && isCount(value.length)) total = value.length
  const out = flat(total)
  if (!Array.isArray(value)) return out
  const n = Math.min(total, value.length)
  for (let i = 0; i < n; i++) out[i] = clampGain(value[i])
  return out
}

function isFlat(gains) {
  const ladder = normalize(gains)
  for (let i = 0; i < ladder.length; i++) {
    if (ladder[i] !== 0) return false
  }
  return true
}

// Whether every part of the ladder is at the shipped default: centre, filter
// width and gain. Flat used to mean only "all gains are zero", so a retuned
// band or a widened Q left the reset button disabled with no way back to the
// defaults. This is the one predicate the button's enabled state needs.
function isDefaultLadder(gains, frequenciesValue, qualitiesValue) {
  const ladder = sortLadder(gains, frequenciesValue, qualitiesValue)
  const total = ladder.bands.length
  const freqs = frequenciesFor(total)
  const qualities = autoQualities(total)
  for (let i = 0; i < total; i++) {
    if (ladder.bands[i] !== 0) return false
    if (Math.abs(ladder.frequencies[i] - freqs[i]) >= 0.001) return false
    if (Math.abs(ladder.qualities[i] - qualities[i]) >= 0.001) return false
  }
  return true
}

function labelAt(index, value) {
  const list = labelsFor(value)
  return list[index] === undefined ? "" : list[index]
}

// The band named under the plot and for a screen reader. It carries the unit
// the old axis print left off, so every bar says what its number means.
function nameAt(index, value) {
  const freqs = frequenciesFor(value)
  const f = freqs[index]
  return f === undefined ? "" : _name(f)
}

function clampFrequency(value) {
  const f = Number(value)
  if (!isFinite(f)) return lowFrequency
  return Math.round(Math.max(lowFrequency, Math.min(highFrequency, f)) * 100) / 100
}

function clampQuality(value) {
  const q = Number(value)
  if (!isFinite(q)) return Math.round(bandQ(defaultCount) * 100) / 100
  return Math.round(Math.max(minQ, Math.min(maxQ, q)) * 100) / 100
}

// The value every unedited band gets: the Q the ladder's own spacing implies.
function autoQualities(value) {
  const total = _total(value)
  const q = Math.round(bandQ(total) * 100) / 100
  const out = []
  for (let i = 0; i < total; i++) out.push(q)
  return out
}

// A stored frequency/Q list, repaired against the ladder it belongs to. A
// length mismatch is not repaired entry by entry: a document written for a
// different count has no mapping we can trust, so the generated ladder wins.
function normalizeFrequencies(value, requested) {
  const total = _total(requested)
  const defaults = frequenciesFor(total)
  if (!Array.isArray(value) || value.length !== total) return defaults
  const out = []
  for (let i = 0; i < total; i++) {
    const f = Number(value[i])
    out.push(isFinite(f) && f > 0 ? clampFrequency(f) : defaults[i])
  }
  return out
}

function normalizeQualities(value, requested) {
  const total = _total(requested)
  const fallback = Math.round(bandQ(total) * 100) / 100
  const out = []
  if (Array.isArray(value) && value.length === total) {
    for (let i = 0; i < total; i++) {
      const q = Number(value[i])
      out.push(isFinite(q) && q > 0 ? clampQuality(q) : fallback)
    }
    return out
  }
  for (let i = 0; i < total; i++) out.push(fallback)
  return out
}

function frequencyName(value) {
  const f = Number(value)
  return isFinite(f) && f > 0 ? _name(clampFrequency(f)) : ""
}

// The plot and the filter chain index their bands by position, so position has
// to mean frequency. A retune can leave one band past its neighbour, and a
// hand-edited or older document can be shuffled outright; sorting the three
// parallel arrays together repairs either without dropping a value. Ties keep
// their stored order, so two bands deliberately put on the same centre do not
// swap every reload.
function sortLadder(gains, frequenciesValue, qualitiesValue) {
  const ladder = normalize(gains)
  const total = ladder.length
  const freqs = normalizeFrequencies(frequenciesValue, total)
  const qualities = normalizeQualities(qualitiesValue, total)
  const order = []
  for (let i = 0; i < total; i++) order.push(i)
  order.sort(function(a, b) {
    return freqs[a] - freqs[b] || a - b
  })
  const outBands = []
  const outFreqs = []
  const outQualities = []
  for (let i = 0; i < total; i++) {
    const at = order[i]
    outBands.push(ladder[at])
    outFreqs.push(freqs[at])
    outQualities.push(qualities[at])
  }
  return { bands: outBands, frequencies: outFreqs, qualities: outQualities }
}

// The Q a ladder's spacing implies: the default every band starts with, not a
// fixed 4.3 for every count and not a ceiling on what a band may use. Each
// peaking biquad is one band wide: with r the frequency ratio between adjacent
// centres, Q = sqrt(r) / (r - 1). At the default 32 bands that is about 4.34
// (the familiar 1/3-octave 4.3); at 10 bands it is about 1.23, so the filters
// meet instead of leaving holes between broad bands. A band can override it
// with setEqualizerQuality, and chainConfig writes the stored value.
function bandQ(value) {
  const total = _total(value)
  if (total < 2) return 4.3
  const ratio = Math.pow(highFrequency / lowFrequency, 1 / (total - 1))
  return Math.sqrt(ratio) / (ratio - 1)
}

// Keep the shape when the ladder changes resolution. The target bands are
// log-spaced, so their positions map linearly onto the source ladder; a linear
// interpolation in that space is what makes an 8-band curve look like the
// 32-band one it came from. Values still land on the half-decibel ladder.
function resample(gains, toCount) {
  const total = _total(toCount)
  const source = normalize(gains)
  if (source.length === total) return source
  const out = []
  for (let i = 0; i < total; i++) {
    const pos = (i / (total - 1)) * (source.length - 1)
    const lo = Math.floor(pos)
    const hi = Math.min(source.length - 1, lo + 1)
    const t = pos - lo
    out.push(clampGain(source[lo] * (1 - t) + source[hi] * t))
  }
  return out
}

// One decimal and an explicit sign on a boost. `-0` prints without its sign:
// a gain of zero is the centre detent, not a cut of nothing.
function gainLabel(value) {
  const v = clampGain(value)
  const shown = Math.abs(v) < step / 2 ? 0 : v
  return (shown > 0 ? "+" : "") + shown.toFixed(1)
}

// A preset is one curve, not a route: output and power belong to the session
// state beside the preset directory. The file is JSON so it can be inspected,
// copied and edited, and the version is written even though there is only one
// schema today so a future reader can refuse a document it does not know.
var presetVersion = 1
var presetMaxNameLength = 64

function _presetError(reason) {
  return { ok: false, reason: reason, limiter: 0, preamp: 0,
    bands: [], frequencies: [], qualities: [] }
}

// Validate a whole preset before any of it reaches the ladder. A missing or
// short array is an incomplete document, not something to pad: the file was
// meant to describe one curve, and half of a different topology cannot be
// mapped onto this one without inventing values.
function parsePreset(text) {
  let document = null
  try { document = JSON.parse(String(text ?? "")) } catch (e) {
    return _presetError("not valid JSON")
  }
  if (document === null || typeof document !== "object" || Array.isArray(document)) {
    return _presetError("not a JSON object")
  }
  if (document.version !== undefined && document.version !== presetVersion) {
    return _presetError("unsupported version")
  }
  if (!Array.isArray(document.bands)) return _presetError("missing bands")
  if (!Array.isArray(document.frequencies)) return _presetError("missing frequencies")
  if (!Array.isArray(document.qualities)) return _presetError("missing qualities")
  if (document.bands.length !== defaultCount
      || document.frequencies.length !== defaultCount
      || document.qualities.length !== defaultCount) {
    return _presetError("needs exactly " + defaultCount + " bands")
  }
  // Preamp was added after the first preset files. Its absence is the neutral
  // chain, not an incomplete document.
  const limiter = document.limiter === undefined ? 0 : document.limiter
  if (typeof limiter !== "number" || !isFinite(limiter)
      || limiter < limiterMinimum || limiter > limiterMaximum) {
    return _presetError("limiter is out of range")
  }
  const preamp = document.preamp === undefined ? 0 : document.preamp
  if (typeof preamp !== "number" || !isFinite(preamp)
      || preamp < preampMinimum || preamp > preampMaximum) {
    return _presetError("preamp is out of range")
  }
  for (let i = 0; i < defaultCount; i++) {
    const gain = document.bands[i]
    if (typeof gain !== "number" || !isFinite(gain)
        || gain < minimum || gain > maximum) {
      return _presetError("band " + (i + 1) + " gain is out of range")
    }
    const frequency = document.frequencies[i]
    if (typeof frequency !== "number" || !isFinite(frequency)
        || frequency < lowFrequency || frequency > highFrequency) {
      return _presetError("band " + (i + 1) + " frequency is out of range")
    }
    const quality = document.qualities[i]
    if (typeof quality !== "number" || !isFinite(quality)
        || quality < minQ || quality > maxQ) {
      return _presetError("band " + (i + 1) + " Q is out of range")
    }
  }
  const ladder = sortLadder(document.bands, document.frequencies, document.qualities)
  return {
    ok: true,
    reason: "",
    limiter: clampLimiter(limiter),
    preamp: clampPreamp(preamp),
    bands: ladder.bands,
    frequencies: ladder.frequencies,
    qualities: ladder.qualities
  }
}

// The one serialized shape, sorted and snapped so a file cannot store a
// ladder the plot would have to hide. The trailing newline keeps a hand edit
// in a normal text editor from adding a "no newline at end of file" marker.
// An older file without a limiter or preamp reads as zero; every write now
// carries both so a ceiling and a chain trim survive a save/load round trip.
function presetDocument(bands, frequenciesValue, qualitiesValue, limiterValue,
  preampValue) {
  const ladder = sortLadder(bands, frequenciesValue, qualitiesValue)
  return JSON.stringify({
    version: presetVersion,
    limiter: clampLimiter(limiterValue),
    preamp: clampPreamp(preampValue),
    bands: ladder.bands,
    frequencies: ladder.frequencies,
    qualities: ladder.qualities
  }, null, 2) + "\n"
}

// A preset name is a filename stem. Refusing separators and control
// characters here is what keeps a display name from becoming a path, and the
// leading-dot rule keeps the state file and editor droppings out of the list.
// A typed ".json" suffix is accepted as the filename it names, not appended
// twice.
function presetId(value) {
  let name = String(value ?? "").trim()
  if (/\.json$/i.test(name)) name = name.slice(0, -5).trim()
  if (name === "" || name === "." || name === ".." || name.charAt(0) === ".") return ""
  if (name.length > presetMaxNameLength) return ""
  if (/[\/\\\x00-\x1f\x7f]/.test(name)) return ""
  return name
}

function presetFileName(value) {
  const id = presetId(value)
  return id === "" ? "" : id + ".json"
}

function presetFromFileName(value) {
  const file = String(value ?? "")
  if (!/\.json$/i.test(file)) return ""
  return presetId(file.slice(0, -5))
}

// Favorites are a small ordered set of preset names in the session state,
// not a field in the curve files. Normalizing on every read and write keeps
// an old document, a hand edit and a duplicate click from putting the same
// name in twice, and sorting here makes the list's alphabetical order a
// property of the data rather than of one view.
function normalizeFavorites(value) {
  if (!Array.isArray(value)) return []
  const out = []
  for (let i = 0; i < value.length; i++) {
    // Favorites are a JSON array of names, so a number is a malformed
    // entry rather than a filename stem to coerce into one.
    if (typeof value[i] !== "string") continue
    const id = presetId(value[i])
    if (id !== "" && out.indexOf(id) < 0) out.push(id)
  }
  out.sort((a, b) => a.localeCompare(b))
  return out
}

// Whether two curves are the same preset value. Both sides go through the
// ladder normalizer first, so a disabled half-step or a fractional frequency
// compared against a stored half-step is the same value rather than a dirty
// flag nobody can clear.
function sameLadder(bandsA, frequenciesA, qualitiesA,
  bandsB, frequenciesB, qualitiesB) {
  const a = sortLadder(bandsA, frequenciesA, qualitiesA)
  const b = sortLadder(bandsB, frequenciesB, qualitiesB)
  if (a.bands.length !== b.bands.length) return false
  for (let i = 0; i < a.bands.length; i++) {
    if (Math.abs(a.bands[i] - b.bands[i]) >= 0.001) return false
    if (Math.abs(a.frequencies[i] - b.frequencies[i]) >= 0.001) return false
    if (Math.abs(a.qualities[i] - b.qualities[i]) >= 0.001) return false
  }
  return true
}

// The filter-chain configuration the equalizer runs as a PipeWire client.
//
// Two chains of one peaking biquad per band, one per channel, so a band moves
// both ears by the same amount and the stereo image is not shifted by a mono
// filter. The chain is a WirePlumber SMART FILTER, not the default sink: its
// capture side carries filter.smart.target for the chosen hardware device, and
// WirePlumber links streams to it transparently. The hardware stays the
// system's default, so there is no virtual default to flash the bar and no
// stream moves when the EQ is enabled or disabled - the policy relinks them.
//
// The node names are b<band><side>, l<side> and p<side>; the live write in
// AudioSettings.qml addresses the same controls ("b3L:Gain", "lL:Max", "pL:Mult"),
// and the initial values are baked in here so a chain that starts before the
// first write is already on the saved curve, ceiling and trim.
//
// The limiter is a builtin clamp between -amplitude and +amplitude, one per
// channel, placed after the biquads and before the preamp. It is a hard peak
// ceiling rather than a lookahead limiter, which is the cheap and dependency-free
// safety stop here; the preamp can still trim the limited signal after it.
//
// The preamp is one linear stage per channel after the limiter. A linear node
// is used rather than a very broad biquad because it is exactly flat at every
// frequency: it changes level and nothing else. It is always present, even at
// 0 dB, so turning the knob can be a live write rather than a graph rebuild.
//
// `enabled` is baked in because the session unit can start a client before the
// shell has written metadata, and a config left from an earlier "on" must not
// link for even one buffer after the user switched it off. Off keeps the client
// resident and unlinked, so this is also the state every start comes up in.
function chainConfig(output, gains, frequenciesValue, qualitiesValue, enabled,
  limiterValue, preampValue) {
  const ordered = sortLadder(gains, frequenciesValue, qualitiesValue)
  const ladder = ordered.bands
  const total = ladder.length
  const freqs = ordered.frequencies
  const qualities = ordered.qualities
  const ceiling = Number(limiterAmplitude(limiterValue).toFixed(6))
  const preamp = Number(preampLinear(preampValue).toFixed(6))
  const nodes = []
  const links = []
  const inputs = []
  const outputs = []
  for (let c = 0; c < 2; c++) {
    const side = c === 0 ? "L" : "R"
    for (let i = 0; i < total; i++) {
      nodes.push('            { type = builtin name = b' + i + side
        + ' label = bq_peaking control = { "Freq" = ' + freqs[i]
        + ' "Q" = ' + qualities[i].toFixed(2) + ' "Gain" = ' + ladder[i].toFixed(2) + ' } }')
      if (i > 0) {
        links.push('            { output = "b' + (i - 1) + side + ':Out" input = "b'
          + i + side + ':In" }')
      }
    }
    nodes.push('            { type = builtin name = l' + side
      + ' label = clamp control = { "Min" = ' + -ceiling + ' "Max" = ' + ceiling + ' } }')
    // The builtin linear node exposes only Mult. Naming an Add control here
    // makes the graph reject the node, so the neutral offset is its absence,
    // not a second field.
    nodes.push('            { type = builtin name = p' + side
      + ' label = linear control = { "Mult" = ' + preamp + ' } }')
    if (total > 0) {
      links.push('            { output = "b' + (total - 1) + side
        + ':Out" input = "l' + side + ':In" }')
    }
    links.push('            { output = "l' + side
      + ':Out" input = "p' + side + ':In" }')
    inputs.push('"b0' + side + ':In"')
    outputs.push('"p' + side + ':Out"')
  }
  return [
    'context.properties = { log.level = 0 }',
    'context.spa-libs = {',
    '    audio.convert.* = audioconvert/libspa-audioconvert',
    '    support.*       = support/libspa-support',
    '}',
    'context.modules = [',
    '    { name = libpipewire-module-rt flags = [ ifexists nofail ] },',
    '    { name = libpipewire-module-protocol-native },',
    '    { name = libpipewire-module-client-node },',
    '    { name = libpipewire-module-adapter },',
    '    { name = libpipewire-module-filter-chain',
    '      args = {',
    '        node.description = "Vibranium Equalizer"',
    '        media.name = "Vibranium Equalizer"',
    '        filter.graph = {',
    '          nodes = [',
    nodes.join(",\n"),
    '          ]',
    '          links = [',
    links.join(",\n"),
    '          ]',
    '          inputs = [ ' + inputs.join(" ") + ' ]',
    '          outputs = [ ' + outputs.join(" ") + ' ]',
    '        }',
    '        capture.props = {',
    '          node.name = "vibranium_eq"',
    '          node.description = "Vibranium Equalizer"',
    '          media.class = Audio/Sink',
    '          audio.channels = 2',
    '          audio.position = [ FL FR ]',
    // Below every hardware sink in the default ranking, and not directly
    // targetable by a client: the capture node exists so the filter chain has
    // a sink to attach to, not so an app can choose it as an output.
    '          priority.session = -1',
    '          filter.smart = true',
    '          filter.smart.name = "vibranium_eq"',
    '          filter.smart.targetable = false',
    '          filter.smart.target = { node.name = ' + JSON.stringify(String(output)) + ' }',
    // Marks a chain whose graph includes the limiter and preamp stages.
    // Adoption uses it to tell a resident old graph from one that can accept
    // lL/lR and pL/pR writes.
    '          filter.smart.limiter = true',
    '          filter.smart.preamp = true',
    enabled === false ? '          filter.smart.disabled = true' : '',
    '        }',
    '        playback.props = {',
    '          node.name = "vibranium_eq_output"',
    '          node.passive = true',
    '          audio.channels = 2',
    '          audio.position = [ FL FR ]',
    '        }',
    '      }',
    '    }',
    ']',
    ''
  ].join("\n")
}
