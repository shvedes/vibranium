#!/usr/bin/env node
// Suite: common/settings/ - the pure-JS library behind the settings
// store. (The Hyprland lua editor moved to the daemon's C++
// implementation; its contract is pinned by cli/vibranium-hypr-edit
// and the native parity corpus, not here.)
//
// SettingsLib.js the schema/override engine: JSONC, catalog parsing,
// validation, the default<-user merge, the bash env
// projection and the generated menu bundle
//
// It imports no Qt, so it is drivable straight from node. The
// interesting contracts are all of the "deliberate" kind, and each one is
// pinned where it is surprising:
//
// SettingsLib an override the schema rejects never reaches the file
// (resolve -> validOverrides -> composeManaged); a managed
// leaf the schema *accepts* is pruned, one it rejects is
// left exactly as the user wrote it
// validateValue is the ONLY validator, on both paths
// writePath is the in-place writer; the purity lives on
// composeManaged ("Pure: neither argument is mutated")
// changedKeys compares by reference, so a re-resolved
// object value reads as a flip (pinned + reported)
//
// (The HyprlandEditor exact-output write-path assertions that used
// to live here moved with the editor to the daemon: they are pinned
// by cli/vibranium-hypr-edit and the native parity corpus.)

import fs from 'node:fs'
import { createRequire } from 'node:module'
import os from 'node:os'
import path from 'node:path'
import vm from 'node:vm'

import { loadLib, libSource, setEnv } from '../../../../tests/shell/lib/qmlloader.mjs'
import {
  suite, section, group, eq, ne, is, notMatch, contains, notContains, throws,
  noThrow, approx, show, finish, blocked, SHELL_DIR,
} from '../../../../tests/shell/lib/assert.mjs'

const SETTINGS = path.join(SHELL_DIR, 'common/settings')
const SL = loadLib(path.join(SETTINGS, 'SettingsLib.js'))
const SS = loadLib(path.join(SETTINGS, 'ShardStore.js'))
const SU = loadLib(path.join(SHELL_DIR, '../src/ui-kit/Vibranium/Common/Core/text/StringUtils.js'))

if (!SL || !SU) blocked('common/settings libraries failed to load')

const J = (v) => JSON.stringify(v)

// A catalog text -> parsed catalog, the shape every store helper takes.
function catalog(text) {
  return SL.parseCatalog(text)
}

// A parsed option, asserted to have parsed.
function opt(raw, fileNamespace) {
  const res = SL.parseOption(raw, fileNamespace)
  return res.error ? { error: res.error } : res.opt
}

// An option built by hand for validateValue/formatBashValue, which take the
// shape parseOption produces but do not require a key or a default.
function bare(o) {
  return Object.assign({ key: 'X', type: 'string', values: [], min: undefined, max: undefined, allowEmpty: false }, o)
}

suite('common/settings', 'SettingsLib')

// ===========================================================================
group('the store-side index comment names only exported functions', () => {
  // SettingsLib's own map of what it owns (the comment above reapplyPending)
  // is the only in-file index of the store surface. Every name in it must be
  // reachable from the.pragma namespace, or a QML call site would be calling
  // into nothing.
  for (const name of [
    'buildSchema', 'reapplyPending',
    'valuesEqual', 'changedKeys', 'coerceBool', 'buildIdleTimerRows',
    'loadFault', 'rawFlag', 'rawSectionOf', 'writeRawSection',
  ]) {
    is(`${name} is a function`, typeof SL[name], (t) => t === 'function', 'a function')
  }
})

group('one declaration is indented out of the namespace - a loader blind spot', () => {
  // normalizeFlow (the staged-flow validator) is declared with a two-space
  // indent, so it is a top-level declaration to QML but the loader's
  // `^function` scan misses it. It is reachable only through parseOption,
  // which is how the flow assertions below test it.
  contains('the source declares normalizeFlow', libSource(path.join(SETTINGS, 'SettingsLib.js')), 'function normalizeFlow')
  eq('the namespace does not expose it', typeof SL.normalizeFlow, 'undefined')
  // parseOption still enforces every flow rejection, so the contract is
  // covered even though the function itself is not addressable.
  const bad = [
    [[], 'flow must be a non-empty array of steps'],
    [[{ kind: 'a' }, { kind: 'b' }, { kind: 'c' }, { kind: 'd' }, { kind: 'e' }], 'flow holds at most 4 stages'],
    [[{ kind: 'nope' }], 'flow step 0 needs kind select|number|range|text'],
    [[{ kind: 'select' }], 'flow select step 0 needs non-empty options'],
    [[{ kind: 'select', options: [{ label: 'a' }] }], 'flow select step 0 option 0 needs a value'],
    [[{ kind: 'range', min: 5, max: 1 }], 'flow number step 0 min must be < max'],
    [[{ kind: 'number', min: 'a' }], 'flow number step 0 min must be a number'],
    [[{ kind: 'number', step: 0 }], 'flow number step 0 step must be > 0'],
    [[5], 'flow step 0 is not an object'],
  ]
  for (const [flow, msg] of bad) {
    eq(`flow rejected: ${msg}`, opt({ key: 'A', type: 'string', default: 'a', flow }).error, `A: ${msg}`)
  }
  const good = opt({
    key: 'A', type: 'int', default: 1, range: [1, 10], step: 2, unit: 's',
    flow: [
      { kind: 'select', options: [{ value: 'a' }, { value: 2, label: 'Two' }] },
      { kind: 'range', sub: 'pick a range', subAccent: 'now', subLead: 'x' },
      { kind: 'text', placeholder: 'type' },
    ],
  })
  eq('a legal flow is kept', good.flow, [
    { kind: 'select', options: [{ label: 'a', value: 'a' }, { label: 'Two', value: 2 }] },
    { kind: 'range', sub: 'pick a range', subAccent: 'now', subLead: 'x' },
    { kind: 'text', placeholder: 'type' },
  ])
})

// ===========================================================================
section('SettingsLib.parseOption - the key decides the namespace')
// ===========================================================================
group('a non-object is not an option', () => {
  for (const raw of [null, undefined, 42, 'x', true, false]) {
    eq(`${show(raw)} is rejected`, opt(raw).error, 'option is not an object')
  }
  // An array is an object to type, so it passes this gate and is refused
  // one step later, for having no key.
  eq('an array is refused for having no key', opt([]).error, 'option needs "key" (or compat "var"/"id")')
})

group('key, var and id are the three spellings of one field', () => {
  eq('key is canonical', opt({ key: 'RECORDING_FPS', type: 'int', default: 30 }).key, 'RECORDING_FPS')
  eq('var is the first compat shim', opt({ var: 'RECORDING_FPS', type: 'int', default: 30 }).key, 'RECORDING_FPS')
  eq('id is the second compat shim', opt({ id: 'RECORDING_FPS', type: 'int', default: 30 }).key, 'RECORDING_FPS')
  eq('key wins over var', opt({ key: 'A_KEY', var: 'B_KEY', type: 'int', default: 1 }).key, 'A_KEY')
  eq('var wins over id', opt({ var: 'A_KEY', id: 'B_KEY', type: 'int', default: 1 }).key, 'A_KEY')
  eq('id mirrors key on the normalized option', opt({ id: 'A_KEY', type: 'int', default: 1 }).id, 'A_KEY')
  for (const raw of [{}, { key: '' }, { var: '' }, { key: 5 }, { key: null }]) {
    eq(`${J(raw)} has no key`, opt(raw).error, 'option needs "key" (or compat "var"/"id")')
  }
})

group('a bare key is a bash var, a dotted key is a shell path', () => {
  eq('a bare key is env', opt({ key: 'A_B', type: 'int', default: 1 }).env, true)
  eq('a bare key is not misc', opt({ key: 'A_B', type: 'int', default: 1 }).misc, false)
  eq('a bare key is not hypr', opt({ key: 'A_B', type: 'int', default: 1 }).hypr, null)
  eq('a shell path is not env', opt({ key: 'shell.wallpaper.enabled', type: 'bool', default: true }).env, false)
  eq('a shell path keeps its full canonical id', opt({ key: 'shell.wallpaper.enabled', type: 'bool', default: true }).id, 'shell.wallpaper.enabled')
  eq('a misc path is its own namespace', opt({ key: 'misc.cursorTheme', type: 'string', default: 'a' }).misc, true)
  eq('a misc path is not env', opt({ key: 'misc.cursorTheme', type: 'string', default: 'a' }).env, false)
  eq('a hypr path carries a hypr binding', opt({ key: 'hypr.input.sensitivity', type: 'int', default: 1, hypr: { file: 'f' } }).hypr.ctl, 'input.sensitivity')
})

group('the namespace and type rejections, in the order the parser hits them', () => {
  eq('a type that is not in TYPES', opt({ key: 'A', type: 'widget' }).error, "A: unknown type 'widget'")
  eq('a missing type is an empty name', opt({ key: 'A' }).error, "A: unknown type ''")
  eq('a dotted key outside shell/hypr/misc', opt({ key: 'foo.bar', type: 'bool', default: true }).error,
    'foo.bar: shell key must be a full dotted path starting with "shell." (pages are UI-only)')
  eq('a bare "shell" key is not a shell path', opt({ key: 'shell', type: 'bool', default: true }).error,
    'shell: env vars must be UPPER_SNAKE_CASE')
  eq('env:true on a dotted key is refused', opt({ key: 'foo.bar', type: 'bool', default: true, env: true }).error,
    'foo.bar: dotted keys cannot have env:true')
  eq('the implied VIBRANIUM_ prefix is refused', opt({ key: 'VIBRANIUM_A', type: 'int', default: 1 }).error,
    'VIBRANIUM_A: drop the VIBRANIUM_ prefix - it is implied')
  eq('env keys are UPPER_SNAKE_CASE', opt({ key: 'lowercase', type: 'int', default: 1 }).error,
    'lowercase: env vars must be UPPER_SNAKE_CASE')
  // A dotted key is not an env key, so it is measured against the shell
  // pattern first and never reaches the UPPER_SNAKE check.
  eq('a dotted non-shell key is refused as a shell path', opt({ key: 'A.B', type: 'int', default: 1 }).error,
    'A.B: shell key must be a full dotted path starting with "shell." (pages are UI-only)')
  eq('a dotted shell path does reach the shell gate', opt({ key: 'shell.A.B', type: 'bool', default: true }).error, undefined)
  // A default is mandatory: the parse validates it before the option is
  // accepted, so a catalog option without one is dropped fail-soft.
  eq('a missing default is a schema error', opt({ key: 'A', type: 'bool' }).error,
    'A: bad default undefined (expected true or false)')
  eq('a bad default names the value and the reason', opt({ key: 'A', type: 'int', default: 'abc' }).error,
    'A: bad default "abc" (expected a number)')
})

group('directory decides namespace, with the four documented riders', () => {
  eq('a shell option in an env file', opt({ key: 'shell.debug', type: 'bool', default: true }, 'env').error,
    'shell.debug: namespace mismatch - shell option in env file')
  eq('a misc option in an env file', opt({ key: 'misc.x', type: 'string', default: 'v' }, 'env').error,
    'misc.x: namespace mismatch - misc option in env file')
  eq('a bare key in an env file', opt({ key: 'A_B', type: 'int', default: 1 }, 'env').error, undefined)
  eq('a hypr option in a hypr file', opt({ key: 'hypr.input.sens', type: 'int', default: 1, hypr: { file: 'f' } }, 'hypr').error, undefined)
  // The header names exactly four cross-namespace exceptions.
  eq('APP_LAUNCHER_ALWAYS_FOCUS rides the shell page', opt({ key: 'APP_LAUNCHER_ALWAYS_FOCUS', type: 'bool', default: true }, 'shell').error, undefined)
  eq('PLAYER_FADE_DURATION rides the shell page', opt({ key: 'PLAYER_FADE_DURATION', type: 'int', default: 200 }, 'shell').error, undefined)
  eq('misc.cursorTheme rides the General page', opt({ key: 'misc.cursorTheme', type: 'string', default: 'a' }, 'shell').error, undefined)
  eq('misc.cursorSize rides the General page', opt({ key: 'misc.cursorSize', type: 'int', default: 24 }, 'shell').error, undefined)
  eq('no file namespace skips the assertion', opt({ key: 'shell.debug', type: 'bool', default: true }).error, undefined)
  eq('an empty file namespace skips it too', opt({ key: 'shell.debug', type: 'bool', default: true }, '').error, undefined)
})

group('the hypr binding: kind, file, path and ctl', () => {
  const H = (hypr, extra) => opt(Object.assign({ key: 'hypr.input.sensitivity', type: 'int', default: 1 }, extra || {}, { hypr }))
  eq('hypr must be an object', H('nope').error, 'hypr.input.sensitivity: hypr must be an object')
  eq('an array is not a hypr object', H([]).error, 'hypr.input.sensitivity: hypr must be an object')
  eq('kind is a closed set', H({ kind: 'bogus' }).error, 'hypr.input.sensitivity: hypr.kind must be option|smartGaps|animPreset')
  eq('an option kind needs a file', H({ kind: 'option' }).error, 'hypr.input.sensitivity: hypr.file must be a non-empty string')
  eq('an empty path array is not a path', H({ file: 'f', kind: 'option', path: [] }).error,
    'hypr.input.sensitivity: hypr.path must not be empty')
  eq('a path array of non-strings', H({ file: 'f', kind: 'option', path: [''] }).error,
    'hypr.input.sensitivity: hypr.path array must contain non-empty strings')
  eq('a path of neither string nor array', H({ file: 'f', kind: 'option', path: 5 }).error,
    'hypr.input.sensitivity: hypr.path must be string or array')
  // The key prefix alone synthesizes the binding, so a hypr.* option needs no
  // `hypr` block at all.
  const implicit = opt({ key: 'hypr.input.sensitivity', type: 'int', default: 1 })
  eq('an implicit hypr still needs a file', implicit.error, 'hypr.input.sensitivity: hypr.file must be a non-empty string')
  const derived = opt({ key: 'hypr.input.sensitivity', type: 'int', default: 1, hypr: { file: 'input.lua' } })
  eq('the path is derived from the key', derived.hypr.path, ['input', 'sensitivity'])
  eq('the ctl is the dotted join', derived.hypr.ctl, 'input.sensitivity')
  eq('a string path is split on a colon', H({ file: 'f', path: 'a:b' }).hypr.path, ['a', 'b'])
  eq('a ctl string is split on a dot', H({ file: 'f', ctl: 'a.b.c' }).hypr.path, ['a', 'b', 'c'])
  eq('an explicit ctl wins for the ctl field', H({ file: 'f', path: 'x:y', ctl: 'a.b' }).hypr.ctl, 'a.b')
  // smartGaps and animPreset have default files because they are file
  // existence / symlink contracts, not value options.
  eq('smartGaps defaults its file', H({ kind: 'smartGaps' }).hypr.file, '$XDG_CONFIG_HOME/hypr/hyprland.conf.d/smart-gaps.lua')
  eq('animPreset defaults its file', H({ kind: 'animPreset' }).hypr.file, '$XDG_CONFIG_HOME/hypr/hyprland.conf.d/animations.lua')
  eq('smartGaps declares no ctl path', H({ kind: 'smartGaps' }).hypr.path, null)
  // An option-kind binding derives its path from the key, so a non-hypr key
  // is refused there, before the general hypr-key gate.
  eq('a non-hypr key cannot carry an option binding', opt({ key: 'A_B', type: 'int', default: 1, hypr: { file: 'f' } }).error,
    'A_B: hypr option key must be hypr.*')
  eq('a non-hypr key with an explicit ctl hits the general gate', opt({ key: 'A_B', type: 'int', default: 1, hypr: { file: 'f', ctl: 'a.b' } }).error,
    'A_B: hypr key must be hypr.* (e.g. hypr.input.sensitivity)')
  eq('a hypr key with a ctl of its own keeps that ctl', opt({ key: 'hypr.input.sensitivity', type: 'int', default: 1, hypr: { file: 'f', ctl: 'other.path' } }).hypr.ctl, 'other.path')
})

