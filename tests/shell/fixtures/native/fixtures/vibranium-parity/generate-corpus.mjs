#!/usr/bin/env node
// Golden-corpus generator for the vibranium native parity suite.
//
// Runs the REAL SettingsLib.js / HyprlandEditor.js (through the
// project's qmlloader) plus the daemon's own bridge composition logic
// extracted verbatim from the Qt daemon's jsbridge.cpp (the kBridgeQml
// transact/resolveRead functions), and records exact
// input -> output bytes for every case. The corpus is the contract
// the native C++ port must match byte-for-byte; expectations are
// never hand-written here, they are whatever the JS produced.
//
// Usage: node generate-corpus.mjs --bridge <jsbridge.cpp> (writes
// corpus.json alongside). The bridge no longer ships in the tree; pass
// the file from a checkout that still carries it.

import fs from 'node:fs'
import path from 'node:path'
import vm from 'node:vm'
import crypto from 'node:crypto'
import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'

import { loadLib } from '../../../../lib/qmlloader.mjs'

const here = path.dirname(fileURLToPath(import.meta.url))
const repoRoot = path.resolve(here, '../../../../../..')
const settingsDir = path.join(repoRoot, 'shell/common/settings')

const SL = loadLib(path.join(settingsDir, 'SettingsLib.js'))
const HE = loadLib(path.join(settingsDir, 'HyprlandEditor.js'))
if (!SL || !HE) throw new Error('settings libraries failed to load')

const catalogText = fs.readFileSync(path.join(settingsDir, 'catalog.jsonc'), 'utf8')
const bridgeAt = process.argv.indexOf('--bridge')
const bridgePath = bridgeAt >= 0 ? path.resolve(process.argv[bridgeAt + 1] || '') : ''
if (!bridgePath || !fs.existsSync(bridgePath)) throw new Error('usage: generate-corpus.mjs --bridge <jsbridge.cpp>')

