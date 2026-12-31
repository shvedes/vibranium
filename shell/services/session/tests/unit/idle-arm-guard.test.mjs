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
// Suite: idle-arm-guard - no timer can be armed without a positive seconds value.
//
// The regression: a settings read path that published canonical `seconds`
// rows met a daemon that still computed `t.minutes * 60`. undefined * 60 is
// NaN, which a QML int timeout coerces to 0. An IdleMonitor with timeout 0
// reports idle on its first event, so the shipped suspend command ran within
// a second of boot or an unlock. This suite drives the daemon's own arm
// helper and its fire guard with mixed and malformed rows, and checks the
// source never derives a threshold from a missing minutes field.
import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, group, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const SL = loadLib(path.join(SHELL_DIR, 'common/settings/SettingsLib.js'))
const daemon = fs.readFileSync(path.join(SHELL_DIR, 'services/session/IdleDaemon.qml'), 'utf8')

suite('idle-arm-guard', 'a missing or non-positive seconds field can never arm a timer')

section('source')

group('the daemon never reads a legacy minutes field', () => {
  eq('no t.minutes expression remains', /t\.minutes/.test(daemon), false)
  eq('no minutes conversion remains', /minutes\s*\*\s*60/.test(daemon), false)
  eq('the arm guard exists', /function _armTimeout\(/.test(daemon), true)
  eq('fire consults the guard', /_armTimeout\(row\)\s*<\s*0/.test(daemon), true)
})

section('arm helper')

// Lift _armTimeout from the real source so the test measures the shipped code.
const fnSource = (() => {
  const at = daemon.indexOf('function _armTimeout(row)')
  if (at < 0) return ''
  const open = daemon.indexOf('{', at)
  let depth = 0
  for (let i = open; i < daemon.length; i++) {
    if (daemon[i] === '{') depth++
    else if (daemon[i] === '}') {
      depth--
      if (depth === 0) return daemon.slice(at, i + 1)
    }
  }
  return ''
})()
const armTimeout = new Function(fnSource + '\nreturn _armTimeout')()

group('canonical seconds rows are armed', () => {
  eq('600 seconds', armTimeout({ seconds: 600 }), 600)
  eq('900 seconds', armTimeout({ seconds: 900 }), 900)
  eq('1 second', armTimeout({ seconds: 1 }), 1)
})

group('mixed and malformed rows are refused', () => {
  eq('legacy minutes only', armTimeout({ minutes: 10 }), -1)
  eq('missing field', armTimeout({ action: 'lock' }), -1)
  eq('both fields are ambiguous and refused', armTimeout({ seconds: 600, minutes: 10 }), -1)
  eq('zero', armTimeout({ seconds: 0 }), -1)
  eq('negative', armTimeout({ seconds: -600 }), -1)
  eq('fractional', armTimeout({ seconds: 0.5 }), -1)
  eq('infinite', armTimeout({ seconds: Infinity }), -1)
  eq('string', armTimeout({ seconds: '600' }), -1)
  eq('null row', armTimeout(null), -1)
})

section('read path')

group('the settings read path always produces canonical seconds', () => {
  const legacy = [
    { minutes: 10, action: 'command', command: 'vb-shell session lock', commandClass: 'lock' },
    { minutes: 15, action: 'command', command: 'vb-shell session suspend', commandClass: 'suspend' }
  ]
  eq('legacy rows validate', SL.validateIdleTimers(legacy), '')
  const canonical = SL.normalizeIdleTimers(legacy)
  eq('both rows armed with whole minutes converted to seconds',
    canonical.map(t => armTimeout(t)), [600, 900])
  eq('no legacy field survives', canonical.every(t => t.minutes === undefined), true)
})
finish()
