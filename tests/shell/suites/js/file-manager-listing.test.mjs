#!/usr/bin/env node

import path from 'node:path'
import { loadLib } from '../../lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../lib/assert.mjs'

const Listing = loadLib(path.join(SHELL_DIR, '../src/apps/file-manager/qml/FileManager/FileManagerListing.js'))
const rows = (...paths) => paths.map(path => ({ path }))
const insert = (index, count) => ({ kind: 'insert', index, count })
const remove = (index, count) => ({ kind: 'remove', index, count })
const move = (index, to) => ({ kind: 'move', index, to })

suite('file-manager-listing', 'File Manager listing identities and projection helpers')

section('tab listing budget')
const oldTab = { id: 'old', selectedKeys: ['key'], listingUse: 1, listing: { entries: [1, 2] } }
const newTab = { id: 'new', listingUse: 2, listing: { entries: [1, 2] } }
const largeTab = { id: 'large', listingUse: 3, listing: { entries: [1, 2, 3, 4] } }
const limited = Listing.trimTabListings([oldTab, newTab, largeTab], 3)
eq('oversized listings and oldest snapshots drop first', limited.map(tab => tab.listing),
  [null, newTab.listing, null])
eq('eviction keeps selection state and leaves the prior snapshot intact',
  [limited[0].selectedKeys, oldTab.listing.entries], [['key'], [1, 2]])

section('structural ListModel edits')
eq('unchanged row identities need no edits',
  Listing.pathModelEdits(rows('a', 'b'), rows('a', 'b')), [])
eq('initial load inserts one run',
  Listing.pathModelEdits([], rows('a', 'b')), [insert(0, 2)])
eq('clearing removes one run',
  Listing.pathModelEdits(rows('a', 'b'), []), [remove(0, 2)])
eq('interleaved sorted inserts preserve every old row',
  Listing.pathModelEdits(rows('c', 'e', 'f'), rows('a', 'b', 'c', 'd', 'e', 'f', 'g')),
  [insert(0, 2), insert(3, 1), insert(6, 1)])
eq('reverse diff removes runs at their live positions',
  Listing.pathModelEdits(rows('a', 'b', 'c', 'd', 'e', 'f', 'g'), rows('c', 'e', 'f')),
  [remove(0, 2), remove(1, 1), remove(3, 1)])
eq('replacement falls back to replacing the changed middle',
  Listing.pathModelEdits(rows('a', 'b', 'c'), rows('a', 'd', 'e', 'c')),
  [remove(1, 1), insert(1, 2)])
eq('a refreshed page keeps shared rows between an insertion and eviction',
  Listing.pathModelEdits(rows('a', 'c', 'd', 'e'), rows('a', 'b', 'c', 'd')),
  [remove(3, 1), insert(1, 1)])
eq('mixed additions and removals preserve a common prefix and suffix',
  Listing.pathModelEdits(rows('a', 'b', 'd', 'e', 'g'), rows('a', 'c', 'd', 'f', 'g')),
  [remove(1, 1), remove(2, 1), insert(1, 1), insert(3, 1)])
eq('survivors that change relative order fall back to replacing the changed middle',
  Listing.pathModelEdits(rows('a', 'b', 'c', 'd', 'z'), rows('a', 'c', 'b', 'e', 'z')),
  [remove(1, 3), insert(1, 3)])
const staged = { path: 'pending:/staged', pending: true }
eq('a staged output moves forward in place',
  Listing.pathModelEdits([staged, ...rows('a', 'b')], [...rows('a', 'b'), staged]),
  [move(0, 2)])
eq('a staged output moves backward in place',
  Listing.pathModelEdits([...rows('a', 'b'), staged], [staged, ...rows('a', 'b')]),
  [move(2, 0)])
const a = { path: '/bad\uFFFD', pathKey: 'key-a' }
const b = { path: a.path, pathKey: 'key-b' }
eq('a distinct raw identity with the same display path inserts structurally',
  Listing.pathModelEdits([b], [a, b]), [insert(0, 1)])
eq('a display collision never picks one key',
  Listing.keysForPaths([a.path], [a, b]), [a.path])
eq('one raw identity resolves from a display path',
  Listing.keysForPaths([a.path, '/virtual'], [a, a]), ['key-a', '/virtual'])
eq('explicit keys take precedence over path keys',
  Listing.rowIdentity({ ...a, key: 'explicit' }), 'explicit')

const indexed = [a, b, { path: '/ordinary' }]
const index = Listing.indexRows(indexed)
eq('path fallback excludes display collisions', index.byPath[a.path], -1)
eq('path fallback finds a unique display path', index.byPath['/ordinary'], 2)
eq('selected rows retain listing order and ignore missing or repeated keys',
  Listing.rowsForKeys(['key-b', 'missing', 'key-a', 'key-b'], indexed, index.byKey), [a, b])
eq('already ordered selections retain their order',
  Listing.rowsForKeys(['key-a', 'key-b', '/ordinary'], indexed, index.byKey), indexed)

section('location and highlight presentation')
eq('remote paths remain URIs',
  Listing.normalizeLocation(' sftp://host/a%20b ', '/tmp'), 'sftp://host/a%20b')
eq('a local file URI decodes path segments and drops its query',
  Listing.normalizeLocation('file://localhost/tmp/a%20b?x=1', '/'), '/tmp/a b')
eq('a file URI for another host does not resolve as a local URI',
  Listing.pathFromFileUri('file://server/tmp/test'), '')
eq('remote parent keeps the authority',
  Listing.parentLocation('sftp://alice@host/a/'), 'sftp://alice@host')
eq('crumbs keep remote path bytes and use the device label',
  Listing.buildCrumbs('mtp://[usb:001,042]/My%20Files', false, '', '/home/user', 'Phone'), [
    { label: 'Phone', path: 'mtp://[usb:001,042]', ellipsis: false },
    { label: 'My Files', path: 'mtp://[usb:001,042]/My%20Files', ellipsis: false }
  ])
eq('the containing directory highlights and escapes the matched text',
  Listing.searchPathHtml('/tmp/<Query>/file.txt', '<query>', 'yellow'),
  '/tmp/<span style="background-color: yellow">&lt;Query&gt;</span>')

finish()
