#!/usr/bin/env node
const __VB_LEGACY_DIR__ = process.env.VB_LEGACY_SUITE_DIR || import.meta.dirname
const __VB_IMPL_DIR__ = import.meta.dirname
// Suite: the bar's tooltip host retires stale placements. ToolTipHost
// is a LayerSurface, which has no offscreen backend, so the placement itself
// cannot be driven headlessly. This probe reads its source and pins the
// mechanism instead: one deferred funnel, one coalescer, and a generation
// captured at scheduling that a newer election retires before the callback
// writes geometry. TrayMenu is now a ContextMenuSurface consumer; its contract
// is pinned to the shared host rather than to the parking code it replaced.

import fs from 'node:fs'
import path from 'node:path'
import { suite, section, group, eq, contains, notContains, finish } from '../../../../../tests/shell/lib/assert.mjs'

const SHELL = path.resolve(__VB_LEGACY_DIR__, '..', '..', '..', '..', 'shell')
const BAR = path.join(SHELL, 'features', 'bar')
const TIP = fs.readFileSync(path.join(BAR, 'ToolTipHost.qml'), 'utf8')
const TRAY = fs.readFileSync(path.join(BAR, 'modules', 'Tray', 'TrayMenu.qml'), 'utf8')

suite('common/bar/placement-epoch', 'coalesced, epoch-guarded bubble and card parking')

// ---------------------------------------------------------------------------
section('ToolTipHost: one deferred placement, captured winner')
// ---------------------------------------------------------------------------

group('every deferred place goes through one coalescer', () => {
  eq('one coalescer declaration', (TIP.match(/property bool _placeQueued/g) || []).length, 1)
  eq('one requestPlace funnel', (TIP.match(/function requestPlace\(/g) || []).length, 1)
  eq('all five deferred sites use it', (TIP.match(/root\.requestPlace\(\)/g) || []).length, 5)
  notContains('no bare deferred place remains', TIP, 'Qt.callLater(root.place)')
})

group('place() refuses a pass captured for a retired winner', () => {
  contains('place takes the captured winner', TIP, 'function place(capturedWinner)')
  contains('and checks it before writing geometry', TIP,
    'if (capturedWinner !== undefined && capturedWinner !== root._winner) return')
  const guardAt = TIP.indexOf('capturedWinner !== root._winner')
  const xAt = TIP.indexOf('bubble.x = Math.round(x)')
  const yAt = TIP.indexOf('bubble.y = Math.round(y)')
  contains('the guard still owns the x write', TIP, 'bubble.x = Math.round(x)')
  contains('the guard still owns the y write', TIP, 'bubble.y = Math.round(y)')
  eq('the guard precedes both writes', guardAt > 0 && guardAt < xAt && guardAt < yAt, true)
})

group('the coalescer is retired by a new election', () => {
  contains('a winner change releases the queued pass', TIP,
    'on_WinnerChanged: root._placeQueued = false')
  contains('the callback rechecks the captured winner', TIP,
    'if (winner !== root._winner) return')
})

group('the election and snapshot contract is preserved', () => {
  contains('the activation serial stays', TIP, 'property int _rev: 0')
  contains('the winner stays', TIP, 'property var _winner: null')
  contains('the snapshot stays', TIP, 'property var _req: null')
  contains('highest-rev election stays', TIP, 'if (!best || r.rev > best.rev) best = r')
  contains('retire-on-destroy stays', TIP, 'function _retire(bind)')
  contains('the show timer stays', TIP, 'id: showTimer')
  contains('the timer revalidates its winner', TIP, 'if (!root._req) return')
  contains('the initial synchronous place stays', TIP, 'root.place()')
})

// ---------------------------------------------------------------------------
section('TrayMenu: the shared surface owns placement')
// ---------------------------------------------------------------------------

group('the layer host and its parking code are gone', () => {
  contains('the shared surface is the root', TRAY, 'ContextMenuSurface {')
  notContains('no local layer surface remains', TRAY, 'LayerSurface {')
  notContains('no local focus grab remains', TRAY, 'HyprlandFocusGrab')
  notContains('no local dismissal net remains', TRAY, 'DismissNet {')
  notContains('no local parking coalescer remains', TRAY, '_parkQueued')
  notContains('no local placement arithmetic remains', TRAY, 'card.x = Math.round')
})

group('the host is given the tray claim and the bar anchor', () => {
  contains('the claim id names the tray role', TRAY, 'claimId: "trayMenu"')
  contains('opening attaches the pressed item', TRAY, 'root.anchorItem = anchor')
  contains('and opens the shared host', TRAY, 'root.open = true')
  contains('each level starts at the top', TRAY, 'root.contentY = 0')
})

group('the tray keeps only its DBusMenu policy', () => {
  contains('a parent row opens a submenu', TRAY, 'if (target.hasChildren === true)')
  contains('a leaf forwards the remote trigger', TRAY, 'target.triggered()')
  contains('a leaf then closes the visit', TRAY, 'root.close()')
  contains('the back row pops one level', TRAY, 'root.popSubmenu()')
  contains('Escape backs out through the host', TRAY, 'onBackRequested: root.popSubmenu()')
  contains('activation does not pre-close the card', TRAY, 'autoClose: false')
  contains('the host can report a back request', TRAY,
    'canGoBack: root.stack.length > 0')
})

finish()
