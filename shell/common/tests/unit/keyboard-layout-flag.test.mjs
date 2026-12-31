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

process.env.VB_REPO_ROOT ||= fileURLToPath(new URL('../../../../', import.meta.url)).replace(/\/$/, '')
// Suite: the bar's keyboard layout indicator maps a configured XKB layout
// identifier to its country flag ("Spanish" -> "es" -> 🇪🇸) and slides that
// value in from the top on next, from the bottom on prev.
//
// shell/features/bar/modules/KeyboardLayout/KeyboardLayout.qml
// shell/services/system/Keyboard.qml
//
// The module needs a compositor and the bar, so construction is out of reach
// offscreen. This suite lifts the real functions and drives them with
// stand-in Keyboard/Settings facts.

import path from 'node:path'
import {
  suite, section, group, eq, is, contains, finish, SHELL_DIR,
} from '../../../../tests/shell/lib/assert.mjs'

const read = (...parts) => fs.readFileSync(path.join(SHELL_DIR, ...parts), 'utf8')
const SRC = read('features', 'bar', 'modules', 'KeyboardLayout', 'KeyboardLayout.qml')
const SVC = read('services', 'system', 'Keyboard.qml')

function bracedBody(src, firstBrace) {
  let depth = 0
  let quote = ''
  let comment = ''
  for (let i = firstBrace; i < src.length; i++) {
    const c = src[i]
    const n = src[i + 1]
    if (comment === 'line') {
      if (c === '\n') comment = ''
      continue
    }
    if (comment === 'block') {
      if (c === '*' && n === '/') { comment = ''; i++ }
      continue
    }
    if (quote) {
      if (c === '\\') { i++; continue }
      if (c === quote) quote = ''
      continue
    }
    if (c === '/' && n === '/') { comment = 'line'; i++; continue }
    if (c === '/' && n === '*') { comment = 'block'; i++; continue }
    if (c === '"' || c === "'" || c === '`') { quote = c; continue }
    if (c === '{') depth++
    if (c === '}') {
      depth--
      if (depth === 0) return src.slice(firstBrace + 1, i)
    }
  }
  throw new Error('body never closes')
}

function functionBody(src, name) {
  const at = src.indexOf(`function ${name}(`)
  if (at < 0) return ''
  const brace = src.indexOf('{', at)
  return brace < 0 ? '' : bracedBody(src, brace)
}

function exprOf(src, name) {
  const re = new RegExp(`^[ \\t]*(readonly[ \\t]+)?property[ \\t]+[\\w<>]+[ \\t]+${name}[ \\t]*:[ \\t]*(.+)$`, 'm')
  const m = re.exec(src)
  return m ? m[2].trim() : ''
}

const CODE = functionBody(SRC, '_codeFor')
const FLAG = functionBody(SRC, '_flagFor')
const APPLY = functionBody(SRC, '_apply')
const SHOW = exprOf(SRC, 'showFlag')
const STEP = functionBody(SVC, '_layoutStep')

const codeFor = (description, authoritative) => new Function(
  'description', 'authoritative', CODE,
)(description, authoritative)
const flagFor = (code) => new Function('code', FLAG)(code)
const stepFor = (prev, next, count) => new Function('prev', 'next', 'count', STEP)(prev, next, count)

function makeModule() {
  const root = {
    label: '',
    showFlag: false,
    _direction: 1,
    _pendingDirection: 1,
    _armed: false,
    _codeFor: codeFor,
    _flagFor: flagFor,
  }
  const Keyboard = { _layoutFact: { value: '', code: '', index: -1, step: 0 } }
  const apply = new Function('root', 'Keyboard', 'fact', 'stepped', APPLY)
    .bind(null, root, Keyboard)
  return { root, Keyboard, apply: (fact, stepped) => apply(fact, stepped) }
}

const esFlag = String.fromCodePoint(0x1f1ea, 0x1f1f8)
const usFlag = String.fromCodePoint(0x1f1fa, 0x1f1f8)

suite('bar/keyboard-layout-flag', 'configured code, country flag and step direction')

section('the authoritative code wins over the description')

group('code derivation', () => {
  is('the code helper is lifted', CODE.length > 0, (v) => v === true)
  is('the flag helper is lifted', FLAG.length > 0, (v) => v === true)
  eq('Spanish is es from the configured layout', codeFor('Spanish', 'es'), 'es')
  eq('English (US) is us', codeFor('English (US)', 'us'), 'us')
  eq('an empty code falls back to the description', codeFor('Spanish', ''), 'sp')
  eq('a parenthesized description still falls back', codeFor('English (US)', ''), 'us')
})

