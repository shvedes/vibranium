#!/usr/bin/env node
import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const Listing = loadLib(path.join(SHELL_DIR,
  '../src/tools/file-picker-portal/qml/PickerListingLogic.js'))

suite('picker-listing-logic', 'portal picker listing projection and model diff rules')

const rows = paths => paths.map(p => ({ path: p }))
const current = paths => i => paths[i] ?? ''

section('model diff boundaries')
const base = ['/a', '/b', '/c']
eq('an unchanged list inserts and removes nothing',
  Listing.modelDiff(3, current(base), rows(base), 0),
  { prefix: 3, suffix: 0, removeCount: 0, insertCount: 0, roleStart: 0 })
eq('a removed middle row is removed by path',
  Listing.modelDiff(3, current(base), rows(['/a', '/c']), 0),
  { prefix: 1, suffix: 1, removeCount: 1, insertCount: 0, roleStart: 0 })
eq('an inserted middle row is inserted at the boundary',
  Listing.modelDiff(3, current(base), rows(['/a', '/x', '/b', '/c']), 0),
  { prefix: 1, suffix: 2, removeCount: 0, insertCount: 1, roleStart: 0 })
eq('a mismatched hint falls back to the full boundary scan',
  Listing.modelDiff(3, current(base), rows(['/a', '/x', '/c']), 2),
  { prefix: 1, suffix: 1, removeCount: 1, insertCount: 1, roleStart: 1 })

section('append hint avoids materializing the model')
const big = []
for (let i = 0; i < 1000; i++) big.push('/p' + i)
const appended = rows(big.concat(['/p1000', '/p1001']))
let pathReads = 0
const appendDiff = Listing.modelDiff(big.length, i => {
  pathReads++
  return big[i] ?? ''
}, appended, big.length)
eq('the append starts at the previous projected count',
  appendDiff.prefix, 1000)
eq('only the new tail is inserted', appendDiff.insertCount, 2)
eq('the append removes nothing', appendDiff.removeCount, 0)
eq('the append only reads the hint boundary', pathReads, 1)
eq('role updates start at the append boundary', appendDiff.roleStart, 1000)

finish()
