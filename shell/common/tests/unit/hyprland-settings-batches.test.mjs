#!/usr/bin/env node
// Suite: HyprlandSettings daemon-client batches.
//
// shell/common/settings/HyprlandSettings.qml talks to the daemon only:
// publications arrive through VbDaemonClient (hyprChanged), writes go
// through VbDaemonClient.transact, and the compositor observation
// fetch + reload live daemon-side (covered by the C++ smoke fake-IPC
// tests and cli/vibranium-race, not here).
//
// Limitation: HyprlandSettings is a pragma Singleton driven by the
// daemon client. This suite runs under node with no compositor and no
// daemon, so it reads the real QML, lifts the handlers by brace
// matching, and drives overlapping commit batches against a stubbed
// daemon client. What is pinned is the mechanism: one in-flight
// Transact at a time, kind-prefix draining with last-value-per-key
// merging, optimistic revert on failure, watchdog settlement, and
// publication adoption binding observed only at the current revision.

import fs from 'node:fs'
import path from 'node:path'
import {
  suite, section, group, eq, contains, notContains, match, notMatch, finish,
  SHELL_DIR,
} from '../../../../tests/shell/lib/assert.mjs'

const QML = fs.readFileSync(
  path.join(SHELL_DIR, 'common', 'settings', 'HyprlandSettings.qml'), 'utf8')

// Lift a block by brace matching so nested ifs and closures survive intact.
// The shipped QML is the only source of truth: nothing is copied into this
// suite.
function bracedBody(src, firstBrace, label) {
  if (firstBrace < 0) throw new Error(`${label} has no body`)
  let depth = 0
  for (let j = firstBrace; j < src.length; j++) {
    if (src[j] === '{') depth++
    if (src[j] === '}') {
      depth--
      if (depth === 0) return src.slice(firstBrace + 1, j)
    }
  }
  throw new Error(`${label} body never closes`)
}

function liftFunction(src, name, required) {
  const head = `function ${name}(`
  const at = src.indexOf(head)
  if (at < 0) {
    if (required) throw new Error(`HyprlandSettings.qml has no ${head}`)
    return ''
  }
  return bracedBody(src, src.indexOf('{', at), head)
}

const QUEUE_BODY = liftFunction(QML, '_queueHyprOp', true)
const DRAIN_BODY = liftFunction(QML, '_drainHyprQueue', true)
const TRANS_FINISHED_BODY = liftFunction(QML, '_onTransactFinished', true)
const EXPIRE_BODY = liftFunction(QML, '_hyprDaemonExpire', true)
const SETTLE_OK_BODY = liftFunction(QML, '_settleHyprOk', false)
const SETTLE_FAIL_BODY = liftFunction(QML, '_settleHyprFail', false)
const KNOWNREV_BODY = liftFunction(QML, '_knownRevision', false)
const APPLY_PUB_BODY = liftFunction(QML, '_applyHyprPublication', false)
const ON_DAEMON_HYPR_BODY = liftFunction(QML, '_onDaemonHypr', false)

// The store surface whose write paths and option records this
// suite pins. An absent body is an empty string so the assertions below fail
// as assertions on the unfixed tree.
const VALUE_BODY = liftFunction(QML, 'value', false)
const COMMIT_BODY = liftFunction(QML, '_commitHypr', false)
const SET_OPTION_BODY = liftFunction(QML, 'setOption', false)
const SCHEMA_DONE_BODY = liftFunction(QML, '_schemaDone', false)
const REFRESH_PRESET_BODY = liftFunction(QML, '_refreshAnimPresetValues', false)

const K_SIZE = 'hypr.general.border_size'
const K_COLOR = 'hypr.general.border_color'
const OPTS = {
  [K_SIZE]: { type: 'int', hypr: { kind: 'option', ctl: 'general:border_size',
    file: '$XDG_CONFIG_HOME/hypr/hyprland.conf.d/advanced.lua',
    path: ['general', 'border_size'] } },
  [K_COLOR]: { type: 'string', hypr: { kind: 'option', ctl: 'general:border_color',
    file: '$XDG_CONFIG_HOME/hypr/hyprland.conf.d/advanced.lua',
    path: ['general', 'border_color'] } },
}
const byKey = () => {
  const out = {}
  for (const k of Object.keys(OPTS)) out[k] = OPTS[k]
  return out
}

const PRESET_KEY = 'hypr.animations.preset'