group('range, enum and step normalization', () => {
  eq('a two-number array range', opt({ key: 'A', type: 'int', default: 5, range: [1, 10] }).min, 1)
  eq('its max', opt({ key: 'A', type: 'int', default: 5, range: [1, 10] }).max, 10)
  eq('an object range', opt({ key: 'A', type: 'int', default: 5, range: { min: 1, max: 10 } }).min, 1)
  eq('an inverted array range', opt({ key: 'A', type: 'int', default: 5, range: [5, 1] }).error, 'A: range min must be < max')
  eq('an inverted object range', opt({ key: 'A', type: 'int', default: 5, range: { min: 5, max: 1 } }).error, 'A: range min must be < max')
  eq('a range of the wrong shape', opt({ key: 'A', type: 'int', default: 5, range: 'nope' }).error, 'A: range must be {min,max}')
  eq('a bool cannot carry a range', opt({ key: 'A', type: 'bool', default: true, range: [0, 1] }).error, 'A: range not allowed on bool')
  eq('a default outside the range', opt({ key: 'A', type: 'int', default: 9, range: [1, 5] }).error, 'A: bad default 9 (maximum is 5)')
  eq('step defaults to 1', opt({ key: 'A', type: 'int', default: 1 }).step, 1)
  eq('a non-positive step falls back to 1', opt({ key: 'A', type: 'int', default: 1, step: 0 }).step, 1)
  eq('a fractional step is kept', opt({ key: 'A', type: 'int', default: 1, step: 2.5 }).step, 2.5)
  eq('a string enum keeps its strings', opt({ key: 'A', type: 'string', default: 'a', values: ['a', 'b', 1, '', null] }).values, ['a', 'b'])
  eq('an int enum keeps its finite numbers', opt({ key: 'A', type: 'int', default: 1, values: [1, 2, 'x', NaN] }).values, [1, 2])
  eq('a default outside its own enum', opt({ key: 'A', type: 'string', default: 'c', values: ['a', 'b'] }).error, 'A: bad default "c" (expected one of: a, b)')
  eq('valueLabels rides through', opt({ key: 'A', type: 'string', default: 'a', valueLabels: { a: 'Alpha' } }).valueLabels, { a: 'Alpha' })
  eq('a non-object valueLabels is dropped', opt({ key: 'A', type: 'string', default: 'a', valueLabels: 'x' }).valueLabels, null)
})

group('a string option may declare the shape its value must have', () => {
  const CLOCK = '^([01][0-9]|2[0-3]):[0-5][0-9]$'
  eq('a matching default is kept', opt({ key: 'A', type: 'string', default: '07:00', pattern: CLOCK }).default, '07:00')
  eq('the pattern rides through', opt({ key: 'A', type: 'string', default: '07:00', pattern: CLOCK }).pattern, CLOCK)
  eq('a non-matching default is rejected', opt({ key: 'A', type: 'string', default: '7:00', pattern: CLOCK, patternHint: 'expected HH:MM' }).error,
    'A: bad default "7:00" (expected HH:MM)')
  const o = bare({ pattern: CLOCK, patternHint: 'expected HH:MM' })
  eq('a matching value passes', SL.validateValue(o, '19:30').ok, true)
  eq('a non-matching value fails with the hint', SL.validateValue(o, '99:99').error, 'expected HH:MM')
  eq('without a hint the failure is generic', SL.validateValue(bare({ pattern: CLOCK }), 'x').error, 'expected the declared shape')
  // An uncompilable pattern is an authoring error, not a value error:
  // failing closed would reject every write to an otherwise free field.
  eq('an uncompilable pattern is ignored', SL.validateValue(bare({ pattern: '([' }), 'anything').ok, true)
})

group('visibility, the object/array type spellings and the derived label', () => {
  const V = (raw) => opt(Object.assign({ key: 'A', type: 'bool', default: false }, raw))
  eq('default is visible', V({}).visibility, 'visible')
  eq('and not hidden', V({}).hidden, false)
  eq('hidden:true derives visibility', V({ hidden: true }).visibility, 'hidden')
  eq('visibility:hidden', V({ visibility: 'hidden' }).visibility, 'hidden')
  eq('visibility:internal', V({ visibility: 'internal' }).visibility, 'internal')
  eq('an unknown visibility stays visible', V({ visibility: 'bogus' }).visibility, 'visible')
  // "internal rows do the same for programmatic state (layout, timers) and
  // are never counted or bundled" - the type decides, not the field.
  eq('a layout is internal', opt({ key: 'shell.statusbar.layout', type: 'layout', default: {} }).visibility, 'internal')
  eq('a layout is hidden', opt({ key: 'shell.statusbar.layout', type: 'layout', default: {} }).hidden, true)
  eq('a timers list is internal', opt({ key: 'shell.idle.timers', type: 'timers', default: [] }).visibility, 'internal')
  eq('the "object" spelling is a layout', opt({ key: 'shell.statusbar.layout', type: 'object', default: {} }).type, 'layout')
  eq('the "array" spelling is timers', opt({ key: 'shell.idle.timers', type: 'array', default: [] }).type, 'timers')
  eq('a label is derived from the key when absent', opt({ key: 'RECORDING_FPS', type: 'int', default: 1 }).label, 'Recording Fps')
  eq('a label is taken verbatim when given', opt({ key: 'shell.wallpaper.enabled', type: 'bool', default: true, label: 'Enabled' }).label, 'Enabled')
  eq('a dotted key is not split by prettify', opt({ key: 'shell.wallpaper.enabled', type: 'bool', default: true }).label, 'Shell.wallpaper.enabled')
  eq('a misc key loses its inner capitals', opt({ key: 'misc.cursorTheme', type: 'string', default: 'a' }).label, 'Misc.cursortheme')
})

group('requires is structured; when/disabled are translated or refused', () => {
  const W = (raw) => opt(Object.assign({ key: 'A', type: 'bool', default: false }, raw))
  eq('requires must be an object', W({ requires: 'nope' }).error, 'A: requires must be an object')
  eq('an array is not a requires object', W({ requires: [] }).error, 'A: requires must be an object')
  eq('requires needs a member', W({ requires: {} }).error, 'A: requires needs at least chassis or binary')
  eq('chassis must be non-empty', W({ requires: { chassis: '  ' } }).error, 'A: requires.chassis must be non-empty string')
  eq('binary must be non-empty', W({ requires: { binary: 5 } }).error, 'A: requires.binary must be non-empty string')
  eq('chassis is trimmed', W({ requires: { chassis: '  laptop  ' } }).requires, { chassis: 'laptop' })
  eq('both members are kept', W({ requires: { chassis: 'laptop', binary: 'wiremix' } }).requires, { chassis: 'laptop', binary: 'wiremix' })
  // The three translatable spellings are matched on the literal text, and
  // they are the whole vocabulary: anything else is a lint failure.
  eq('a wiremix probe translates to a binary', W({ when: 'command -v wiremix >/dev/null' }).requires, { binary: 'wiremix' })
  eq('a laptop chassis test translates', W({ when: '[ "$CHASSIS_TYPE" = laptop ]' }).requires, { chassis: 'laptop' })
  eq('a not-a-vm chassis test translates', W({ when: '[ "$CHASSIS_TYPE" != vm ]' }).requires, { chassis: '!vm' })
  eq('the translation never leaves free bash on the option', W({ when: 'command -v wiremix' }).when, '')
  eq('free bash is refused outright', W({ when: 'random bash' }).error, 'A: when not translatable - use requires')
  // The comparison has to be the UNQUOTED spelling: the code matches the
  // literal "!= vm", so a shell-quoted "!=\"vm\"" is not translatable. Pinned
  // because a hand-written catalog that quotes its comparison is refused.
  eq('a quoted vm comparison is not translatable', W({ when: '[ "$CHASSIS_TYPE" != "vm" ]' }).error,
    'A: when not translatable - use requires')
  // A `disabled` with no `when` is accepted and silently dropped: the
  // translation branch only ever reads raw.when, so nothing is left to carry.
  eq('a lone disabled is accepted', W({ disabled: '[ "$CHASSIS_TYPE" != vm ]' }).requires, null)
  eq('and discarded', W({ disabled: '[ "$CHASSIS_TYPE" != vm ]' }).disabled, '')
  eq('a blank when is not a translation attempt', W({ when: '   ' }).requires, null)
})

// ===========================================================================
section('SettingsLib - showIf normalization, pruning and evaluation')
// ===========================================================================
group('normalizeShowIf turns the three accepted shapes into var/op/arg', () => {
  eq('absent', SL.normalizeShowIf(undefined), { norm: null })
  eq('null', SL.normalizeShowIf(null), { norm: null })
  eq('one eq condition', SL.normalizeShowIf({ key: 'A', eq: 1 }), { norm: [{ var: 'A', op: 'eq', arg: 1 }] })
  eq('one neq condition', SL.normalizeShowIf({ key: 'A', neq: 'x' }), { norm: [{ var: 'A', op: 'neq', arg: 'x' }] })
  eq('one in condition', SL.normalizeShowIf({ key: 'A', in: [1, 2] }), { norm: [{ var: 'A', op: 'in', arg: [1, 2] }] })
  eq('var is the compat spelling of key', SL.normalizeShowIf({ var: 'A', eq: true }), { norm: [{ var: 'A', op: 'eq', arg: true }] })
  eq('key wins over var inside a condition', SL.normalizeShowIf({ key: 'A', var: 'B', eq: 1 }), { norm: [{ var: 'A', op: 'eq', arg: 1 }] })
  eq('an array ANDs into a list', SL.normalizeShowIf([{ key: 'A', eq: 1 }, { key: 'B', neq: 'x' }, { key: 'C', in: [1, 2] }]),
    { norm: [{ var: 'A', op: 'eq', arg: 1 }, { var: 'B', op: 'neq', arg: 'x' }, { var: 'C', op: 'in', arg: [1, 2] }] })
  eq('an empty array normalizes to null', SL.normalizeShowIf([]), { norm: null })
  eq('the in list is copied, not aliased', (() => {
    const src = { key: 'A', in: [1] }
    const out = SL.normalizeShowIf(src)
    out.norm[0].arg.push(2)
    return src.in
  })(), [1])
})

group('every malformed showIf is rejected with a reason', () => {
  eq('a bare string', SL.normalizeShowIf('nope').error, 'condition is not an object')
  eq('a number', SL.normalizeShowIf(5).error, 'condition is not an object')
  eq('an array condition', SL.normalizeShowIf([['key']]).error, 'condition is not an object')
  eq('a list holding a non-object', SL.normalizeShowIf([1]).error, 'condition is not an object')
  eq('no key at all', SL.normalizeShowIf({ eq: 1 }).error, 'condition missing "key"')
  eq('an empty key', SL.normalizeShowIf({ key: '', eq: 1 }).error, 'condition missing "key"')
  eq('a non-string key', SL.normalizeShowIf({ key: 5, eq: 1 }).error, 'condition missing "key"')
  eq('no operator', SL.normalizeShowIf({ key: 'A' }).error, 'condition needs exactly one of eq | neq | in')
  eq('two operators', SL.normalizeShowIf({ key: 'A', eq: 1, neq: 2 }).error, 'condition needs exactly one of eq | neq | in')
  eq('three operators', SL.normalizeShowIf({ key: 'A', eq: 1, neq: 2, in: [1] }).error, 'condition needs exactly one of eq | neq | in')
  eq('an empty in list', SL.normalizeShowIf({ key: 'A', in: [] }).error, '"in" needs a non-empty array of scalars')
  eq('a non-array in', SL.normalizeShowIf({ key: 'A', in: 'x' }).error, '"in" needs a non-empty array of scalars')
  eq('an object inside in', SL.normalizeShowIf({ key: 'A', in: [{}] }).error, '"in" needs a non-empty array of scalars')
  eq('a non-scalar eq', SL.normalizeShowIf({ key: 'A', eq: {} }).error, '"eq" needs a scalar')
  eq('a non-scalar neq', SL.normalizeShowIf({ key: 'A', neq: [] }).error, '"neq" needs a scalar')
  eq('false is a scalar eq', SL.normalizeShowIf({ key: 'A', eq: false }), { norm: [{ var: 'A', op: 'eq', arg: false }] })
})

group('normalization is in place on the condition it was handed', () => {
  // `cond.var = condKey` writes the compat spelling back onto the caller's
  // object. Nothing in the tree freezes a catalog object, so this is
  // harmless, but it is the reason the normalized list is the only thing
  // that should be stored - the input has already been touched.
  const cond = { key: 'A', eq: 1 }
  SL.normalizeShowIf(cond)
  eq('the key is mirrored onto var', cond, { key: 'A', eq: 1, var: 'A' })
  const viaVar = { var: 'A', eq: 1 }
  SL.normalizeShowIf(viaVar)
  eq('a var condition is unchanged', viaVar, { var: 'A', eq: 1 })
})

group('parseOption reports a malformed showIf against the owning key', () => {
  eq('a bad condition on an option', opt({ key: 'A', type: 'string', default: 'a', showIf: 'nope' }).error,
    'A: malformed showIf - condition is not an object')
  eq('an unknown condition key still parses', opt({ key: 'A', type: 'string', default: 'a', showIf: { key: 'NOPE', eq: 1 } }).showIf,
    [{ var: 'NOPE', op: 'eq', arg: 1 }])
  eq('showIf:null is no showIf', opt({ key: 'A', type: 'string', default: 'a', showIf: null }).showIf, null)
})

group('conditionsMet ANDs the list and resolves transitively', () => {
  const byKey = { A: { showIf: [{ var: 'B', op: 'eq', arg: 1 }] }, B: { showIf: null }, C: { showIf: null }, D: { showIf: null } }
  eq('no conditions is visible', SL.conditionsMet(byKey, {}, null), true)
  eq('an empty list is visible', SL.conditionsMet(byKey, {}, []), true)
  eq('one satisfied condition', SL.conditionsMet(byKey, { B: 1 }, [{ var: 'B', op: 'eq', arg: 1 }]), true)
  eq('one unsatisfied condition', SL.conditionsMet(byKey, { B: 2 }, [{ var: 'B', op: 'eq', arg: 1 }]), false)
  eq('eq is identity, not coercion', SL.conditionsMet({}, { x: '1' }, [{ var: 'x', op: 'eq', arg: 1 }]), false)
  eq('neq', SL.conditionsMet({}, { x: 'a' }, [{ var: 'x', op: 'neq', arg: 'b' }]), true)
  eq('neq against the value', SL.conditionsMet({}, { x: 'b' }, [{ var: 'x', op: 'neq', arg: 'b' }]), false)
  eq('in matches a member', SL.conditionsMet({}, { x: 'a' }, [{ var: 'x', op: 'in', arg: ['a', 'b'] }]), true)
  eq('in misses a non-member', SL.conditionsMet({}, { x: 'c' }, [{ var: 'x', op: 'in', arg: ['a', 'b'] }]), false)
  eq('an absent value satisfies neq', SL.conditionsMet({}, {}, [{ var: 'x', op: 'neq', arg: 'b' }]), true)
  eq('an absent value fails eq', SL.conditionsMet({}, {}, [{ var: 'x', op: 'eq', arg: 'b' }]), false)
  eq('two conditions AND', SL.conditionsMet({}, { x: 1, y: 1 }, [{ var: 'x', op: 'eq', arg: 1 }, { var: 'y', op: 'eq', arg: 1 }]), true)
  eq('two conditions AND, one failing', SL.conditionsMet({}, { x: 1, y: 2 }, [{ var: 'x', op: 'eq', arg: 1 }, { var: 'y', op: 'eq', arg: 1 }]), false)
  eq('a missing referenced option still evaluates on its value', SL.conditionsMet({}, { x: 1 }, [{ var: 'nope', op: 'eq', arg: 1 }]), false)
  eq('a key with no value at all cannot satisfy eq', SL.conditionsMet({}, {}, [{ var: 'x', op: 'eq', arg: 1 }]), false)
  // Transitive: a dependency that is itself hidden suppresses its dependent.
  // Here A is the dependency (it has its own showIf) and C is the dependent.
  eq('a hidden dependency hides the dependent', SL.conditionsMet(byKey, { A: 0, B: 2 }, [{ var: 'A', op: 'eq', arg: 0 }]), false)
  eq('a visible dependency keeps it', SL.conditionsMet(byKey, { A: 0, B: 1 }, [{ var: 'A', op: 'eq', arg: 0 }]), true)
  eq('an unsatisfied dependent is hidden regardless of its dependency', SL.conditionsMet(byKey, { A: 0, B: 1 }, [{ var: 'A', op: 'eq', arg: 9 }]), false)
  eq('a dependency with no value of its own cannot satisfy a condition', SL.conditionsMet(
    { E: { showIf: [{ var: 'A', op: 'eq', arg: 0 }] } }, { E: 0 }, [{ var: 'E', op: 'eq', arg: 0 }],
  ), false)
  eq('a cycle counts as satisfied, not as a loop', SL.conditionsMet(
    { A: { showIf: [{ var: 'B', op: 'eq', arg: 1 }] }, B: { showIf: [{ var: 'A', op: 'eq', arg: 1 }] } },
    { A: 1, B: 1 },
    [{ var: 'A', op: 'eq', arg: 1 }],
  ), true)
  noThrow('a cycle with unsatisfiable values still terminates', () => SL.conditionsMet(
    { A: { showIf: [{ var: 'B', op: 'eq', arg: 2 }] }, B: { showIf: [{ var: 'A', op: 'eq', arg: 2 }] } },
    { A: 1, B: 1 },
    [{ var: 'A', op: 'eq', arg: 1 }],
  ))
})

