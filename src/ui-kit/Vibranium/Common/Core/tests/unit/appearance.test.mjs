#!/usr/bin/env node
// Suite: common/theme/Appearance.js - the shared light/dark/system resolver.
import path from 'node:path'
import { loadLib } from '../../../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, group, eq, finish } from '../../../../../../../tests/shell/lib/assert.mjs'

const SHELL = path.resolve(import.meta.dirname, '../../../../../../../shell')
const A = loadLib(path.join(SHELL, '../src/ui-kit/Vibranium/Common/Core/theme/Appearance.js'))

suite('appearance', 'Light, dark and system resolution for document surfaces')

section('modes')
group('stored modes normalize to the three known values', () => {
  eq('the vocabulary', A.MODES, ['light', 'dark', 'system'])
  eq('light', A.normalize('light'), 'light')
  eq('dark', A.normalize('dark'), 'dark')
  eq('system', A.normalize('system'), 'system')
  eq('case folds', A.normalize('DARK'), 'dark')
  eq('unknown follows the system', A.normalize('sepia'), 'system')
  eq('missing follows the system', A.normalize(undefined), 'system')
})

section('luminance')
group('the background decides the system appearance', () => {
  eq('black is dark', A.systemDark('#000000'), true)
  eq('white is light', A.systemDark('#ffffff'), false)
  eq('the Canvas dark ground is dark', A.systemDark('#101012'), true)
  eq('the Canvas light ground is light', A.systemDark('#f9fafb'), false)
  eq('short hex', A.systemDark('#fff'), false)
  eq('rgb()', A.systemDark('rgb(10, 10, 10)'), true)
  eq('unreadable is light', A.systemDark('not-a-color'), false)
})

group('a fixed mode ignores the background', () => {
  eq('dark on a light palette', A.isDark('dark', '#ffffff'), true)
  eq('light on a dark palette', A.isDark('light', '#000000'), false)
  eq('system reads the palette', A.isDark('system', '#000000'), true)
  eq('system on light', A.isDark('system', '#ffffff'), false)
  eq('unknown is system', A.isDark('sepia', '#000000'), true)
})

section('cycle')
group('the mode walks light -> dark -> system', () => {
  eq('light', A.next('light'), 'dark')
  eq('dark', A.next('dark'), 'system')
  eq('system', A.next('system'), 'light')
  eq('unknown is system, so it wraps to light', A.next('nope'), 'light')
})

finish()