function makeSim(opts = {}) {
  const publishes = []
  const changes = []
  const transactCalls = []
  const calls = { scheduledDrains: 0, presetRefreshes: 0 }

  const daemonClient = {
    hypr: '',
    epoch: 'e1',
    revision: 9,
    transactCalls,
    transact(expected, domain, opsJson) {
      transactCalls.push({ expected, domain, ops: JSON.parse(opsJson) })
    },
  }

  const root = {
    tag: 'hyprlandSettings',
    _byKey: byKey(),
    rev: 0,
    ready: false,
    _schema: opts.schema === null ? null : {},
    _quiesced: false,
    _pubMode: false,
    _pubRevision: -1,
    _pubEpoch: '',
    _pubPresets: [],
    _pubPresetsKey: '',
    _commitRevision: -1,
    _hyprQueue: [],
    _hyprInflight: [],
    _hyprTransactBusy: false,
    _hyprDrainPending: false,
  }
  // Shards funnel like the real store: _putShard publishes one fresh
  // merged map through the values setter, so publishes are counted.
  Object.defineProperty(root, 'values', {
    configurable: true,
    get() { return this._values },
    set(v) {
      this._values = v
      publishes.push({ size: v[K_SIZE], color: v[K_COLOR], rev: this.rev + 1 })
    },
  })
  root._values = { [K_SIZE]: 1, [K_COLOR]: '0x22' }
  root._shards = [{}, {}, {}, {}, {}, {}, {}, {}]
  root._shardMemo = Object.create(null)
  root._shardOf = (k) => {
    const s = String(k)
    const hit = root._shardMemo[s]
    if (hit !== undefined) return hit
    let h = 0
    for (let i = 0; i < s.length; i++) h = (h * 31 + s.charCodeAt(i)) & 7
    root._shardMemo[s] = h
    return h
  }
  const mergedValues = (shards) => {
    let m = {}
    for (const shard of shards) m = Object.assign(m, shard)
    return m
  }
  root._shardOfMap = (k) => root._shards[root._shardOf(k)]
  root._putShard = (k, v) => {
    const s = root._shardOf(k)
    const m = Object.assign({}, root._shards[s])
    m[k] = v
    root._shards[s] = m
    root.values = mergedValues(root._shards)
  }
  root._replaceAllShards = (map) => {
    const shards = [{}, {}, {}, {}, {}, {}, {}, {}]
    for (const k in map) shards[root._shardOf(k)][k] = map[k]
    root._shards = shards
    root.values = mergedValues(shards)
  }
  root._markReady = () => { root.ready = true }
  root.optionChanged = (k, v) => { changes.push([k, v]) }
  root.optionError = (k, msg) => { changes.push([k, 'error:' + msg]) }
  root._refreshAnimPresetValues = () => { calls.presetRefreshes++ }
  root._initSchema = (schema) => {
    root._receivedSchema = schema
    root._schema = { sections: [] }
  }

  const SL = {
    validateValue: (opt, value) => {
      if (opt.type === 'int' && typeof value === 'number') return { ok: true, value }
      if (opt.type === 'string' && typeof value === 'string') return { ok: true, value }
      return { ok: false, error: 'bad value' }
    },
    valuesEqual: (a, b) => a === b,
  }
  const LogStub = { error: () => {}, warn: () => {} }
  const hyprDaemonWatch = { restart: () => {}, stop: () => {} }

  const compile = (body, params) => body
    ? new Function(...params, `with (root) {\n${body}\n}`) : null

  const queueFn = compile(QUEUE_BODY, ['root', 'op'])
  const drainFn = compile(DRAIN_BODY, ['root', 'daemonClient', 'hyprDaemonWatch'])
  const transFinishedFn = compile(TRANS_FINISHED_BODY, ['root', 'hyprDaemonWatch', 'ok', 'revision', 'errorMessage'])
  const expireFn = compile(EXPIRE_BODY, ['root'])
  const settleOkFn = compile(SETTLE_OK_BODY, ['root', 'batch', 'revision'])
  const settleFailFn = compile(SETTLE_FAIL_BODY, ['root', 'Log', 'batch', 'msg'])
  const knownRevFn = compile(KNOWNREV_BODY, ['root'])
  const applyPubFn = compile(APPLY_PUB_BODY, ['root', 'SL', 'daemonClient', 'pub', 'epoch'])
  const onDaemonHyprFn = compile(ON_DAEMON_HYPR_BODY, ['root', 'daemonClient'])

  root._scheduleHyprDrain = () => { calls.scheduledDrains++ }
  root._knownRevision = () => knownRevFn(root)
  root._queueHyprOp = (op) => queueFn(root, op)
  root._drainHyprQueue = () => drainFn(root, daemonClient, hyprDaemonWatch)
  root._onTransactFinished = (ok, revision, errorMessage) =>
    transFinishedFn(root, hyprDaemonWatch, ok, revision, errorMessage)
  root._hyprDaemonExpire = () => expireFn(root)
  root._settleHyprOk = (batch, revision) => settleOkFn(root, batch, revision)
  root._settleHyprFail = (batch, msg) => settleFailFn(root, LogStub, batch, msg)
  root._applyHyprPublication = (pub, epoch) => applyPubFn(root, SL, daemonClient, pub, epoch)
  root._onDaemonHypr = () => onDaemonHyprFn(root, daemonClient)

  const sim = { root, daemonClient, publishes, changes, transactCalls, calls }
  sim.queuePreset = (name, base = 'default') =>
    root._queueHyprOp({ kind: 'animPreset', key: PRESET_KEY, value: name, base })
  sim.queueOption = (v, base = 1) =>
    root._queueHyprOp({ kind: 'option', key: K_SIZE, value: v, base })
  sim.queueSmartGaps = (v, base = false) =>
    root._queueHyprOp({ kind: 'smartGaps', key: 'hypr.general.smart_gaps', value: v, base })
  sim.drain = () => root._drainHyprQueue()
  sim.transactFinished = (ok, revision, msg = '') => root._onTransactFinished(ok, revision, msg)
  sim.expire = () => root._hyprDaemonExpire()
  sim.publish = (pub) => {
    daemonClient.hypr = JSON.stringify(pub)
    root._onDaemonHypr()
  }
  return sim
}