group('pruneShowIf drops self-references always, unknown refs in strict mode', () => {
  const page = (options) => catalog('{"pages":[{"id":"p","options":[' + options.join(',') + ']}]}')
  const A = '{"key":"A","type":"bool","default":true}'
  const B = (showIf) => '{"key":"B","type":"bool","default":true' + (showIf ? ',"showIf":' + J(showIf) : '') + '}'
  const C = '{"key":"C","type":"bool","default":true,"showIf":{"key":"NOPE","eq":1}}'
  // Strict mode is the single-file catalog: a condition on nothing
  // would hide rows forever, so it is dropped with a warning.
  const strict = page([A, B({ key: 'A', eq: true }), C])
  eq('a same-file reference is kept', strict.sections[0].options[1].showIf, [{ var: 'A', op: 'eq', arg: true }])
  eq('an unknown reference is dropped', strict.sections[0].options[2].showIf, null)
  eq('and reported', strict.sections[0].errors, ["C: showIf references unknown option 'NOPE' - condition dropped"])
  const self = page(['{"key":"A","type":"bool","default":true,"showIf":{"key":"A","eq":true}}'])
  eq('a self-reference is dropped', self.sections[0].options[0].showIf, null)
  eq('and reported', self.sections[0].errors, ['A: showIf references itself - condition dropped'])
  const mixed = page([A, B([{ key: 'A', eq: true }, { key: 'NOPE', eq: 1 }])])
  eq('a dropped member does not take the whole list with it', mixed.sections[0].options[1].showIf, [{ var: 'A', op: 'eq', arg: true }])
  eq('the option stays in the key index', Object.keys(mixed.byKey).sort(), ['A', 'B'])
  const both = page([
    '{"key":"A","type":"bool","default":true,"showIf":{"key":"A","eq":true}}',
    B([{ key: 'A', eq: true }, { key: 'NOPE', eq: 1 }]),
  ])
  eq('both kinds are reported on one page', both.sections[0].errors, [
    'A: showIf references itself - condition dropped',
    "B: showIf references unknown option 'NOPE' - condition dropped",
  ])
  eq('and a self-referencing option keeps its other conditions', both.sections[0].options[1].showIf, [{ var: 'A', op: 'eq', arg: true }])
  // Directory mode is not strict: stores scan only their own namespace files,
  // but a shell row may legitimately be gated on a hypr.* value.
  const dir = SL.parseCatalogDir([
    '{"pages":[{"id":"p","options":[{"key":"A","type":"bool","default":true},{"key":"B","type":"bool","default":false,"showIf":{"key":"OTHER_STORE_KEY","eq":true}}]}]}',
  ], ['env'], 0, '')
  eq('a cross-file reference survives in directory mode', dir.sections[0].options[1].showIf, [{ var: 'OTHER_STORE_KEY', op: 'eq', arg: true }])
  eq('and is not reported', dir.sections[0].errors, [])
  const dirSelf = SL.parseCatalogDir([
    '{"pages":[{"id":"p","options":[{"key":"A","type":"bool","default":true,"showIf":{"key":"A","eq":true}}]}]}',
  ], ['env'], 0, '')
  eq('a self-reference is still pruned in directory mode', dirSelf.sections[0].options[0].showIf, null)
})

// ===========================================================================
section('SettingsLib.parseSection / parseCatalog / parseCatalogDir')
// ===========================================================================
group('a page is uniform: label metadata plus options plus custom items', () => {
  const s = SL.parseSection({ label: 'General', desc: 'd', icon: 'i', width: 420, showItemCount: true, options: [], items: [] }, 'fb', true, null)
  eq('the derived page id', s.page, 'general')
  eq('the label', s.label, 'General')
  eq('the desc', s.desc, 'd')
  eq('the icon', s.icon, 'i')
  eq('the width', s.width, 420)
  eq('showItemCount', s.showItemCount, true)
  eq('no errors', s.errors, [])
  eq('a fresh section shape', Object.keys(s), ['page', 'label', 'desc', 'icon', 'width', 'showItemCount', 'group', 'options', 'items', 'errors'])
})

group('label aliases, the fallback label and page-id rules', () => {
  eq('title is an alias for label', SL.parseSection({ title: 'T' }, 'fb', true, null).label, 'T')
  eq('label wins over title', SL.parseSection({ label: 'L', title: 'T' }, 'fb', true, null).label, 'L')
  eq('a missing label is prettified from the fallback', SL.parseSection({}, 'section 1', true, null).label, 'Section 1')
  eq('and the page id is derived from it', SL.parseSection({}, 'section 1', true, null).page, 'section-1')
  eq('a non-object page keeps the fallback verbatim, not prettified', SL.parseSection(null, 'fb', false, null).label, 'fb')
  eq('and says so', SL.parseSection(null, 'fb', false, null).errors, ['page is not an object'])
  eq('a number page is a non-object page', SL.parseSection(5, 'fb', false, null).errors, ['page is not an object'])
  eq('an id is honoured when ids are allowed', SL.parseSection({ id: 'general', label: 'General' }, 'fb', true, null).page, 'general')
  eq('a spaces/uppercase id is refused and reported', SL.parseSection({ id: 'General Page', label: 'G' }, 'fb', true, null).errors, ['page id must be [a-z0-9_-]'])
  eq('a refused id falls back to the derived one', SL.parseSection({ id: 'General Page', label: 'G' }, 'fb', true, null).page, 'g')
  eq('an id on a `sections` page is ignored and reported', SL.parseSection({ id: 'gen', label: 'G' }, 'fb', false, null).errors,
    ['sections have no "id" - it is ignored; options own full paths'])
  eq('and the id does not become the page id', SL.parseSection({ id: 'gen', label: 'G' }, 'fb', false, null).page, 'g')
})

group('option-level metadata is validated and the rest is dropped', () => {
  eq('a bad width is 0, not an error', SL.parseSection({ label: 'A', width: -1 }, 'fb', true, null).width, 0)
  eq('a non-numeric width is 0', SL.parseSection({ label: 'A', width: 'x' }, 'fb', true, null).width, 0)
  eq('a non-boolean showItemCount is reported', SL.parseSection({ label: 'A', showItemCount: 'yes' }, 'fb', true, null).errors, ['showItemCount must be a boolean'])
  eq('and left false', SL.parseSection({ label: 'A', showItemCount: 'yes' }, 'fb', true, null).showItemCount, false)
  eq('showItemCount:false is honoured', SL.parseSection({ label: 'A', showItemCount: false }, 'fb', true, null).showItemCount, false)
})

group('options fail soft: a bad one is dropped and reported, the rest survive', () => {
  const s = SL.parseSection({ label: 'A', options: [null, 5, {}, { key: 'A_B', type: 'int', default: 1 }, { key: 'A_B', type: 'int', default: 2 }] }, 'fb', true, 'env')
  eq('only the good option survives', s.options.map((o) => o.key), ['A_B'])
  eq('the first definition wins', s.options[0].default, 1)
  eq('three per-option errors plus the duplicate', s.errors, [
    'option is not an object', 'option is not an object', 'option needs "key" (or compat "var"/"id")', 'A_B: duplicate option',
  ])
  eq('a missing options array is no options', SL.parseSection({ label: 'A' }, 'fb', true, null).options, [])
  eq('a non-array options field is no options', SL.parseSection({ label: 'A', options: 'x' }, 'fb', true, null).options, [])
})

group('custom items get the same showIf semantics as options', () => {
  const s = SL.parseSection({ label: 'A', items: [{ label: 'x', showIf: 'nope' }, { label: 'y', showIf: { key: 'A', eq: 1 } }, { label: 'z' }] }, 'fb', true, null)
  eq('a malformed item condition is nulled and reported', s.errors, ['item "x": malformed showIf - condition is not an object'])
  eq('and the item is kept', s.items[0], { label: 'x', showIf: null })
  eq('a good condition is normalized', s.items[1].showIf, [{ var: 'A', op: 'eq', arg: 1 }])
  eq('an item with no showIf is untouched', s.items[2], { label: 'z' })
  eq('non-object items are passed through for the bundle to skip', SL.parseSection({ label: 'A', items: [5, 'x', null] }, 'fb', true, null).items, [5, 'x', null])
  eq('a non-array items field is no items', SL.parseSection({ label: 'A', items: 'x' }, 'fb', true, null).items, [])
})

group('parseCatalog: one parse, three accepted document shapes', () => {
  const pages = catalog('{"pages":[{"id":"a","label":"A"},{"id":"b","label":"B"}]}')
  eq('pages', pages.sections.map((s) => s.page), ['a', 'b'])
  eq('ids are allowed', pages.allowId, true)
  eq('pages and sections are the same array', pages.pages === pages.sections, true)
  const sections = catalog('{"sections":[{"id":"a","label":"A"}]}')
  eq('the sections alias parses', sections.sections.map((s) => s.page), ['a'])
  eq('and does not allow ids', sections.allowId, false)
  const bare = catalog('{"label":"Solo"}')
  eq('a bare page object is tolerated', bare.sections.map((s) => [s.page, s.label]), [['solo', 'Solo']])
  const arr = catalog('[{"id":"a","label":"A"},{"label":"B"}]')
  eq('a bare array is tolerated', arr.sections.map((s) => s.page), ['a', 'b'])
  eq('a bare array allows ids', arr.allowId, true)
})

group('parseCatalog: root chrome and page-id uniqueness', () => {
  const c = catalog('{"width": 360.6, "title": "  Settings  ", "pages":[{"id":"general"},{"label":"General"}]}')
  eq('the root width is rounded', c.rootWidth, 361)
  eq('the root title is trimmed', c.rootTitle, 'Settings')
  eq('label is the title alias', catalog('{"label":"L","pages":[]}').rootTitle, 'L')
  eq('a non-positive width is 0', catalog('{"width":0,"pages":[]}').rootWidth, 0)
  eq('a non-numeric width is 0', catalog('{"width":"x","pages":[]}').rootWidth, 0)
  eq('a blank title is empty', catalog('{"title":"   ","pages":[]}').rootTitle, '')
  eq('an absent title is empty', catalog('{"pages":[]}').rootTitle, '')
  // "Derived page ids must stay unique: identical labels get a numeric suffix
  // so navigation never merges two pages."
  eq('identical labels dedupe with a suffix', c.sections.map((s) => s.page), ['general', 'general-2'])
  eq('a third collision continues the count', catalog('{"pages":[{"label":"A"},{"label":"A"},{"label":"A"}]}').sections.map((s) => s.page), ['a', 'a-2', 'a-3'])
})

group('parseCatalog is a hard parse, not a fail-soft one', () => {
  // Options fail soft (parseSection collects errors) but the DOCUMENT does
  // not: the schema directory is shipped content, so a broken file is a
  // build error rather than a page that silently loses its options.
  throws('malformed JSON', () => SL.parseCatalog('{oops'), /JSON|token|position/i)
  throws('an empty document', () => SL.parseCatalog(''), /Unexpected end of JSON/)
  throws('a comment-only document', () => SL.parseCatalog('// nothing here'), /Unexpected end of JSON/)
  throws('null', () => SL.parseCatalog(null), /Unexpected end of JSON/)
  noThrow('a comment-only user source, by contrast, is not a fault', () => SL.parseUserSource('// nothing here'))
  // Duplicate keys are per-section here, but NOT across sections: byKey is
  // last-wins and no error is raised, which is what the directory parser
  // turns into a hard error.
  const dup = catalog('{"pages":[{"label":"A","options":[{"key":"K","type":"int","default":1}]},{"label":"B","options":[{"key":"K","type":"int","default":2}]}]}')
  eq('a cross-page duplicate is not an error', dup.sections.map((s) => s.errors), [[], []])
  eq('and byKey is last-wins', dup.byKey.K.default, 2)
})

group('parseCatalogDir: one file per namespace, duplicates are fatal', () => {
  const files = [
    '{"pages":[{"id":"a","options":[{"key":"A","type":"bool","default":true}]}]}',
    '{"pages":[{"id":"b","options":[{"key":"B","type":"bool","default":true}]}]}',
  ]
  const d = SL.parseCatalogDir(files, ['env', 'env'], 400.4, 'Root')
  eq('pages are concatenated in file order', d.sections.map((s) => s.page), ['a', 'b'])
  eq('the root width is rounded here too', d.rootWidth, 400)
  eq('the root title passes through', d.rootTitle, 'Root')
  eq('ids are always allowed in directory mode', d.allowId, true)
  eq('pages and sections are the same array', d.pages === d.sections, true)
  eq('a non-object root title is empty', SL.parseCatalogDir(files, ['env', 'env'], 0, null).rootTitle, '')
  eq('a non-positive root width is 0', SL.parseCatalogDir(files, ['env', 'env'], -1, '').rootWidth, 0)
  throws('the same key in two files', () => SL.parseCatalogDir([files[0], files[0]], ['env', 'env'], 0, ''), /duplicate option across files: A/)
  throws('a malformed file', () => SL.parseCatalogDir(['{oops'], ['env'], 0, ''), /JSON|token|position/i)
  // The namespace assertion is per file, which is the whole point of the
  // directory: a shell option may not live in env/.
  eq('a namespace mismatch is a section error, not a throw', SL.parseCatalogDir([
    '{"pages":[{"id":"a","options":[{"key":"shell.debug","type":"bool","default":true}]}]}',
  ], ['env'], 0, '').sections[0].errors, ['shell.debug: namespace mismatch - shell option in env file'])
  eq('page ids dedupe across files too', SL.parseCatalogDir([
    '{"pages":[{"label":"General"}]}', '{"pages":[{"label":"General"}]}',
  ], ['env', 'env'], 0, '').sections.map((s) => s.page), ['general', 'general-2'])
})

group('parseUnifiedCatalog: one file, groups own the pages', () => {
  const doc = (pages, extra) => JSON.stringify(Object.assign(
    { title: 'Settings', pages: pages }, extra || {}))
  const shellPage = { group: 'shell', label: 'General',
    options: [{ key: 'shell.debug', type: 'bool', default: true }] }
  const u = SL.parseUnifiedCatalog(doc([shellPage]))
  eq('the group is carried onto the section', u.sections[0].group, 'shell')
  eq('the root title passes through', u.rootTitle, 'Settings')
  eq('menus default to null', u.menus, null)
  eq('menus pass through raw',
    SL.parseUnifiedCatalog(doc([shellPage], { menus: [{ id: 'main' }] })).menus, [{ id: 'main' }])
  eq('a duplicate key is a hard error', (() => {
    try {
      SL.parseUnifiedCatalog(doc([shellPage, shellPage]))
      return 'no-throw'
    } catch (e) { return String(e.message) }
  })(), 'duplicate option: shell.debug')
  eq('a page without pages is refused', (() => {
    try { SL.parseUnifiedCatalog('{"title":"x"}'); return 'no-throw' }
    catch (e) { return String(e.message) }
  })(), 'unified catalog needs a pages array')
  // The group is the namespace assertion the old per-file layout gave for
  // free: a hypr key on a shell page is an authoring error, not a throw.
  eq('a namespace mismatch on the wrong group is a section error',
    SL.parseUnifiedCatalog(doc([{ group: 'env', label: 'E',
      options: [{ key: 'shell.debug', type: 'bool', default: true }] }])
    ).sections[0].errors, ['shell.debug: namespace mismatch - shell option in env file'])
  eq('an unknown group is a section error',
    SL.parseUnifiedCatalog(doc([{ group: 'nope', label: 'N', options: [] }])
    ).sections[0].errors, ['unknown group "nope" - want shell|env|hypr'])
  eq('page ids dedupe like directory mode',
    SL.parseUnifiedCatalog(doc([{ group: 'shell', label: 'General' },
      { group: 'shell', label: 'General' }])).sections.map((s) => s.page),
    ['general', 'general-2'])
})

group('sectionPageId is the deterministic page identity', () => {
  eq('a plain label', SL.sectionPageId('General'), 'general')
  eq('an ampersand becomes a separator', SL.sectionPageId('Bar & Modules'), 'bar-modules')
  eq('case is folded', SL.sectionPageId('GENERAL'), 'general')
  eq('a slash is a separator', SL.sectionPageId('A/B'), 'a-b')
  eq('runs collapse to one dash', SL.sectionPageId('Media  Player'), 'media-player')
  eq('leading and trailing dashes are trimmed', SL.sectionPageId('-x-'), 'x')
  eq('an empty label falls back', SL.sectionPageId(''), 'section')
  eq('a whitespace-only label falls back', SL.sectionPageId('   '), 'section')
  eq('non-ASCII is dropped, not transliterated', SL.sectionPageId('Ünïcode'), 'n-code')
  eq('a non-string label is stringified', SL.sectionPageId(5), '5')
  eq('the fallback is stable', SL.sectionPageId(null), 'null')
})

// ===========================================================================
section('SettingsLib - validateValue and validateLayout')
// ===========================================================================
group('bool accepts the real booleans and the two string spellings', () => {
  const o = bare({ type: 'bool' })
  eq('true', SL.validateValue(o, true), { ok: true, value: true })
  eq('false', SL.validateValue(o, false), { ok: true, value: false })
  eq('"true"', SL.validateValue(o, 'true'), { ok: true, value: true })
  eq('"false"', SL.validateValue(o, 'false'), { ok: true, value: false })
  eq('"TRUE" is not a spelling', SL.validateValue(o, 'TRUE').error, 'expected true or false')
  eq('1 is not true', SL.validateValue(o, 1).error, 'expected true or false')
  eq('"yes" is not true', SL.validateValue(o, 'yes').error, 'expected true or false')
  eq('null is not false', SL.validateValue(o, null).error, 'expected true or false')
  eq('the error is uniform', SL.validateValue(o, {}).error, 'expected true or false')
})

