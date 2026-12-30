#!/usr/bin/env node
// Suite: features/apps/audioSettings/MixerModel.js - what a node IS, what a row is
// CALLED, and what a level prints as. (The daemon parsers that used to live
// here moved to the native backend; see src/apps/audio-settings.)
//
// A `.pragma library` with no Qt imports and no host object, so every claim in
// it is a claim about plain values: two booleans, a property map, and a
// string. Four contracts live here, and each is the difference between a row
// that is right and a row that acts on the wrong object:
//
// classify four rows out of the two booleans the API documents,
// and null for everything else - a guessed row would
// write a volume onto whatever node it landed next to
// label / iconName a fallback order, with the client-chosen node name last
// because that is the string a filter chain publishes
// volumeText a mute prints no percentage, and a percent string that
// parsePercent is not one is refused rather than coerced
//
// The parser section runs against a fixture committed in this file. There is no
// daemon read, no child process and no network here, so the suite answers the
// same on a host with no PipeWire as it does on one that has a graph running.

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import {
  suite,
  section,
  group,
  eq,
  is,
  deepEqual,
  noThrow,
  skip,
  show,
  finish,
} from '../../../../../tests/shell/lib/assert.mjs'

// The shell tree, resolved from this file's own location the way
// collections.test.mjs does. `SHELL_DIR` in the kit climbs four levels out of
// tests/shell/lib and lands beside the repo rather than in it, so a suite that
// used it would not find the library at all.
const SHELL = path.resolve(import.meta.dirname, '../../../../../shell')
const M = loadLib(path.join(SHELL, '../src/apps/audio-settings/qml/AudioSettings/MixerModel.js'))

// A node with both boolean flags present and nothing else. classify is
// documented as reading those two fields only, so this is the whole input the
// four-row table needs.
const NODE = (sink, stream, extra) => ({ isSink: sink, isStream: stream, ...extra })

suite(
  'features/apps/audioSettings/MixerModel',
  'node classification, labels, levels, the Pulse list parser',
)

// ---------------------------------------------------------------------------
section('classify - four rows from two booleans, and null for the rest')
// ---------------------------------------------------------------------------
group('the four combinations land in four different rows', () => {
  // The library's own table, which is also the tab split: a sink that is not a
  // stream is an output device, a source that is not a stream is an input
  // device, and isStream is what moves a node from the device tab to the stream
  // list under it.
  eq('isSink and isStream is a playback stream', M.classify(NODE(true, true)), 'playbackStream')
  eq('isSink alone is an output device', M.classify(NODE(true, false)), 'outputDevice')
  eq('isStream alone is a capture stream', M.classify(NODE(false, true)), 'captureStream')
  eq('neither is an input device', M.classify(NODE(false, false)), 'inputDevice')
  // Four distinct answers, so a row cannot be labelled by a kind that belongs
  // to another row.
  is('the four rows are four distinct strings', [
    M.classify(NODE(true, true)),
    M.classify(NODE(true, false)),
    M.classify(NODE(false, true)),
    M.classify(NODE(false, false)),
  ], (kinds) => new Set(kinds).size === 4, 'four distinct kinds')
})

group('classification reads the two booleans and nothing else', () => {
  // `type` is a flags value the API publishes, and a flag word read as a string
  // and substring-matched is how a node lands in the wrong row. The header says
  // it is not read at all, so a node whose type contradicts its flags classifies
  // by the flags.
  eq('a contradicting type string does not change the row', M.classify(NODE(false, true, { type: 'Sink' })), 'captureStream')
  eq('a flags number does not change the row either', M.classify(NODE(true, false, { type: 0x20 })), 'outputDevice')
  eq('a node carrying every other field still classifies', M.classify(NODE(true, true, {
    id: 310,
    nickname: 'Chromium',
    name: 'Chromium',
    properties: { 'media.name': 'Song' },
  })), 'playbackStream')
})

group('a node that cannot be placed is null, never a guess', () => {
  // null is a real answer here rather than a failure: a dropped node is invisible
  // in the mixer, while a guessed row would act on a node the user never picked.
  eq('null', M.classify(null), null)
  eq('undefined', M.classify(undefined), null)
  eq('an object with no flags at all', M.classify({}), null)
  eq('one flag of two', M.classify({ isSink: true }), null)
  eq('the other flag alone', M.classify({ isStream: true }), null)
  // The gate is `typeof === "boolean"`, so anything a truthiness check would
  // accept is refused here: a 0 is not a false, it is a number.
  eq('a string-valued flag', M.classify({ isSink: 'true', isStream: false }), null)
  eq('a numeric flag', M.classify({ isSink: 1, isStream: 0 }), null)
  eq('a null flag', M.classify({ isSink: null, isStream: true }), null)
  eq('a flag read as undefined on a present object', M.classify({ isSink: undefined, isStream: true }), null)
  // A node whose flag read throws is a destroyed handle, which is the same
  // answer: a binding must not fault on it.
  eq('a node whose flag read throws', M.classify({
    get isSink() { throw new Error('handle deleted') },
    isStream: false,
  }), null)
  // The two kind predicates read a null as "not a kind", so a caller that
  // branches on the predicate after a null classification takes the drop path
  // rather than the device path.
  eq('a null kind is not a device kind', M.isDeviceKind(null), false)
  eq('a null kind is not a stream kind', M.isStreamKind(null), false)
})