// --- the daemon bridge composition logic, extracted verbatim --------
function loadBridge() {
  const cpp = fs.readFileSync(bridgePath, 'utf8')
  const start = cpp.indexOf('R"VBQML(')
  const end = cpp.indexOf(')VBQML"', start)
  if (start < 0 || end < 0) throw new Error('daemon bridge QML not found')
  let src = cpp.slice(start + 'R"VBQML('.length, end)
  src = src.replace(/^[ \t]*import\s+[^\n]*\n/gm, '')
  src = src.replace(/property\s+(var|bool|int|string|real)\s+[^\n]*\n/g, '')
  src = src.replace(/QtObject\s*\{/, '')
  const lines = src.split('\n')
  for (let i = lines.length - 1; i >= 0; i--) {
    if (lines[i].trim() === '}') { lines.splice(i, 1); break }
  }
  src = 'let _schema = null\nlet _hyprSchema = null\nlet _loaded = false\nlet _hyprLoaded = false\n'
    + lines.join('\n')
  const holder = { console, SL }
  const ctx = vm.createContext(holder)
  vm.runInContext(src, ctx, { filename: 'vibranium-bridge-extracted.js' })
  return ctx
}

const bridge = loadBridge()
const loaded = JSON.parse(bridge.loadCatalog(catalogText))
if (!loaded.ok) throw new Error('bridge catalog load failed: ' + JSON.stringify(loaded))

const sha256 = (text) => crypto.createHash('sha256').update(text).digest('hex')

const cases = []

function transactCase(id, input, ops) {
  const result = JSON.parse(bridge.transact(input, JSON.stringify(ops)))
  cases.push({ id, kind: 'transact', input, ops, expected: result })
}

function resolveCase(id, input) {
  const result = JSON.parse(bridge.resolveRead(input))
  cases.push({ id, kind: 'resolve', input, expected: result })
}

function hyprCase(id, op, content, pathArr, value, opts) {
  let expected
  if (op === 'get') {
    expected = HE.hyprGetContent(content, pathArr, opts || {})
  } else {
    expected = HE.hyprEditContent(content, pathArr, value, opts || {})
    if (expected.content === undefined) delete expected.content
  }
  const record = { id, kind: 'hypr-' + op, content, path: pathArr, opts: opts || {}, expected }
  if (op === 'edit') record.value = value
  cases.push(record)
}

// --- settings transactions ------------------------------------------
transactCase('set-bool-false', '{}\n', [
  { op: 'set', key: 'shell.wallpaper.enabled', value: false },
])
transactCase('set-int-from-string', '{}\n', [
  { op: 'set', key: 'RECORDING_FPS', value: '60' },
])
transactCase('set-enum-string', '{}\n', [
  { op: 'set', key: 'shell.time.format', value: '12' },
])
transactCase('toggle-to-default-prunes', '{"shell":{"wallpaper":{"enabled":false}}}\n', [
  { op: 'toggle', key: 'shell.wallpaper.enabled' },
])
transactCase('reset-deviant', '{"options":{"BRIGHTNESS_STEP":9}}\n', [
  { op: 'reset', key: 'BRIGHTNESS_STEP' },
])
transactCase('setraw-preserves-foreign',
  '{\n  "shell": {"migration": {"x": 1}, "wallpaper": {"enabled": true}},\n  "foreignTop": "keepme"\n}\n',
  [{ op: 'setRaw', section: 'wallpaper', key: 'custom', value: 42 }])
transactCase('unknown-fields-order',
  '{\n  "options": {"RECORDING_FPS": 30},\n  "shell": {\n    "migration": {"x": 1},\n    "customThing": {"a": [1, 2]},\n    "wallpaper": {"enabled": true}\n  },\n  "wallpaper": {"rawSection": {"keep": [1, 2, 3]}},\n  "foreignTop": "keepme",\n  "zzz": {"last": true}\n}\n',
  [{ op: 'set', key: 'BRIGHTNESS_STEP', value: 7 }])
transactCase('invalid-value-rejected', '{}\n', [
  { op: 'set', key: 'RECORDING_FPS', value: 'fast' },
])
transactCase('invalid-enum-rejected', '{}\n', [
  { op: 'set', key: 'shell.time.format', value: '25h' },
])
transactCase('toggle-non-bool-rejected', '{}\n', [
  { op: 'toggle', key: 'RECORDING_FPS' },
])
transactCase('unknown-option-rejected', '{}\n', [
  { op: 'set', key: 'NOPE_KEY', value: 1 },
])
transactCase('nightlight-pair-ok', '{}\n', [
  { op: 'set', key: 'shell.nightLight.schedule.dayStart', value: '08:00' },
  { op: 'set', key: 'shell.nightLight.schedule.nightStart', value: '20:00' },
])
transactCase('nightlight-equal-starts-rejected', '{}\n', [
  { op: 'set', key: 'shell.nightLight.schedule.dayStart', value: '19:00' },
])
transactCase('nightlight-bad-pattern-rejected', '{}\n', [
  { op: 'set', key: 'shell.nightLight.schedule.dayStart', value: '8am' },
])
transactCase('temperature-out-of-range', '{}\n', [
  { op: 'set', key: 'shell.nightLight.schedule.dayTemperature', value: 500 },
])
transactCase('idle-minutes-normalize', '{}\n', [
  { op: 'set', key: 'shell.idle.timers', value: [
    { minutes: 2, action: 'lock' },
    { seconds: 300, action: 'command', command: 'true', commandClass: 'suspend' },
  ] },
])
transactCase('idle-empty-legal', '{}\n', [
  { op: 'set', key: 'shell.idle.timers', value: [] },
])
transactCase('idle-nonincreasing-rejected', '{}\n', [
  { op: 'set', key: 'shell.idle.timers', value: [
    { seconds: 300, action: 'lock' },
    { seconds: 100, action: 'suspend' },
  ] },
])
transactCase('idle-duplicate-action-rejected', '{}\n', [
  { op: 'set', key: 'shell.idle.timers', value: [
    { seconds: 100, action: 'lock' },
    { seconds: 200, action: 'lock' },
  ] },
])
transactCase('malformed-input-fault', '{ not json\n', [
  { op: 'set', key: 'BRIGHTNESS_STEP', value: 3 },
])
transactCase('layout-value', '{}\n', [
  { op: 'set', key: 'shell.statusbar.layout', value: { left: ['clock'], center: [], right: ['clock', 'clock'], disabled: ['battery'] } },
])

transactCase('int-comma-decimal-string', '{}\n', [
  { op: 'set', key: 'RECORDING_FPS', value: '6,0' },
])

resolveCase('resolve-invalid-override-keeps-default',
  '{"options":{"RECORDING_FPS":"fast","BRIGHTNESS_STEP":11}}\n')
resolveCase('resolve-volume-migration',
  '{"shell":{"statusbar":{"volumeRightClick":"vb-shell app audioMixer"}}}\n')
resolveCase('resolve-env-projection',
  '{"options":{"RECORDING_FPS":60,"SEARCH_ENGINE":"test engine \'x\'"},"shell":{"debug":false},"foreignTop":"keepme"}\n')
resolveCase('resolve-idle-legacy-minutes',
  '{"shell":{"idle":{"timers":[{"minutes":3,"action":"lock"}]}}}\n')

// --- HyprlandEditor ---------------------------------------------------
const LOOK = 'hl.config({\n    general = {\n        border_size = 2,\n        gaps_in = 4,\n    },\n    decoration = {\n        rounding = 0,\n        blur = {\n            enabled = true,\n            acrylic = false,\n        },\n    },\n})\n'
hyprCase('get-existing', 'get', LOOK, ['general', 'border_size'])
hyprCase('get-bool', 'get', LOOK, ['decoration', 'blur', 'enabled'])
hyprCase('get-missing-option', 'get', LOOK, ['general', 'no_such_option'])
hyprCase('get-missing-section', 'get', LOOK, ['nope', 'x'])
hyprCase('get-deep-nested', 'get', LOOK, ['decoration', 'blur', 'acrylic'])
hyprCase('get-bracket-key', 'get',
  'hl.config({\n    general = {\n        ["col.active_border"] = "0xff89b4fa",\n    },\n})\n',
  ['general', 'col.active_border'])
hyprCase('edit-existing-scalar', 'edit', LOOK, ['general', 'border_size'], 5)
hyprCase('edit-string-value', 'edit', LOOK, ['general', 'layout'], 'dwindle')
hyprCase('edit-new-option-in-section', 'edit', LOOK, ['general', 'gaps_out'], 12)
hyprCase('edit-new-nested-section', 'edit', LOOK, ['decoration', 'shadow', 'enabled'], true)
hyprCase('edit-existing-nested', 'edit', LOOK, ['decoration', 'blur', 'acrylic'], true)
hyprCase('edit-root-scalar', 'edit', LOOK, ['border_size'], 3)
hyprCase('edit-batch-section', 'edit', LOOK, ['general'], { border_size: 9, gaps_in: 2, gaps_out: 6 })
hyprCase('edit-batch-root', 'edit', LOOK, [], { border_size: 8, layout: 'master' })
hyprCase('edit-empty-file', 'edit', '', ['general', 'border_size'], 4)
hyprCase('edit-occurrence', 'edit',
  'hl.config({\n    general = {\n        border_size = 1,\n    },\n})\n\nhl.config({\n    general = {\n        border_size = 2,\n    },\n})\n',
  ['general', 'border_size'], 7, { occurrence: 1 })
hyprCase('edit-monitor-scope', 'edit',
  'hl.monitor({\n    output = "HDMI-A-1",\n    mode = "preferred",\n})\n\nhl.monitor({\n    output = "DP-1",\n    mode = "highrr",\n})\n',
  ['mode'], '1920x1080@60', { scope: 'monitor', output: 'DP-1' })
hyprCase('edit-string-escapes', 'edit', LOOK, ['general', 'layout'], 'we"ird\\path')
hyprCase('edit-float-value', 'edit', LOOK, ['general', 'border_size'], 2.5)
hyprCase('edit-preserves-comments', 'edit',
  '-- top comment\n' + LOOK + '-- trailing\n', ['general', 'gaps_in'], 8)
hyprCase('get-number-forms', 'get',
  'hl.config({\n    general = {\n        a = 2.0,\n        b = -3,\n        c = "text",\n    },\n})\n',
  ['general', 'a'])
hyprCase('get-negative-number', 'get',
  'hl.config({\n    general = {\n        a = 2.0,\n        b = -3,\n        c = "text",\n    },\n})\n',
  ['general', 'b'])

// --- smart-gaps template (QS literal, extracted) ----------------------
{
  const qml = fs.readFileSync(
    path.join(settingsDir, 'HyprlandSettings.qml'), 'utf8')
  const at = qml.indexOf('_writeSmartGaps')
  const match = qml.slice(at).match(/const content = ("(?:[^"\\]|\\.)*")/)
  if (!match) throw new Error('smart-gaps template literal not found in HyprlandSettings.qml')
  const content = Function('return ' + match[1])()
  cases.push({ id: 'smartgaps-template', kind: 'smartgaps', expectedContent: content })
}

let head = 'unknown'
try {
  head = execFileSync('git', ['rev-parse', 'HEAD'], { cwd: repoRoot, encoding: 'utf8' }).trim()
} catch (e) { /* provenance records unknown*/ }

const corpus = {
  version: 1,
  provenance: {
    gitHead: head,
    generatedBy: 'tests/shell/fixtures/native/fixtures/vibranium-parity/generate-corpus.mjs',
    catalogSha256: sha256(catalogText),
    settingsLibSha256: sha256(fs.readFileSync(path.join(settingsDir, 'SettingsLib.js'), 'utf8')),
    hyprlandEditorSha256: sha256(fs.readFileSync(path.join(settingsDir, 'HyprlandEditor.js'), 'utf8')),
    bridgeSha256: sha256(fs.readFileSync(bridgePath, 'utf8')),
  },
  cases,
}

const outPath = path.join(here, 'corpus.json')
fs.writeFileSync(outPath, JSON.stringify(corpus, null, 2) + '\n')
console.log('wrote ' + outPath + ' (' + cases.length + ' cases, head ' + head + ')')
