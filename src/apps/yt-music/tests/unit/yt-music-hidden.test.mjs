#!/usr/bin/env node

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const Hidden = loadLib(path.join(SHELL_DIR,
  '../src/apps/yt-music/qml/YtMusic/YtMusicHidden.js'))

suite('yt-music-hidden', 'YT Music hidden-items overlay and applied-write marks')

section('keys')
eq('empty items have no key', Hidden.hiddenKeyFor(null), '')
eq('plain items key by kind and id',
  Hidden.hiddenKeyFor({ kind: 'album', id: 'MPRE123' }), 'album:MPRE123')
eq('items without an id have no key', Hidden.hiddenKeyFor({ title: 'X' }), '')
eq('playlist rows key by setVideoId first',
  Hidden.hiddenKeyFor({ kind: 'track', id: 'vid', setVideoId: 'set1' }), 'set:set1')
eq('tracks default to the track kind',
  Hidden.hiddenKeyFor({ id: 'vid' }), 'track:vid')

section('hide and unhide')
const empty = Hidden.emptyState()
eq('a fresh state has nothing hidden', Hidden.hasHidden(empty), false)
const one = Hidden.hideKey(empty, 'set:set1')
eq('hiding a key changes the state', one.changed, true)
eq('the original state is untouched', Hidden.hasHidden(empty), false)
eq('the keyed item is hidden',
  Hidden.isItemHidden(one.state, { id: 'v1', setVideoId: 'set1' }), true)
eq('another item in the same playlist is untouched',
  Hidden.isItemHidden(one.state, { id: 'v2', setVideoId: 'set2' }), false)
const again = Hidden.hideKey(one.state, 'set:set1')
eq('hiding the same key again is a no-op', again.changed, false)
eq('empty keys are ignored', Hidden.hideKey(one.state, '').changed, false)
eq('history rows hide by feedbackToken',
  Hidden.isItemHidden(Hidden.hideKey(empty, 'hist:tok').state,
    { id: 'v1', feedbackToken: 'tok' }), true)
const removed = Hidden.unhideKey(one.state, 'set:set1')
eq('unhiding removes the key', removed.changed, true)
eq('hasHidden goes back to false', Hidden.hasHidden(removed.state), false)
eq('unhiding an absent key is a no-op',
  Hidden.unhideKey(removed.state, 'set:set1').changed, false)

section('artist hides')
const byId = Hidden.hideArtist(empty, 'UC1', 'Artist')
eq('a hidden artist id hides artist items',
  Hidden.isItemHidden(byId, { kind: 'artist', id: 'UC1' }), true)
eq('a hidden artist id hides credited tracks',
  Hidden.isItemHidden(byId,
    { kind: 'track', id: 'v1', artists: [{ name: 'Other' }, { name: 'Artist', id: 'UC1' }] }), true)
eq('a hidden artist id hides by artistId',
  Hidden.isItemHidden(byId, { kind: 'track', id: 'v1', artistId: 'UC1' }), true)
eq('the id rule does not also record a name rule',
  Hidden.isItemHidden(byId, { kind: 'track', id: 'v2', artist: 'Artist' }), false)
eq('hiding the same artist twice keeps identity',
  Hidden.hideArtist(byId, 'UC1', 'Artist') === byId, true)
const unhidden = Hidden.unhideArtist(byId, 'UC1', 'Artist')
eq('unhiding the artist clears its id', Hidden.hasHidden(unhidden), false)
eq('unhiding an absent artist keeps identity',
  Hidden.unhideArtist(unhidden, 'UC1', 'Artist') === unhidden, true)
const byName = Hidden.hideArtist(empty, '', 'Only Name')
eq('name-only hides match non-artist rows',
  Hidden.isItemHidden(byName, { kind: 'track', id: 'v1', artist: 'Only Name' }), true)
eq('name-only hides do not hide artist items',
  Hidden.isItemHidden(byName, { kind: 'artist', id: 'X', title: 'Only Name' }), false)
eq('unhiding by name clears the name rule',
  Hidden.hasHidden(Hidden.unhideArtist(byName, '', 'Only Name')), false)
eq('a non-object item is never hidden', Hidden.isItemHidden(byId, undefined), false)

section('list projections')
const a = { id: 'a' }
const b = { id: 'b', setVideoId: 's1' }
const c = { id: 'c' }
const items = [a, b, c]
eq('non-arrays collapse to empty', Hidden.visibleItems(empty, null), [])
eq('with nothing hidden the input array is reused',
  Hidden.visibleItems(empty, items) === items, true)
const state = Hidden.hideKey(empty, 'set:s1').state
eq('visibleItems filters hidden rows in order',
  Hidden.visibleItems(state, items), [a, c])
eq('allItemsHidden is false for a partial hide',
  Hidden.allItemsHidden(state, items), false)
eq('allItemsHidden is true when every row is hidden',
  Hidden.allItemsHidden(Hidden.hideKey(Hidden.hideKey(state, 'track:a').state,
    'track:c').state, items), true)
eq('empty lists are not all hidden', Hidden.allItemsHidden(state, []), false)

section('applied-write marks')
eq('playlist scopes carry the VL prefix',
  Hidden.playlistScopes('PL1'), ['playlist:VLPL1', 'library:playlists'])
const marked = Hidden.markApplied([], 'playlistEdit', ['playlist:VL1', 'library:playlists'])
const mark = marked.mark
eq('applied bookkeeping is separate from the hidden state',
  'applied' in empty, false)
eq('marks cap at eight entries',
  (function() {
    let s = []
    for (let i = 0; i < 12; i++) s = Hidden.markApplied(s, 'op' + i, ['s']).marks
    return s.length
  })(), 8)
const consumed = Hidden.consumeApplied(marked.marks, 'playlistEdit',
  ['library:playlists', 'playlist:VL1'])
eq('a matching command and scopes consume the mark', consumed.consumed, true)
eq('consuming removes only that mark', consumed.marks, [])
eq('different scopes do not consume',
  Hidden.consumeApplied(marked.marks, 'playlistEdit', ['history']).consumed, false)
eq('different commands do not consume',
  Hidden.consumeApplied(marked.marks, 'historyRemove', mark.scopes).consumed, false)
eq('clearing a mark removes it by identity',
  Hidden.clearApplied(marked.marks, mark), [])
eq('clearing null is a no-op', Hidden.clearApplied(marked.marks, null), marked.marks)

finish()
