#!/usr/bin/env node
import fs from 'node:fs'
import os from 'node:os'
import { fileURLToPath, pathToFileURL } from 'node:url'

if (!process.env.VB_TEST_RUN_ID && !process.env.VB_TEST_ISOLATED) {
  const root = fs.mkdtempSync(`${os.tmpdir()}/vb-node-suite-`)
  process.env.VB_TEST_ISOLATED = '1'
  process.env.VB_TEST_AUTO_ROOT = root
  for (const name of ['home', 'config', 'cache', 'state', 'data', 'run', 'tmp']) {
    fs.mkdirSync(`${root}/${name}`, { recursive: true })
  }
  process.env.HOME = `${root}/home`
  process.env.XDG_CONFIG_HOME = `${root}/config`
  process.env.XDG_CACHE_HOME = `${root}/cache`
  process.env.XDG_STATE_HOME = `${root}/state`
  process.env.XDG_DATA_HOME = `${root}/data`
  process.env.XDG_RUNTIME_DIR = `${root}/run`
  process.env.TMPDIR = `${root}/tmp`
  process.env.VIBRANIUM_STATE = `${root}/state/vibranium`
  process.env.VIBRANIUM_CACHE = `${root}/cache/vibranium`
  process.env.VIBRANIUM_RUNTIME = `${root}/run/vibranium`
  process.env.QT_QPA_PLATFORM = 'offscreen'
  process.env.NO_COLOR = '1'
  for (const key of ['DBUS_SESSION_BUS_ADDRESS', 'DBUS_SYSTEM_BUS_ADDRESS', 'WAYLAND_DISPLAY', 'DISPLAY', 'HYPRLAND_INSTANCE_SIGNATURE']) delete process.env[key]
}

process.env.VB_REPO_ROOT ||= fileURLToPath(new URL('../../../../../../../', import.meta.url)).replace(/\/$/, '')
process.env.VB_LEGACY_SUITE_DIR = fileURLToPath(new URL('../../../../../../../tests/shell/fixtures/js/', import.meta.url)).replace(/\/$/, '')
const __VB_LEGACY_DIR__ = process.env.VB_LEGACY_SUITE_DIR || path.resolve(process.env.VB_REPO_ROOT, 'tests/shell/fixtures/js')
// Suite: marquee - the shared scroll gate.
//
// Scrolling a clipped title is how the full text is read at all. The animation
// setting governs motion, not whether the text can be revealed, so the gate is
// overflow alone. These tests pin that split at the primitive rather than
// relying on every QML caller to remember it.
import path from 'node:path'
import { loadLib } from '../../../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, group, eq, is, contains, notContains, finish } from '../../../../../../../tests/shell/lib/assert.mjs'

const SHELL = path.resolve(__VB_LEGACY_DIR__, '..', '..', '..', '..', 'shell')
const M = loadLib(path.join(SHELL, '../src/ui-kit/Vibranium/Common/Ui/Marquee.js'))
const DI = fs.readFileSync(path.join(SHELL, 'features', 'bar', 'modules',
  'Downloader', 'DownloaderIsland.qml'), 'utf8')
const NI = fs.readFileSync(path.join(SHELL, 'features', 'bar', 'modules',
  'NowPlaying', 'NowPlayingIsland.qml'), 'utf8')
const LE = fs.readFileSync(path.join(SHELL, 'features', 'launcher',
  'LauncherEntry.qml'), 'utf8')
const CE = fs.readFileSync(path.join(SHELL, 'features', 'clipboard', 'ClipboardEntry.qml'), 'utf8')
const SL = fs.readFileSync(path.join(SHELL, '../src/ui-kit/Vibranium/Common/Ui/ScrollLabel.qml'), 'utf8')

suite('marquee', 'the shared text-scroll overflow gate')