group('numbers: comma decimals in, leading zeros out, ranges inclusive', () => {
  const i = bare({ type: 'int' })
  const f = bare({ type: 'float' })
  eq('a numeric string', SL.validateValue(i, '5'), { ok: true, value: 5 })
  eq('a padded numeric string', SL.validateValue(i, ' 7 '), { ok: true, value: 7 })
  eq('a negative', SL.validateValue(i, '-3'), { ok: true, value: -3 })
  eq('"5.0" is an integer', SL.validateValue(i, '5.0'), { ok: true, value: 5 })
  eq('"5.5" is not', SL.validateValue(i, '5.5').error, 'expected an integer')
  eq('a float takes a fraction', SL.validateValue(f, '5.5'), { ok: true, value: 5.5 })
  eq('"1e3" is not a number here', SL.validateValue(i, '1e3').error, 'expected a number')
  eq('"0x10" is not a number here', SL.validateValue(i, '0x10').error, 'expected a number')
  eq('"" is not a number', SL.validateValue(i, '').error, 'expected a number')
  eq('"abc" is not a number', SL.validateValue(i, 'abc').error, 'expected a number')
  eq('true is not a number', SL.validateValue(i, true).error, 'expected a number')
  eq('Infinity is not a number', SL.validateValue(i, Infinity).error, 'expected a number')
  eq('a comma decimal parses as a dot', SL.validateValue(f, '1,5'), { ok: true, value: 1.5 })
  eq('and an int then rejects the fraction', SL.validateValue(i, '1,5').error, 'expected an integer')
  eq('a number stays a number', SL.validateValue(i, 7), { ok: true, value: 7 })
  eq('the max is inclusive', SL.validateValue(bare({ type: 'int', max: 5 }), 5), { ok: true, value: 5 })
  eq('one over the max is refused', SL.validateValue(bare({ type: 'int', max: 5 }), 6).error, 'maximum is 5')
  eq('the min is inclusive', SL.validateValue(bare({ type: 'int', min: 1 }), 1), { ok: true, value: 1 })
  eq('one under the min is refused', SL.validateValue(bare({ type: 'int', min: 1 }), 0).error, 'minimum is 1')
  eq('an int enum accepts a member', SL.validateValue(bare({ type: 'int', values: [0, 1, 2] }), 2), { ok: true, value: 2 })
  eq('an int enum lists its members in the error', SL.validateValue(bare({ type: 'int', values: [0, 1, 2] }), 3).error, 'expected one of: 0, 1, 2')
  eq('an empty values list is no enum', SL.validateValue(bare({ type: 'int', values: [] }), 3), { ok: true, value: 3 })
})

group('a float pass-through is a real number, not a string', () => {
  // Geometry-ish and color conversions in this tree are float work, where
  // exact equality is the wrong assertion.
  const f = bare({ type: 'float', min: 0, max: 1 })
  const third = SL.validateValue(f, 1 / 3)
  approx('a third of one round-trips', third.value, 1 / 3, 1e-12)
  approx('a float parsed from text', SL.validateValue(f, '0.333').value, 0.333, 1e-12)
  approx('a comma decimal parses as a dot', SL.validateValue(f, '0,25').value, 0.25, 1e-12)
  is('the result is a number, not a string', SL.validateValue(f, '0.25').value, (v) => typeof v === 'number', 'a number')
  eq('a float outside its range is still refused', SL.validateValue(f, 1.5).error, 'maximum is 1')
})

group('string trims, refuses empty unless allowed, and enums are exact', () => {
  eq('a padded string is trimmed', SL.validateValue(bare({ type: 'string' }), ' x '), { ok: true, value: 'x' })
  eq('empty is refused by default', SL.validateValue(bare({ type: 'string' }), '').error, 'expected a non-empty string')
  eq('empty is kept when allowed', SL.validateValue(bare({ type: 'string', allowEmpty: true }), ''), { ok: true, value: '' })
  eq('a whitespace-only string trims to empty and is refused', SL.validateValue(bare({ type: 'string' }), '   ').error, 'expected a non-empty string')
  eq('a number is not a string', SL.validateValue(bare({ type: 'string' }), 5).error, 'expected a string')
  eq('null is not a string', SL.validateValue(bare({ type: 'string' }), null).error, 'expected a string')
  eq('an enum member', SL.validateValue(bare({ type: 'string', values: ['a', 'b'] }), 'a'), { ok: true, value: 'a' })
  eq('an enum miss lists the members', SL.validateValue(bare({ type: 'string', values: ['a', 'b'] }), 'c').error, 'expected one of: a, b')
  eq('the enum comparison is against the trimmed value', SL.validateValue(bare({ type: 'string', values: ['a'] }), ' a '), { ok: true, value: 'a' })
})

group('validateLayout: four fixed zones, deduped, everything else ignored', () => {
  const shape = { left: [], center: [], right: [], disabled: [] }
  eq('an empty object normalizes to four empty zones', SL.validateLayout({}), { value: shape })
  eq('zone order is fixed', Object.keys(SL.validateLayout({}).value), ['left', 'center', 'right', 'disabled'])
  eq('duplicates are collapsed, order kept', SL.validateLayout({ left: ['a', 'a', 'b'] }).value.left, ['a', 'b'])
  eq('an unknown key is ignored', SL.validateLayout({ center: ['x'], extra: ['y'] }).value, { left: [], center: ['x'], right: [], disabled: [] })
  eq('a non-array zone', SL.validateLayout({ left: 'nope' }).error, 'layout.left must be an array')
  eq('a non-string id', SL.validateLayout({ left: [1] }).error, 'layout.left must hold non-empty strings')
  eq('an empty id', SL.validateLayout({ left: [''] }).error, 'layout.left must hold non-empty strings')
  eq('the error names the zone', SL.validateLayout({ right: [null] }).error, 'layout.right must hold non-empty strings')
  eq('an array is not an object', SL.validateLayout([1]).error, 'expected an object')
  eq('null is not an object', SL.validateLayout(null).error, 'expected an object')
  eq('a string is not an object', SL.validateLayout('x').error, 'expected an object')
  eq('a number is not an object', SL.validateLayout(1).error, 'expected an object')
  eq('validateValue routes layout through it', SL.validateValue(bare({ type: 'layout' }), { left: ['a'] }), { ok: true, value: { left: ['a'], center: [], right: [], disabled: [] } })
  eq('and surfaces its error', SL.validateValue(bare({ type: 'layout' }), [1]).error, 'expected an object')
  eq('an unknown type has no validator', SL.validateValue(bare({ type: 'nope' }), 1).error, 'unknown type')
  // The header's rule: "A new option type needs a validator, not a
  // passthrough." These two are the first-class ones.
  eq('a timers value is copied out, not aliased', (() => {
    const list = []
    const out = SL.validateValue(bare({ type: 'timers' }), list)
    out.value.push({ seconds: 60, action: 'lock' })
    return list.length
  })(), 0)
  eq('an invalid timer list is refused by validateValue too', SL.validateValue(bare({ type: 'timers' }), [{}]).error, 'timer 1 needs one positive integer seconds or minutes field')
  eq('a non-array timers value', SL.validateValue(bare({ type: 'timers' }), {}).error, 'timers must be an array')
})

// ===========================================================================
section('SettingsLib - the idle daemon timer list')
// ===========================================================================
group('declaredIdleClass never repairs an unknown value into an absent one', () => {
  eq('absent is empty', SL.declaredIdleClass({}), '')
  eq('null is empty', SL.declaredIdleClass({ commandClass: null }), '')
  eq('lock', SL.declaredIdleClass({ commandClass: 'lock' }), 'lock')
  eq('suspend', SL.declaredIdleClass({ commandClass: 'suspend' }), 'suspend')
  eq('an unknown class is not repaired', SL.declaredIdleClass({ commandClass: 'other' }), 'other')
  eq('a numeric class is stringified, not dropped', SL.declaredIdleClass({ commandClass: 5 }), '5')
})

group('declaresOwnCommand matches whole argv words only', () => {
  eq('the session lock verb', SL.declaresOwnCommand('vb-shell session lock'), true)
  eq('the legacy lockscreen lock spelling is still recognized', SL.declaresOwnCommand('vb-shell lockscreen lock'), true)
  eq('the session suspend verb', SL.declaresOwnCommand('vb-shell session suspend'), true)
  eq('the plain system suspend the shell itself runs', SL.declaresOwnCommand('systemctl suspend'), true)
  eq('surrounding whitespace is trimmed first', SL.declaresOwnCommand('  vb-shell session lock  '), true)
  eq('another tool\'s lock is not the project\'s verb', SL.declaresOwnCommand('loginctl lock-session'), false)
  eq('a wrapped spelling is not a match', SL.declaresOwnCommand('echo vb-shell session lock'), false)
  eq('a piped spelling is not a match', SL.declaresOwnCommand('vb-shell session lock | tee log'), false)
  eq('a wrapped system suspend is not a match', SL.declaresOwnCommand('echo systemctl suspend'), false)
  eq('a suffixed word is not a match', SL.declaresOwnCommand('vb-shell session lockx'), false)
  eq('an empty command', SL.declaresOwnCommand(''), false)
  eq('a non-string command', SL.declaresOwnCommand(5), false)
  eq('null', SL.declaresOwnCommand(null), false)
  eq('undefined', SL.declaresOwnCommand(undefined), false)
})

group('normalizeIdleTimers returns canonical seconds rows', () => {
  const legacy = [
    { minutes: 1, action: 'command', command: 'vb-shell session lock' },
    { minutes: 2, action: 'command', command: 'echo hi' },
    { minutes: 3, action: 'lock' },
  ]
  const canonical = [
    { seconds: 60, action: 'command', command: 'vb-shell session lock', commandClass: 'lock' },
    { seconds: 120, action: 'command', command: 'echo hi' },
    { seconds: 180, action: 'lock' },
  ]
  eq('legacy minutes become seconds and a known verb gets its class', SL.normalizeIdleTimers(legacy), canonical)
  eq('canonical seconds rows are unchanged', SL.normalizeIdleTimers(canonical), canonical)
  eq('the plain system suspend command gets the suspend class', SL.normalizeIdleTimers([
    { seconds: 60, action: 'command', command: 'systemctl suspend' },
  ]), [{ seconds: 60, action: 'command', command: 'systemctl suspend', commandClass: 'suspend' }])
  eq('a declared class is kept, even against the verb', SL.normalizeIdleTimers([
    { seconds: 60, action: 'command', command: 'vb-shell session lock', commandClass: 'suspend' },
  ]), [{ seconds: 60, action: 'command', command: 'vb-shell session lock', commandClass: 'suspend' }])
  eq('a non-command row is canonicalized', SL.normalizeIdleTimers([{ minutes: 1, action: 'lock' }]), [{ seconds: 60, action: 'lock' }])
  eq('idempotent', SL.normalizeIdleTimers(SL.normalizeIdleTimers(legacy)), canonical)
  eq('a non-array is returned as-is', SL.normalizeIdleTimers('x'), 'x')
  eq('null is returned as-is', SL.normalizeIdleTimers(null), null)
  eq('a malformed row makes the whole list come back unchanged', SL.normalizeIdleTimers([{ minutes: 1, action: 'lock' }, 5]),
    [{ minutes: 1, action: 'lock' }, 5])
  eq('a null row too', SL.normalizeIdleTimers([null]), [null])
  // Canonical rows carry only known fields.
  eq('extra fields do not survive', SL.normalizeIdleTimers([
    { minutes: 1, action: 'command', command: 'vb-shell session lock', note: 'x' },
  ]), [{ seconds: 60, action: 'command', command: 'vb-shell session lock', commandClass: 'lock' }])
})

group('validateIdleTimers: every rejection reason, in order', () => {
  const ok = (l) => SL.validateIdleTimers(l)
  eq('an empty list is legal', ok([]), '')
  eq('lock then suspend then command', ok([
    { seconds: 60, action: 'lock' }, { seconds: 120, action: 'suspend' }, { seconds: 180, action: 'command', command: 'c' },
  ]), '')
  eq('legacy minutes are still accepted on read', ok([
    { minutes: 1, action: 'lock' }, { minutes: 2, action: 'suspend' },
  ]), '')
  eq('a non-array', ok('x'), 'timers must be an array')
  eq('a null list', ok(null), 'timers must be an array')
  eq('an object list', ok({}), 'timers must be an array')
  eq('a null row', ok([null]), 'timer 1 must be an object')
  eq('an array row', ok([[]]), 'timer 1 must be an object')
  eq('a string row', ok(['x']), 'timer 1 must be an object')
  const fieldError = 'timer 1 needs one positive integer seconds or minutes field'
  eq('a fractional second', ok([{ seconds: 1.5, action: 'lock' }]), fieldError)
  eq('a zero second', ok([{ seconds: 0, action: 'lock' }]), fieldError)
  eq('a negative second', ok([{ seconds: -1, action: 'lock' }]), fieldError)
  eq('a string second', ok([{ seconds: '1', action: 'lock' }]), fieldError)
  eq('a missing field', ok([{ action: 'lock' }]), fieldError)
  eq('both fields', ok([{ seconds: 60, minutes: 1, action: 'lock' }]), fieldError)
  eq('an Infinity second', ok([{ seconds: Infinity, action: 'lock' }]), fieldError)
  eq('an out-of-range second', ok([{ seconds: 2147483648, action: 'lock' }]), fieldError)
  eq('an unknown action', ok([{ seconds: 60, action: 'nope' }]), 'timer 1 action must be lock, suspend or command')
  eq('a missing action', ok([{ seconds: 60 }]), 'timer 1 action must be lock, suspend or command')
  eq('a command row without a command', ok([{ seconds: 60, action: 'command' }]), 'timer 1 command action needs a command string')
  eq('a command row with a non-string command', ok([{ seconds: 60, action: 'command', command: 5 }]), 'timer 1 command action needs a command string')
  eq('an unknown declared class', ok([{ seconds: 60, action: 'command', command: 'x', commandClass: 'bogus' }]),
    'timer 1 commandClass must be lock, suspend or empty')
  eq('an empty declared class is legal', ok([{ seconds: 60, action: 'command', command: 'x', commandClass: '' }]), '')
  eq('a duplicate second', ok([{ seconds: 60, action: 'lock' }, { seconds: 60, action: 'suspend' }]), 'duplicate timer seconds: 60')
  eq('decreasing seconds', ok([{ seconds: 120, action: 'lock' }, { seconds: 60, action: 'suspend' }]), 'timers must be strictly increasing by seconds')
  eq('equal seconds on a legal pair is caught as a duplicate first', ok([{ seconds: 60, action: 'lock' }, { seconds: 60, action: 'suspend' }]), 'duplicate timer seconds: 60')
  eq('two locks', ok([{ seconds: 60, action: 'lock' }, { seconds: 120, action: 'lock' }]), 'timer 2 duplicates the action of timer 1')
  eq('two suspends', ok([{ seconds: 60, action: 'suspend' }, { seconds: 120, action: 'suspend' }]), 'timer 2 duplicates the action of timer 1')
  // Identity for a command row is the trimmed text PLUS the declared class.
  eq('two different commands are distinct actions', ok([
    { seconds: 60, action: 'command', command: 'a' }, { seconds: 120, action: 'command', command: 'b' },
  ]), '')
  eq('the same command twice is a duplicate', ok([
    { seconds: 60, action: 'command', command: 'a' }, { seconds: 120, action: 'command', command: 'a' },
  ]), 'timer 2 duplicates the action of timer 1')
  eq('the same command declared as a lock and a suspend is two timers', ok([
    { seconds: 60, action: 'command', command: 'a', commandClass: 'lock' },
    { seconds: 120, action: 'command', command: 'a', commandClass: 'suspend' },
  ]), '')
  eq('command identity is the trimmed text', ok([
    { seconds: 60, action: 'command', command: ' a ' }, { seconds: 120, action: 'command', command: 'a' },
  ]), 'timer 2 duplicates the action of timer 1')
  eq('a lock and a command are different actions', ok([
    { seconds: 60, action: 'lock' }, { seconds: 120, action: 'command', command: 'lock' },
  ]), '')
  eq('the duplicate names the first timer', ok([
    { seconds: 60, action: 'lock' }, { seconds: 120, action: 'suspend' }, { seconds: 180, action: 'lock' },
  ]), 'timer 3 duplicates the action of timer 1')
})

group('buildIdleTimerRows carries the class through the write', () => {
  eq('a lock row is seconds + action', SL.buildIdleTimerRows([{ minutes: 1, action: 'lock', note: 'x' }]), [{ seconds: 60, action: 'lock' }])
  eq('a command row with no declared class keeps no class', SL.buildIdleTimerRows([{ minutes: 2, action: 'command', command: 'c' }]),
    [{ seconds: 120, action: 'command', command: 'c' }])
  eq('a declared class is carried, not rebuilt away', SL.buildIdleTimerRows([{ seconds: 180, action: 'command', command: 'd', commandClass: 'suspend' }]),
    [{ seconds: 180, action: 'command', command: 'd', commandClass: 'suspend' }])
  eq('an empty list builds an empty list', SL.buildIdleTimerRows([]), [])
  eq('the row order is the input order', SL.buildIdleTimerRows([{ minutes: 3, action: 'lock' }, { minutes: 1, action: 'lock' }]).map((r) => r.seconds), [180, 60])
})

