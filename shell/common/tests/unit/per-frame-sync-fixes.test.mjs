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
// Suite: animated geometry must not drive compositor or animation state.
//
// shell/features/notifications/NotificationsView.qml input mask box
// shell/common/ui/IslandHost.qml notification clearance
// src/ui-kit/Vibranium/Common/Ui/LyricsPane.qml deferred cue follow
//
// These QML surfaces cannot be constructed under QT_QPA_PLATFORM=offscreen, so
// the suite reads the shipped sources and pins the mechanism of each fix: a
// tween's per-frame value never reaches a layer-surface property, a shared
// state publish, a full canvas repaint, or an animation restart.

import path from 'node:path'
import {
  suite, section, group, eq, match, contains, notMatch, finish, SHELL_DIR,
} from '../../../../tests/shell/lib/assert.mjs'

const read = (...parts) => fs.readFileSync(path.join(SHELL_DIR, ...parts), 'utf8')
const NOTIFS = read('features', 'notifications', 'NotificationsView.qml')
const ISLAND = read('common', 'ui', 'IslandHost.qml')
const LYRICS = read('../src/ui-kit/Vibranium/Common/Ui/LyricsPane.qml')

const mask = (NOTIFS.match(/  mask: Region \{([\s\S]*?)\n  \}/) || [])[1] || ''
const publish = (ISLAND.match(/DesktopLayoutState\.publishIsland\(islandName, root\.open,[^\n]+/) || [])[0] || ''
const centre = (LYRICS.match(/  function _centre\(index\) \{([\s\S]*?)\n  \}/) || [])[1] || ''

suite('shell/per-frame-sync', 'animated geometry stays off frame-critical state')

section('the three fixes')

group('the notification mask uses the settled box height', () => {
  contains('the mask is explicit scalars, not the animating Item', NOTIFS, 'mask: Region {')
  notMatch('the mask no longer tracks the pile Item', NOTIFS, /mask: Region \{ item: pile \}/)
  contains('height is the settled target', mask, 'Notifications.pileHeight()')
  contains('bottom y is dock minus the settled height', mask, 'win.height - win.bottomInset - Notifications.pileHeight()')
  notMatch('the mask does not read the animated pile.height', mask, /pile\.height/)
})

group('the island publishes the settled footprint', () => {
  contains('the publish uses the settled top edge', publish, 'clearY')
  notMatch('the publish no longer uses the live tween height', publish, /parkH/)
  match('clearY is derived from the destination height', ISLAND, /clearY = Range\.clamp\([\s\S]*?barH - h - root\.margin/)
  contains('the live card still parks from its own height', ISLAND, 'cardItem.height > 0')
})

group('the lyrics follow is coalesced and re-aims', () => {
  match('a pending flag guards the follow', LYRICS, /property bool _followPending: false/)
  match('the handler queues instead of posting each time', LYRICS, /onHeightChanged: root\._queueFollow\(\)/)
  eq('every follow post goes through the queue', (LYRICS.match(/Qt\.callLater\(root\._follow\)/g) || []).length, 0)
  contains('the pending flag is cleared on the queued turn', LYRICS, 'root._followPending = false')
  contains('a running scroll is re-aimed, not restarted', centre, 'if (scrollTo.running)')
  notMatch('the glide branch no longer stops before re-aiming', centre, /const row = view\.itemAtIndex\(index\)\n\s*scrollTo\.stop\(\)/)
})

finish()
