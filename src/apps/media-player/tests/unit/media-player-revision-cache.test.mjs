#!/usr/bin/env node
import { fileURLToPath } from 'node:url'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish } from '../../../../../tests/shell/lib/assert.mjs'

const cache = loadLib(fileURLToPath(
  new URL('../../qml/MediaPlayer/lib/RevisionCache.js', import.meta.url)))

suite('media-player-revision-cache', 'bounded thumbnail revision tokens')

section('versioning and invalidation')
const a = 'file:///pictures/a.jpg'
const b = 'file:///pictures/b.png'
eq('an empty source stays empty', cache.versioned('', a, null), '')
eq('no revisions leaves the source unchanged', cache.versioned(a, a, null), a)

const first = cache.invalidate(null, a, '1-t0')
eq('a save versions only its own url', cache.versioned(a, a, first), a + '?vb-thumbnail=1-t0')
eq('other files keep their original source', cache.versioned(b, b, first), b)

const second = cache.invalidate(first, a, '2-t1')
eq('a later save replaces the token without mutating the old map',
  cache.versioned(a, a, second), a + '?vb-thumbnail=2-t1')
eq('the old published map is unchanged', cache.versioned(a, a, first),
  a + '?vb-thumbnail=1-t0')

section('bounded history')
let map = null
for (let i = 0; i < 80; i++) map = cache.invalidate(map, 'file:///pictures/' + i + '.jpg', 'r' + i)
eq('the cache keeps at most 64 entries', Object.keys(map).length, 64)
eq('the oldest revision is evicted', cache.versioned('file:///pictures/0.jpg',
  'file:///pictures/0.jpg', map), 'file:///pictures/0.jpg')
eq('the newest revision survives', cache.versioned('file:///pictures/79.jpg',
  'file:///pictures/79.jpg', map), 'file:///pictures/79.jpg?vb-thumbnail=r79')

finish()