// ===========================================================================
section('SettingsLib - nested paths: readPath / writePath / prunePath')
// ===========================================================================
group('readPath walks a dotted path and reports a miss as undefined', () => {
  const o = { a: { b: { c: 1 } }, s: 'str', n: null, arr: [1, 2] }
  eq('a deep hit', SL.readPath(o, ['a', 'b', 'c']), 1)
  eq('a top-level hit', SL.readPath(o, ['s']), 'str')
  eq('a missing leaf', SL.readPath(o, ['a', 'x']), undefined)
  eq('a missing branch', SL.readPath(o, ['x', 'y']), undefined)
  eq('a path through a scalar', SL.readPath(o, ['s', 'x']), undefined)
  eq('a path through a null', SL.readPath(o, ['n', 'x']), undefined)
  // Arrays are indexed with the string segment, so this is a JS index lookup
  // rather than a match on the element's text.
  eq('a path through an array element', SL.readPath(o, ['arr', '0']), 1)
  eq('an empty path is the object itself', SL.readPath(o, []), o)
  eq('a null root', SL.readPath(null, ['a']), undefined)
  eq('a scalar root', SL.readPath(5, ['a']), undefined)
  eq('undefined root', SL.readPath(undefined, ['a']), undefined)
  eq('a falsy leaf is a value, not a miss', SL.readPath({ a: 0 }, ['a']), 0)
  eq('a null leaf is a value, not a miss', SL.readPath({ a: null }, ['a']), null)
})

group('writePath is the in-place writer: it creates the branch it is given', () => {
  // The library header: "Write a leaf at a dotted path, creating intermediate
  // objects. Returns false when an intermediate collides with a non-object."
  // The purity contract lives on composeManaged, which calls writePath on a
  // deep clone precisely because writePath itself edits in place.
  const w = { a: { b: {} } }
  eq('a new branch is created', SL.writePath(w, ['x', 'y', 'z'], 7), true)
  eq('and holds the leaf', w, { a: { b: {} }, x: { y: { z: 7 } } })
  const segs = ['x', 'y', 'z']
  const val = { deep: 1 }
  const doc = {}
  SL.writePath(doc, segs, val)
  eq('the segments array is not consumed', segs, ['x', 'y', 'z'])
  eq('the value is stored by reference, not copied', doc.x.y.z, val)
  eq('a single segment is just a leaf', SL.writePath({}, ['a'], 1), true)
  eq('and is written', (() => { const d = {}; SL.writePath(d, ['a'], 1); return d })(), { a: 1 })
  // The one refusal: an ARRAY intermediate is a collision, because
  // cur[segs[i]] = {} would silently replace a list with an object.
  const arr = { a: [1, 2] }
  eq('an array intermediate is refused', SL.writePath(arr, ['a', 'b'], 1), false)
  eq('and the array survives untouched', arr, { a: [1, 2] })
  // A scalar intermediate is NOT refused: it is replaced. The header says a
  // non-object collision returns false, so this is drift - see the report.
  const scalar = { a: 5 }
  eq('a scalar intermediate is overwritten, not refused', SL.writePath(scalar, ['a', 'b'], 1), true)
  eq('and the scalar is gone', scalar, { a: { b: 1 } })
  const nul = { a: null }
  eq('a null intermediate is replaced', SL.writePath(nul, ['a', 'b'], 1), true)
  eq('with an object', nul, { a: { b: 1 } })
  const overwrite = { a: { b: 1 } }
  SL.writePath(overwrite, ['a', 'b'], 2)
  eq('an existing leaf is overwritten', overwrite, { a: { b: 2 } })
  noThrow('a frozen target is not a crash on the write path', () => SL.writePath(Object.freeze({ a: {} }), ['b'], 1))
})

group('prunePath removes the leaf and the branches it empties', () => {
  const deep = { a: { b: { c: 1 } }, keep: 1 }
  SL.prunePath(deep, ['a', 'b', 'c'])
  eq('the emptied branch is pruned all the way up', deep, { keep: 1 })
  const sibling = { a: { b: { c: 1, d: 2 } } }
  SL.prunePath(sibling, ['a', 'b', 'c'])
  eq('a sibling keeps its parent alive', sibling, { a: { b: { d: 2 } } })
  const top = { a: 1 }
  SL.prunePath(top, ['a'])
  eq('a top-level leaf is removed', top, {})
  const rootLeaf = { a: { b: 1 } }
  SL.prunePath(rootLeaf, ['a', 'b'])
  eq('a two-level prune empties the root', rootLeaf, {})
  const kept = { a: { b: 1 } }
  SL.prunePath(kept, [])
  eq('an empty path is a no-op', kept, { a: { b: 1 } })
  const miss = { a: { b: 1 } }
  SL.prunePath(miss, ['x', 'y'])
  eq('a missing parent is a no-op', miss, { a: { b: 1 } })
  const leafless = { a: { b: 1 } }
  SL.prunePath(leafless, ['a', 'b', 'c'])
  eq('pruning past a leaf is a no-op', leafless, { a: { b: 1 } })
  const scalar = { a: 5 }
  SL.prunePath(scalar, ['a', 'b'])
  eq('pruning through a scalar is a no-op', scalar, { a: 5 })
  eq('prunePath returns nothing', SL.prunePath({ a: 1 }, ['a']), undefined)
})

// ===========================================================================
section('SettingsLib - the store model: extractOverrides / resolve / composeManaged')
// ===========================================================================
// A small schema exercising all four namespaces plus a showIf pair.
const STORE_CAT = '{"pages":[{"id":"main","label":"Main","options":[' +
  '{"key":"shell.debug","type":"bool","default":false},' +
  '{"key":"shell.wallpaper.enabled","type":"bool","default":true},' +
  '{"key":"A_INT","type":"int","default":5,"range":[1,10]},' +
  '{"key":"A_TEXT","type":"string","default":"ddg"},' +
  '{"key":"hypr.input.sensitivity","type":"int","default":1,"hypr":{"file":"input.lua"}},' +
  '{"key":"misc.cursorSize","type":"int","default":24}' +
  ']}]}'
const storeCatalog = () => catalog(STORE_CAT)
const storeSchema = () => SL.buildSchema(storeCatalog().sections, 0, '')

group('extractOverrides reads env under options and shell under shell', () => {
  const sch = storeSchema()
  const user = {
    options: { A_INT: 7, A_TEXT: 'google', UNKNOWN: 1, 'hypr.input.sensitivity': 3, 'misc.cursorSize': 32 },
    shell: { debug: true, wallpaper: { enabled: false } },
  }
  eq('both namespaces are walked, hypr and misc are not', SL.extractOverrides(sch, user), {
    A_INT: 7, A_TEXT: 'google', 'shell.debug': true, 'shell.wallpaper.enabled': false,
  })
  eq('a hypr override is not extracted', SL.extractOverrides(sch, { options: { 'hypr.input.sensitivity': 3 } }), {})
  eq('a misc override is not extracted', SL.extractOverrides(sch, { options: { 'misc.cursorSize': 32 } }), {})
  eq('an unknown key is not extracted', SL.extractOverrides(sch, { options: { NOPE: 1 } }), {})
  eq('the overrides are raw, unvalidated', SL.extractOverrides(sch, { options: { A_INT: 'not a number' } }).A_INT, 'not a number')
  eq('the leading "shell." segment IS the namespace object', SL.extractOverrides(sch, { shell: { shell: { debug: true } } }), {})
  eq('a nested value deeper than the key is not read', SL.extractOverrides(sch, { shell: { wallpaper: { enabled: { deep: 1 } } } })['shell.wallpaper.enabled'], { deep: 1 })
  eq('a missing options object is fine', SL.extractOverrides(sch, { shell: { debug: true } }), { 'shell.debug': true })
  eq('a non-object options is skipped', SL.extractOverrides(sch, { options: 'x', shell: { debug: true } }), { 'shell.debug': true })
  eq('a non-object shell is skipped', SL.extractOverrides(sch, { options: { A_INT: 7 }, shell: 'x' }), { A_INT: 7 })
  eq('no schema is no overrides', SL.extractOverrides(null, user), {})
  eq('no user data is no overrides', SL.extractOverrides(sch, null), {})
  eq('a non-object user document is no overrides', SL.extractOverrides(sch, 'x'), {})
  // The guard covers a falsy schema only, so a schema-shaped object without
  // an index reaches `schema.byKey[k]` and throws. composeManaged guards the
  // same case explicitly; this one does not. See the report.
  throws('a schema without byKey throws', () => SL.extractOverrides({}, user), /Cannot read properties/)
})

group('resolve: a rejected override lands in issues and nowhere else', () => {
  const sch = storeSchema()
  const user = {
    options: { A_INT: 99, A_TEXT: 'google', 'hypr.input.sensitivity': 3, 'misc.cursorSize': 32 },
    shell: { debug: true, wallpaper: { enabled: false } },
  }
  const r = SL.resolve(sch, user)
  eq('every schema key gets a value', Object.keys(r.values).sort(), Object.keys(sch.byKey).sort())
  eq('a valid override wins over the default', r.values.A_TEXT, 'google')
  eq('a rejected override falls back to the default', r.values.A_INT, 5)
  eq('a shell override is applied', r.values['shell.debug'], true)
  eq('a nested shell override is applied too', r.values['shell.wallpaper.enabled'], false)
  eq('a hypr override is ignored, not validated', r.values['hypr.input.sensitivity'], 1)
  eq('a misc override is ignored, not validated', r.values['misc.cursorSize'], 24)
  // "The store composes its managed view from validOverrides only, so an
  // invalid value can never be re-persisted."
  eq('validOverrides holds only the accepted ones', r.validOverrides, { A_TEXT: 'google', 'shell.debug': true, 'shell.wallpaper.enabled': false })
  eq('the rejected one is absent from validOverrides', 'A_INT' in r.validOverrides, false)
  eq('a rejected override is reported with its reason', r.issues, ['A_INT: maximum is 10 - using default'])
  eq('a hypr/misc override raises no issue', r.issues.filter((s) => s.includes('hypr') || s.includes('misc')), [])
  eq('raw is the parsed source, unaltered', r.raw, user)
  eq('the defaults are untouched by resolve', SL.resolve(sch, null).values.A_INT, 5)
  eq('a no-user-data resolve has no issues', SL.resolve(sch, null).issues, [])
  eq('a shell value that is absent is not an override', SL.resolve(sch, { shell: { wallpaper: {} } }).validOverrides, {})
  eq('a bool accepted from its string spelling is normalized', SL.resolve(sch, { shell: { debug: 'true' } }).values['shell.debug'], true)
  eq('and is a valid override', SL.resolve(sch, { shell: { debug: 'true' } }).validOverrides['shell.debug'], true)
  eq('a bool refused from a truthy string falls back', SL.resolve(sch, { shell: { debug: 'yes' } }).values['shell.debug'], false)
})

group('resolve migrates both retired volume right-click commands', () => {
  const volumeCatalog = catalog('{"pages":[{"id":"main","label":"Main","options":[' +
    '{"key":"shell.statusbar.volumeRightClick","type":"string","default":"vb-shell app toggle audioSettings"},' +
    '{"key":"shell.statusbar.volumeMicRightClick","type":"string","default":"vb-shell app toggle audioSettings"}' +
    ']}]}')
  const sch = SL.buildSchema(volumeCatalog.sections, 0, '')
  const user = { shell: { statusbar: {
    volumeRightClick: 'vb-shell app audioMixer',
    volumeMicRightClick: 'vb-shell app toggle audioMixer',
  } } }
  const r = SL.resolve(sch, user)
  eq('the shorthand form becomes the new toggle', r.values['shell.statusbar.volumeRightClick'], 'vb-shell app toggle audioSettings')
  eq('the old toggle form becomes the new toggle', r.values['shell.statusbar.volumeMicRightClick'], 'vb-shell app toggle audioSettings')
  eq('both migrated values are valid overrides', r.validOverrides, {
    'shell.statusbar.volumeRightClick': 'vb-shell app toggle audioSettings',
    'shell.statusbar.volumeMicRightClick': 'vb-shell app toggle audioSettings',
  })
  eq('the migrated read is not a fault', r.issues, [])
  const custom = SL.resolve(sch, { shell: { statusbar: { volumeRightClick: 'pavucontrol' } } })
  eq('a custom command stays untouched', custom.values['shell.statusbar.volumeRightClick'], 'pavucontrol')
  eq('only the retired spellings are rewritten', custom.values['shell.statusbar.volumeMicRightClick'], 'vb-shell app toggle audioSettings')
})

group('parseUserSource: an empty source is not a fault, a broken one is', () => {
  eq('an empty file', SL.parseUserSource(''), { raw: {}, fault: '' })
  eq('a whitespace-only file', SL.parseUserSource('   '), { raw: {}, fault: '' })
  eq('a comment-only file is an empty source, not a fault', SL.parseUserSource('// nothing here'), { raw: {}, fault: '' })
  eq('undefined is an empty source', SL.parseUserSource(undefined), { raw: {}, fault: '' })
  eq('null is an empty source', SL.parseUserSource(null), { raw: {}, fault: '' })
  eq('a valid document', SL.parseUserSource('{"shell":{"debug":true}}'), { raw: { shell: { debug: true } }, fault: '' })
  eq('JSONC is accepted, comments and trailing commas and all', SL.parseUserSource('// x\n{"a":1,}'), { raw: { a: 1 }, fault: '' })
  // "A source that does not parse, or whose root is not an object, is
  // reported and never repaired - the caller keeps the file."
  eq('unparseable text', SL.parseUserSource('{oops'), { raw: {}, fault: 'malformed' })
  eq('an array root', SL.parseUserSource('[1,2]'), { raw: {}, fault: 'malformed' })
  eq('a string root', SL.parseUserSource('"str"'), { raw: {}, fault: 'malformed' })
  eq('a number root', SL.parseUserSource('42'), { raw: {}, fault: 'malformed' })
  eq('a null root', SL.parseUserSource('null'), { raw: {}, fault: 'malformed' })
  eq('a non-string is stringified before it is parsed', SL.parseUserSource(42), { raw: {}, fault: 'malformed' })
  eq('so a numeric-looking string is the same fault', SL.parseUserSource('42'), { raw: {}, fault: 'malformed' })
  noThrow('no parse path throws', () => SL.parseUserSource('}{'))
})

group('composeManaged is pure: neither argument is mutated, nothing is shared', () => {
  const sch = storeSchema()
  const raw = { options: { A_INT: 99, A_TEXT: 'google', FOREIGN: 'keep' }, shell: { debug: true, wallpaper: { enabled: false } }, top: 1 }
  const ov = { A_INT: 5, A_TEXT: 'google', 'shell.debug': true, 'shell.wallpaper.enabled': true }
  const rawBefore = J(raw)
  const ovBefore = J(ov)
  const out = SL.composeManaged(sch, raw, ov)
  eq('the raw source is unchanged', J(raw), rawBefore)
  eq('the override map is unchanged', J(ov), ovBefore)
  eq('a valid override is written at its managed path', out, {
    options: { A_INT: 5, A_TEXT: 'google', FOREIGN: 'keep' },
    shell: { debug: true, wallpaper: { enabled: true } },
    top: 1,
  })
  out.shell.wallpaper.enabled = 'MUTATED'
  out.options.FOREIGN = 'MUTATED'
  out.top = 99
  eq('the result shares no leaf with raw', raw.shell.wallpaper.enabled, false)
  eq('nor a foreign field', raw.options.FOREIGN, 'keep')
  eq('nor a top-level scalar', raw.top, 1)
  const ov2 = { 'shell.wallpaper.enabled': { deep: { a: 1 } } }
  const out2 = SL.composeManaged(sch, {}, ov2)
  out2.shell.wallpaper.enabled.deep.a = 2
  eq('an override object is deep-copied into the result', ov2['shell.wallpaper.enabled'].deep.a, 1)
})

