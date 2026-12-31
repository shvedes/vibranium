#!/usr/bin/env node

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const Browse = loadLib(path.join(SHELL_DIR,
  '../src/apps/yt-music/qml/YtMusic/YtMusicBrowse.js'))

suite('yt-music-browse', 'YT Music browse and search data helpers')

section('search types and URIs')
eq('all eight search types are declared',
  Browse.SEARCH_TYPES.map(e => e.t),
  ['all', 'songs', 'videos', 'artists', 'albums', 'playlists', 'podcasts', 'episodes'])
eq('a known type stays unchanged', Browse.normalizeSearchType('albums'), 'albums')
eq('an unknown type falls back to songs', Browse.normalizeSearchType('bogus'), 'songs')
eq('an unset type falls back to songs', Browse.normalizeSearchType(undefined), 'songs')
eq('a known type has a label', Browse.searchTypeLabel('podcasts'), 'Podcasts')
eq('an unknown type has no label', Browse.searchTypeLabel('bogus'), '')
eq('ytmusic URIs are detected', Browse.looksLikeMusicUri('ytmusic:search?q=x'), true)
eq('music.youtube.com URLs are detected',
  Browse.looksLikeMusicUri('https://music.youtube.com/watch?v=abc'), true)
eq('plain queries are not URIs', Browse.looksLikeMusicUri('never gonna give you up'), false)

section('browse arguments')
eq('search args normalize the type and use the search replaceKey',
  Browse.browseArgs('search', '', 'query', '', 'bogus'),
  { kind: 'search', replaceKey: 'search', query: 'query', searchType: 'songs' })
eq('home args carry mood params when added by caller',
  Browse.browseArgs('home', '', '', 'cont'),
  { kind: 'home', replaceKey: 'home', continuation: 'cont' })
eq('library args include sub and its replaceKey',
  Browse.browseArgs('library', '', '', '', '', 'albums'),
  { kind: 'library', replaceKey: 'library-albums', sub: 'albums' })
eq('detail args default to the detail replaceKey',
  Browse.browseArgs('artist', 'UC1'),
  { kind: 'artist', replaceKey: 'detail', browseId: 'UC1' })
eq('page and track args share the page replaceKey',
  [Browse.browseArgs('page', 'FEmusic_explore').replaceKey,
    Browse.browseArgs('track', 'vid').replaceKey], ['page', 'page'])
eq('radio and history args get their own replaceKeys',
  [Browse.browseArgs('radio', 'RD1').replaceKey,
    Browse.browseArgs('history').replaceKey], ['radio', 'history'])
eq('empty optional fields are omitted',
  Browse.browseArgs('album', '', '', ''), { kind: 'album', replaceKey: 'detail' })

section('section transforms')
const sections = [
  { title: 'Songs', items: [{ kind: 'track', id: 'a' }, { kind: 'track', id: 'b' }] },
  { title: 'Albums', items: [{ kind: 'album', id: 'm1' }] }
]
eq('sections extracts arrays only',
  Browse.sections({ sections }), sections)
eq('sections defaults to empty', Browse.sections(null), [])
eq('flatten keeps item order',
  Browse.flatten(sections).map(i => i.id), ['a', 'b', 'm1'])
eq('flattenKind filters by kind',
  Browse.flattenKind(sections, 'track').map(i => i.id), ['a', 'b'])
eq('itemKey falls back to title',
  Browse.itemKey({ title: 'Untitled' }), 'track:Untitled')
eq('dedupeAppend keeps the first occurrence',
  Browse.dedupeAppend([{ id: 'a' }], [{ id: 'a' }, { id: 'b' }]).map(i => i.id),
  ['a', 'b'])
eq('dedupeAppend does not mutate its input', sections[0].items.length, 2)
eq('trimFront drops the oldest items',
  Browse.trimFront([1, 2, 3, 4], 2), [3, 4])
eq('trimSections preserves section identity under the cap',
  Browse.trimSections(sections, 10), sections)
eq('trimSections drops whole sections then trims the boundary',
  Browse.trimSections(sections, 1),
  [{ title: 'Albums', items: [{ kind: 'album', id: 'm1' }] }])
eq('trimSections does not mutate section objects',
  sections[0].items.length, 2)

section('recent searches')
eq('legacy strings normalize to all',
  Browse.recentEntry('  hello  '), { q: 'hello', t: 'all' })
eq('blank strings are discarded', Browse.recentEntry('   '), null)
eq('objects normalize their type',
  Browse.recentEntry({ q: '  hi ', t: 'albums' }), { q: 'hi', t: 'albums' })
eq('invalid entries are discarded', Browse.recentEntry(42), null)
const recents = [
  { q: 'one', t: 'songs' }, { q: 'two', t: 'all' }, { q: 'three', t: 'songs' }
]
eq('recentSections groups in chip order',
  Browse.recentSections(recents).map(s => s.type), ['songs', 'all'])
eq('recentSectionsFor with all keeps every section',
  Browse.recentSectionsFor(Browse.recentSections(recents), 'all').length, 2)
eq('recentSectionsFor filters to one chip',
  Browse.recentSectionsFor(Browse.recentSections(recents), 'songs').map(s => s.type),
  ['songs'])
eq('recordRecent dedupes case-insensitively by query and type',
  Browse.recordRecent(recents, ' ONE ', 'songs'),
  [{ q: 'ONE', t: 'songs' }, { q: 'two', t: 'all' }, { q: 'three', t: 'songs' }])
eq('recordRecent caps at 24 entries',
  Browse.recordRecent(Array.from({ length: 30 }, (_, i) => ({ q: 'q' + i, t: 'songs' })),
    'new', 'songs').length, 24)
eq('removeRecent drops only the matching query and type',
  Browse.removeRecent(recents, { q: 'one', t: 'songs' }),
  [{ q: 'two', t: 'all' }, { q: 'three', t: 'songs' }])
eq('a legacy string remove targets the all type only',
  Browse.removeRecent(recents, 'one'), recents)
eq('clearRecent with all empties the list', Browse.clearRecent(recents, 'all'), [])
eq('clearRecent with a type keeps other types',
  Browse.clearRecent(recents, 'songs'), [{ q: 'two', t: 'all' }])

finish()