section('only a two-letter country code becomes a flag')

group('flag derivation', () => {
  eq('es is the Spain flag', flagFor('es'), esFlag)
  eq('us is the US flag', flagFor('us'), usFlag)
  eq('a qualified code keeps its country', flagFor('us, intl'), usFlag)
  eq('a non-country XKB layout has no flag', flagFor('epo'), '')
  eq('a long layout name has no flag', flagFor('latam'), '')
  eq('an empty code has no flag', flagFor(''), '')
})

section('the flag is opt-in')

group('label selection', () => {
  contains('reads the opt-in setting', SHOW, 'shell.statusbar.keyboardLayoutFlag')
  const m = makeModule()
  m.apply({ value: 'Spanish', code: 'es', index: 1, step: 0 }, false)
  eq('default off shows the code', m.root.label, 'es')
  const on = makeModule()
  on.root.showFlag = true
  on.apply({ value: 'Spanish', code: 'es', index: 1, step: 0 }, false)
  eq('enabled shows the flag', on.root.label, esFlag)
})

section('a published step picks the enter side')

group('wrap-aware step derivation', () => {
  eq('next advances the index', stepFor(0, 1, 3), 1)
  eq('prev steps back', stepFor(1, 0, 3), -1)
  eq('next wraps from the last layout', stepFor(2, 0, 3), 1)
  eq('prev wraps from the first layout', stepFor(0, 2, 3), -1)
  eq('an unchanged index has no step', stepFor(1, 1, 3), 0)
  eq('a jump is not a single step', stepFor(0, 2, 4), 0)
  eq('an unknown old index has no step', stepFor(-1, 1, 3), 0)
})

group('direction handed to the swap', () => {
  const next = makeModule()
  next.apply({ value: 'English (US)', code: 'us', index: 0, step: 0 }, false)
  next.apply({ value: 'Spanish', code: 'es', index: 1, step: 1 }, true)
  eq('next enters from the top', next.root._direction, -1)
  eq('and lands the new code', next.root.label, 'es')

  const prev = makeModule()
  prev.apply({ value: 'Spanish', code: 'es', index: 1, step: 0 }, false)
  prev.apply({ value: 'English (US)', code: 'us', index: 0, step: -1 }, true)
  eq('prev enters from the bottom', prev.root._direction, 1)
  eq('and lands the previous code', prev.root.label, 'us')

  const click = makeModule()
  click.apply({ value: 'English (US)', code: 'us', index: -1, step: 0 }, false)
  click.root._pendingDirection = -1
  click.apply({ value: 'Spanish', code: 'es', index: -1, step: 0 }, true)
  eq('a next click is the fallback without an index', click.root._direction, -1)
  eq('the intent is consumed', click.root._pendingDirection, 1)
})

group('the first label is a reveal, not a switch', () => {
  const m = makeModule()
  m.apply({ value: '', code: '', index: -1, step: 0 }, false)
  eq('an empty snapshot keeps the module collapsed', m.root.label, '')
  eq('the swap stays unarmed', m.root._armed, false)
  m.apply({ value: 'English (US)', code: 'us', index: 0, step: 0 }, false)
  eq('the first real label is shown', m.root.label, 'us')
  eq('and the swap is armed afterwards', m.root._armed, true)
})

section('the module shows only with more than one layout')

group('single-layout collapse', () => {
  const shown = (SRC.match(/^\s*collapseShown:\s*(.+)$/m) ?? [])[1] ?? ''
  contains('collapse waits for a label', shown, 'root.label !== ""')
  contains('and for a second configured layout', shown, 'Keyboard.layoutCount > 1')
})

group('a config reload refreshes the layout count', () => {
  const at = SVC.indexOf('function onRawEvent(event)')
  is('the raw event handler is present', at, (v) => v !== -1)
  const body = bracedBody(SVC, SVC.indexOf('{', at))
  contains('configreloaded is observed', body, '"configreloaded"')
  is('and asks the socket for a fresh snapshot',
    /"configreloaded"\)\s*\{\s*root\.sync\(\)/.test(body), (v) => v === true)
})

group('the module is on in the default bar layout', () => {
  const catalog = read('common', 'settings', 'catalog.jsonc')
  const at = catalog.indexOf('"key": "shell.statusbar.layout"')
  is('the bar layout option is present', at, (v) => v !== -1)
  const disabled = catalog.slice(catalog.indexOf('"disabled"', at))
  const list = disabled.slice(disabled.indexOf('['), disabled.indexOf(']') + 1)
  is('keyboardLayout is not disabled by default', list.includes('"keyboardLayout"'), (v) => v === false)
})

finish()