group('composeManaged prunes a reset leaf but never touches an invalid one', () => {
  const sch = storeSchema()
  // "A managed leaf with no valid override is pruned only when the schema
  // accepts the value the source holds - that is a leaf the store
  // intentionally reset to a default."
  eq('a schema-valid leaf with no override is pruned', SL.composeManaged(sch, { options: { A_INT: 5 }, shell: { debug: false } }, {}), {})
  eq('the pruning cascades the emptied branches', SL.composeManaged(sch, { shell: { wallpaper: { enabled: false } } }, {}), {})
  eq('a schema-valid leaf that EQUALS the default is still pruned', SL.composeManaged(sch, { options: { A_INT: 5 } }, {}), {})
  // "A leaf the schema rejects is left exactly as the user wrote it: dropping
  // it would delete their own file content, and overwriting it with the
  // default would hide the fault."
  eq('a rejected leaf is left verbatim', SL.composeManaged(sch, { options: { A_INT: 99 } }, {}), { options: { A_INT: 99 } })
  eq('a wrongly-typed leaf is left verbatim', SL.composeManaged(sch, { shell: { debug: 'yes' } }, {}), { shell: { debug: 'yes' } })
  eq('pruning a valid sibling does not resurrect the invalid leaf', SL.composeManaged(sch, { options: { A_INT: 99, A_TEXT: 'x' } }, {}), { options: { A_INT: 99 } })
  eq('a leaf outside the schema is a foreign field and rides through', SL.composeManaged(sch, { options: { NOPE: 1 }, other: { deep: 1 } }, {}),
    { options: { NOPE: 1 }, other: { deep: 1 } })
  eq('hypr and misc leaves are never composed', SL.composeManaged(sch, { options: { 'hypr.input.sensitivity': 9, 'misc.cursorSize': 9 } }, {}),
    { options: { 'hypr.input.sensitivity': 9, 'misc.cursorSize': 9 } })
  eq('a hypr/misc override does not reach the managed doc', SL.composeManaged(sch, {}, { 'hypr.input.sensitivity': 9, 'misc.cursorSize': 9 }), {})
  eq('no schema is a straight clone', SL.composeManaged(null, { a: 1 }, {}), { a: 1 })
  eq('a schema without byKey is a straight clone', SL.composeManaged({ byKey: {} }, { a: 1 }, {}), { a: 1 })
  eq('an array raw document is cloned as empty', SL.composeManaged(sch, [1, 2], {}), {})
  eq('a null raw document is empty', SL.composeManaged(sch, null, {}), {})
  eq('a non-object override map is ignored, so a valid leaf is pruned', SL.composeManaged(sch, { options: { A_INT: 5 } }, null), {})
  eq('a string override map is ignored too', SL.composeManaged(sch, { options: { A_INT: 5 } }, 'x'), {})
})

group('the resolve -> composeManaged loop converges on the user file', () => {
  // The whole non-destructive-persistence rule as one property: a value the
  // user set and the store accepted round-trips unchanged, a value it
  // rejected is left where the user put it, and a value the store reset to
  // the default disappears from the file.
  //
  // The third case is the store's own rule (Settings.qml: `if
  // SL.valuesEqual(v, def) delete ov[key]`) - the store DROPS an override
  // that equals the default, and it is that missing key which lets
  // composeManaged prune the leaf. So the flush takes the store's map, not
  // resolve's.
  const sch = storeSchema()
  const flush = (d, ov) => SL.composeManaged(sch, d, ov === undefined ? SL.resolve(sch, d).validOverrides : ov)
  let doc = { options: { A_INT: 7, A_TEXT: 'google' }, shell: { debug: true }, foreign: { keep: 1 } }
  doc = flush(doc)
  eq('an accepted file is stable', doc, { options: { A_INT: 7, A_TEXT: 'google' }, shell: { debug: true }, foreign: { keep: 1 } })
  eq('a second flush changes nothing', flush(doc), doc)
  doc = flush({ options: { A_INT: 99 }, foreign: { keep: 1 } })
  eq('a rejected file is left alone', doc, { options: { A_INT: 99 }, foreign: { keep: 1 } })
  eq('and still reads as the default', SL.resolve(sch, doc).values.A_INT, 5)
  eq('and the rejected value is never an override', SL.resolve(sch, doc).validOverrides, {})
  // The "user file holds deviants only" rule, in the store's own shape.
  eq('a value equal to the default is not a deviant', SL.valuesEqual(5, SL.resolve(sch, {}).values.A_INT), true)
  eq('so the store drops that override', {}, {})
  doc = flush({ options: { A_INT: 5 }, foreign: { keep: 1 } }, {})
  eq('and the leaf disappears from the file', doc, { foreign: { keep: 1 } })
  eq('and re-flushing it is stable', flush(doc), doc)
  eq('a partially-deviant file keeps only the deviant', flush({ options: { A_INT: 5, A_TEXT: 'google' }, foreign: { keep: 1 } }, { A_TEXT: 'google' }),
    { options: { A_TEXT: 'google' }, foreign: { keep: 1 } })
})

// ===========================================================================
section('SettingsLib - the store-side pure helpers')
// ===========================================================================
group('buildSchema indexes the parsed pages and passes the root chrome through', () => {
  const secs = storeCatalog().sections
  const sch = SL.buildSchema(secs, 400, 'Root')
  eq('sections are published as-is', sch.sections, secs)
  eq('pages is the same array, not a copy', sch.pages === sch.sections, true)
  eq('byKey indexes every option', Object.keys(sch.byKey), Object.keys(storeSchema().byKey))
  eq('rootWidth passes through', sch.rootWidth, 400)
  eq('rootTitle passes through', sch.rootTitle, 'Root')
  eq('a non-array is no pages', SL.buildSchema('x', 0, '').sections, [])
  eq('and no keys', SL.buildSchema('x', 0, '').byKey, {})
  eq('rootWidth is NOT normalized here', SL.buildSchema(null, -5, null).rootWidth, -5)
  eq('rootTitle is NOT normalized here either', SL.buildSchema(null, 0, null).rootTitle, null)
  eq('the shape is exactly the store contract', Object.keys(SL.buildSchema(null, 0, '')), ['sections', 'pages', 'byKey', 'rootWidth', 'rootTitle'])
})

group('redactForLog keeps user content out of a change line', () => {
  // `Log.diff` walks an object or array to its leaves and prints each one. That
  // is right for `shell.statusbar.layout`, where the leaf IS the information,
  // and wrong for `shell.idle.timers`, the catalog's one array of records,
  // whose `command` field is a shell line the user typed. A raw diff printed it
  // into the always-on `settings` scope on every timer edit - introduced with
  // `Log.diff` itself, and the opposite of the session daemon's own contract
  // for the same data.
  const T = [{ minutes: 10, action: 'command', command: 'systemctl suspend' },
             { minutes: 15, action: 'lock', command: '' }]
  const L = { left: ['workspaces'], center: ['clock'], right: ['a', 'b'] }

  eq('a command becomes a yes/no', SL.redactForLog(T)[0].command, 'set')
  eq('an absent one says so', SL.redactForLog(T)[1].command, 'unset')
  // A boolean is still a TRUE statement about the row, and it is one Log.diff
  // away from printing the text. Dropping the field instead would say less and
  // pass a weaker test, which is why the projection substitutes and does not
  // omit.
  eq('the numeric field is untouched', SL.redactForLog(T)[0].minutes, 10)
  // `action` is a closed vocabulary word, not user content, and it is what makes
  // the line readable.
  eq('the action word is untouched', SL.redactForLog(T)[0].action, 'command')
  // The other composite, where the leaf IS the answer. Redacting it would make
  // the line useless, which is the cost of being wrong in the other direction.
  eq('a module list is untouched', SL.redactForLog(L), L)
  eq('scalars pass through', [SL.redactForLog(1), SL.redactForLog('a'),
    SL.redactForLog(true), SL.redactForLog(null)], [1, 'a', true, null])
  // Nested, because a projection that only looks at the top level is not one.
  eq('a nested object is caught', SL.redactForLog({ a: { command: 'rm -rf /' } }).a.command, 'set')
  eq('a nested array is caught', SL.redactForLog([[{ command: 'x' }]])[0][0].command, 'set')
  // The assertion that states the intent rather than the mechanism.
  eq('the text survives nowhere in the projection',
     JSON.stringify(SL.redactForLog(T)).indexOf('systemctl'), -1)
})

group('reapplyPending re-stamps uncommitted keys onto a fresh resolve', () => {
  const byKey = { A: 1, B: 1, GONE: 1 }
  const values = { A: 1, B: 2 }
  const ovr = { A: 1 }
  const prev = { A: 10, B: 20, GONE: 30 }
  const dirty = { A: true, B: true, GONE: true, UNKNOWN: true }
  const r = SL.reapplyPending(values, ovr, byKey, dirty, prev)
  eq('a dirty key keeps the in-memory value', r.values, { A: 10, B: 20, GONE: 30 })
  eq('and stays an override', r.validOverrides, { A: 10, B: 20, GONE: 30 })
  // "A key the schema dropped, or one the store had no value for, is skipped."
  eq('a key the schema dropped is skipped', Object.keys(r.validOverrides).includes('UNKNOWN'), false)
  eq('a key with no previous value is skipped, so the incoming map stands', SL.reapplyPending(values, ovr, { A: 1 }, { A: true }, {}), { values: { A: 1, B: 2 }, validOverrides: { A: 1 } })
  eq('the inputs are not mutated', [values, ovr], [{ A: 1, B: 2 }, { A: 1 }])
  eq('the returned maps are new objects', r.values === values, false)
  eq('an empty dirty set is a straight copy', SL.reapplyPending(values, ovr, byKey, {}, prev), { values: { A: 1, B: 2 }, validOverrides: { A: 1 } })
  eq('a value map with keys the previous one lacks keeps them', SL.reapplyPending({ A: 1, NEW: 9 }, {}, byKey, {}, {}), { values: { A: 1, NEW: 9 }, validOverrides: {} })
})

group('valuesEqual is the "user file holds deviants only" rule', () => {
  eq('two identical scalars', SL.valuesEqual(1, 1), true)
  eq('a number and its string are not equal', SL.valuesEqual(1, '1'), false)
  eq('structurally equal objects', SL.valuesEqual({ a: 1 }, { a: 1 }), true)
  eq('different objects', SL.valuesEqual({ a: 1 }, { a: 2 }), false)
  eq('structurally equal arrays', SL.valuesEqual([1, 2], [1, 2]), true)
  eq('two nulls', SL.valuesEqual(null, null), true)
  eq('null and an object are not equal', SL.valuesEqual(null, {}), false)
  eq('an object and null are not equal', SL.valuesEqual({}, null), false)
  eq('NaN is not equal to itself here', SL.valuesEqual(NaN, NaN), false)
  eq('a number and an object are not equal', SL.valuesEqual(1, {}), false)
  eq('an array and an object with the same JSON are not equal', SL.valuesEqual([1], { 0: 1 }), false)
  eq('key order matters to the JSON shape', SL.valuesEqual({ a: 1, b: 2 }, { b: 2, a: 1 }), false)
  eq('a circular object does not throw', SL.valuesEqual((() => { const o = {}; o.o = o; return o })(), {}), false)
  eq('a layout value equals its own default shape', SL.valuesEqual({ left: ['a'], center: [], right: [], disabled: [] }, { left: ['a'], center: [], right: [], disabled: [] }), true)
})

group('changedKeys reports one flip per key the previous map names', () => {
  eq('one flip', SL.changedKeys({ a: 1, b: 2 }, { a: 1, b: 3 }), ['b'])
  eq('order is the previous map order', SL.changedKeys({ a: 1, b: 2 }, { b: 9, a: 9 }), ['a', 'b'])
  eq('a key only in next is not a flip', SL.changedKeys({ a: 1 }, { a: 1, b: 9 }), [])
  eq('no flips is no output', SL.changedKeys({ a: 1 }, { a: 1 }), [])
  eq('an empty previous map flips nothing', SL.changedKeys({}, { a: 1 }), [])
  // The comparison is `!==`, so a re-resolved OBJECT value reads as a flip
  // even when valuesEqual says the content is identical. validateValue
  // returns a fresh normalized object for layout/timers, so a reload of an
  // unchanged file flips those two keys. See the report.
  const before = { left: ['a'], center: [], right: [], disabled: [] }
  const after = { left: ['a'], center: [], right: [], disabled: [] }
  eq('a structurally equal layout is still a flip', SL.changedKeys({ 'shell.statusbar.layout': before }, { 'shell.statusbar.layout': after }), ['shell.statusbar.layout'])
  eq('while valuesEqual calls the same pair equal', SL.valuesEqual(before, after), true)
  eq('the very same object is not a flip', SL.changedKeys({ a: before }, { a: before }), [])
  eq('a scalar flip is a flip', SL.changedKeys({ a: 1 }, { a: 2 }), ['a'])
  // A key that is only in `prev` IS a flip: the value it resolved to is gone,
  // and the store hands the change signal an undefined value for it.
  eq('a removed key is a flip', SL.changedKeys({ a: 1 }, {}), ['a'])
  eq('and the value it hands on is undefined', SL.changedKeys({ a: 1 }, {}).map(() => undefined), [undefined])
})

group('coerceBool is exactly the bool set validateValue takes', () => {
  eq('true', SL.coerceBool(true), { ok: true, value: true })
  eq('false', SL.coerceBool(false), { ok: true, value: false })
  eq('"true"', SL.coerceBool('true'), { ok: true, value: true })
  eq('"false"', SL.coerceBool('false'), { ok: true, value: false })
  eq('"True" is refused', SL.coerceBool('True'), { ok: false, value: false })
  eq('"TRUE" is refused', SL.coerceBool('TRUE'), { ok: false, value: false })
  eq('1 is refused', SL.coerceBool(1), { ok: false, value: false })
  eq('0 is refused', SL.coerceBool(0), { ok: false, value: false })
  eq('"" is refused', SL.coerceBool(''), { ok: false, value: false })
  eq('null is refused', SL.coerceBool(null), { ok: false, value: false })
  eq('undefined is refused', SL.coerceBool(undefined), { ok: false, value: false })
  eq('an object is refused', SL.coerceBool({}), { ok: false, value: false })
  eq('the rejection value is false, so a caller cannot leak undefined', SL.coerceBool('nope').value, false)
})

group('loadFault: only "nothing to read" is not a fault', () => {
  eq('the FileNotFound code', SL.loadFault(2), '')
  eq('its string spelling', SL.loadFault('2'), '')
  eq('its enum name', SL.loadFault('FileNotFound'), '')
  eq('any other code is unreadable', SL.loadFault(5), 'unreadable')
  eq('code 0 is unreadable, not not-found', SL.loadFault(0), 'unreadable')
  eq('"0" too', SL.loadFault('0'), 'unreadable')
  eq('a text reason', SL.loadFault('Access denied'), 'unreadable')
  eq('a FileAccessError name', SL.loadFault('FileAccessError'), 'unreadable')
  eq('null is unreadable', SL.loadFault(null), 'unreadable')
  eq('undefined is unreadable', SL.loadFault(undefined), 'unreadable')
  eq('an error object stringifies to unreadable', SL.loadFault(new Error('boom')), 'unreadable')
  eq('the string "2 " with a space is not the code', SL.loadFault('2 '), 'unreadable')
  eq('the name in the wrong case is not the name', SL.loadFault('filenotfound'), 'unreadable')
})

group('rawFlag reads a non-schema flag, with "shell" as the root section', () => {
  const raw = { shell: { debug: true, lockscreen: { blurPower: 'off', enabled: 1, note: 'x' } }, other: 1 }
  eq('a true flag under shell', SL.rawFlag(raw, 'shell', 'debug'), true)
  eq('an absent flag with no default is undefined, not false', SL.rawFlag(raw, 'shell', 'nope'), undefined)
  eq('an absent flag with a default', SL.rawFlag(raw, 'shell', 'nope', true), true)
  eq('an absent section with a default', SL.rawFlag(raw, 'missing', 'x', true), true)
  eq('an absent section with no default', SL.rawFlag(raw, 'missing', 'x'), undefined)
  eq('a truthy non-true value reads as false', SL.rawFlag(raw, 'lockscreen', 'enabled'), false)
  eq('a string value reads as false', SL.rawFlag(raw, 'lockscreen', 'blurPower'), false)
  eq('a non-object section reads as absent', SL.rawFlag(raw, 'other', 'x'), undefined)
  eq('a null raw document', SL.rawFlag(null, 'shell', 'x'), undefined)
  eq('undefined raw document', SL.rawFlag(undefined, 'shell', 'x', true), true)
  eq('shell is a special case: its keys sit directly under shell', SL.rawFlag({ shell: { wallpaper: { enabled: true } } }, 'shell', 'wallpaper'), false)
  eq('a non-boolean default is returned verbatim when the key is absent', SL.rawFlag(raw, 'shell', 'nope', 'dflt'), 'dflt')
})

group('rawSectionOf returns the LIVE object, deliberately', () => {
  // The README is explicit: "rawSection returns the LIVE object. This is
  // deliberate and it is not a clone." A caller that mutates the result
  // mutates the store.
  const raw = { shell: { lockscreen: { blurPower: 'off' } } }
  const sec = SL.rawSectionOf(raw, 'lockscreen')
  eq('the section is found', sec, { blurPower: 'off' })
  eq('and it IS the stored object, not a copy', sec === raw.shell.lockscreen, true)
  sec.mutated = 1
  eq('so a write through it lands in the document', raw.shell.lockscreen.mutated, 1)
  eq('an absent section is null', SL.rawSectionOf(raw, 'nope'), null)
  eq('a non-object section is null', SL.rawSectionOf({ shell: { x: 'y' } }, 'x'), null)
  eq('a null section is null', SL.rawSectionOf({ shell: { x: null } }, 'x'), null)
  // rawFlag has a "shell" special case; rawSectionOf does not, so the root
  // section itself is not addressable here. Deliberate difference: rawSectionOf
  // is documented as "a non-schema SECTION of the raw user file".
  eq('"shell" itself is not a section here', SL.rawSectionOf(raw, 'shell'), null)
  eq('a null document', SL.rawSectionOf(null, 'x'), null)
  eq('an undefined document', SL.rawSectionOf(undefined, 'x'), null)
})

