#!/usr/bin/env node

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const Diagnostics = loadLib(path.join(SHELL_DIR,
  '../src/apps/file-manager/qml/FileManager/FileManagerDiagnostics.js'))

suite('file-manager-diagnostics', 'File Manager diagnostics summary and report')

section('summary labels')
eq('every summary state maps to its display label', [
  Diagnostics.summaryLabel('healthy'),
  Diagnostics.summaryLabel('partial'),
  Diagnostics.summaryLabel('degraded'),
  Diagnostics.summaryLabel('missing'),
  Diagnostics.summaryLabel('')
], ['Operational', 'Partially operational', 'Degraded', 'Unknown', 'Unknown'])

section('count rows and segments')
eq('zero counts are omitted and rows stay in severity order',
  Diagnostics.countRows({ counts: { blocked: 1, healthy: 3, missing: 2, degraded: 0 } }),
  [{ state: 'healthy', count: 3 }, { state: 'missing', count: 2 }, { state: 'blocked', count: 1 }])
eq('a heading without summary fields has no rows',
  [Diagnostics.countRows(null), Diagnostics.countRows({})], [[], []])
eq('segments need a positive total',
  [Diagnostics.segments({ total: 0, counts: { healthy: 2 } }),
    Diagnostics.segments({ total: 2, counts: { healthy: 2 } })],
  [[], [{ state: 'healthy', count: 2 }]])

section('plain text report')
eq('an empty report still has the heading and zero checks',
  Diagnostics.report({}, [], []),
  'Diagnostics\n\nUnknown · 0 checks\n')
eq('a report uses the summary total and count line',
  Diagnostics.report({ state: 'partial', total: 5, counts: { healthy: 4, degraded: 1 } }, [], []),
  'Diagnostics\n\nPartially operational · 5 checks\n4 healthy   1 degraded\n')
eq('without a summary total the daemon count is the fallback',
  Diagnostics.report({ state: 'healthy' }, [{ name: 'a' }, { name: 'b' }], []),
  'Diagnostics\n\nOperational · 2 checks\n')
eq('checks render every field with its lines',
  Diagnostics.report({ state: 'degraded', total: 1 }, [], [{
    title: 'Multimedia',
    checks: [{
      id: 'libvips',
      version: '1.2',
      description: 'Image engine',
      state: 'degraded',
      message: 'Slow start',
      details: ['detail one', 'detail two'],
      impact: 'Thumbnails lag',
      resolution: 'Install the newer package'
    }]
  }]),
  'Diagnostics\n\nDegraded · 1 checks\n\nMULTIMEDIA\n'
    + 'libvips 1.2 · Image engine — degraded\n'
    + '  Slow start\n  detail one\n  detail two\n'
    + '  Impact: Thumbnails lag\n  Resolution: Install the newer package\n')
eq('a check name is the fallback identity and spacing depends on the version',
  Diagnostics.report({}, [], [{
    title: 'Core',
    checks: [
      { name: 'legacy', description: 'Old row', state: 'healthy' },
      { id: 'empty', state: 'missing' }
    ]
  }]),
  'Diagnostics\n\nUnknown · 0 checks\n\nCORE\n'
    + 'legacy  Old row — healthy\n'
    + 'empty — missing\n')

finish()
