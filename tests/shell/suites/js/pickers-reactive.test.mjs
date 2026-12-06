#!/usr/bin/env node
// Lift the picker functions from QML to exercise their state changes without
// a compositor or process runner.

import fs from 'node:fs'
import path from 'node:path'
import {
  suite, section, group, eq, notMatch, contains, skip, finish, SHELL_DIR,
} from '../../lib/assert.mjs'

const KEY = fs.readFileSync(
  path.join(SHELL_DIR, 'features', 'pickers', 'keybindings', 'Keybindings.qml'), 'utf8')
const CUR = fs.readFileSync(
  path.join(SHELL_DIR, 'features', 'pickers', 'cursor', 'CursorPicker.qml'), 'utf8')

// Lift a function body by brace matching so nested ifs and closures survive.
function liftFunction(src, name, from = 0) {
  const head = `function ${name}(`
  const at = src.indexOf(head, from)
  if (at < 0) return ''
  return liftBraced(src, src.indexOf('{', at))
}

// Lift a brace-delimited block starting at `{` at braceAt.
function liftBraced(src, braceAt) {
  if (braceAt < 0) return ''
  let depth = 0
  for (let j = braceAt; j < src.length; j++) {
    if (src[j] === '{') depth++
    if (src[j] === '}') {
      depth--
      if (depth === 0) return src.slice(braceAt + 1, j)
    }
  }
  return ''
}

// The size-scan onExited is the second handler in the file; anchor it.
function liftSizeExit(src) {
  const at = src.indexOf('id: sizeScanProc')
  const ex = src.indexOf('onExited:', at)
  return liftBraced(src, src.indexOf('{', ex))
}

suite('pickers-reactive', 'keybindings window lifecycle and cursor size answers')

section('Keybindings window lifecycle')

group('a scan can finish after close without reopening the window', () => {
  const calls = []
  const root = {
    _window: null,
    _scan: () => { calls.push('scan') },
    _modName: () => 'Super',
  }
  const windowComponent = {
    createObject: () => ({
      visible: false,
      show() { this.visible = true },
      hide() { this.visible = false },
      requestActivate() { calls.push('activate') },
    }),
  }
  root._bindingWarning = new Function('submap', 'dispatcher', 'description',
    liftFunction(KEY, '_bindingWarning'))
  const open = new Function('root', 'windowComponent', liftFunction(KEY, 'open'))
  const close = new Function('root', liftFunction(KEY, 'close'))
  const applyScan = new Function('root', 'text', liftFunction(KEY, '_applyScan'))

  open(root, windowComponent)
  eq('the window opens immediately and starts a scan', calls, ['scan', 'activate'])
  eq('the window is visible', root._window.visible, true)
  close(root)
  applyScan(root, JSON.stringify([
    { key: 'XF86AudioMute', description: 'Mute audio', submap: 'media' },
    { key: 'switch:Lid Switch', description: 'Handle lid switch' },
  ]))
  eq('the scan leaves the window closed', root._window.visible, false)
  eq('media and switch binds are displayed', root.rows, [
    {
      keys: ['Super', 'switch:Lid Switch'],
      combo: 'Super + switch:Lid Switch',
      action: 'Handle lid switch',
      submap: '',
      warning: '',
      specialKey: '',
    },
    {
      keys: ['Super', 'XF86AudioMute'],
      combo: 'Super + XF86AudioMute',
      action: 'Mute audio',
      submap: 'media',
      warning: 'This shortcut requires media submap mode',
      specialKey: 'XF86AudioMute',
    },
  ])
})

group('warning text distinguishes modal binds and window groups', () => {
  const warning = new Function('submap', 'dispatcher', 'description',
    liftFunction(KEY, '_bindingWarning'))
  eq('submap binds name their mode', warning('resize', '__lua', 'Resize left'),
    'This shortcut requires resize submap mode')
  contains('Lua group descriptions identify contextual actions',
    warning('', '__lua', 'Group: next tab'), 'requires an active window group')
  contains('legacy group dispatchers are recognized',
    warning('', 'changegroupactive', ''), 'requires an active window group')
  contains('group creation remains available in normal mode',
    warning('', 'togglegroup', 'Toggle group'), 'available in normal mode')
  eq('ordinary shortcuts have no warning', warning('', '__lua', 'Open terminal'), '')
})