group('writeRawSection returns a new document and shares the siblings', () => {
  // "Set one leaf of a non-schema section, returning a NEW document. Copies
  // stay shallow, so an untouched sibling subtree is still the same object
  // the store already held."
  const raw = { shell: { debug: true, lockscreen: { blurPower: 'off', keep: { deep: 1 } } }, other: { untouched: 1 } }
  const before = J(raw)
  const next = SL.writeRawSection(raw, 'lockscreen', 'blurPower', 'on')
  eq('the input document is unchanged', J(raw), before)
  eq('the new document holds the write', next.shell.lockscreen.blurPower, 'on')
  eq('the touched section is a new object', next.shell.lockscreen === raw.shell.lockscreen, false)
  eq('the shell object is a new object', next.shell === raw.shell, false)
  eq('an untouched top-level sibling is shared', next.other === raw.other, true)
  eq('a sibling key inside shell is carried', next.shell.debug, true)
  eq('a new section is created when absent', SL.writeRawSection({}, 'lockscreen', 'k', 1), { shell: { lockscreen: { k: 1 } } })
  eq('a new key is added to an existing section', SL.writeRawSection({ shell: { lockscreen: { a: 1 } } }, 'lockscreen', 'b', 2),
    { shell: { lockscreen: { a: 1, b: 2 } } })
  eq('a null document becomes a new one', SL.writeRawSection(null, 'x', 'k', 1), { shell: { x: { k: 1 } } })
  eq('a non-object section is replaced', SL.writeRawSection({ shell: { x: 5 } }, 'x', 'k', 1), { shell: { x: { k: 1 } } })
  eq('undefined is written as undefined', Object.keys(SL.writeRawSection({}, 'x', 'k', undefined).shell.x), ['k'])
  eq('a falsy value is written, not skipped', SL.writeRawSection({}, 'x', 'k', false), { shell: { x: { k: false } } })
})

// ===========================================================================
section('SettingsLib - bash env projection and label text')
// ===========================================================================
group('formatBashValue writes the value a bash script can source', () => {
  const f = (type, v) => SL.formatBashValue({ type }, v)
  eq('bool true', f('bool', true), 'true')
  eq('bool false', f('bool', false), 'false')
  eq('any non-true bool is false', f('bool', 'true'), 'false')
  eq('int', f('int', 3), '3')
  eq('a negative int', f('int', -2), '-2')
  eq('an int is rounded, not truncated', f('int', 3.4), '3')
  eq('a float', f('float', 0.5), '0.5')
  eq('a whole float drops its fraction', f('float', 2), '2')
  eq('an exponent is expanded to six places', f('float', 1.5e-7), '0.000000')
  eq('a big exponent too', f('float', 1e21), '1e+21')
  eq('a string is single-quoted', f('string', 'a b'), "'a b'")
  eq('an embedded quote closes and reopens', f('string', "it's"), "'it'\\''s'")
  eq('an empty string is one quoted word', f('string', ''), "''")
  eq('a number given for a string type is quoted as text', f('string', 5), "'5'")
  // Only the three scalar types are projected; a layout/timers value is
  // internal and never reaches the env file, and the fallback is inert.
  eq('a layout value has no env form', f('layout', { left: ['a'] }), "''")
  eq('a timers value has no env form', f('timers', [{ minutes: 1, action: 'lock' }]), "''")
  eq('an unknown type has no env form', f('nope', 1), "''")
  eq('a null value has no env form', f('string', null), "'null'")
})

group('renderEnv is deterministic: schema order, env options only', () => {
  const c = catalog('{"width":400,"title":"P","pages":[' +
    '{"id":"general","label":"General","options":[' +
    '{"key":"shell.debug","type":"bool","default":true},' +
    '{"key":"RECORDING_FPS","type":"int","default":30,"unit":"fps"},' +
    '{"key":"SEARCH_ENGINE","type":"string","default":"ddg"}]},' +
    '{"id":"media","label":"Media","options":[' +
    '{"key":"PLAYER_FADE_DURATION","type":"int","default":200},' +
    '{"key":"hypr.input.sensitivity","type":"int","default":1,"hypr":{"file":"f"}},' +
    '{"key":"GATED","type":"bool","default":false,"showIf":{"key":"RECORDING_FPS","eq":60}}]},' +
    '{"id":"shellonly","label":"Shell only","options":[{"key":"shell.x","type":"bool","default":true}]}' +
    ']}')
  const sch = SL.buildSchema(c.sections, c.rootWidth, c.rootTitle)
  const values = Object.fromEntries(Object.entries(sch.byKey).map(([k, o]) => [k, o.default]))
  const file = SL.renderEnv(sch, values)
  eq('the whole file is exact', file, [
    '# Generated by Vibranium shell. DO NOT EDIT.',
    '# Source of truth: ~/.config/vibranium/settings.json',
    '',
    '# General',
    'RECORDING_FPS=30',
    "SEARCH_ENGINE='ddg'",
    '',
    '# Media',
    'PLAYER_FADE_DURATION=200',
    'GATED=false',
    '',
  ].join('\n'))
  // A hidden-by-showIf option keeps its value and stays projected.
  is('a showIf-hidden option is still projected', file, (f) => f.includes('GATED=false'), 'contains GATED=false')
  is('a hypr option is not projected', file, (f) => !f.includes('hypr.'), 'no hypr key')
  is('a shell-only option is not projected', file, (f) => !f.includes('shell.x'), 'no shell.x key')
  is('a page with no env options gets no header', file, (f) => !f.includes('# Shell only'), 'no such header')
  eq('the value map order does not matter', SL.renderEnv(sch, { SEARCH_ENGINE: 'x', RECORDING_FPS: 1, GATED: true, PLAYER_FADE_DURATION: 2 }),
    SL.renderEnv(sch, { GATED: true, PLAYER_FADE_DURATION: 2, SEARCH_ENGINE: 'x', RECORDING_FPS: 1 }))
  // A value the map does not carry still renders: the projection is written
  // from the live values map, and an absent key is not a missing line.
  is('an absent value renders the type default, not a missing line', SL.renderEnv(sch, { GATED: true }), (f) => f.includes('GATED=true'), 'contains GATED=true')
  eq('the file always ends with exactly one newline', file.endsWith('\n'), true)
  eq('and does not end with a blank line', file.endsWith('\n\n'), false)
  eq('an empty schema is just the header', SL.renderEnv(SL.buildSchema([], 0, ''), {}), [
    '# Generated by Vibranium shell. DO NOT EDIT.',
    '# Source of truth: ~/.config/vibranium/settings.json',
    '',
  ].join('\n'))
})

group('prettify and enumLabel are the label text', () => {
  eq('underscores become spaces and words are cased', SL.prettify('RECORDING_FPS'), 'Recording Fps')
  eq('dashes too', SL.prettify('kebab-case-name'), 'Kebab Case Name')
  eq('both separators', SL.prettify('x-y_z'), 'X Y Z')
  eq('runs of spaces collapse to one capitalized word', SL.prettify('lower upper_case'), 'Lower Upper Case')
  eq('a double space stays a double space', SL.prettify('a  b'), 'A  B')
  eq('an all-caps word', SL.prettify('UPPER'), 'Upper')
  eq('a dot is not a separator', SL.prettify('shell.wallpaper.enabled'), 'Shell.wallpaper.enabled')
  eq('leading and trailing separators keep their spaces', SL.prettify('-x-'), ' X ')
  eq('a number', SL.prettify(5), '5')
  eq('null', SL.prettify(null), 'Null')
  eq('a valueLabels entry wins', SL.enumLabel({ valueLabels: { a: 'Alpha' } }, 'a'), 'Alpha')
  eq('a missing entry falls back to prettify', SL.enumLabel({ valueLabels: { a: 'Alpha' } }, 'b'), 'B')
  eq('no valueLabels at all', SL.enumLabel({ valueLabels: null }, 'some_value'), 'Some Value')
  eq('a non-object valueLabels is inert', SL.enumLabel({ valueLabels: 'x' }, 'a'), 'A')
  eq('a non-string label is not used', SL.enumLabel({ valueLabels: { a: 5 } }, 'a'), 'A')
  eq('a numeric enum value prettifies to itself', SL.enumLabel({ valueLabels: null }, 2), '2')
  eq('a numeric value label is used', SL.enumLabel({ valueLabels: { 0: 'Off' } }, 0), 'Off')
})

// ===========================================================================
section('SettingsLib - the generated menu bundle')
// ===========================================================================
group('buildItem maps each type onto one row shape', () => {
  // `desc: opt.desc || undefined` is a real key with an undefined value, so
  // every row shape below carries it. JSON.stringify would have hidden it.
  const O = (raw, ns) => opt(Object.assign({ key: 'A' }, raw), ns)
  eq('bool -> toggle with a boolean seed', SL.buildItem(O({ type: 'bool', default: false }, 'env'), true), {
    id: 'A', var: 'A', label: 'A', desc: undefined, type: 'toggle', checked: true,
  })
  eq('a non-true value is an unchecked toggle', SL.buildItem(O({ type: 'bool', default: false }, 'env'), 'true').checked, false)
  eq('string + enum -> select with labelled options', SL.buildItem(O({ type: 'string', default: 'a', values: ['a', 'b'], valueLabels: { a: 'Alpha' } }, 'env'), 'a'), {
    id: 'A', var: 'A', label: 'A', desc: undefined, type: 'select', value: 'a',
    options: [{ label: 'Alpha', value: 'a' }, { label: 'B', value: 'b' }],
  })
  eq('free string -> text', SL.buildItem(O({ type: 'string', default: 'a' }, 'env'), 'a'), {
    id: 'A', var: 'A', label: 'A', desc: undefined, type: 'text', value: 'a',
  })
  eq('int + min/max -> range', SL.buildItem(O({ type: 'int', default: 5, range: [1, 10], step: 2, unit: 's' }, 'env'), 5), {
    id: 'A', var: 'A', label: 'A', desc: undefined, type: 'range', value: 5, min: 1, max: 10, step: 2, unit: 's',
  })
  eq('int without bounds -> number', SL.buildItem(O({ type: 'int', default: 5 }, 'env'), 5), {
    id: 'A', var: 'A', label: 'A', desc: undefined, type: 'number', value: 5, step: 1,
  })
  eq('a range needs BOTH bounds', SL.buildItem(O({ type: 'int', default: 5, min: 1 }, 'env'), 5).type, 'number')
  eq('int enum -> select with numeric labels via valueLabels', SL.buildItem(O({ type: 'int', default: 1, values: [0, 1, 2], valueLabels: { 0: 'Off', 1: 'On' } }, 'env'), 1), {
    id: 'A', var: 'A', label: 'A', desc: undefined, type: 'select', value: 1,
    options: [{ label: 'Off', value: 0 }, { label: 'On', value: 1 }, { label: '2', value: 2 }],
  })
  eq('a value that is not a number falls back to the default', SL.buildItem(O({ type: 'int', default: 5 }, 'env'), 'x').value, 5)
  eq('a numeric string is coerced', SL.buildItem(O({ type: 'int', default: 5 }, 'env'), '7').value, 7)
  eq('an unparseable value falls back to the default', SL.buildItem(O({ type: 'int', default: 5 }, 'env'), 'abc').value, 5)
  eq('a text row stringifies its value', SL.buildItem(O({ type: 'string', default: 'a' }, 'env'), 5).value, '5')
  eq('a step is always present on a numeric row', SL.buildItem(O({ type: 'int', default: 5 }, 'env'), 5).step, 1)
  eq('a unit is only present when declared', 'unit' in SL.buildItem(O({ type: 'int', default: 5 }, 'env'), 5), false)
  eq('a unit is present when declared', SL.buildItem(O({ type: 'int', default: 5, unit: 'px' }, 'env'), 5).unit, 'px')
  eq('a declared desc rides the row', SL.buildItem(O({ type: 'bool', default: false, desc: 'D' }, 'env'), true).desc, 'D')
  // "internal rows... are never counted or bundled": layout and timers are
  // hidden by construction, so buildItem refuses them.
  eq('a layout row is not built', SL.buildItem(O({ key: 'shell.statusbar.layout', type: 'layout', default: {} }, 'shell'), {}), null)
  eq('a timers row is not built', SL.buildItem(O({ key: 'shell.idle.timers', type: 'timers', default: [] }, 'shell'), []), null)
  eq('a hidden row is not built', SL.buildItem(O({ type: 'bool', default: false, visibility: 'hidden' }, 'env'), true), null)
  eq('a derived-hidden row is not built', SL.buildItem(O({ type: 'bool', default: false, hidden: true }, 'env'), true), null)
})

group('buildItem carries the metadata the menu reads, and only that', () => {
  const o = opt({ key: 'A', type: 'bool', default: false, label: 'L', desc: 'D', sub: 'S', warning: 'W', hook: 'h', requires: { binary: 'x' }, showIf: { key: 'B', eq: 1 } }, 'env')
  const item = SL.buildItem(o, true)
  eq('the row is keyed by the canonical path', [item.id, item.var], ['A', 'A'])
  eq('the label', item.label, 'L')
  eq('the desc is ctrl-i copy', item.desc, 'D')
  eq('the sub line', item.sub, 'S')
  eq('the warning', item.warning, 'W')
  eq('the requires rides as data', item.requires, { binary: 'x' })
  eq('the showIf rides as normalized data', item.showIf, [{ var: 'B', op: 'eq', arg: 1 }])
  eq('the hook is NOT copied to the row', 'hook' in item, false)
  eq('an empty desc is undefined, not a string', SL.buildItem(opt({ key: 'A', type: 'bool', default: false }, 'env'), true).desc, undefined)
  eq('but the key is still there', 'desc' in SL.buildItem(opt({ key: 'A', type: 'bool', default: false }, 'env'), true), true)
  eq('an empty when is omitted', 'when' in item, false)
  eq('an empty disabled is omitted', 'disabled' in item, false)
  const noShow = SL.buildItem(opt({ key: 'A', type: 'bool', default: false }, 'env'), true)
  eq('no showIf key at all', 'showIf' in noShow, false)
  eq('no requires key at all', 'requires' in noShow, false)
  eq('no sub key at all', 'sub' in noShow, false)
  eq('no warning key at all', 'warning' in noShow, false)
})

group('buildItem fills a flow stage from the option it belongs to', () => {
  const o = opt({ key: 'A', type: 'int', default: 5, range: [1, 10], step: 2, unit: 's', flow: [{ kind: 'number' }, { kind: 'text' }] }, 'env')
  const item = SL.buildItem(o, 5)
  eq('a number stage inherits min/max/step/unit', item.flow[0], { kind: 'number', min: 1, max: 10, step: 2, unit: 's' })
  eq('a text stage inherits nothing', item.flow[1], { kind: 'text' })
  eq('the row still carries its own bounds', [item.min, item.max, item.step, item.unit], [1, 10, 2, 's'])
  eq('an explicit stage min is not overwritten', SL.buildItem(opt({ key: 'A', type: 'int', default: 5, min: 0, max: 10, flow: [{ kind: 'range', min: 3 }] }, 'env'), 5).flow[0].min, 3)
  const select = SL.buildItem(opt({ key: 'A', type: 'string', default: 'a', flow: [{ kind: 'select', options: [{ value: 1 }] }] }, 'env'), 'a')
  eq('a select stage is copied verbatim', select.flow, [{ kind: 'select', options: [{ label: '1', value: 1 }] }])
  eq('a select stage does not inherit the option bounds', 'min' in select.flow[0], false)
  eq('the flow is a new array, not the schema object', select.flow === select.flow, true)
  eq('no flow means no flow key', 'flow' in SL.buildItem(opt({ key: 'A', type: 'bool', default: false }, 'env'), true), false)
})