group('the kind predicates split the four rows the way the tabs do', () => {
  eq('the device rows', [M.isDeviceKind('outputDevice'), M.isDeviceKind('inputDevice')], [true, true])
  eq('the stream rows', [M.isStreamKind('playbackStream'), M.isStreamKind('captureStream')], [true, true])
  eq('a device row is not a stream', M.isStreamKind('outputDevice'), false)
  eq('a stream row is not a device', M.isDeviceKind('captureStream'), false)
  // Both vocabularies are closed and exact, so a misspelled or invented kind is
  // refused rather than drawn as a row of its own.
  eq('a near-miss spelling', M.isDeviceKind('outputdevice'), false)
  eq('an unknown kind', M.isDeviceKind('device'), false)
  eq('the empty string', M.isDeviceKind(''), false)
  eq('undefined', M.isStreamKind(undefined), false)
  eq('a number', M.isStreamKind(1), false)
})

// ---------------------------------------------------------------------------
section('labels - a fallback order, with the client-chosen name last')
// ---------------------------------------------------------------------------
group('the display name takes the first rung that carries text', () => {
  // The order is nickname, then the hardware description, then the media name,
  // then the node's own name. The first three are things the driver or the
  // media stack wrote; the fourth is what the application chose to call itself.
  eq('a nickname wins', M.label(NODE(true, false, {
    nickname: 'Speakers',
    description: 'Built-in Audio Analog Stereo',
    properties: { 'media.name': 'System Sounds' },
    name: 'alsa_output.pci-0000_00_1f.3.analog-stereo',
  })), 'Speakers')
  eq('a blank nickname falls through to the description', M.label(NODE(true, false, {
    nickname: '',
    description: 'Built-in Audio Analog Stereo',
    properties: { 'media.name': 'System Sounds' },
    name: 'alsa_output.pci-0000_00_1f.3.analog-stereo',
  })), 'Built-in Audio Analog Stereo')
  eq('a blank description falls through to the media name', M.label(NODE(true, false, {
    nickname: '',
    description: '',
    properties: { 'media.name': 'System Sounds' },
    name: 'alsa_output.pci-0000_00_1f.3.analog-stereo',
  })), 'System Sounds')
  eq('with nothing above it, the node name is the label', M.label(NODE(true, false, {
    nickname: '',
    description: '',
    properties: {},
    name: 'alsa_output.pci-0000_00_1f.3.analog-stereo',
  })), 'alsa_output.pci-0000_00_1f.3.analog-stereo')
  // Every rung is trimmed, so a name the daemon printed with padding does not
  // render as a row with a leading space.
  eq('a padded nickname is trimmed', M.label(NODE(true, false, { nickname: '  Desk speakers  ', description: 'x' })), 'Desk speakers')
  eq('whitespace alone is not a name', M.label(NODE(true, false, { nickname: '   ', description: 'Real' })), 'Real')
  eq('a padded description is trimmed', M.label(NODE(true, false, { nickname: '', description: '  Built-in  ' })), 'Built-in')
  eq('a padded node name is trimmed', M.label(NODE(true, false, { name: '  alsa_output  ' })), 'alsa_output')
})

group('a rung that is not a string is skipped like an empty one', () => {
  // A PipeWire string property is a string and a deleted QObject reads as
  // undefined, so both have to fall through rather than print "undefined".
  eq('a numeric nickname', M.label(NODE(true, false, { nickname: 7, description: 'Real' })), 'Real')
  eq('a null nickname', M.label(NODE(true, false, { nickname: null, description: 'Real' })), 'Real')
  eq('a numeric media name in the property map', M.label(NODE(true, false, {
    properties: { 'media.name': 42 },
    name: 'alsa_output',
  })), 'alsa_output')
  eq('a non-string property map', M.label(NODE(true, false, { properties: null, name: 'alsa_output' })), 'alsa_output')
  eq('a property map that is not an object at all', M.label(NODE(true, false, { properties: 'x', name: 'alsa_output' })), 'alsa_output')
  // The graph id is not a name. A row labelled "95" would be a node id printed
  // as if the user had named it, which is graph state rather than a label.
  eq('a node with only an id has no label', M.label(NODE(true, false, { id: 95 })), '')
  eq('and the id does not become one either', M.label(NODE(true, false, { id: '95', name: 5 })), '')
})

group('a node with nothing to name it answers ""', () => {
  // "" is the documented answer, and it is what a row binds a glyph to when
  // there is no text to show.
  eq('an empty object', M.label({}), '')
  eq('null', M.label(null), '')
  eq('undefined', M.label(undefined), '')
  eq('a numeric node name', M.label({ name: 42 }), '')
  eq('a whitespace-only node name', M.label({ name: '   ' }), '')
  // A node whose field read throws is a deleted handle. The label is a string in
  // a QML binding, so a throw here would be a warning on stderr and an
  // undefined row on screen.
  eq('a node whose nickname read throws', M.label({
    get nickname() { throw new Error('handle deleted') },
    description: 'Real',
  }), '')
  eq('a node whose property read throws', M.label({
    nickname: '',
    description: '',
    name: 'alsa_output',
    get properties() { throw new Error('handle deleted') },
  }), 'alsa_output')
})

