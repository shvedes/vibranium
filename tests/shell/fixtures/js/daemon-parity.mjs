#!/usr/bin/env node
// Suite: js/daemon-parity - seeded random settings transactions run
// through (a) the real SettingsLib.js bridge algorithm in-process
// and (b) `vibranium --shadow settings transact` on scratch state.
// The shadow decision's proof: the would-be durable
// outputs (pub-shadow/settings.json + settings.env) must be
// byte-identical to the JS reference, the durable inputs must not
// move, and the production pub/ must never appear.
//
// The JS reference mirrors the daemon bridge composition exactly
// (the algorithm the native port in domains/settings/settingslib.cpp implements,
// itself proven against the corpus in
// tests/shell/fixtures/native/fixtures/vibranium-parity): resolve ->
// per-op validate/commit with default-pruning -> night-light and
// idle cross-checks -> composeManaged + renderEnv.

import { execFileSync } from 'node:child_process'
import crypto from 'node:crypto'
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

import { loadLib } from '../../lib/qmlloader.mjs'

const here = path.dirname(fileURLToPath(import.meta.url))
const repoRoot = path.resolve(here, '../../../..')
const settingsDir = path.join(repoRoot, 'shell/common/settings')

const SL = loadLib(path.join(settingsDir, 'SettingsLib.js'))
if (!SL) throw new Error('SettingsLib.js failed to load')
const schema = SL.parseUnifiedCatalog(fs.readFileSync(path.join(settingsDir, 'catalog.jsonc'), 'utf8'))
if (!schema || !schema.byKey) throw new Error('catalog did not parse')

const args = process.argv.slice(2)
const argValue = (name, fallback) => {
  const at = args.indexOf(name)
  return at >= 0 && at + 1 < args.length ? args[at + 1] : fallback
}
const bin = argValue('--bin', '')
const work = argValue('--work', '')
if (!bin || !work) throw new Error('usage: daemon-parity.mjs --bin <vibranium> --work <scratch>')
if (!fs.existsSync(bin)) throw new Error('daemon binary not found: ' + bin)

// --- seeded PRNG (mulberry32) ----------------------------------------
function mulberry32(seed) {
  let a = seed >>> 0
  return () => {
    a = (a + 0x6D2B79F5) >>> 0
    let t = a
    t = Math.imul(t ^ (t >>> 15), t | 1)
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61)
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296
  }
}
const pick = (rand, arr) => arr[Math.floor(rand() * arr.length) % arr.length]

// --- JS reference transact (mirrors the bridge/native algorithm) -----
const IDLE_KEY = 'shell.idle.timers'
const DAY_START = 'shell.nightLight.schedule.dayStart'
const NIGHT_START = 'shell.nightLight.schedule.nightStart'
const DAY_TEMP = 'shell.nightLight.schedule.dayTemperature'
const NIGHT_TEMP = 'shell.nightLight.schedule.nightTemperature'
const DAY_GAMMA = 'shell.nightLight.schedule.dayGamma'
const NIGHT_GAMMA = 'shell.nightLight.schedule.nightGamma'

function idleEffective(values) {
  const opt = schema.byKey[IDLE_KEY]
  const cur = values[IDLE_KEY]
  if (cur !== undefined && SL.validateIdleTimers(cur) === '') return SL.normalizeIdleTimers(cur)
  return opt ? SL.normalizeIdleTimers(opt.default) : []
}

