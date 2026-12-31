#!/usr/bin/env node

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const L = loadLib(path.join(SHELL_DIR,
  '../src/apps/yt-music/qml/YtMusic/YtMusicLibrary.js'))

suite('yt-music-library', 'YT Music library, episode and override projections')

section('library segment titles and scope mapping')
eq('all segments have titles', L.LIBRARY_SEGMENTS.map(L.segmentTitle),
  ['Playlists', 'Albums', 'Artists', 'Podcasts', 'Channels',
    'Episodes', 'New episodes', 'History'])
eq('unknown segment has empty title', L.segmentTitle('other'), '')
eq('bare playlist id strips the VL prefix', L.barePlaylistId('VLPL123'), 'PL123')
eq('bare playlist id keeps plain ids', L.barePlaylistId('PL123'), 'PL123')
eq('scope maps to segment', L.scopeToSegment('library:subscriptions'), 'artists')
eq('history scope maps to history', L.scopeToSegment('history'), 'history')
eq('unknown scope maps to undefined', L.scopeToSegment('playlist:VL1'), undefined)
eq('uniqueSegments dedupes aliases',
  L.uniqueSegments(['library:artists', 'library:subscriptions', 'history', 'home']),
  ['artists', 'history'])
eq('detail playlist scope hit compares bare ids',
  L.detailPlaylistScopeHit(['playlist:VLPL1'], 'PL1', L.barePlaylistId), true)
eq('detail playlist scope miss for another id',
  L.detailPlaylistScopeHit(['playlist:VLPL2'], 'PL1', L.barePlaylistId), false)

section('segment loading and empty projections')
const segs = {
  playlists: { page: { sections: [] }, loading: false },
  albums: { page: { sections: [{ items: [{ id: 'a1' }] }] }, loading: false },
  artists: { loading: true }
}
eq('libraryLoading reflects in-flight segments',
  L.libraryLoading(segs, L.LIBRARY_SEGMENTS), true)
eq('libraryEmpty is false while any segment loads',
  L.libraryEmpty(segs, L.LIBRARY_SEGMENTS), false)
const loaded = {}
for (const seg of L.LIBRARY_SEGMENTS)
  loaded[seg] = { page: { sections: [] }, loading: false, appending: true }
eq('libraryEmpty when all segments loaded and empty',
  L.libraryEmpty(loaded, L.LIBRARY_SEGMENTS), true)
loaded.artists = { loading: true }
eq('libraryEmpty is false when a segment is still loading',
  L.libraryEmpty(loaded, L.LIBRARY_SEGMENTS), false)
eq('clearSegmentLoads resets flags and keeps pages',
  L.clearSegmentLoads(segs, ['playlists', 'artists']),
  { playlists: { page: { sections: [] }, loading: false, appending: false },
    artists: { loading: false, appending: false } })
eq('clearSegmentLoads returns a new map',
  L.clearSegmentLoads(segs, L.LIBRARY_SEGMENTS) === segs, false)

section('liked songs projection')
const likedPage = { sections: [{ items: [
  { kind: 'track', id: 't1' }, { kind: 'track', id: 't2' },
  { kind: 'album', id: 'a1' }
] }] }
eq('likedTracks keeps only track items',
  L.likedTracks(likedPage, {}).map(t => t.id), ['t1', 't2'])
eq('likedTracks drops override-unliked rows',
  L.likedTracks(likedPage, { t1: false }).map(t => t.id), ['t2'])
eq('likedTracks handles null page', L.likedTracks(null, {}), [])
eq('likedTracks treats a missing kind as a track',
  L.likedTracks({ sections: [{ items: [{ id: 't3' }] }] }, {}).map(t => t.id),
  ['t3'])

section('played episodes')
eq('normalizePlayedEpisodes trims, dedupes and caps',
  L.normalizePlayedEpisodes([' e2 ', 'e1', 'e2', '', 'x'.repeat(65), 'e3'], 2),
  ['e2', 'e1'])
eq('normalizePlayedEpisodes rejects non-arrays', L.normalizePlayedEpisodes(null), [])
eq('episode detection by itemType',
  L.isEpisodeEntry({ kind: 'track', itemType: 'episode' }), true)
eq('episode detection by videoType',
  L.isEpisodeEntry({ kind: 'track', videoType: 'episode' }), true)
eq('episode detection by episodeId',
  L.isEpisodeEntry({ kind: 'track', episodeId: 'MPED1' }), true)
eq('plain track is not an episode',
  L.isEpisodeEntry({ kind: 'track', id: 'vid' }), false)
eq('episodePlayedKey prefers the track id',
  L.episodePlayedKey({ kind: 'track', id: 'vid', episodeId: 'MPED1' }), 'vid')
eq('episodePlayedKey falls back to episodeId',
  L.episodePlayedKey({ kind: 'track', episodeId: 'MPED1' }), 'MPED1')