// ======================================================================
section('OVL-11 - a stale size answer must not publish over newer UI')
const EXIT_BODY = liftSizeExit(CUR)
const APPLY_BODY = liftFunction(CUR, 'applyCurrent')

function runSizeExit(genMatches, themeMatches) {
  const calls = []
  const root = {
    _scanGen: 3,
    _currentTheme: 'A',
    _sizeCache: {},
    _updateSizeOptions: (t, s) => { calls.push('update:' + t + ':' + s.join(',')) },
  }
  const sizeScanProc = {
    _scanGen: genMatches ? 3 : 1,
    _theme: themeMatches ? 'A' : 'B',
    _replacePending: false,
  }
  const sizeOut = { text: 'A 24 48' }
  const code = 0
  const fn = new Function('root', 'sizeScanProc', 'sizeOut', 'code', EXIT_BODY) // eslint-disable-line no-new-func
  fn(root, sizeScanProc, sizeOut, code)
  return { root, calls }
}

group('the size answer carries a generation alongside the theme check', () => {
  contains('CursorPicker declares a monotone _scanGen', CUR, 'property int _scanGen: 0')
  contains('_ensureSizes bumps it for each scan', liftFunction(CUR, '_ensureSizes'),
    'root._scanGen++')
  contains('the process captures the generation', liftFunction(CUR, '_ensureSizes'),
    'sizeScanProc._scanGen = root._scanGen')
  contains('onExited retires a stale generation', EXIT_BODY,
    'sizeScanProc._scanGen !== root._scanGen')
  contains('and still checks the theme name', EXIT_BODY, 'root._currentTheme')
})
group('an A->B->A answer with an old generation is retired', () => {
  const r = runSizeExit(false, true)
  eq('the size cache is untouched', r.root._sizeCache, {})
  eq('no options were published', r.calls, [])
})
group('a current generation with the right theme still publishes', () => {
  const r = runSizeExit(true, true)
  eq('the sizes are cached for that theme', r.root._sizeCache.A, [24, 48])
  eq('the options are published', r.calls, ['update:A:24,48'])
})
group('_pendingShow is gone (it was written and cleared but never read)', () => {
  notMatch('no _pendingShow property or write survives', CUR, /_pendingShow/)
})
group('_replacePending is labelled with the process-restart race', () => {
  contains('the flag is still present', CUR, '_replacePending')
  // The comment must sit with the property, naming the restart race it owns.
  const near = CUR.slice(CUR.indexOf('property bool _replacePending') - 260,
    CUR.indexOf('property bool _replacePending') + 80)
  contains('the label names the restart race', near, 'restart')
})
group('the state file is the only writer of the current theme/size', () => {
  notMatch('applyCurrent exists', APPLY_BODY, /^\s*$/)
  contains('_readStateFile routes through applyCurrent', liftFunction(CUR, '_readStateFile'),
    'applyCurrent(')
  const bodyAt = CUR.indexOf('function applyCurrent(')
  const bodyEnd = CUR.indexOf('\n    }', bodyAt)
  const assigns = [...CUR.matchAll(/root\._current(?:Theme|Size)\s*=/g)].map((m) => m.index)
  eq('every assignment lives in applyCurrent',
    assigns.filter((i) => i < bodyAt || i > bodyEnd).length, 0)
  notMatch('setTheme no longer writes the current theme optimistically',
    liftFunction(CUR, 'setTheme'), /_currentTheme\s*=/)
  notMatch('setSize no longer writes the current size optimistically',
    liftFunction(CUR, 'setSize'), /_currentSize\s*=/)
})
group('applyCurrent publishes the state-file values and ensures sizes', () => {
  const calls = []
  const root = { _currentTheme: 'A', _currentSize: 24, _ensureSizes: (t) => { calls.push('sizes:' + t) } }
  const fn = new Function('root', 'theme', 'size', APPLY_BODY) // eslint-disable-line no-new-func
  fn(root, 'B', 32)
  eq('the theme is published', root._currentTheme, 'B')
  eq('the size is published', root._currentSize, 32)
  eq('a new theme triggers a size scan', calls, ['sizes:B'])
  const before = calls.length
  fn(root, 'B', 32)
  eq('an unchanged state writes nothing', calls.length, before)
})
skip('a live vb-cursor-set write seen through the watched state file',
  'needs FileView and the compositor; the applyCurrent publish decision is pinned above')

finish()