function jsTransact(text, ops) {
  const fail = (code) => ({ ok: false, code })
  const src = SL.parseUserSource(text)
  if (src.fault === 'malformed') return fail('fault')
  const resolved = SL.resolve(schema, src.raw)
  const values = { ...resolved.values }
  const overrides = { ...resolved.validOverrides }
  let rawDoc = structuredClone(src.raw)
  const commitOne = (key, v) => {
    values[key] = v
    const opt = schema.byKey[key]
    if (opt && SL.valuesEqual(v, opt.default)) delete overrides[key]
    else overrides[key] = v
  }
  for (const op of ops) {
    if (op === null || typeof op !== 'object' || Array.isArray(op)) return fail('invalid')
    if (op.op === 'setRaw') {
      if (typeof op.section !== 'string' || typeof op.key !== 'string') return fail('invalid')
      rawDoc = SL.writeRawSection(rawDoc, op.section, op.key, 'value' in op ? op.value : null)
      continue
    }
    const key = op.key
    if (typeof key !== 'string' || key === '') return fail('invalid')
    const opt = schema.byKey[key]
    if (!opt) return fail('invalid')
    if (opt.hypr || opt.misc) return fail('invalid')
    if (op.op === 'set') {
      const check = SL.validateValue(opt, 'value' in op ? op.value : null)
      if (!check.ok) return fail('invalid')
      let v = check.value
      if (key === IDLE_KEY && opt.type === 'timers') v = SL.buildIdleTimerRows(check.value)
      commitOne(key, v)
    } else if (op.op === 'toggle') {
      if (opt.type !== 'bool') return fail('invalid')
      const check = SL.validateValue(opt, !(values[key] === true))
      if (!check.ok) return fail('invalid')
      commitOne(key, check.value)
    } else if (op.op === 'reset') {
      commitOne(key, opt.default)
    } else {
      return fail('invalid')
    }
  }
  if (values[DAY_START] !== undefined && values[NIGHT_START] !== undefined
      && SL.valuesEqual(values[DAY_START], values[NIGHT_START])) return fail('invalid')
  const pair = (k1, k2, lo, hi) => {
    for (const k of [k1, k2]) {
      const v = values[k]
      if (typeof v !== 'number' || v < lo || v > hi) return false
    }
    return true
  }
  if (!pair(DAY_TEMP, NIGHT_TEMP, 1000, 20000)) return fail('invalid')
  if (!pair(DAY_GAMMA, NIGHT_GAMMA, 0, 200)) return fail('invalid')
  const idleError = values[IDLE_KEY] === undefined
    ? 'timers must be an array' : SL.validateIdleTimers(values[IDLE_KEY])
  if (idleError !== '') return fail('invalid')
  const composed = SL.composeManaged(schema, rawDoc, overrides)
  const effective = { ...values }
  effective[IDLE_KEY] = idleEffective(values)
  return {
    ok: true,
    code: 'ok',
    composedText: JSON.stringify(composed, null, 2) + '\n',
    envText: SL.renderEnv(schema, effective),
    values,
  }
}

function jsResolveEnv(text) {
  const src = SL.parseUserSource(text)
  const resolved = SL.resolve(schema, src.fault === 'malformed' ? {} : src.raw)
  const effective = { ...resolved.values }
  effective[IDLE_KEY] = idleEffective(resolved.values)
  return SL.renderEnv(schema, effective)
}

// --- op generation -----------------------------------------------------
const domain1Keys = Object.keys(schema.byKey).filter((k) => {
  const o = schema.byKey[k]
  return !o.hypr && !o.misc
})
const boolKeys = domain1Keys.filter((k) => schema.byKey[k].type === 'bool')
const numericKeys = domain1Keys.filter((k) => {
  const o = schema.byKey[k]
  return (o.type === 'int' || o.type === 'float')
    && typeof o.min === 'number' && typeof o.max === 'number' && o.max > o.min
})
const enumKeys = domain1Keys.filter((k) => Array.isArray(schema.byKey[k].values)
  && schema.byKey[k].values.length > 0 && k !== IDLE_KEY)
const stringKeys = domain1Keys.filter((k) => schema.byKey[k].type === 'string'
  && !(Array.isArray(schema.byKey[k].values) && schema.byKey[k].values.length > 0))

function validIdleList(rand) {
  const actions = ['lock', 'suspend', 'dpms', 'screen-off']
  const count = 1 + Math.floor(rand() * 3)
  const start = 60 + Math.floor(rand() * 300)
  const out = []
  let seconds = start
  for (let i = 0; i < count; i++) {
    const action = actions.splice(Math.floor(rand() * actions.length), 1)[0]
    if (rand() < 0.3) out.push({ minutes: Math.round(seconds / 60), action })
    else out.push({ seconds, action })
    seconds += 120 + Math.floor(rand() * 600)
  }
  // minutes form must stay strictly increasing after normalization
  return out
}