section('scrollable')
group('overflow is the only gate', () => {
  eq('a real overflow scrolls', M.scrollable(24), true)
  eq('half a pixel is not an overflow', M.scrollable(0.5), false)
  eq('just over half a pixel scrolls', M.scrollable(0.6), true)
  eq('zero does not scroll', M.scrollable(0), false)
  eq('negative overflow does not scroll', M.scrollable(-10), false)
  eq('a non-number does not scroll', M.scrollable(NaN), false)
  eq('infinity does not scroll', M.scrollable(Infinity), false)
  eq('a numeric string works', M.scrollable('12'), true)
})

section('legMs keeps a linear reading pace')
group('duration is proportional to distance, with only a small floor', () => {
  eq('the floor', M.legMs(0), 250)
  eq('a short overflow still gets the floor', M.legMs(-5), 250)
  eq('a short leg is proportional', M.legMs(50), 1200)
  eq('twice the distance takes twice the time', M.legMs(200), 2 * M.legMs(100))
  eq('a long overflow is not capped', M.legMs(100000), 2400000)
  eq('a malformed overflow uses the floor', M.legMs(NaN), 250)
})

section('returnMs - a handed-back title parks on the same linear pace, faster')
group('the return scales with distance but runs at a fraction of a leg', () => {
  is('the library publishes the return pace', M.returnMs,
    (v) => typeof v === 'function', 'a function')
  eq('a short distance lands near the floor', M.returnMs(10), 120)
  eq('a further offset takes longer', M.returnMs(200) > M.returnMs(50), true)
  eq('a long return keeps the same fraction of the leg', M.returnMs(100000), 192000)
  eq('a malformed distance uses the floor', M.returnMs(NaN), 120)
  eq('the return is much quicker than the leg over the same distance',
    M.returnMs(200) < M.legMs(200), true)
  eq('the factor is published too', M.RETURN_FACTOR, 0.08)
})

section('endpointPauseMs - one published dwell for every marquee row')
group('the pause is one named value in the shared library', () => {
  is('Marquee publishes endpointPauseMs', M.endpointPauseMs,
    (v) => typeof v === 'function', 'a function')
  eq('the shared endpoint pause is 400ms',
    typeof M.endpointPauseMs === 'function' ? M.endpointPauseMs() : null, 400)
  eq('the constant is published too', M.ENDPOINT_PAUSE_MS, 400)
})
group('no call site carries a pause literal', () => {
  notContains('DownloaderIsland has no literal 400ms pause', DI, 'duration: 400')
  notContains('NowPlayingIsland has no literal 400ms endpoint', NI,
    'endpointPauseMs: 400')
  notContains('LauncherEntry has no literal 400ms endpoint either', LE,
    'endpointPauseMs: 400')
})