group('the app name asks who is playing, in the stream-shaped order', () => {
  // This is the primary line of a stream row and `label` is its last resort,
  // so the two share a vocabulary: application.name, then media.name, then the
  // same four-rung label.
  eq('the application name wins', M.appName(NODE(true, true, {
    properties: { 'application.name': 'Firefox', 'media.name': 'Sound Tab' },
  })), 'Firefox')
  eq('a blank application name falls through to the media name', M.appName(NODE(true, true, {
    properties: { 'application.name': '', 'media.name': 'Sound Tab' },
  })), 'Sound Tab')
  eq('with neither property, the label order takes over', M.appName(NODE(true, true, {
    properties: {},
    nickname: 'Speakers',
  })), 'Speakers')
  eq('and the label order reaches the node name last', M.appName(NODE(true, true, {
    properties: {},
    name: 'alsa_input.usb-microphone',
  })), 'alsa_input.usb-microphone')
  // media.title is what is playing, not who is playing it, so it is not an app
  // name.
  eq('a media title is not an app name', M.appName(NODE(true, true, { properties: { 'media.title': 'A Song' } })), '')
  eq('null', M.appName(null), '')
  eq('an empty object', M.appName({}), '')
})

group('a media name never falls back to node.name', () => {
  // The deliberate rule, stated in the header: `node.name` is client-supplied
  // text and is also the string a filter chain publishes, so the secondary line
  // answers "" rather than filling itself with an application-chosen token.
  eq('the media name is preferred', M.mediaName(NODE(true, true, {
    properties: { 'media.name': 'Sound Tab', 'media.title': 'A Song' },
  })), 'Sound Tab')
  eq('a media title is the second rung', M.mediaName(NODE(true, true, {
    properties: { 'media.name': '', 'media.title': 'A Song' },
  })), 'A Song')
  eq('a node name is never a media name', M.mediaName(NODE(true, true, {
    properties: {},
    name: 'Chromium',
  })), '')
  eq('a nickname is never a media name', M.mediaName(NODE(true, true, {
    properties: {},
    nickname: 'Speakers',
  })), '')
  eq('a description is never a media name', M.mediaName(NODE(true, true, { description: 'Built-in' })), '')
  eq('null', M.mediaName(null), '')
  eq('an empty object', M.mediaName({}), '')
})

group('the icon name reads client data, then device data, then the graph class', () => {
  // Ordered so the most specific answer wins: what the application chose for
  // itself, then what the driver chose for the device, then the graph's own
  // class, and only then the node's own name. The result is a NAME, not a path,
  // so the caller resolves it through the shell icon set and a miss degrades to
  // the generic glyph rather than to a broken image.
  eq('the application icon name wins', M.iconName(NODE(true, true, {
    properties: {
      'application.icon_name': 'firefox',
      'device.icon_name': 'audio-headphones',
      'media.class': 'Stream/Output/Audio',
    },
  })), 'firefox')
  // The daemon spells this key both ways depending on the driver, so both
  // spellings are candidates rather than one being a near-miss refusal.
  eq('the dashed spelling is the same candidate', M.iconName(NODE(true, true, {
    properties: { 'application.icon-name': 'firefox', 'device.icon_name': 'audio-headphones' },
  })), 'firefox')
  eq('the device icon name is the next candidate', M.iconName(NODE(true, true, {
    properties: {
      'application.icon_name': '',
      'device.icon_name': 'audio-headphones',
      'media.class': 'Stream/Output/Audio',
    },
  })), 'audio-headphones')
  eq('the dashed device spelling too', M.iconName(NODE(true, true, {
    properties: { 'device.icon-name': 'audio-headphones' },
  })), 'audio-headphones')
  // The class is the only candidate that is correct for a node with no
  // application behind it - a device row has no client of its own.
  eq('a sink class becomes the speaker glyph', M.iconName(NODE(true, false, {
    properties: { 'media.class': 'Audio/Sink' },
  })), 'speaker')
  eq('a playback stream class becomes the music glyph', M.iconName(NODE(true, true, {
    properties: { 'media.class': 'Stream/Output/Audio' },
  })), 'music')
  eq('a capture stream class becomes the mic glyph', M.iconName(NODE(false, true, {
    properties: { 'media.class': 'Stream/Input/Audio' },
  })), 'mic-on')
  eq('a source class becomes the mic glyph', M.iconName(NODE(false, false, {
    properties: { 'media.class': 'Audio/Source' },
  })), 'mic-on')
  eq('a link class becomes the link glyph', M.iconName(NODE(false, false, {
    properties: { 'media.class': 'Sink/Input/Audio' },
  })), 'link')
  eq('and the other link spelling', M.iconName(NODE(false, false, {
    properties: { 'media.class': 'Source/Output/Audio' },
  })), 'link')
})

group('a class nobody matches falls through instead of guessing a glyph', () => {
  eq('an unmapped class with a node name uses the name', M.iconName(NODE(true, true, {
    properties: { 'media.class': 'Stream/Video/Audio' },
    name: 'mpv',
  })), 'mpv')
  eq('an unmapped class with nothing else names no icon', M.iconName(NODE(true, true, {
    properties: { 'media.class': 'Stream/Video/Audio' },
  })), '')
  eq('the map is a closed vocabulary', M.iconForMediaClass('Nope'), '')
  eq('a case variant is not in it', M.iconForMediaClass('audio/sink'), '')
  eq('an unpadded class is not in it', M.iconForMediaClass(' Audio/Sink '), '')
  eq('null is not in it', M.iconForMediaClass(null), '')
  eq('a number is not in it', M.iconForMediaClass(5), '')
  eq('null node', M.iconName(null), '')
})

