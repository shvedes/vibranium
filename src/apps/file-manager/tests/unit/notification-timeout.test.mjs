#!/usr/bin/env node
// Suite: src/apps/file-manager/qml/FileManager/NotificationTimeout.js - how long a
// File Manager notification earns from the text it asks the user to read.
//
// The policy is pure so it is drivable here without a window: every case is
// the arithmetic behind the dwell, not an animation. The cases that matter are
// the bounds (a one-word confirmation must not vanish), markup invisibility,
// multiline weight, importance, and the hard ceiling that keeps a very long
// summary from holding the corner forever.

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import {
  suite, section, group, eq, is, finish, SHELL_DIR,
} from '../../../../../tests/shell/lib/assert.mjs'

const NT = loadLib(path.join(SHELL_DIR, '../src/apps/file-manager/qml/FileManager/NotificationTimeout.js'))

suite('file-manager-notifications', 'NotificationTimeout - content earns reading time within bounds')

section('plainText - measure what the user reads')
group('markup and entities are not content', () => {
  eq('tags are stripped', NT.plainText('<b>Copied</b> 2 files'), 'Copied 2 files')
  eq('a line break tag is a line', NT.plainText('one<br/>two'), 'one\ntwo')
  eq('entities are decoded', NT.plainText('A &amp; B &lt; C'), 'A & B < C')
  eq('nbsp is a space', NT.plainText('a&nbsp;b'), 'a b')
  eq('null is empty', NT.plainText(null), '')
  eq('undefined is empty', NT.plainText(undefined), '')
  eq('numbers are read', NT.plainText(12), '12')
})

group('invisible whitespace is collapsed', () => {
  eq('runs of spaces', NT.plainText('a   b'), 'a b')
  eq('leading and trailing space', NT.plainText('  a b  '), 'a b')
  eq('tabs are spaces', NT.plainText('a\tb'), 'a b')
})

section('readingMs - baseline and content allowance')
group('empty content is the floor', () => {
  eq('null content', NT.readingMs(null), NT.MIN_MS)
  eq('an empty title', NT.readingMs({ title: '' }), NT.MIN_MS)
  eq('only markup', NT.readingMs({ title: '<b></b>' }), NT.MIN_MS)
})

group('a short confirmation is still readable', () => {
  is('one word stays near the floor', NT.readingMs({ title: 'Copied' }),
    (ms) => ms >= NT.MIN_MS && ms < NT.MIN_MS + 500, 'floor plus one word')
  is('a short line is at least the floor',
    NT.readingMs({ title: 'Copied 2 files' }), (ms) => ms >= NT.MIN_MS, 'floor')
})

group('more content earns more time', () => {
  const short = NT.readingMs({ title: 'Copied 2 files' })
  const long = NT.readingMs({
    title: 'Copied 2 files',
    lines: ['2 files copied to /home/user/Documents/Projects/Vibranium', '4.2 seconds'],
  })
  eq('a detailed summary outlives a short one', long > short, true)
  eq('and both are bounded', long <= NT.MAX_MS, true)
})

group('lines are content even when the word count is equal', () => {
  const one = NT.readingMs({ title: 'one two three four five' })
  const five = NT.readingMs({ title: 'one', lines: ['two', 'three', 'four', 'five'] })
  eq('five lines outlast one', five > one, true)
})

group('markup does not earn time', () => {
  eq('plain and marked-up text dwell the same',
    NT.readingMs({ title: 'Copied 2 files' }),
    NT.readingMs({ title: '<b>Copied</b> <font color="red">2 files</font>' }))
})

section('importance and interaction')
group('important text is weighted', () => {
  const body = { title: 'Permission denied', lines: ['Could not write to /etc'] }
  const normal = NT.readingMs({ ...body, importance: 'normal' })
  const warning = NT.readingMs({ ...body, importance: 'warning' })
  const error = NT.readingMs({ ...body, importance: 'error' })
  const cancelled = NT.readingMs({ ...body, importance: 'cancelled' })
  eq('a warning outlasts a normal notice', warning > normal, true)
  eq('an error outlasts a warning', error > warning, true)
  eq('a cancellation is slightly longer', cancelled > normal, true)
})

group('interactive content gets a small allowance', () => {
  const body = { title: 'Replace "report.pdf"?' }
  eq('an action adds time', NT.readingMs({ ...body, interactive: true })
    > NT.readingMs(body), true)
})

section('bounds and determinism')
group('the ceiling applies to a long description', () => {
  const huge = 'word '.repeat(20000)
  eq('a very long notice is capped', NT.readingMs({ title: huge }), NT.MAX_MS)
})

group('the same content always answers the same duration', () => {
  const body = { title: 'Archive created', lines: ['2 files', '1.2 MB'] }
  eq('first read', NT.readingMs(body), NT.readingMs(body))
})

finish()