section('ScrollLabel owns the mechanics in one place')
group('the shared type is the only reader of the timing library', () => {
  // ScrollLabel and Marquee.js both live in Vibranium.Common.Ui now, so the
  // import is the sibling "Marquee.js", not the old../motion/ relative path.
  contains('ScrollLabel imports the shared timing library', SL,
    'import "Marquee.js" as Marquee')
  contains('the endpoint beat is the shared value', SL,
    'property int endpointPauseMs: Marquee.endpointPauseMs()')
  contains('the overflow gate is the shared one', SL,
    '&& Marquee.scrollable(overflow)')
  contains('the leg duration is the shared one', SL,
    'readonly property int legMs: Marquee.legMs(overflow)')
  eq('both endpoint beats read the shared pause',
    (SL.match(/duration: root\.endpointPauseMs/g) || []).length, 2)
  eq('both travelling legs read the shared duration',
    (SL.match(/duration: root\.legMs/g) || []).length, 2)
})
group('one reset puts the label back at the head', () => {
  contains('reset parks the label at the head', SL, 'root._offset = 0')
  eq('every content change calls reset',
    ['onOverflowChanged: root.reset()', 'onTextChanged: root.reset()',
      'Component.onCompleted: root.reset()']
      .every(s => SL.includes(s)), true)
  notContains('the gate no longer resets unconditionally', SL,
    'onScrollingChanged: root.reset()')
  contains('a stopped leg also parks at the head', SL, 'onStopped: root._offset = 0')
  contains('the rendered offset stays within the live overflow', SL,
    'x: Math.max(-root.overflow, Math.min(0, root._offset))')
})
group('an opted-in row glides back instead of snapping', () => {
  contains('the handback is opt-in on the shared type', SL,
    'property bool returnOnGateClose: false')
  contains('a closing gate takes the handback path', SL, 'root.returnToHead()')
  contains('the handback captures the interrupted offset', SL,
    'returnLeg.from = from')
  contains('the return leg lands at the head', SL, 'id: returnLeg')
  contains('its duration comes from the shared return pace', SL,
    'returnLeg.duration = Marquee.returnMs(-from)')
  eq('the return keeps the travelling curve',
    (SL.match(/easing\.type: Easing\.InOutSine/g) || []).length, 3)
  contains('the leg is driven imperatively, not by a running binding', SL,
    '// Driven only from the functions above.')
  contains('the imperative start follows the current overflow', SL,
    'if (root.scrolling && Marquee.scrollable(root.overflow))')
  contains('the label stays unwrapped until it lands', SL,
    'readonly property bool travelling: root.scrollable || root._returning')
  contains('full width for the whole handback', SL,
    'width: root.travelling ? implicitWidth : root.width')
  contains('no elide for the whole handback', SL,
    'elide: root.travelling ? Text.ElideNone : root.idleElide')
})
group('the former call sites instantiate ScrollLabel instead of hand-rolling', () => {
  eq('three Downloader rows use ScrollLabel',
    (DI.match(/\bScrollLabel \{/g) || []).length, 3)
  eq('three NowPlaying rows use ScrollLabel',
    (NI.match(/\bScrollLabel \{/g) || []).length, 3)
  contains('every Downloader row gates its own scrolling', DI,
    'scrolling: previewPaneInput.overTitle')
  contains('the playlist title gates on hover', DI,
    'scrolling: plTitleHover.hovered')
  contains('the history title gates on hover', DI,
    'scrolling: histTitleHover.hovered')
  contains('the NowPlaying title gates on marqueeEnabled and the copied link', NI,
    'scrolling: root.marqueeEnabled && !root.linkCopied')
  eq('two more NowPlaying rows gate on marqueeEnabled',
    (NI.match(/scrolling: root\.marqueeEnabled$/gm) || []).length, 2)
  eq('the NowPlaying rows keep their zero head pause',
    (NI.match(/startPauseMs: 0/g) || []).length, 3)
  notContains('Downloader no longer reads the timing library itself', DI,
    'Marquee.js')
  notContains('NowPlaying no longer reads the timing library itself', NI,
    'Marquee.js')
})

section('the launcher sub line scrolls only where it is focused')
group('current row marquees, the rest read from the left', () => {
  contains('the launcher reads ScrollLabel from qs.common', LE, 'import qs.common')
  notContains('the launcher no longer imports the timing library itself', LE,
    'Marquee.js')
  eq('one ScrollLabel carries the sub line',
    (LE.match(/\bScrollLabel \{/g) || []).length, 1)
  contains('only the current row may scroll', LE, 'scrolling: subMarquee.current')
  contains('currentness is the view cursor, not a row flag', LE,
    'row.ListView.view.currentIndex === row.index')
  contains('the shared type owns the overflow gate', LE,
    'visible: subText.scrollable')
  contains('an unfocused row elides on the right, keeping its left edge', LE,
    'elide: Text.ElideRight')
  eq('only the title still middle-elides, never the sub',
    (LE.match(/Text\.ElideMiddle/g) || []).length, 1)
})

section('the clipboard title scrolls only on the focused row')
group('the selected path row marquees, the rest read from the left', () => {
  eq('one ScrollLabel carries the title',
    (CE.match(/\bScrollLabel \{/g) || []).length, 1)
  contains('the path gate still applies', CE,
    'scrolling: row.pathLike && row.current')
  contains('currentness is the view cursor, not a row flag', CE,
    'row.ListView.view.currentIndex === row.index')
  contains('the selected row hands its scroll back when focus moves on', CE,
    'returnOnGateClose: true')
  contains('an idle title is parked at its head, not its tail', CE,
    'idleElide: Text.ElideRight')
})

finish()