function genOp(rand, values, counter) {
  const r = rand()
  if (r < 0.28) {
    const key = pick(rand, boolKeys)
    const c = rand()
    if (c < 0.45) return { op: 'toggle', key }
    if (c < 0.8) return { op: 'set', key, value: rand() < 0.5 }
    return { op: 'reset', key }
  }
  if (r < 0.48) {
    const key = pick(rand, numericKeys)
    const opt = schema.byKey[key]
    const c = rand()
    if (c < 0.55) {
      let v = opt.min + rand() * (opt.max - opt.min)
      if (opt.type === 'int') v = Math.round(v)
      return { op: 'set', key, value: rand() < 0.25 ? String(v) : v }
    }
    if (c < 0.75) return { op: 'set', key, value: 'fast' }
    return { op: 'set', key, value: opt.max + 1000 }
  }
  if (r < 0.58) {
    const key = pick(rand, enumKeys)
    const opt = schema.byKey[key]
    return rand() < 0.7
      ? { op: 'set', key, value: pick(rand, opt.values) }
      : { op: 'set', key, value: '__bogus__' }
  }
  if (r < 0.68) {
    const c = rand()
    if (c < 0.3) return { op: 'set', key: DAY_START, value: pick(rand, ['06:30', '07:30', '19:00']) }
    if (c < 0.55) return { op: 'set', key: NIGHT_START, value: pick(rand, ['19:45', '20:00', '18:30']) }
    if (c < 0.7) {
      // Equal starts must be rejected against the live values.
      return { op: 'set', key: DAY_START, value: values[NIGHT_START] }
    }
    if (c < 0.85) {
      return rand() < 0.6
        ? { op: 'set', key: DAY_TEMP, value: 4000 + Math.floor(rand() * 5000) }
        : { op: 'set', key: NIGHT_TEMP, value: 500 }
    }
    return rand() < 0.6
      ? { op: 'set', key: DAY_GAMMA, value: 100 + Math.floor(rand() * 81) }
      : { op: 'set', key: NIGHT_GAMMA, value: 999 }
  }
  if (r < 0.79) {
    const c = rand()
    if (c < 0.55) return { op: 'set', key: IDLE_KEY, value: validIdleList(rand) }
    if (c < 0.7) return { op: 'set', key: IDLE_KEY, value: [] }
    if (c < 0.85) {
      return { op: 'set', key: IDLE_KEY, value: [
        { seconds: 300, action: 'lock' }, { seconds: 100, action: 'suspend' }] }
    }
    return { op: 'set', key: IDLE_KEY, value: [
      { seconds: 100, action: 'lock' }, { seconds: 200, action: 'lock' }] }
  }
  if (r < 0.87) {
    // toggle/reset on a random key (toggle of a non-bool is invalid)
    const key = pick(rand, domain1Keys)
    return rand() < 0.5 ? { op: 'toggle', key } : { op: 'reset', key }
  }
  if (r < 0.93) return { op: 'set', key: 'NOPE_KEY_' + counter, value: 1 }
  if (r < 0.97) return { op: 'setRaw', section: 'wallpaper', key: 'custom' + counter, value: counter }
  const key = pick(rand, stringKeys.concat(boolKeys))
  return { op: 'set', key, value: 'parity-' + counter }
}

// --- daemon driving ------------------------------------------------------
function sha256File(p) {
  return crypto.createHash('sha256').update(fs.readFileSync(p)).digest('hex')
}