group('the node name is the last icon candidate, normalised to a bare token', () => {
  // The direction suffix is dropped and the leading segment is kept, because
  // that segment is the application's own token: "firefox.monitor" is
  // "firefox", and the long name a browser publishes becomes its lower-case
  // form so the icon set can answer it.
  eq('the direction suffix is stripped', M.iconName({ name: 'alsa_output.pci-0000_00_1f.3.analog-stereo' }), 'alsa_output')
  eq('a browser stream name is lower-cased', M.iconName({ name: 'Chromium Web Content' }), 'chromium web content')
  eq('the suffix and the case both go', M.iconName({ name: 'FireFox.Playback' }), 'firefox')
  // A name with no dot at all keeps its whole text, so a plain token is not
  // truncated to nothing.
  eq('a name with no dot is kept whole', M.iconName({ name: 'mpv' }), 'mpv')
  eq('an empty node name names no icon', M.iconName({ name: '' }), '')
  eq('a whitespace-only node name names no icon', M.iconName({ name: '   ' }), '')
  eq('a name that is only a suffix names no icon', M.iconName({ name: '.mono' }), '')
  eq('a monitor name names no icon', M.iconName({ name: 'alsa_output.monitor' }), '')
  // The monitor's glyph belongs to the device it watches, so a `.monitor` name
  // yields "" rather than an icon named after the node it duplicates.
  eq('a monitor name is refused even with a leading segment', M.iconName({ name: 'firefox.monitor' }), '')
  eq('null', M.iconName(null), '')
  eq('undefined', M.iconName(undefined), '')
})

group('a device with no media class but a driver description gets the generic glyph', () => {
  // device.class is what says "this is hardware", and the description is what
  // says the class glyph would be wrong for a device nobody named - a paired
  // headset has no media class and no application, so an absent icon reads as
  // a broken row rather than as hardware.
  eq('a device class with no description is headphones', M.iconName(NODE(true, false, {
    properties: { 'device.class': 'sound' },
  })), 'headphones')
  eq('a description takes precedence over the generic device glyph', M.iconName(NODE(true, false, {
    properties: { 'device.class': 'sound' },
    description: 'Built-in Audio',
  })), '')
  eq('without a device class there is nothing to key the glyph on', M.iconName(NODE(true, false, {
    properties: { 'media.class': '' },
  })), '')
  // An application icon still wins over the generic device glyph.
  eq('an application icon beats the generic device glyph', M.iconName(NODE(true, false, {
    properties: { 'device.class': 'sound', 'application.icon_name': 'firefox' },
  })), 'firefox')
})

group('isMonitorName is the one suffix rule both callers read', () => {
  // PipeWire makes one node object per monitor and names it after the device it
  // watches with a `.monitor` suffix. The icon fallback uses it to refuse a
  // duplicate glyph; the parser uses it to split a source from its monitor.
  // Both answers come from this function, so both change together.
  eq('a monitor name', M.isMonitorName('alsa_output.pci-0000_00_1f.3.analog-stereo.monitor'), true)
  eq('a padded monitor name', M.isMonitorName('  alsa_output.monitor  '), true)
  eq('a bare suffix', M.isMonitorName('.monitor'), true)
  eq('the device name itself', M.isMonitorName('alsa_output'), false)
  eq('a name that only starts like one', M.isMonitorName('monitoring'), false)
  eq('a name that ends near one', M.isMonitorName('monitor2'), false)
  eq('an empty string', M.isMonitorName(''), false)
  eq('null', M.isMonitorName(null), false)
  eq('undefined', M.isMonitorName(undefined), false)
  eq('a number', M.isMonitorName(5), false)
})

// ---------------------------------------------------------------------------
section('levels - a percentage on the way out, a number on the way back')
// ---------------------------------------------------------------------------
group('a level prints as a whole percentage', () => {
  eq('unity volume', M.percentText(1), '100%')
  eq('a fraction of unity', M.percentText(0.42), '42%')
  eq('silence', M.percentText(0), '0%')
  eq('a tiny fraction rounds down', M.percentText(0.004), '0%')
  eq('a tiny fraction rounds up', M.percentText(0.005), '1%')
  eq('just under unity', M.percentText(0.999), '100%')
  eq('a negative level keeps its sign', M.percentText(-0.5), '-50%')
  eq('a negative fraction that rounds to zero loses the sign', M.percentText(-0.004), '0%')
})

group('an over-unity level is not clamped to a hundred', () => {
  // A mixer row can be above unity - a filter chain raises a stream's gain, and
  // a device with headroom accepts it. Printing 100% there would be a claim the
  // mixer is not making, and it would hide the level the user set.
  eq('half over unity', M.percentText(1.5), '150%')
  eq('double unity', M.percentText(2), '200%')
  eq('an unrepresentable multiplier is still printed', M.percentText(100), '10000%')
  eq('and the row reads the same way unmuted', M.volumeText(1.5, false), '150%')
})

group('a muted row prints no percentage at all', () => {
  // A percentage beside a mute would be rating a level nobody is hearing, so the
  // mute is the whole readout and the level is not printed next to it.
  eq('a muted half-volume row', M.volumeText(0.42, true), 'Muted')
  eq('a muted over-unity row', M.volumeText(1.5, true), 'Muted')
  eq('a muted silence', M.volumeText(0, true), 'Muted')
  // The mute is the whole answer even when the volume beside it is unusable, so
  // a mute can never print an empty percentage.
  eq('a muted row with an unusable volume', M.volumeText('abc', true), 'Muted')
  eq('a muted row with no volume', M.volumeText(undefined, true), 'Muted')
  // The mute flag is an argument, so a call that passes neither prints no level
  // and names no mute: neither branch is taken from an unassigned argument.
  eq('a row with no arguments at all is blank, not muted', M.volumeText(), '')
  // The flag is `=== true`, so an unassigned mute property does not mute.
  eq('no mute flag at all', M.volumeText(0.42), '42%')
  eq('an undefined mute flag', M.volumeText(0.42, undefined), '42%')
  eq('a false mute flag', M.volumeText(0.42, false), '42%')
  eq('a truthy non-boolean is not a mute', M.volumeText(0.42, 'true'), '42%')
  eq('a numeric one is not a mute either', M.volumeText(0.42, 1), '42%')
})

