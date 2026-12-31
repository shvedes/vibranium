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
// Suite: shipped keybinds use the rearranged CLI spellings, with no retired
// audio verbs left in either binding file or its comments.
import path from 'node:path'
import { suite, section, group, contains, notContains, SHELL_DIR } from '../../../../tests/shell/lib/assert.mjs'

const ROOT_DIR = path.dirname(SHELL_DIR)
const read = (...parts) => fs.readFileSync(path.join(ROOT_DIR, ...parts), 'utf8')
const DEFAULT = read('data', 'hypr', 'binds.lua')
const USER = read('data', 'skel', 'config', 'hypr', 'hyprland.conf.d', 'binds.lua')

suite('keybind-spellings', 'audio keybinds use the nested verbs')

section('default binds')
group('volume and microphone keys', () => {
  for (const verb of ['audio.volume.down', 'audio.volume.up', 'audio.volume.toggle',
    'audio.microphone.toggle', 'microphone set N', 'microphone down/microphone up']) {
    contains(`default binds use or teach ${verb}`, DEFAULT, verb)
  }
  for (const retired of ['audio volumeDown', 'audio volumeUp', 'audio volumeToggle',
    'audio micToggle', 'audio micUp', 'audio micDown', 'audio set mic']) {
    notContains(`default binds retire ${retired}`, DEFAULT, retired)
  }
})

section('user binds')
group('microphone key', () => {
  contains('uses microphone toggle', USER, 'Hypr.Helpers.BindShell(mainMod .. " + M", "audio.microphone.toggle"')
  contains('teaches microphone set', USER, 'vb-shell audio microphone set N')
  for (const retired of ['micToggle', 'micDown/micUp', 'audio set mic']) {
    notContains(`user binds retire ${retired}`, USER, retired)
  }
})

section('shell shortcuts')
const router = read('shell', 'common', 'bus', 'IpcRouter.qml')
for (const config of [DEFAULT, USER]) {
  // Standalone apps exec the vb-shell app gateway directly: their
  // keybinds must work with the shell process stopped, so this one
  // spawn is the sanctioned exception to the no-CLI rule below.
  const withoutAppOpens = config.replace(/exec_raw\("vb-shell app open [A-Za-z]+"\)/g, '')
  notContains('avoids spawning the CLI from a keybind', withoutAppOpens, 'exec_raw("vb-shell ')
  for (const [, action] of config.matchAll(/Hypr\.Helpers\.BindShell\(\s*[^\n,]+,\s*"([^"]+)"/g)) {
    contains(`router allows ${action}`, router, `"${action}": [`)
  }
}
contains('SUPER+E execs the standalone app gateway',
  DEFAULT, 'exec_raw("vb-shell app open fileManager")')
notContains('SUPER+E is not a shell shortcut', DEFAULT,
  'BindShell(mainMod .. " + E", "fileManager.open"')