suite('hyprland-settings daemon batches', 'client transact queue and publication adoption')

// ---------------------------------------------------------------------------
section('a preset pick behind a running transaction is queued, not started')

group('two fast picks collapse to the newest preset in one transaction', () => {
  const sim = makeSim()
  sim.queuePreset('alpha')
  sim.queuePreset('beta')

  eq('the two picks merged into one queued op', sim.root._hyprQueue.length, 1)
  eq('the newest pick is the queued value', sim.root._hyprQueue[0].value, 'beta')
  eq('the revert base stayed the first pick base', sim.root._hyprQueue[0].base, 'default')
  eq('a drain was scheduled per pick', sim.calls.scheduledDrains, 2)

  sim.drain()
  eq('exactly one daemon transaction started', sim.transactCalls.length, 1)
  eq('it is one hypr transact with the newest pick as a set op', sim.transactCalls[0],
    { expected: 0, domain: 'hypr', ops: [{ op: 'set', key: PRESET_KEY, value: 'beta' }] })
  eq('the queue was consumed into the in-flight batch', sim.root._hyprQueue.length, 0)

  sim.queuePreset('gamma')
  sim.drain()
  eq('no second transaction starts behind the running one', sim.transactCalls.length, 1)
  eq('the newer pick waits in the queue', sim.root._hyprQueue[0].value, 'gamma')

  sim.transactFinished(true, 10)
  eq('the settled pick started as its own transaction', sim.transactCalls.length, 2)
  eq('the follow-up carries the waiting pick', sim.transactCalls[1].ops,
    [{ op: 'set', key: PRESET_KEY, value: 'gamma' }])
  eq('the commit revision was recorded from the reply', sim.root._commitRevision, 10)
})

group('a drain takes one kind prefix, then the next transaction', () => {
  const sim = makeSim()
  sim.queuePreset('alpha')
  sim.queueOption(5)

  sim.drain()
  eq('only the preset transaction started', sim.transactCalls.length, 1)
  eq('the preset transact is a set op on the preset key', sim.transactCalls[0].ops,
    [{ op: 'set', key: PRESET_KEY, value: 'alpha' }])
  eq('the option op stayed queued behind it', sim.root._hyprQueue.length, 1)
  eq('the queued op is the option', sim.root._hyprQueue[0].kind, 'option')

  sim.transactFinished(true, 10)
  eq('the option transaction started next', sim.transactCalls.length, 2)
  eq('it carries the one set op', sim.transactCalls[1].ops,
    [{ op: 'set', key: K_SIZE, value: 5 }])
  eq('a single-key batch is unconditional', sim.transactCalls[1].expected, 0)
})

group('smart gaps rides the same transact queue as a set op', () => {
  const sim = makeSim()
  sim.queueSmartGaps(true)
  sim.drain()
  eq('one transaction started', sim.transactCalls.length, 1)
  eq('it sets hypr.general.smart_gaps', sim.transactCalls[0].ops,
    [{ op: 'set', key: 'hypr.general.smart_gaps', value: true }])
})

