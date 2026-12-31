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

process.env.VB_REPO_ROOT ||= fileURLToPath(new URL('../../../../../', import.meta.url)).replace(/\/$/, '')
// Suite: the clipboard controller layout and absence of retired flat verbs.
import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, group, eq, contains, notContains, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const C = loadLib(path.join(SHELL_DIR, 'common/text/IpcCatalog.js'))
const P = loadLib(path.join(SHELL_DIR, 'common/text/IpcProtocol.js'))
const SRC = fs.readFileSync(path.join(SHELL_DIR, 'features/clipboard/ClipboardProxy.qml'), 'utf8')
const DOCS = fs.readFileSync(path.join(path.dirname(SHELL_DIR), 'docs/user/clipboard.md'), 'utf8')
const BINDS = fs.readFileSync(path.join(path.dirname(SHELL_DIR), 'data/hypr/binds.lua'), 'utf8')

suite('clipboard-controllers', 'window/list/purge/clear controllers')

section('new paths and grammar')
group('controller rows', () => {
  const forms = [
    ['clipboard.window.open', ['window', 'open'], {}],
    ['clipboard.window.open', ['window', 'open', 'pinned'], {}],
    ['clipboard.window.close', ['window', 'close'], {}],
    ['clipboard.window.toggle', ['window', 'toggle'], {}],
    ['clipboard.window.toggle', ['window', 'toggle', 'pinned'], {}],
    ['clipboard.list.regular', ['list'], {}],
    ['clipboard.list.pinned', ['list', 'pinned'], {}],
    ['clipboard.list.current', ['list', 'current'], {}],
    ['clipboard.purge.regular', ['purge', '0'], { INDEX: '0' }],
    ['clipboard.purge.pinned', ['purge', 'pinned', '0'], { INDEX: '0' }],
    ['clipboard.clear.regular', ['clear'], {}],
    ['clipboard.clear.pinned', ['clear', 'pinned'], {}]
  ]
  for (const [id, argv, args] of forms) {
    const m = P.match(C.findRow(id).words, argv)
    eq(`${argv.join(' ')} matches`, m.ok, true)
    for (const key of Object.keys(args)) eq(`${argv.join(' ')}: ${key}`, m.args[key], args[key])
  }
  eq('window open usage is derived from words', P.usage(C.findRow('clipboard.window.open').words), 'window open [pinned]')
  eq('window toggle usage is derived from words', P.usage(C.findRow('clipboard.window.toggle').words), 'window toggle [pinned]')
  eq('no PINNED argument record', C.findRow('clipboard.window.open').arguments, [])
  eq('copy entry displays literal alternatives',
    C.findRow('clipboard.copy.entry').usage, 'copy entry regular|pinned <INDEX>')
  eq('copy text displays the dash alternative',
    C.findRow('clipboard.copy.text').usage, 'copy text <TEXT|->')
  eq('copy entry still has an enum BUCKET argument',
    C.findRow('clipboard.copy.entry').arguments[0].type, 'enum')
  eq('copy entry accepts regular',
    P.match(C.findRow('clipboard.copy.entry').words,
      ['copy', 'entry', 'regular', '0']).args.BUCKET, 'regular')
  eq('copy entry still refuses an unknown bucket',
    P.match(C.findRow('clipboard.copy.entry').words,
      ['copy', 'entry', 'other', '0']).ok, false)
})

section('retired rows are absent')
group('catalog, owner, docs and binds', () => {
  for (const id of ['clipboard.windowOpen', 'clipboard.windowClose', 'clipboard.windowToggle',
    'clipboard.windowOpenPinned', 'clipboard.listPinned', 'clipboard.listCurrent',
    'clipboard.purgePinned', 'clipboard.clearHistory', 'clipboard.clearPinned',
    'clipboard.copyEntry']) {
    eq(`${id} is gone`, C.findRow(id), null)
    notContains(`${id} has no closure`, SRC, `"${id}"`)
  }
  notContains('docs have no windowToggle', DOCS, 'clipboard windowToggle')
  notContains('docs have no clearHistory', DOCS, 'clipboard clearHistory')
  notContains('binds use window toggle', BINDS, 'clipboard windowToggle')
  contains('binds use the clear action', BINDS, '"clipboard.clear"')
})

section('no Output prose on clipboard pages')
group('output summaries are empty', () => {
  const t = C.findTarget('clipboard')
  const noisy = t.rows.filter(r => r.output && typeof r.output.summary === 'string'
    && r.output.summary !== '')
  eq(`${noisy.length} rows with Output prose`, noisy, [])
})

section('kept commands are unchanged')
group('pin/unpin/select/copyEntry/status/ping', () => {
  for (const id of ['clipboard.pin', 'clipboard.unpin', 'clipboard.select',
    'clipboard.copy.entry', 'clipboard.status', 'clipboard.ping']) {
    eq(`${id} still exists`, C.findRow(id) !== null, true)
  }
})

finish()