eq('episodePlayedKey rejects long ids',
  L.episodePlayedKey({ kind: 'track', id: 'x'.repeat(65) }), '')
eq('isEpisodePlayed checks the list',
  L.isEpisodePlayed({ kind: 'track', id: 'e1', itemType: 'episode' },
    ['e2', 'e1']), true)
eq('isNewEpisodesSource detects the library sub',
  L.isNewEpisodesSource({ kind: 'library', id: 'newEpisodes' }, L.barePlaylistId), true)
eq('isNewEpisodesSource detects the VLRDPN autolist',
  L.isNewEpisodesSource({ kind: 'playlist', id: 'VLRDPN' }, L.barePlaylistId), true)
eq('isNewEpisodesSource rejects ordinary playlists',
  L.isNewEpisodesSource({ kind: 'playlist', id: 'VLPL1' }, L.barePlaylistId), false)
const isPlayed = it => L.isEpisodePlayed(it, ['e1'])
const sections = [
  { title: 'S1', items: [{ id: 'e1', kind: 'track', itemType: 'episode' }, { id: 't1' }] },
  { title: 'S2', items: [{ id: 't2' }] }
]
const cleanSections = [sections[1]]
eq('withoutPlayedEpisodes keeps delegate identity when nothing filtered',
  L.withoutPlayedEpisodes(cleanSections, isPlayed) === cleanSections, true)
const filtered = L.withoutPlayedEpisodes(sections, isPlayed)
eq('withoutPlayedEpisodes drops only the played row',
  filtered[0].items.map(t => t.id), ['t1'])
eq('withoutPlayedEpisodes preserves untouched sections',
  filtered[1] === sections[1], true)
const filteredPage = L.withoutPlayedEpisodesPage(
  { sections: sections, info: { trackCount: 3 } }, isPlayed)
eq('withoutPlayedEpisodesPage decrements trackCount',
  filteredPage.info.trackCount, 2)
eq('setPlayedEpisodeKey prepends and dedupes',
  L.setPlayedEpisodeKey(['e2', 'e3'], 'e1', true, 3), ['e1', 'e2', 'e3'])
eq('setPlayedEpisodeKey removes',
  L.setPlayedEpisodeKey(['e2', 'e1'], 'e1', false, 500), ['e2'])
eq('setPlayedEpisodeKey honors the cap',
  L.setPlayedEpisodeKey(['e2', 'e3'], 'e1', true, 2), ['e1', 'e2'])

section('optimistic playlist membership')
const published = [{ kind: 'playlist', id: 'VL1' }]
const warm = [{ kind: 'playlist', id: 'VL2' }]
const merged = L.mergeOptimisticPlaylists(
  published, warm, ['VL1', 'VL2'], () => false)
eq('merge keeps published and still-optimistic playlists',
  merged.merged.map(it => it.id), ['VL1', 'VL2'])
eq('merge retires optimistic ids seen in the publication',
  merged.remainingOptimistic, ['VL2'])
eq('merge drops hidden optimistic entries',
  L.mergeOptimisticPlaylists(published, warm, ['VL2'], () => true).merged.length, 1)
const optimisticReply = L.applyOptimisticPlaylistsToReply(
  { sections: [{ title: '', items: [{ id: 'VL1' }] }] },
  ['VL2'], warm)
eq('optimistic playlist joins the first section',
  optimisticReply.sections[0].items.map(it => it.id), ['VL1', 'VL2'])
eq('optimistic ids remaining after reply',
  optimisticReply.remainingOptimistic, ['VL2'])
eq('missing warm item leaves sections unchanged',
  L.applyOptimisticPlaylistsToReply(
    { sections: [{ title: '', items: [{ id: 'VL1' }] }] },
    ['VL3'], warm).sections[0].items.length, 1)
const segEntry = {
  page: { sections: [{ title: '', items: [{ id: 'VL1' }] }] }
}
eq('insertOptimisticPlaylistInSeg appends the new id',
  L.insertOptimisticPlaylistInSeg(segEntry, 'VL9', 'New').sections[0].items[1],
  { kind: 'playlist', id: 'VL9', title: 'New' })
eq('insertOptimisticPlaylistInSeg skips duplicates',
  L.insertOptimisticPlaylistInSeg(segEntry, 'VL1', 'New'), null)
eq('insertOptimisticPlaylistInSeg ignores empty pages',
  L.insertOptimisticPlaylistInSeg({ page: { sections: [] } }, 'VL9', 'New'), null)

section('like/dislike override undo')
const restored = L.restoreLikeOverrides(
  { t1: true }, { t1: false }, 't1', undefined, false)
eq('undefined prior liked deletes the key', restored.liked.t1, undefined)
eq('defined prior disliked is restored', restored.disliked.t1, false)
eq('undo does not mutate the input maps',
  Object.prototype.hasOwnProperty.call(restored.liked, 't1'), false)

finish()