group('a failed transaction reverts optimistic shards and drains on', () => {
  const sim = makeSim()
  sim.queueOption(5, 1)
  sim.drain()
  sim.transactFinished(false, 0, 'stale revision')
  eq('the shard reverted to its base', sim.root._shardOfMap(K_SIZE)[K_SIZE], 1)
  contains('the option error was reported', JSON.stringify(sim.changes), 'stale revision')
})

group('the watchdog settles a lost reply exactly once', () => {
  const sim = makeSim()
  sim.queueOption(5, 1)
  sim.drain()
  sim.expire()
  eq('the shard reverted to its base', sim.root._shardOfMap(K_SIZE)[K_SIZE], 1)
  const changesAfterExpire = sim.changes.length
  sim.transactFinished(true, 10)
  eq('a late finish does not settle again', sim.changes.length, changesAfterExpire)
  eq('the late finish recorded no revision', sim.root._commitRevision, -1)
})

// ---------------------------------------------------------------------------
section('publications adopt through the daemon client')

group('adoption binds per key using the daemon pending list', () => {
  const sim = makeSim()
  const desired = { [K_SIZE]: 21, [K_COLOR]: '0x99' }
  const observed = { [K_SIZE]: 22, [K_COLOR]: '0x22' }
  sim.publish({ revision: 11, desired, observed, observedRevision: 10 })
  eq('stale observation falls back to desired (missing pending list)',
    sim.root._shardOfMap(K_SIZE)[K_SIZE], 21)
  eq('stale observation falls back to desired for the neighbour',
    sim.root._shardOfMap(K_COLOR)[K_COLOR], '0x99')
  sim.publish({ revision: 11, desired, observed, observedRevision: 10, pendingObservation: K_SIZE })
  eq('stale observation falls back to desired (malformed pending list)',
    sim.root._shardOfMap(K_SIZE)[K_SIZE], 21)
  sim.publish({ revision: 11, desired, observed, observedRevision: 11, pendingObservation: [K_SIZE] })
  eq('pending key shows its daemon desired value', sim.root._shardOfMap(K_SIZE)[K_SIZE], 21)
  eq('neighbour key keeps current observed', sim.root._shardOfMap(K_COLOR)[K_COLOR], '0x22')
  sim.publish({ revision: 11, desired, observed: { [K_SIZE]: 23 }, observedRevision: 11, pendingObservation: [] })
  eq('caught-up observed lands', sim.root._shardOfMap(K_SIZE)[K_SIZE], 23)
  eq('skipped neighbour falls back to desired', sim.root._shardOfMap(K_COLOR)[K_COLOR], '0x99')
})

group('an in-flight write overlays the daemon publication', () => {
  const sim = makeSim()
  sim.queueOption(24)
  sim.drain()
  sim.publish({ revision: 11, desired: { [K_SIZE]: 21 }, observed: { [K_SIZE]: 22 }, observedRevision: 10,
    pendingObservation: [K_SIZE] })
  eq('the in-flight write keeps its optimistic value', sim.root._shardOfMap(K_SIZE)[K_SIZE], 24)
})

group('the first publication initializes the schema', () => {
  const sim = makeSim({ schema: null })
  sim.publish({ revision: 3, schema: { pages: [{ group: 'hypr' }] }, desired: { [K_SIZE]: 5 }, observed: {}, observedRevision: 0 })
  eq('the schema was handed to the initializer', sim.root._receivedSchema.pages.length, 1)
  eq('the same publication then applied', sim.root._shardOfMap(K_SIZE)[K_SIZE], 5)
})

// ---------------------------------------------------------------------------
section('the mechanism is in the handlers, not in the test stubs')

group('the store talks only to the daemon client', () => {
  contains('a VbDaemonClient is instantiated', QML, 'VbDaemonClient {')
  contains('writes go through daemonClient.transact', DRAIN_BODY, 'daemonClient.transact(expected, "hypr", JSON.stringify(ops))')
  contains('the drain takes one kind prefix at a time', DRAIN_BODY,
    'root._hyprQueue[0].kind === kind')
  notContains('no hyprctl spawn remains in the store', QML, '["hyprctl"')
  notContains('no fetch process remains', QML, 'fetchProc')
  notContains('no child-process transact remains', QML, '_runHyprDaemon')
  notContains('no QS-side reload remains', QML, '_reloadHyprland')
  notContains('no written-keys withholding remains', QML, '_writtenKeys')
})

