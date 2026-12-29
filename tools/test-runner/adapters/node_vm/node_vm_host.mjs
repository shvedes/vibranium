// Trusted host-side loader and restricted VM runner for the node-vm adapter.
//
// BOUNDARY (proposal-v5 §2.2): this is a convenience/reproducibility boundary,
// NOT a security sandbox. The host reads declared product module files and
// fixture files, then evaluates them in a vm context with no fs/process/
// child_process/require/dynamic import and no host-realm objects in the
// sandbox (Object.create(null), codeGeneration.strings=false). Product source
// bytes still enter the VM through compilation, so Function.prototype.toString
// can leak product source text; host-realm prototype escapes are possible if a
// host object is ever introduced into the context. The permanent
// source-coupling policy check + governance is the actual guarantee.
//
// Communication with the Python adapter wrapper is one JSON result document
// on stdout prefixed with VB_RESULT= (single line); no host functions are
// passed into the VM, and VM results are read back as plain JSON-safe values.

import fs from 'node:fs'
import path from 'node:path'
import vm from 'node:vm'

const CONFIG_ENV = 'VB_NODE_VM_CONFIG'
const RESULT_PREFIX = 'VB_RESULT='
const CASE_RE = /\b(?:case_|test)\s*\(\s*(['"`])([A-Za-z0-9][A-Za-z0-9._/-]*)\1\s*,/g
const TEST_API_SPECIFIER = 'vibranium:test-api'
const TEST_API_SOURCE = `
export const {
  suite, section, ok, no, eq, ne, is, match, notMatch, contains, notContains,
  throws, noThrow, approx, skip, note, blocked, deepEqual, show, fixtures,
  case_, test, group,
} = globalThis.__vbApi;
`

function fail(code, message) {
  process.stdout.write(RESULT_PREFIX + JSON.stringify({
    status: 'ERROR', reason: message, rows: [], cases: [], exit_code: code,
  }) + '\n')
  process.exit(code)
}

function readConfig() {
  const file = process.env[CONFIG_ENV]
  if (!file) fail(2, 'missing ' + CONFIG_ENV)
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'))
  } catch (e) {
    fail(2, 'invalid adapter config: ' + e.message)
  }
}

// Static case discovery: never evaluates test or product code.
export function discoverCases(source) {
  const cases = []
  const seen = new Set()
  for (const match of source.matchAll(CASE_RE)) {
    const id = match[2]
    if (!seen.has(id)) {
      seen.add(id)
      cases.push(id)
    }
  }
  return cases
}

// The VM-realm API bootstrap. All API functions are created inside the VM
// realm; the host passes only primitive strings (sources, fixture values).
const API_BOOTSTRAP = `
(function installApi(fixtureTexts) {
  const rows = []
  const cases = []
  let section_ = ''
  let failCount = 0
  let passCount = 0
  let skipCount = 0

  const esc = (v) => String(v).replace(/\\\\/g, '\\\\\\\\')
    .replace(/\\n/g, '\\\\n').replace(/\\r/g, '\\\\r').replace(/\\t/g, '\\\\t')
  const show = (v) => {
    if (typeof v === 'string') return v
    if (v === undefined) return 'undefined'
    try { return JSON.stringify(v, replacer) } catch { return String(v) }
  }
  const replacer = (_k, v) => {
    if (typeof v === 'bigint') return String(v) + 'n'
    if (typeof v === 'function') return '[fn ' + (v.name || 'anon') + ']'
    if (typeof v === 'undefined') return '[undefined]'
    if (v instanceof Map) return { __map: [...v.entries()] }
    if (v instanceof Set) return { __set: [...v.values()] }
    return v
  }
  const deepEqual = (a, b) => {
    if (a === b) return true
    if (typeof a === 'number' && typeof b === 'number')
      return Number.isNaN(a) && Number.isNaN(b)
    if (a === null || b === null || typeof a !== 'object' || typeof b !== 'object')
      return false
    if (Array.isArray(a) !== Array.isArray(b)) return false
    if (a instanceof Map || b instanceof Map) {
      if (!(a instanceof Map) || !(b instanceof Map) || a.size !== b.size) return false
      for (const [k, v] of a) if (!b.has(k) || !deepEqual(v, b.get(k))) return false
      return true
    }
    if (a instanceof Set || b instanceof Set) {
      if (!(a instanceof Set) || !(b instanceof Set) || a.size !== b.size) return false
      for (const v of a) if (!b.has(v)) return false
      return true
    }
    const ka = Object.keys(a), kb = Object.keys(b)
    if (ka.length !== kb.length) return false
    for (const k of ka)
      if (!Object.prototype.hasOwnProperty.call(b, k) || !deepEqual(a[k], b[k])) return false
    return true
  }
  const record = (status, label, detail = '') => {
    // Escaping and bounding are done by the single TSV writer in Python.
    rows.push({ status, section: section_, label: String(label), detail: String(detail) })
  }
  const ok = (label, detail = '') => {
    passCount++
    record('PASS', label, detail)
  }
  const no = (label, detail = '') => {
    failCount++
    record('FAIL', label, detail)
  }

  const api = {
    suite(label, desc = '') { section_ = '' },
    section(label) { section_ = String(label) },
    ok, no,
    eq(label, actual, expected) {
      if (deepEqual(actual, expected)) ok(label)
      else no(label, 'expect: ' + show(expected) + '\\ngot:    ' + show(actual))
    },
    ne(label, actual, unexpected) {
      if (!deepEqual(actual, unexpected)) ok(label)
      else no(label, 'must not be: ' + show(unexpected))
    },
    is(label, actual, predicate, description = 'predicate') {
      let r
      try { r = predicate(actual) }
      catch (e) { no(label, 'predicate threw: ' + (e && e.message)); return }
      if (r) ok(label)
      else no(label, 'predicate (' + description + ') rejected: ' + show(actual))
    },
    match(label, actual, regex) {
      const s = typeof actual === 'string' ? actual : show(actual)
      if (regex.test(s)) ok(label)
      else no(label, 'must match ' + String(regex) + '\\ngot: ' + s)
    },
    notMatch(label, actual, regex) {
      const s = typeof actual === 'string' ? actual : show(actual)
      if (!regex.test(s)) ok(label)
      else no(label, 'must not match ' + String(regex) + '\\ngot: ' + s)
    },
    contains(label, haystack, needle) {
      const s = typeof haystack === 'string' ? haystack : show(haystack)
      if (s.includes(String(needle))) ok(label)
      else no(label, 'must contain: ' + show(needle) + '\\ngot:           ' + s)
    },
    notContains(label, haystack, needle) {
      const s = typeof haystack === 'string' ? haystack : show(haystack)
      if (!s.includes(String(needle))) ok(label)
      else no(label, 'must not contain: ' + show(needle) + '\\ngot:              ' + s)
    },
    throws(label, fn, pattern) {
      let err = null
      try { fn() } catch (e) { err = e }
      if (!err) { no(label, 'expected a throw, call returned normally'); return }
      if (pattern && !pattern.test(String(err.message))) {
        no(label, 'message must match ' + String(pattern) + '\\ngot: ' + err.message)
        return
      }
      ok(label)
    },
    noThrow(label, fn) {
      try { const v = fn(); ok(label, typeof v === 'string' ? v : '') }
      catch (e) { no(label, 'threw: ' + (e && e.message)) }
    },
    approx(label, actual, expected, epsilon = 1e-9) {
      if (typeof actual === 'number' && Number.isFinite(actual) &&
          Math.abs(actual - expected) <= epsilon) ok(label)
      else no(label, 'expect ~' + expected + ' (+-' + epsilon + '), got ' + show(actual))
    },
    skip(label, reason = 'no reason given') {
      skipCount++
      record('SKIP', label, reason)
    },
    note(label) { record('NOTE', label, '') },
    blocked(reason) {
      record('BLOCKED', 'blocked', reason)
      throw new Error('VB_BLOCKED: ' + reason)
    },
    deepEqual, show,
    // Capability-based fixture API: only pre-loaded fixture strings by name,
    // never paths, file handles or host objects.
    fixtures: Object.freeze({
      names: () => Object.keys(fixtureTexts).sort(),
      has: (name) => Object.prototype.hasOwnProperty.call(fixtureTexts, name),
      get: (name) => {
        if (!Object.prototype.hasOwnProperty.call(fixtureTexts, name))
          throw new Error('unknown fixture: ' + name)
        return fixtureTexts[name]
      },
      json: (name) => JSON.parse(api.fixtures.get(name)),
    }),
    // Stable case registration; case ids must be unique.
    case_(id, fn) {
      const cid = String(id)
      if (cases.includes(cid)) throw new Error('duplicate case id: ' + cid)
      cases.push(cid)
      const outer = section_
      section_ = outer ? outer + ' / ' + cid : cid
      try { fn() }
      catch (e) {
        if (String(e && e.message || '').startsWith('VB_BLOCKED:')) throw e
        no(cid + ' (threw)', (e && e.stack) || String(e))
      }
      finally { section_ = outer }
    },
  }
  api.case = api.case_
  api.test = api.case_
  api.group = api.case_
  globalThis.__vbApi = api
  return { api, rows, cases, counts: () => ({ pass: passCount, fail: failCount, skip: skipCount }) }
})
`

async function main() {
  const config = readConfig()
  if (config.listOnly) {
    try {
      const src = fs.readFileSync(config.testFile, 'utf8')
      process.stdout.write(RESULT_PREFIX + JSON.stringify({
        status: 'OK', cases: discoverCases(src), rows: [], counts: {},
      }) + '\n')
    } catch (e) {
      fail(2, 'cannot read test file: ' + e.message)
    }
    return
  }

  const sandbox = Object.create(null)
  const context = vm.createContext(sandbox, {
    codeGeneration: { strings: Boolean(config.allowStringCodegen), wasm: false },
  })
  // Install the API entirely inside the VM realm using VM intrinsics only.
  const bootstrap = new vm.Script(
    `globalThis.__vb = (${API_BOOTSTRAP})(${JSON.stringify(config.fixtures || {})});`,
    { filename: 'node-vm:bootstrap' },
  )
  try {
    bootstrap.runInContext(context)
  } catch (e) {
    fail(2, 'API bootstrap failed: ' + e.message)
  }

  const moduleMap = new Map(Object.entries(config.productModules || {}))
  const cache = new Map()
  const blockedImport = (specifier) =>
    new Error('disallowed module import in restricted vm: ' + specifier)

  // Trusted loader: the host reads declared product files; the linker never
  // consults node_modules, node: builtins or the filesystem at test runtime.
  function loadModule(specifier, identifier) {
    const file = moduleMap.get(specifier)
    if (!file) throw blockedImport(specifier)
    if (cache.has(specifier)) return cache.get(specifier)
    let source
    try {
      source = fs.readFileSync(file, 'utf8')
    } catch (e) {
      throw new Error('trusted loader failed for ' + specifier + ': ' + e.message)
    }
    const mod = new vm.SourceTextModule(source, {
      identifier: file,
      context,
      // No host-realm objects in import.meta.
      initializeImportMeta(meta) {
        meta.url = 'node-vm:' + specifier
      },
      importModuleDynamically: () => {
        throw new Error('dynamic import is disabled in the restricted vm')
      },
    })
    cache.set(specifier, mod)
    return mod
  }

  const linker = async (specifier, _referencingModule) => {
    if (specifier === TEST_API_SPECIFIER) {
      if (!cache.has(specifier)) {
        cache.set(specifier, new vm.SourceTextModule(TEST_API_SOURCE, {
          identifier: 'node-vm:test-api', context,
          importModuleDynamically: () => { throw new Error('dynamic import disabled') },
        }))
      }
      return cache.get(specifier)
    }
    return loadModule(specifier, _referencingModule.identifier)
  }

  let testMod
  try {
    const testSrc = fs.readFileSync(config.testFile, 'utf8')
    testMod = new vm.SourceTextModule(testSrc, {
      identifier: config.testFile,
      context,
      initializeImportMeta(meta) { meta.url = 'node-vm:test' },
      importModuleDynamically: () => {
        throw new Error('dynamic import is disabled in the restricted vm')
      },
    })
    await testMod.link(linker)
    await testMod.evaluate()
  } catch (e) {
    const status = String(e && e.message || '').startsWith('VB_BLOCKED:') ? 'BLOCK' : 'ERROR'
    const reason = String(e && e.message || e)
    sandbox.__vb.rows.push({ status: status === 'BLOCK' ? 'BLOCKED' : 'FAIL',
                             section: '', label: 'test evaluation', detail: reason })
    process.stdout.write(RESULT_PREFIX + JSON.stringify({
      status, reason, exit_code: status === 'BLOCK' ? 77 : 2,
      rows: sandbox.__vb.rows, cases: sandbox.__vb.cases,
      counts: sandbox.__vb.counts(),
    }) + '\n')
    return
  }

  const payload = {
    status: sandbox.__vb.counts().fail > 0 ? 'FAIL' : 'OK',
    rows: sandbox.__vb.rows,
    cases: sandbox.__vb.cases,
    counts: sandbox.__vb.counts(),
  }
  process.stdout.write(RESULT_PREFIX + JSON.stringify(payload) + '\n')
}

main().catch((e) => fail(2, 'adapter host error: ' + (e && e.stack || e)))