group('unmuted is exactly the percentage half, so the two cannot disagree', () => {
  // volumeText is percentText plus the mute branch. Sharing the function is the
  // whole point: a row's digits and the digits a caller parses come from one
  // place, so they cannot drift apart.
  for (const v of [0, 0.005, 0.42, 1, 1.5, 2]) {
    eq(`an unmuted ${show(v)} row is percentText(${show(v)})`, M.volumeText(v, false), M.percentText(v))
  }
  eq('and the mute branch is the only difference', [M.volumeText(0.42, true), M.volumeText(0.42, false)], ['Muted', '42%'])
})

group('an unusable level prints nothing rather than NaN%', () => {
  // The readout is a string in a QML binding, so "" is what a row renders as no
  // text. Anything else would put "NaN%" on screen.
  // Named rather than rendered, because show prints NaN and both infinities as
  // the same "null", and three identical assertion labels would hide which
  // shape each one exercises.
  const notLevels = [
    ['NaN', NaN],
    ['Infinity', Infinity],
    ['-Infinity', -Infinity],
    ['a word', 'abc'],
    ['null', null],
    ['undefined', undefined],
    ['true', true],
    ['an array', []],
    ['an object', {}],
  ]
  for (const [what, v] of notLevels) {
    eq(`${what} is not a level`, M.percentText(v), '')
  }
  eq('and the row inherits that', M.volumeText('abc', false), '')
  // Number is applied verbatim to a string, so a numeric string is a level and
  // anything else Number rejects is not. This is the asymmetry with
  // parsePercent below: one coerces and the other refuses.
  eq('a numeric string is a level', M.percentText('0.42'), '42%')
  eq('Number() decides, so a padded string keeps its value', M.percentText(' 42 '), '4200%')
  eq('a percent-suffixed string is not a level to Number()', M.percentText('42%'), '')
  eq('the empty string is zero to Number()', M.percentText(''), '0%')
  eq('a whitespace string is zero to Number()', M.percentText('  '), '0%')
})

group('parsePercent reads back exactly what percentText prints', () => {
  for (const v of [0, 0.42, 1, 1.5, 2]) {
    eq(`"${M.percentText(v)}" parses to ${M.percentText(v).slice(0, -1)}`, M.parsePercent(M.percentText(v)), v * 100)
  }
  eq('the trailing percent sign is optional', M.parsePercent('42'), 42)
  eq('surrounding space is trimmed', M.parsePercent('  42  '), 42)
  eq('space inside the pair is trimmed', M.parsePercent(' 42 % '), 42)
  eq('unity', M.parsePercent('100%'), 100)
  eq('over unity', M.parsePercent('150%'), 150)
  eq('silence', M.parsePercent('0%'), 0)
  eq('leading zeros are a number', M.parsePercent('00042%'), 42)
  eq('a fraction is kept', M.parsePercent('0.5%'), 0.5)
  eq('a signed value is kept', M.parsePercent('-5%'), -5)
  eq('an explicit plus is kept', M.parsePercent('+5%'), 5)
  eq('a negative zero reads as zero', M.parsePercent('-0%'), 0)
})

group('a percent string that is not one is refused, not coerced', () => {
  // The one place a level is read back out of text rather than off the node is
  // the place a wrong answer would be written back as a volume, so every shape
  // the grammar does not cover answers null and leaves the level alone.
  const refused = [
    ['', 'the empty string'],
    ['   ', 'a whitespace-only string'],
    ['%', 'a bare percent sign'],
    [' %', 'a percent sign with nothing before it'],
    ['42%%', 'two percent signs'],
    ['4 2%', 'a space inside the digits'],
    ['4.2.3', 'two decimal points'],
    ['1e3', 'exponent notation'],
    ['.5%', 'a fraction with no leading digit'],
    ['1.', 'a trailing decimal point'],
    ['42 %x', 'trailing text'],
    ['abc', 'a word'],
    ['0x10', 'a hexadecimal literal'],
    ['Infinity', 'a non-number keyword'],
    ['--5%', 'a doubled sign'],
    ['42,5%', 'a decimal comma'],
    ['4\t2%', 'a tab inside the digits'],
    ['42%%', 'a doubled suffix on digits'],
  ]
  for (const [value, what] of refused) {
    eq(`${what} is refused`, M.parsePercent(value), null)
  }
  eq('null is refused', M.parsePercent(null), null)
  eq('undefined is refused', M.parsePercent(undefined), null)
  eq('a number is not a percent string', M.parsePercent(42), null)
  eq('a boolean is not a percent string', M.parsePercent(true), null)
  eq('an object is not a percent string', M.parsePercent({}), null)
  eq('nothing is coerced to zero', M.parsePercent(''), null)
  eq('and a refused read is null, so a caller can branch on it', M.parsePercent('4.2.3'), null)
})

// The Pulse-index parser and card parser that used to live here moved to the
// native backend with the rest of the audio graph: device enumeration,
// profiles and stream routing are now PipeWire-native in C++ and covered by
// the native unit tests (src/apps/audio-settings/tests) and the isolated
// protocol suite, not by a stdout parser. What remains here is the
// presentation model - classification, labels, levels and card-shape policy
// over plain values, which is what this library still owns.

// ---------------------------------------------------------------------------
section('disabledDeviceNodes - the cards the graph has no node for')
// ---------------------------------------------------------------------------

