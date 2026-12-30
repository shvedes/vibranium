#!/usr/bin/env node

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const P = loadLib(path.join(SHELL_DIR,
  '../src/apps/yt-music/qml/YtMusic/YtMusicPageLayout.js'))

suite('yt-music-page-layout', 'YT Music browse-page layout and projection helpers')

section('card grid sizing')
eq('one column fits a narrow row', P.cardColumnsForWidth(180), 1)
eq('four columns fit a 760px row', P.cardColumnsForWidth(760), 4)
eq('columns never drop below one', P.cardColumnsForWidth(-10), 1)
eq('stretched card width fills the row exactly',
  P.cardWidthForWidth(760), (760 - 3 * 14) / 4)
eq('card width has a 120px floor', P.cardWidthForWidth(10), 120)

section('track columns')
const tracks = [
  { title: 'A', album: 'Alb', year: 2020, plays: 100, durationSec: 200 },
  { title: 'B' }
]
eq('all columns when every fact is present',
  P.trackColumns([tracks[0]], 1200),
  { album: true, year: true, streams: true, duration: true })
eq('only structural columns for sparse tracks',
  P.trackColumns(tracks, 1200),
  { album: true, year: true, streams: true, duration: true })
eq('missing facts suppress their columns',
  P.trackColumns([tracks[1]], 1200),
  { album: false, year: false, streams: false, duration: false })
eq('playsText enables the streams column',
  P.trackColumns([{ playsText: '1M' }], 1200).streams, true)
eq('narrow rows hide secondary columns',
  P.trackColumns([tracks[0]], 900),
  { album: false, year: false, streams: false, duration: true })
eq('non-array input yields no columns',
  P.trackColumns(null, 1200),
  { album: false, year: false, streams: false, duration: false })

section('title width')
eq('title width reserves all visible columns',
  P.detailsTitleWidth(1200, { album: true, duration: true }, 0),
  1200 - (16 + 28 + 40 + 108 + 48 + (12 + 150) + (12 + 64)))
eq('title width accounts for the reorder lane',
  P.detailsTitleWidth(1200, {}, 30),
  P.detailsTitleWidth(1200, {}, 0) - 30)
eq('title width has an 80px floor', P.detailsTitleWidth(100, {}, 0), 80)

section('track ordering')
const list = [
  { title: 'Beta', artist: 'Zed', album: 'B', year: 2001, durationSec: 100, plays: 5 },
  { title: 'alpha', artist: 'Amy', album: 'A', year: 1999, durationSec: 300, plays: 20 },
  { title: 'Gamma', artist: 'Amy', album: 'C', year: 2020, durationSec: 200 }
]
eq('index order returns the original list', P.sortTrackItems(list, '', false), list)
eq('title sorts case-insensitively',
  P.sortTrackItems(list, 'title', false).map(t => t.title), ['alpha', 'Beta', 'Gamma'])
eq('descending duration is numeric',
  P.sortTrackItems(list, 'duration', true).map(t => t.durationSec), [300, 200, 100])
eq('year sorts numerically',
  P.trackOrder(list, 'year', false), [1, 0, 2])
eq('missing plays sort last ascending',
  P.sortTrackItems(list, 'streams', false).map(t => t.title),
  ['Beta', 'alpha', 'Gamma'])
eq('missing plays sort first descending',
  P.sortTrackItems(list, 'streams', true).map(t => t.title),
  ['Gamma', 'alpha', 'Beta'])
eq('ties keep loaded order',
  P.sortTrackItems(list, 'artist', false).map(t => t.title),
  ['alpha', 'Gamma', 'Beta'])

section('disc layout projection')
const album = {
  title: 'Album',
  sections: [{ items: [
    { kind: 'track', title: 'A', trackNumber: 1 },
    { kind: 'track', title: 'B', trackNumber: 2 },
    { kind: 'track', title: 'C', trackNumber: 3 },
    { kind: 'track', title: 'D', trackNumber: 4 }
  ] }]
}
eq('countAlbumTracks counts track rows', P.countAlbumTracks(album), 4)
eq('no layout returns the detail unchanged', P.withDiscs(album, null), album)
eq('single-disc layout is ignored', P.withDiscs(album, [4]), album)
eq('mismatched total returns the detail unchanged', P.withDiscs(album, [2, 3]), album)
eq('two-disc layout numbers rows per disc',
  P.withDiscs(album, [2, 2]).sections[0].items.map(t => [t.discNumber, t.trackNumber]),
  [[1, 1], [1, 2], [2, 1], [2, 2]])
eq('withDiscs does not mutate the input', album.sections[0].items[0].discNumber, undefined)

section('explore, podcast and home projections')
eq('canonical explore links detected from more targets',
  P.exploreLinksCanonical([{ more: { id: 'FEmusic_charts' } }]), true)
eq('canonical explore links detected from titles',
  P.exploreLinksCanonical([{ title: 'New Releases', items: [] }]), true)
eq('canonical explore links detected from tile ids',
  P.exploreLinksCanonical([{ items: [{ id: 'FEmusic_moods_and_genres' }] }]), true)
eq('no canonical links returns false',
  P.exploreLinksCanonical([{ title: 'Shelves', items: [{ id: 'VL1' }] }]), false)
eq('podcastEpisodes flattens only track items',
  P.podcastEpisodes({ sections: [
    { items: [{ kind: 'track', id: 'e1' }, { kind: 'album', id: 'm1' }] },
    { items: [{ kind: 'track', id: 'e2' }] }
  ] }).map(e => e.id), ['e1', 'e2'])
const first = [{ title: 'Shelf 1' }]
eq('pure append keeps delegate identity',
  P.syncHomeSections(first.concat([{ title: 'Shelf 2' }]), first).appendOnly, true)
eq('replacement is not an append',
  P.syncHomeSections([{ title: 'Other' }], first).appendOnly, false)
eq('tapHomeChip selects the tapped chip',
  P.tappedHomeChips({ chips: [{ title: 'Moods', params: 'p1' }] },
    { title: 'Moods', params: 'p1', selected: false }),
  { params: 'p1', info: { chips: [{ title: 'Moods', params: 'p1', selected: true }] } })
eq('tapHomeChip deselects with deselectParams',
  P.tappedHomeChips({ chips: [{ title: 'Moods', params: 'p1', selected: true }] },
    { title: 'Moods', params: 'p1', deselectParams: 'off', selected: true }),
  { params: 'off', info: { chips: [{ title: 'Moods', params: 'p1', selected: false }] } })

finish()