function runSeed(seed, steps) {
  const rand = mulberry32(seed)
  const root = path.join(work, 'seed' + seed)
  const env = {
    PATH: process.env.PATH || '/usr/bin:/bin',
    HOME: path.join(root, 'home'),
    XDG_CONFIG_HOME: path.join(root, 'config'),
    XDG_DATA_HOME: path.join(root, 'home/.local/share'),
    XDG_RUNTIME_DIR: path.join(root, 'run'),
    VIBRANIUM_RUNTIME: path.join(root, 'run/vibranium'),
    VIBRANIUM_STATE: path.join(root, 'state'),
    VIBRANIUM: repoRoot,
  }
  for (const d of ['config/vibranium', 'run/vibranium', 'state', 'home']) {
    fs.mkdirSync(path.join(root, d), { recursive: true })
  }
  const durableSettings = path.join(env.XDG_CONFIG_HOME, 'vibranium/settings.json')
  const initialText = '{\n  "foreignTop": "keepme",\n  "options": {"RECORDING_FPS": 30},\n'
    + '  "shell": {"migration": {"x": 1}}\n}\n'
  fs.writeFileSync(durableSettings, initialText)
  const durableSha = sha256File(durableSettings)

  let refText = initialText
  let refEnv = jsResolveEnv(initialText)
  let refValues = SL.resolve(schema, SL.parseUserSource(initialText).raw).values
  let refRevision = 0

  for (let step = 0; step < steps; step++) {
    const counter = seed * 1000 + step
    const batchRand = rand()
    let ops
    let expected
    let stale = false
    if (batchRand < 0.1) {
      stale = true
      ops = [genOp(rand, refValues, counter)]
      expected = refRevision + 7
    } else if (batchRand < 0.5) {
      ops = [genOp(rand, refValues, counter)]
      expected = 0
    } else {
      const n = 2 + Math.floor(rand() * 2)
      ops = []
      for (let i = 0; i < n; i++) ops.push(genOp(rand, refValues, counter * 10 + i))
      expected = refRevision
    }

    // JS reference (store pre-checks, then bridge transact).
    let ref
    if (expected !== 0 && expected !== refRevision) {
      ref = { ok: false, code: 'conflict' }
    } else if (expected === 0 && ops.length > 1) {
      ref = { ok: false, code: 'invalid' }
    } else {
      ref = jsTransact(refText, ops)
    }
    const refOk = ref.ok === true

    // Daemon shadow transact.
    const payload = JSON.stringify({ expectedRevision: expected, ops })
    let out
    try {
      out = execFileSync(bin, ['--json', '--shadow', 'settings', 'transact'], {
        input: payload, encoding: 'utf8', env, timeout: 30000,
      })
    } catch (e) {
      out = (e.stdout || '').toString()
      if (!out.trim() && e.stderr) {
        throw new Error(`seed ${seed} step ${step}: daemon failed: ${e.stderr}`)
      }
    }
    const reply = JSON.parse(out.trim().split('\n').pop())
    const wantRevision = refOk ? refRevision + 1 : refRevision
    const where = `seed ${seed} step ${step} ops=${JSON.stringify(ops)} expected=${expected}`
    if (reply.ok !== refOk) {
      throw new Error(`${where}: ok mismatch daemon=${reply.ok} (${reply.code || ''} ${reply.error || ''}) ref=${refOk} (${ref.code})`)
    }
    if (!refOk) {
      const daemonCode = reply.code || 'invalid'
      if (daemonCode !== ref.code) {
        throw new Error(`${where}: code mismatch daemon=${daemonCode} ref=${ref.code}`)
      }
      // Invalid replies carry no revision field (printReply shape);
      // conflict replies carry the current revision.
      if (typeof reply.revision === 'number' && reply.revision !== refRevision) {
        throw new Error(`${where}: revision mismatch on failure daemon=${reply.revision} ref=${refRevision}`)
      }
      continue
    }
    if (reply.revision !== wantRevision) {
      throw new Error(`${where}: revision mismatch daemon=${reply.revision} ref=${wantRevision}`)
    }
    refText = ref.composedText
    refEnv = ref.envText
    refValues = ref.values
    refRevision = wantRevision
  }

  const shadowSettings = path.join(env.VIBRANIUM_RUNTIME, 'pub-shadow/settings.json')
  const shadowEnv = path.join(env.VIBRANIUM_RUNTIME, 'pub-shadow/settings.env')
  const actualSettings = fs.readFileSync(shadowSettings, 'utf8')
  if (actualSettings !== refText) {
    throw new Error(`seed ${seed}: settings.json bytes diverge\n--- daemon ---\n${actualSettings}\n--- js ---\n${refText}`)
  }
  const actualEnv = fs.readFileSync(shadowEnv, 'utf8')
  if (actualEnv !== refEnv) {
    throw new Error(`seed ${seed}: settings.env bytes diverge\n--- daemon ---\n${actualEnv}\n--- js ---\n${refEnv}`)
  }
  if (sha256File(durableSettings) !== durableSha) {
    throw new Error(`seed ${seed}: durable settings.json moved under shadow mode`)
  }
  if (fs.existsSync(path.join(env.VIBRANIUM_RUNTIME, 'pub/manifest.json'))) {
    throw new Error(`seed ${seed}: shadow mode wrote the production pub/`)
  }
  return { steps, revision: refRevision }
}

const seeds = [1, 2, 3]
const stepsPerSeed = 90
let total = 0
for (const seed of seeds) {
  const r = runSeed(seed, stepsPerSeed)
  total += r.steps
  console.log(`seed ${seed}: ${r.steps} batches byte-identical (final revision ${r.revision})`)
}
console.log(`daemon-parity: ${total} batches across ${seeds.length} seeds, settings.json + settings.env byte-identical`)