// A card as parseCardProfiles publishes one. The disable profile is index 0 and
// carries no sink and no source, which is what makes it the profile that takes
// the device out of the graph rather than a mode it can play in.
const CARD = (over) => ({
  index: 0,
  name: 'alsa_card.pci',
  driver: 'module-alsa-card',
  description: 'Built-in Audio',
  active: 'off',
  objectId: '902',
  alsa: '',
  key: 'card:902',
  profiles: [
    { index: 0, name: 'off', description: 'Off (disables the device)', available: true, sinks: 0, sources: 0 },
    { index: 1, name: 'output:analog-stereo', description: 'Analog Stereo Output', available: true, sinks: 1, sources: 0 },
  ],
  ...over,
})

const CARDS = (cards, byKey) => ({ cards: cards, byKey: byKey || {}, ambiguous: {} })

const DEVICE = (over) => ({ isSink: true, isStream: false, properties: {}, ...over })

group('a disabled card is listed as a row, keyed by the card and not by an id', () => {
  const out = M.disabledDeviceNodes(CARDS([CARD()]), [])
  eq('one card with no node is one row', out.length, 1)
  eq('the row is keyed by the card', out[0].mixerKey, 'card:902')
  eq('and marked disabled, which is what tells it from a node', out[0].disabled, true)
  eq('the label is the card description', out[0].description, 'Built-in Audio')
  // `device.id` is the join nodeCardKey resolves, so the profile picker on this
  // row reaches the card it was built from.
  eq('device.id is the join back to the card', out[0].properties['device.id'], '902')
  eq('the media class follows the heading it is offered under',
    out[0].properties['media.class'], 'Audio/Sink')
  // No audio of its own: a card with no node has no volume, and a row that
  // claimed one would draw a dead fader as a live level.
  eq('the row carries no audio object', out[0].audio, null)
  eq('and is not a stream', out[0].isStream, false)
})

group('only the disable profile makes a card a row of its own', () => {
  eq('a live card is not listed', M.disabledDeviceNodes(CARDS([CARD({ active: 'output:analog-stereo' })]), []).length, 0)
  eq('a card whose profile was never read is not listed either',
    M.disabledDeviceNodes(CARDS([CARD({ active: '' })]), []).length, 0)
})

group('a card a device already names is not listed twice', () => {
  eq('the same key claims the card',
    M.disabledDeviceNodes(CARDS([CARD()]), [DEVICE({ properties: { 'device.id': '902' } })]).length, 0)
  // A device can name its card through any of four keys, and the card publishes
  // its own under a different one: the claim is resolved THROUGH the card map
  // rather than by comparing the two spellings.
  const cards = CARDS([CARD({ key: 'alsa:1' })], { 'card:902': CARD({ key: 'alsa:1' }) })
  eq('a claim through another key form still claims it',
    M.disabledDeviceNodes(cards, [DEVICE({ properties: { 'device.id': '902' } })]).length, 0)
  eq('and the card is listed when the device is gone',
    M.disabledDeviceNodes(cards, [DEVICE({ properties: { 'device.id': '904' } })]).length, 1)
})

group('the heading comes from what the card offers, not from a node flag', () => {
  const output = M.disabledDeviceNodes(CARDS([CARD()]), [])
  eq('a card with a sink profile is an output row', output[0].isSink, true)
  const input = M.disabledDeviceNodes(CARDS([CARD({ profiles: [
    { index: 0, name: 'off', description: 'Off (disables the device)', available: true, sinks: 0, sources: 0 },
    { index: 1, name: 'input:analog-stereo', description: 'Analog Stereo Input', available: true, sinks: 0, sources: 1 },
  ] })]), [])
  eq('a card with a source profile is an input row', input[0].isSink, false)
  eq('and wears the source class', input[0].properties['media.class'], 'Audio/Source')
  // One row, not two: two rows over one profile list would be two pickers.
  const duplex = M.disabledDeviceNodes(CARDS([CARD({ profiles: [
    { index: 0, name: 'off', description: 'Off (disables the device)', available: true, sinks: 0, sources: 0 },
    { index: 1, name: 'output:analog-stereo+input:analog-stereo', description: 'Duplex', available: true, sinks: 1, sources: 1 },
  ] })]), [])
  eq('a duplex card is one row', duplex.length, 1)
  eq('offered under the output heading', duplex[0].isSink, true)
  eq('a card with nothing but the disable profile has no row',
    M.disabledDeviceNodes(CARDS([CARD({ profiles: [{ index: 0, name: 'off', description: 'Off', available: true, sinks: 0, sources: 0 }] })]), []).length, 0)
})

group('a card map that was never read answers nothing rather than throwing', () => {
  eq('null cards', M.disabledDeviceNodes(null, []).length, 0)
  eq('a missing card list', M.disabledDeviceNodes({}, []).length, 0)
  eq('null devices', M.disabledDeviceNodes(CARDS([CARD()]), null).length, 1)
  eq('a null member', M.disabledDeviceNodes({ cards: [null] }, []).length, 0)
})