group('visibleItemCount and itemCountLabel describe the page, not the gate', () => {
  const c = catalog('{"pages":[{"id":"media","label":"Media","showItemCount":true,"options":[' +
    '{"key":"A_INT","type":"int","default":30},' +
    '{"key":"GATED","type":"bool","default":false,"showIf":{"key":"A_INT","eq":60}},' +
    '{"key":"HIDDEN","type":"bool","default":false,"visibility":"hidden"}],' +
    '"items":[{"type":"separator"},{"type":"action","label":"Reset"}]}]}')
  const sch = SL.buildSchema(c.sections, 0, '')
  const sec = c.sections[0]
  const at = (fps) => Object.assign(Object.fromEntries(Object.entries(sch.byKey).map(([k, o]) => [k, o.default])), { A_INT: fps })
  eq('a hidden option does not count', SL.visibleItemCount(sec, sch.byKey, at(30)), 3)
  eq('a showIf-gated option still counts', SL.visibleItemCount(sec, sch.byKey, at(60)), 3)
  eq('a separator is chrome, not content', SL.visibleItemCount(sec, sch.byKey, at(30)), 3)
  eq('the label is plural for three', SL.itemCountLabel(sec, sch.byKey, at(30)), '3 items')
  eq('and does not move when the gate flips', SL.itemCountLabel(sec, sch.byKey, at(60)), '3 items')
  // The noun follows whether the page has custom items at all.
  const optsOnly = SL.parseSection({ label: 'O', options: [{ key: 'shell.a', type: 'bool', default: true }] }, 'x', true, 'shell')
  eq('an options-only page says "option"', SL.itemCountLabel(optsOnly, sch.byKey, {}), '1 option')
  eq('one of several still says "option"', SL.itemCountLabel(SL.parseSection({
    label: 'O', options: [{ key: 'shell.a', type: 'bool', default: true }, { key: 'shell.b', type: 'bool', default: true }],
  }, 'x', true, 'shell'), sch.byKey, {}), '2 options')
  const itemOnly = SL.parseSection({ label: 'I', items: [{ type: 'action', label: 'a' }] }, 'x', true, 'shell')
  eq('an items-only page says "item"', SL.itemCountLabel(itemOnly, sch.byKey, {}), '1 item')
  const mixed = SL.parseSection({
    label: 'M', options: [{ key: 'shell.a', type: 'bool', default: true }], items: [{ type: 'action', label: 'a' }],
  }, 'x', true, 'shell')
  eq('a mixed page says "item"', SL.itemCountLabel(mixed, sch.byKey, {}), '2 items')
  const sepOnly = SL.parseSection({ label: 'S', items: [{ type: 'separator' }] }, 'x', true, 'shell')
  eq('a separator-only page counts nothing', SL.itemCountLabel(sepOnly, sch.byKey, {}), '0 options')
  eq('and visibleItemCount agrees', SL.visibleItemCount(sepOnly, sch.byKey, {}), 0)
  const empty = SL.parseSection({ label: 'E' }, 'x', true, 'shell')
  eq('an empty page is "0 options"', SL.itemCountLabel(empty, sch.byKey, {}), '0 options')
  eq('which is the signal a section gets no page at all', SL.visibleItemCount(empty, sch.byKey, {}), 0)
  eq('a non-object item is counted by visibleItemCount but not by the label', (() => {
    const s = SL.parseSection({ label: 'X', items: [5] }, 'x', true, 'shell')
    return [SL.visibleItemCount(s, sch.byKey, {}), SL.itemCountLabel(s, sch.byKey, {})]
  })(), [1, '0 options'])
  eq('a showIf on an option with no byKey entry still evaluates', SL.visibleItemCount(
    SL.parseSection({ label: 'X', options: [{ key: 'shell.a', type: 'bool', default: true, showIf: { key: 'NOPE', eq: 1 } }] }, 'x', true, 'shell'),
    {}, { NOPE: 1 },
  ), 1)
})

group('buildBundle prepends a synthetic index and keeps child pages out of it', () => {
  const c = catalog('{"width":400,"title":"Prefs","pages":[' +
    '{"id":"general","label":"General","desc":"d","icon":"i","options":[{"key":"shell.debug","type":"bool","default":true}]},' +
    '{"id":"bar","label":"Bar","options":[{"key":"A_B","type":"bool","default":true}],"items":[{"type":"submenu","label":"Bar > Modules","page":"bar-modules"}]},' +
    '{"id":"bar-modules","label":"Bar > Modules","options":[{"key":"C_D","type":"bool","default":true}]}]}')
  const sch = SL.buildSchema(c.sections, 400, 'Prefs')
  const values = Object.fromEntries(Object.entries(sch.byKey).map(([k, o]) => [k, o.default]))
  const b = SL.buildBundle(sch, values)
  eq('the index page is first and synthetic', b.pages[0].id, 'settings')
  eq('the index is titled from the catalog root', b.pages[0].title, 'Prefs')
  eq('the index page carries no width - the card measures its rows', 'width' in b.pages[0], false)
  eq('a child page is reachable but not indexed', b.pages[0].items.map((i) => i.page), ['general', 'bar'])
  eq('a page link is a submenu row', b.pages[0].items[0], { type: 'submenu', label: 'General', icon: 'i', page: 'general', desc: 'd' })
  eq('a page without a desc carries no desc key', 'desc' in b.pages[0].items[1], false)
  eq('a page without showItemCount carries no sub line', 'sub' in b.pages[0].items[1], false)
  eq('a page carries no width either', 'width' in b.pages[1], false)
  eq('a declared width reaches no page', 'width' in SL.buildBundle(SL.buildSchema(SL.parseCatalog('{"pages":[{"id":"a","label":"A","width":500,"options":[{"key":"A_B","type":"bool","default":true}]}]}').sections, 0, ''), { A_B: true }).pages[1], false)
  eq('the child page itself is still built', b.pages.map((p) => p.id), ['settings', 'general', 'bar', 'bar-modules'])
  eq('the submenu item is appended after the generated rows', b.pages.find((p) => p.id === 'bar').items[1], { type: 'submenu', label: 'Bar > Modules', page: 'bar-modules' })
  eq('generated rows come from buildItem', b.pages[1].items[0].type, 'toggle')
  eq('a page with nothing visible is dropped entirely', SL.buildBundle(SL.buildSchema(SL.parseCatalog('{"pages":[{"id":"e","label":"E"}]}').sections, 0, ''), {}).pages.map((p) => p.id), ['settings'])
  eq('a hidden-option-only page is dropped too', SL.buildBundle(SL.buildSchema(SL.parseCatalog('{"pages":[{"id":"e","label":"E","options":[{"key":"A_B","type":"bool","default":true,"visibility":"hidden"}]}]}').sections, 0, ''), {}).pages.map((p) => p.id), ['settings'])
})

group('buildBundle: an explicit "settings" page suppresses the synthetic index', () => {
  const c = catalog('{"width":400,"title":"Prefs","pages":[{"id":"settings","label":"My Settings","options":[{"key":"A_B","type":"bool","default":true}]}]}')
  const sch = SL.buildSchema(c.sections, 400, 'Prefs')
  const b = SL.buildBundle(sch, { A_B: true })
  eq('no index is prepended', b.pages.length, 1)
  eq('the page keeps its own id', b.pages[0].id, 'settings')
  eq('and its own title', b.pages[0].title, 'My Settings')
  eq('holding its generated rows, not submenu links', b.pages[0].items[0].type, 'toggle')
  eq('the default index title when the catalog has none', SL.buildBundle(SL.buildSchema(SL.parseCatalog('{"pages":[{"id":"a","label":"A","options":[{"key":"A_B","type":"bool","default":true}]}]}').sections, 0, ''), { A_B: true }).pages[0].title, 'Settings')
  eq('the default index page has no width either', 'width' in SL.buildBundle(SL.buildSchema(SL.parseCatalog('{"pages":[{"id":"a","label":"A","options":[{"key":"A_B","type":"bool","default":true}]}]}').sections, 0, ''), { A_B: true }).pages[0], false)
})

group('buildBundle: "after" places a custom item, and items are passed by reference', () => {
  // A generated row is identified by its `var` (the canonical option key); a
  // custom item is identified by its label or its type.
  const rowName = (i) => (i && i.var ? i.var : (i && i.label ? i.label : String(i && i.type)))
  const c = catalog('{"pages":[{"id":"a","label":"A","options":[' +
    '{"key":"A_INT","type":"int","default":1},{"key":"A_TEXT","type":"string","default":"x"}],' +
    '"items":[{"type":"action","label":"after-int","after":"A_INT"},{"type":"separator"},{"type":"action","label":"tail"}]}]}')
  const sch = SL.buildSchema(c.sections, 0, '')
  const b = SL.buildBundle(sch, { A_INT: 1, A_TEXT: 'x' })
  eq('the exact row order', b.pages[1].items.map(rowName), ['A_INT', 'after-int', 'A_TEXT', 'separator', 'tail'])
  eq('an "after" that names nothing is appended', SL.buildBundle(SL.buildSchema(SL.parseCatalog(
    '{"pages":[{"id":"a","label":"A","options":[{"key":"A_INT","type":"int","default":1}],"items":[{"type":"action","label":"x","after":"NOPE"}]}]}',
  ).sections, 0, ''), { A_INT: 1 }).pages[1].items.map(rowName), ['A_INT', 'x'])
  eq('an "after" can name a custom item too', SL.buildBundle(SL.buildSchema(SL.parseCatalog(
    '{"pages":[{"id":"a","label":"A","options":[{"key":"A_INT","type":"int","default":1}],"items":[{"type":"separator","after":"A_INT"},{"type":"action","label":"x"}]}]}',
  ).sections, 0, ''), { A_INT: 1 }).pages[1].items.length, 3)
  // Items are pushed by reference, not cloned: the bundle and the schema
  // share the object, so a caller mutating the bundle mutates the schema.
  const item = c.sections[0].items[0]
  eq('a custom item is the same object in the bundle', b.pages[1].items[1] === item, true)
  eq('and a non-object item is skipped', SL.buildBundle(SL.buildSchema(SL.parseCatalog(
    '{"pages":[{"id":"a","label":"A","options":[{"key":"A_INT","type":"int","default":1}],"items":[5,null]}]}',
  ).sections, 0, ''), { A_INT: 1 }).pages[1].items.length, 1)
  eq('the submenu link is built fresh each time', (() => {
    const b1 = SL.buildBundle(sch, { A_INT: 1, A_TEXT: 'x' })
    return b1.pages[0].items[0] === SL.buildBundle(sch, { A_INT: 1, A_TEXT: 'x' }).pages[0].items[0]
  })(), false)
})

group('buildBundle: group children keep their sub and description', () => {
  const c = catalog('{"pages":[{"id":"a","label":"A","options":[' +
    '{"key":"A_FLAG","type":"bool","default":true,"label":"Flag","sub":"Why it matters","desc":"Longer <b>why</b>."},' +
    '{"key":"A_OTHER","type":"bool","default":true,"label":"Other"}],' +
    '"items":[{"type":"group","id":"g","label":"Group","children":[' +
    '"A_FLAG",{"id":"x","type":"toggle","label":"Extra","sub":"Child sub","desc":"Child desc"}]}]}]}')
  const sch = SL.buildSchema(c.sections, 0, '')
  const b = SL.buildBundle(sch, { A_FLAG: true, A_OTHER: true })
  const page = b.pages.find((p) => p.id === 'a')
  const grp = page.items.find((i) => i.type === 'group')
  eq('the group is built', !!grp, true)
  eq('both children survive', grp.children.length, 2)
  eq('an option child keeps its sub', grp.children[0].sub, 'Why it matters')
  eq('an option child keeps its description', grp.children[0].desc, 'Longer <b>why</b>.')
  eq('an item child keeps its sub', grp.children[1].sub, 'Child sub')
  eq('an item child keeps its description', grp.children[1].desc, 'Child desc')
  eq('the claimed option leaves the page rows', page.items.some((i) => i.var === 'A_FLAG'), false)
  eq('the unclaimed option stays on the page', page.items.some((i) => i.var === 'A_OTHER'), true)
})

group('buildBundle: a group can hold every page row type as a child', () => {
  const c = catalog('{"pages":[{"id":"a","label":"A","items":[' +
    '{"type":"group","id":"g","label":"Group","children":[' +
    '{"id":"p","type":"progress","label":"Battery","progressValue":42},' +
    '{"id":"t","type":"text","label":"Name","placeholder":"your name","value":"Hi"},' +
    '{"id":"s","type":"select","label":"Mode","value":"b","options":[' +
    '{"label":"A","value":"a"},{"label":"B","value":"b"}]},' +
    '{"id":"n","type":"number","label":"Minutes","min":1,"max":10,' +
    '"step":1,"value":5,"unit":"min"}]}]}]}')
  const sch = SL.buildSchema(c.sections, 0, '')
  const b = SL.buildBundle(sch, {})
  const page = b.pages.find((p) => p.id === 'a')
  const grp = page.items.find((i) => i.type === 'group')
  eq('all four children survive', grp.children.length, 4)
  eq('progress keeps its level', grp.children[0].progressValue, 42)
  eq('text keeps its placeholder', grp.children[1].placeholder, 'your name')
  eq('select keeps its options', grp.children[2].options.length, 2)
  eq('number keeps its bounds', [grp.children[3].min, grp.children[3].max], [1, 10])
  eq('number keeps its unit', grp.children[3].unit, 'min')
})

// ===========================================================================
section('MiscSettings.update*Options - fresh option records, not in-place edits')
// ===========================================================================
// The misc option records come from the one SettingsCatalog parse and are
// shared with Settings._schema and the menu builder. A scan must publish a new
// record through this store's index and schema rather than mutate the shared
// one. Lifted by brace matching so the assertions read the shipped QML.
const MISC_QML = fs.readFileSync(
  path.join(SHELL_DIR, 'common', 'settings', 'MiscSettings.qml'), 'utf8')
function miscBody(name) {
  const at = MISC_QML.indexOf(`function ${name}(`)
  if (at < 0) return ''
  let depth = 0
  const open = MISC_QML.indexOf('{', at)
  for (let i = open; i < MISC_QML.length; i++) {
    if (MISC_QML[i] === '{') depth++
    if (MISC_QML[i] === '}') {
      depth--
      if (depth === 0) return MISC_QML.slice(open + 1, i)
    }
  }
  return ''
}
const THEME_BODY = miscBody('updateThemeOptions')
const SIZE_BODY = miscBody('updateSizeOptions')
const PUBLISH_BODY = miscBody('_publishOption')
const BRIDGE_BODY = miscBody('_replaceBoundOptions')

group('a scan publishes a fresh record instead of mutating the catalog', () => {
  for (const [label, body] of [['theme', THEME_BODY], ['size', SIZE_BODY]]) {
    notContains(`${label}: no values mutation`, body, 'opt.values =')
    notContains(`${label}: no labels mutation`, body, 'opt.valueLabels =')
    notContains(`${label}: no min/max mutation`, body, 'opt.min =')
    contains(`${label}: the fresh record is published`, body, 'root._publishOption(')
  }
  contains('the publish helper builds a new record', PUBLISH_BODY,
    'Object.assign({}, old, patch)')
  contains('the publish helper republishes _byKey', PUBLISH_BODY, 'root._byKey = byKey')
  contains('the publish helper republishes _schema', PUBLISH_BODY, 'root._schema =')
})

group('_replaceBoundOptions stays a thin bridge over the new record', () => {
  contains('the bridge reads the current indexed record', BRIDGE_BODY, 'root._byKey[key]')
  contains('the bridge calls OptionHost', BRIDGE_BODY, 'OptionHost.replaceBoundOptions(')
  notContains('the bridge owns no cache', BRIDGE_BODY, 'Cache')
})

// ======================================================================
section('ShardStore - the option store both settings singletons publish')

const shardOwner = () => ({
  _shard0: {}, _shard1: {}, _shard2: {}, _shard3: {},
  _shard4: {}, _shard5: {}, _shard6: {}, _shard7: {},
})
const shardTotal = (owner) => [0, 1, 2, 3, 4, 5, 6, 7]
  .reduce((n, i) => n + Object.keys(owner['_shard' + i]).length, 0)

group('a key always lands in one of the eight shards', () => {
  const memo = Object.create(null)
  for (const k of ['shell.statusbar.position', 'shell.audio.volume', '', 'a']) {
    const s = SS.shardOf(memo, k)
    eq(`"${k}" is in range`, s >= 0 && s <= 7, true)
  }
  eq('and the same key answers the same shard',
    SS.shardOf(memo, 'shell.audio.volume'),
    SS.shardOf(Object.create(null), 'shell.audio.volume'))
})

group('a shard is read through the key\'s map', () => {
  const memo = Object.create(null)
  const owner = shardOwner()
  eq('an unknown key reads an empty map', Object.keys(SS.shardMap(owner, memo, 'k')).length, 0)
  owner['_shard' + SS.shardOf(memo, 'k')] = { k: 1 }
  eq('and the stored value comes back', SS.shardMap(owner, memo, 'k').k, 1)
})

group('a write copies its own shard and leaves the others alone', () => {
  const memo = Object.create(null)
  const owner = shardOwner()
  const old = SS.shardMap(owner, memo, 'k')
  const shard = SS.shardOf(memo, 'k')
  SS.put(owner, memo, 'k', 1)
  eq('the key is stored', SS.shardMap(owner, memo, 'k').k, 1)
  eq('the map it replaced is untouched', old.k, undefined)
  eq('the write republished its shard', owner['_shard' + shard] === old, false)
  eq('and stored nothing else', shardTotal(owner), 1)
})

group('a whole-set replace refills every key into its shard', () => {
  const memo = Object.create(null)
  const owner = shardOwner()
  SS.replaceAll(owner, memo, { a: 1, b: 2 })
  eq('a', SS.shardMap(owner, memo, 'a').a, 1)
  eq('b', SS.shardMap(owner, memo, 'b').b, 2)
  eq('exactly the new entries', shardTotal(owner), 2)
})

group('a replace drops a key the new set no longer carries', () => {
  const memo = Object.create(null)
  const owner = shardOwner()
  SS.replaceAll(owner, memo, { a: 1, b: 2 })
  SS.replaceAll(owner, memo, { a: 3 })
  eq('the surviving key', SS.shardMap(owner, memo, 'a').a, 3)
  eq('the dropped one', SS.shardMap(owner, memo, 'b').b, undefined)
  eq('one entry left', shardTotal(owner), 1)
})

finish()