group('the daemon queue carries kind, key and base per op', () => {
  contains('_commitHypr routes animPreset ops to the preset kind', COMMIT_BODY,
    'meta.kind === "animPreset" ? "animPreset"')
  contains('queued picks merge last-value-per-key', QUEUE_BODY, 'queued.value = op.value')
  contains('a merged pick reschedules the drain', QUEUE_BODY, 'root._scheduleHyprDrain()')
  contains('a settled commit drains the next transaction', SETTLE_OK_BODY, 'root._drainHyprQueue()')
  notContains('no local symlink chain remains', QML, '_writeAnimPreset')
  notContains('no preset generation slots remain', QML, '_presetGen')
})

// ---------------------------------------------------------------------------
section('the whole map is derived, single-key writes use one shard')

group('value() reads one shard, not the whole map or the coarse rev', () => {
  notMatch('values is not a writable property', QML, /\n\s*property var values:/)
  contains('values is a derived view of the shards', QML, 'readonly property var values:')
  contains('value() reads the key shard', VALUE_BODY, '_shardOfMap(key)[key]')
  notContains('value() does not depend on rev', VALUE_BODY, 'root.rev')
})

group('single-key writers use _putShard, bulk publishers use _replaceAllShards', () => {
  contains('_commitHypr writes one shard', COMMIT_BODY, 'root._putShard(key, v)')
  notContains('_commitHypr no longer replacing the map', COMMIT_BODY, 'root.values = next')
  contains('the schema seed replaces all shards', SCHEMA_DONE_BODY, 'root._replaceAllShards(init)')
  contains('the publication writes preset shards', APPLY_PUB_BODY, 'root._putShard(k, check.value)')
  eq('no file fallback function remains', liftFunction(QML, '_fallbackToFiles', false), '')
  notContains('no fetch merge remains', QML, '_mergeFetch')
})

group('setting the held value is a no-op, not a daemon write', () => {
  const setOption = new Function('root', 'SL', 'key', 'v', 'hook',
    `with (root) {\n${SET_OPTION_BODY}\n}`)
  const opts = byKey()
  const held = { [K_SIZE]: 4, [K_COLOR]: '0x22' }
  let commits = 0
  let hooks = 0
  const root = {
    _quiesced: false,
    byKey: (k) => (opts[k] !== undefined ? opts[k] : null),
    value: (k) => held[k],
    _commitHypr: (k, v) => { commits++; held[k] = v; return true },
    optionError: () => {},
    runHook: () => { hooks++ },
  }
  const SL = {
    validateValue: (opt, value) => {
      if (opt.type === 'int' && typeof value === 'number') return { ok: true, value }
      if (opt.type === 'string' && typeof value === 'string') return { ok: true, value }
      return { ok: false, error: 'bad value' }
    },
    valuesEqual: (a, b) => a === b,
  }
  eq('unchanged set reports success', setOption(root, SL, K_SIZE, 4, undefined), true)
  eq('unchanged set commits nothing', commits, 0)
  eq('unchanged set runs no hook', hooks, 0)
  eq('changed set still commits', setOption(root, SL, K_SIZE, 5, undefined), true)
  eq('changed set commits once', commits, 1)
  eq('changed value is held', held[K_SIZE], 5)
  eq('changed set runs its hook when given', setOption(root, SL, K_SIZE, 6, 'notify'), true)
  eq('hook ran once for the real change', hooks, 1)
})

group('smart gaps rides the daemon queue kind like every other op', () => {
  contains('_commitHypr routes smartGaps ops to their own kind', COMMIT_BODY,
    'meta.kind === "smartGaps" ? "smartGaps"')
  contains('the drain sets the smart gaps key', DRAIN_BODY, '"hypr.general.smart_gaps"')
  contains('the publication carries the smart gaps desired value', APPLY_PUB_BODY, 'pub.desired')
  notContains('no smart-gaps file probe remains', QML, '_probeSmartGaps')
  notContains('no symlink preset probe remains', QML, 'readlinkProc')
})

// ---------------------------------------------------------------------------
section('the preset refresh republishes a fresh option record')

group('the dynamic enum never mutates the shared catalog record', () => {
  notContains('no in-place values write', REFRESH_PRESET_BODY, 'opt.values =')
  notContains('no in-place labels write', REFRESH_PRESET_BODY, 'opt.valueLabels =')
  contains('a fresh record is built', REFRESH_PRESET_BODY, 'Object.assign({}, opt,')
  contains('the fresh record is republished through the index and schema',
    REFRESH_PRESET_BODY, 'root._republishOption(')
  contains('the shelf names come from the publication', REFRESH_PRESET_BODY, 'root._pubPresets')
})

finish()