group('the volume half of a node reads one way for both mixer rows', () => {
  eq('a node with no audio answers no controls', M.nodeAudio({}), null)
  eq('a null node answers no controls', M.nodeAudio(null), null)
  eq('an undefined node answers no controls', M.nodeAudio(undefined), null)
  eq('an audio member that is null is no controls', M.nodeAudio({ audio: null }), null)
  is('an audio object is handed back as it is', M.nodeAudio({ audio: { volume: 0.4 } }), (a) => a.volume === 0.4, 'same object')
  eq('its volume is the fraction', M.nodeVolume({ audio: { volume: 0.4 } }), 0.4)
  eq('a node with no audio has no level', M.nodeVolume({}), 0)
  eq('a non-numeric level reads 0 rather than NaN', M.nodeVolume({ audio: { volume: 'loud' } }), 0)
  eq('an explicit mute is a mute', M.nodeMuted({ audio: { muted: true } }), true)
  eq('an explicit unmute is not', M.nodeMuted({ audio: { muted: false } }), false)
  eq('a truthy non-boolean is not a mute', M.nodeMuted({ audio: { muted: 1 } }), false)
  eq('a node with no audio is not muted', M.nodeMuted({}), false)
})

group('the effective level is the cubic UI scale over the live Props', () => {
  eq('a UI level maps to linear gain by cubing', M.linearFromLevel(0.5), 0.125)
  eq('zero and negative levels map to zero', [M.linearFromLevel(0), M.linearFromLevel(-1)], [0, 0])
  eq('an unusable level maps to zero', [M.linearFromLevel('loud'), M.linearFromLevel(NaN)], [0, 0])
  eq('a linear gain maps back through the cube root', M.levelFromLinear(0.125), 0.5)
  eq('zero and negative gains map to zero', [M.levelFromLinear(0), M.levelFromLinear(-1)], [0, 0])
  eq('channelVolumes alone give the effective level', M.nodeLevelFromProps(0, false, [0.125, 0.125]), 0.5)
  is('a legacy global volume multiplies channelVolumes',
    M.nodeLevelFromProps(0.9, true, [0.091125, 0.091125]),
    (v) => Math.abs(v - Math.cbrt(0.9 * 0.091125)) < 1e-9, 'cbrt(0.9 * 0.091125)')
  is('a node without channelVolumes falls back to the global volume',
    M.nodeLevelFromProps(0.5, true, []),
    (v) => Math.abs(v - Math.cbrt(0.5)) < 1e-9, 'cbrt(0.5)')
  eq('an unknown global volume does not zero known channels', M.nodeLevelFromProps(0, false, [0.125]), 0.5)
  eq('an unknown global volume with no channels reads zero', M.nodeLevelFromProps(0.5, false, []), 0)
  eq('invalid channel samples are skipped in the average', M.nodeLevelFromProps(1, true, [0.125, 'x', 0.125]), 0.5)
  eq('per-channel UI levels are cube roots in order', M.channelLevels([0.125, 0.001, 0]), [0.5, 0.1, 0])
  eq('a missing channel volume list has no channel levels', M.channelLevels(null), [])
})

section('attachedStreams - the streams a device disclosure lists')

group('the far end of a device link is a row, in either orientation', () => {
  // A stream's audio travels INTO a sink and a microphone's INTO a source, and
  // PipeWire expresses both as a link whose ends are the two nodes, so the
  // device is recognised at whichever end it sits.
  const device = { id: 95, isSink: true, isStream: false }
  const stream = { id: 310, isSink: true, isStream: true, properties: { 'application.name': 'Chromium' } }
  is('a stream feeding the device',
    M.attachedStreams([{ source: stream, target: device }], '95'),
    (out) => out.length === 1 && out[0] === stream, 'the stream itself')
  is('a stream fed by the device',
    M.attachedStreams([{ source: device, target: stream }], '95'),
    (out) => out.length === 1 && out[0] === stream, 'the stream itself')
  // A device-to-device pair is topology. The disclosure answers who plays over
  // the device, and the other device is not a player.
  eq('a device-to-device link contributes no row',
    M.attachedStreams([{ source: device, target: { id: 128, isSink: false, isStream: false } }], '95').length, 0)
  eq('a link that does not touch the device contributes nothing',
    M.attachedStreams([{ source: { id: 400, isSink: true, isStream: true }, target: { id: 401, isSink: true, isStream: false } }], '95').length, 0)
})

group("the shell's own peak taps are not applications of the device", () => {
  // A tap captures from the device it meters, so it is linked to that device.
  // The disclosure lists who plays over the device, and the shell's meter is
  // not an application there - the same test the Apps tab applies keeps it out.
  const device = { id: 128, isSink: false, isStream: false }
  const tap = {
    id: 501,
    name: 'quickshell',
    isSink: false,
    isStream: true,
    properties: { 'application.name': 'Quickshell Peak Detect', 'media.class': 'Stream/Input/Audio' },
  }
  eq('a peak tap linked to the device is not listed',
    M.attachedStreams([{ source: tap, target: device }], '128').length, 0)
  // An application's own capture stream carries the same media class and is
  // kept, so the test is the tap's identity rather than the class.
  const recorder = { id: 502, name: 'firefox', isSink: false, isStream: true, properties: { 'application.name': 'Firefox', 'media.class': 'Stream/Input/Audio' } }
  is('a real capture stream is listed',
    M.attachedStreams([{ source: device, target: recorder }], '128'),
    (out) => out.length === 1 && out[0] === recorder, 'the recorder')
})

