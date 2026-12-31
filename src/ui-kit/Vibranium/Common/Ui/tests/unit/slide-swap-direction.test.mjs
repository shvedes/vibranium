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
// Suite: SlideSwap's enter side. The shared primitive enters from the bottom
// by default; the keyboard layout module flips it for "next" so the new
// value drops in from the top. A flip captures the direction into both
// layers, so a later flip cannot reverse a tween already in flight.
//
// src/ui-kit/Vibranium/Common/Ui/SlideSwap.qml

import path from 'node:path'
import {
  suite, group, eq, is, match, finish, SHELL_DIR,
} from '../../../../../../../tests/shell/lib/assert.mjs'

const SRC = fs.readFileSync(path.join(SHELL_DIR, '../src/ui-kit/Vibranium/Common/Ui/SlideSwap.qml'), 'utf8')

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

const at = SRC.indexOf('function _setLayerDir(')
const SET_DIR = at < 0 ? '' : bracedBody(SRC, SRC.indexOf('{', at))
const RISE = [...SRC.matchAll(/^[ \t]*property real rise: (.+)$/gm)].map(m => m[1])

const riseFor = (root, i) => new Function('root', `return (${RISE[i]})`)(root)
const setDir = (root, i) => new Function('root', 'i', SET_DIR)(root, i)

// Before a flip A is front, B is the idle layer about to receive the new
// string. After the flip A exits while B rests at zero and fades in.
const beforeFlip = (dir) => {
  const root = {
    slide: 10,
    direction: dir,
    _front: 0,
    _exitA: false,
    _exitB: false,
    _dirA: 1,
    _dirB: 1,
    _dirC: 1,
  }
  setDir(root, 1)
  return root
}
const afterFlip = (dir) => {
  const root = beforeFlip(dir)
  setDir(root, 0)
  root._front = 1
  root._exitA = true
  return root
}

suite('common/slide-swap-direction', 'enter side of the shared text swap')

group('the primitive is lifted', () => {
  is('the direction capture is lifted', SET_DIR.length > 0, (v) => v === true)
  eq('all three layers carry a rise binding', RISE.length, 3)
  match('the default enters from below', SRC, /property int direction: 1\b/)
})

group('bottom-to-top is the unchanged default', () => {
  eq('an idle layer is staged below', riseFor(beforeFlip(1), 1), 10)
  const root = afterFlip(1)
  eq('the outgoing layer exits above', riseFor(root, 0), -10)
  eq('the incoming layer rests at zero', riseFor(root, 1), 0)
  eq('an untouched layer has no travel', riseFor({ ...root, _front: 2, _exitA: false }, 2), 0)
})

group('the flipped side drops the new value in from the top', () => {
  const staged = beforeFlip(-1)
  eq('the incoming layer is staged above', riseFor(staged, 1), -10)
  const root = afterFlip(-1)
  eq('both layers captured -1', root._dirA, -1)
  eq('and the second layer too', root._dirB, -1)
  eq('the outgoing layer exits below', riseFor(root, 0), 10)
})

group('a capture is not undone by a later direction change', () => {
  const staged = beforeFlip(-1)
  staged.direction = 1
  eq('the layer keeps its own captured side', riseFor(staged, 1), -10)
})

finish()