group("the equalizer's own playback leg is plumbing, not a player", () => {
  // The filter chain plays into the hardware sink behind it, so its output leg
  // is linked to the device. The Apps tab refuses it as a virtual filter node;
  // the disclosure has to agree, or the shell's own equalizer reads as an app.
  const device = { id: 95, isSink: true, isStream: false }
  const filterLeg = {
    id: 1906,
    name: 'vibranium_eq_output',
    isSink: true,
    isStream: true,
    properties: { 'media.class': 'Stream/Output/Audio', 'node.virtual': true, 'media.name': 'Vibranium Equalizer' },
  }
  eq('a virtual filter leg linked to the device is not listed',
    M.attachedStreams([{ source: filterLeg, target: device }], '95').length, 0)
  // The chain group is the same answer when `node.virtual` is not published.
  const grouped = { ...filterLeg, properties: { 'media.class': 'Stream/Output/Audio', 'node.group': 'filter-chain-1906-1' } }
  eq('a filter-chain group is not listed either',
    M.attachedStreams([{ source: grouped, target: device }], '95').length, 0)
  // A stream that carries the same label but is not virtual is a real player.
  const plain = { ...filterLeg, properties: { 'media.class': 'Stream/Output/Audio', 'media.name': 'Vibranium Equalizer' } }
  is('a plain playback stream is listed',
    M.attachedStreams([{ source: plain, target: device }], '95'),
    (out) => out.length === 1 && out[0] === plain, 'the stream itself')
})

group('a device with no readable links answers an empty list', () => {
  const stream = { id: 310, isSink: true, isStream: true }
  const link = { source: stream, target: { id: 95, isSink: true, isStream: false } }
  eq('no links', M.attachedStreams([], '95').length, 0)
  eq('null links', M.attachedStreams(null, '95').length, 0)
  eq('undefined links', M.attachedStreams(undefined, '95').length, 0)
  eq('an object that is not a link list', M.attachedStreams({}, '95').length, 0)
  eq('an empty device key', M.attachedStreams([link], '').length, 0)
  eq('a non-string device key', M.attachedStreams([link], 95).length, 0)
  eq('a null link member', M.attachedStreams([null], '95').length, 0)
})

section('targetDevice - a route through the equalizer names the device behind it')
group('a chain target resolves to the hardware it filters', () => {
  // The route map is keyed by PipeWire id, so the chain arrives here as its
  // numeric id. The row must name the physical device the chain taps, not the
  // node WirePlumber inserted between it and the stream.
  const physical = { id: 69, name: 'alsa_output.pci-0000_2f_00.4.analog-stereo' }
  const chain = { id: 1905, name: 'vibranium_eq' }
  const devices = [physical, chain]
  is('a chain id resolves to the physical node',
    M.targetDevice(devices, '1905', 'vibranium_eq', physical), (v) => v === physical, 'physical node')
  // The older shape carried the chain's name in the map instead of its id.
  is('a chain name resolves to the physical node too',
    M.targetDevice(devices, 'vibranium_eq', 'vibranium_eq', physical), (v) => v === physical, 'physical node')
  // The facade's adopted node id is the same key the route map carries, and it
  // resolves even when the node is not in the device list at all.
  is('the adopted chain id resolves to the physical node',
    M.targetDevice([physical], '1905', 'vibranium_eq', physical, '1905'),
    (v) => v === physical, 'physical node')
  // An ordinary hardware id is not special and is returned as itself.
  is('a hardware id resolves to that hardware node',
    M.targetDevice(devices, '69', 'vibranium_eq', physical), (v) => v === physical, 'hardware node')
  // A caller with no resolved physical answer gets null, not the chain: the row
  // prints "choose device" rather than claiming the plumbing is the device.
  eq('a chain target without physical hardware is null',
    M.targetDevice(devices, '1905', 'vibranium_eq', null), null)
  eq('a chain name without physical hardware is null',
    M.targetDevice(devices, 'vibranium_eq', 'vibranium_eq', null), null)
  eq('an adopted chain id without physical hardware is null',
    M.targetDevice([physical], '1905', 'vibranium_eq', null, '1905'), null)
})

group('an absent or unreadable target is null, never a guess', () => {
  const physical = { id: 69, name: 'alsa_output.x' }
  const devices = [null, { id: 1905, name: 'vibranium_eq' }, physical]
  eq('a key no device carries', M.targetDevice(devices, '404', 'vibranium_eq', physical), null)
  eq('an empty key', M.targetDevice(devices, '', 'vibranium_eq', physical), null)
  eq('an undefined key', M.targetDevice(devices, undefined, 'vibranium_eq', physical), null)
  eq('a non-string key', M.targetDevice(devices, 69, 'vibranium_eq', physical), null)
  eq('no device list', M.targetDevice(null, '69', 'vibranium_eq', physical), null)
  eq('an object that is not a device list', M.targetDevice({}, '69', 'vibranium_eq', physical), null)
  // A node with no usable id cannot be looked up, so it does not claim the key.
  eq('a node without an id', M.targetDevice([{ name: 'alsa_output.x' }], '69', 'vibranium_eq', physical), null)
})

section('channelsMonitorable - a peak monitor needs a count, not named positions')

group('count is the whole question', () => {
  // Spotify publishes its stream with `position = [ UNK UNK ]`, which the API
  // reports as two Unknown channels. The per-channel rows cannot name those,
  // but the peak monitor captures the same unpositioned stream and matches
  // Unknown to Unknown, so the meter works. Refusing on 0 is what made
  // Spotify's meter dead while Chromium's worked.
  eq('unpositioned stereo is monitorable', M.channelsMonitorable([0, 0]), true)
  eq('positioned stereo is monitorable', M.channelsMonitorable([1, 2]), true)
  eq('no channels is not', M.channelsMonitorable([]), false)
  eq('null is not', M.channelsMonitorable(null), false)
  eq('undefined is not', M.channelsMonitorable(undefined), false)
  // The stricter question keeps its own answer: those positions are not
  // nameable, so device channel rows still report unknown.
  eq('but the same list is not channelsKnown', M.channelsKnown([0, 0]), false)
})

finish()
