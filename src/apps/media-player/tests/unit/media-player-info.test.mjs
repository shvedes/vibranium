#!/usr/bin/env node
import { fileURLToPath } from 'node:url'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish } from '../../../../../tests/shell/lib/assert.mjs'

const info = loadLib(fileURLToPath(new URL('../../qml/MediaPlayer/MediaPlayerInfo.js', import.meta.url)))

function parse(...track) {
  return info.parse(JSON.stringify({ media: { track } }))
}

function row(groups, sectionName, label) {
  return groups.find(group => group.title === sectionName)?.rows.find(item => item.label === label)?.value
}

suite('media-player-info', 'MediaInfo sections, detail fields, and payload filtering')

section('full metadata preserves track structure and detail')
const tracks = info.sections(parse(
  { '@type': 'General', Format: 'Matroska', InternetMediaType: 'video/x-matroska',
    Duration: '2.023', Duration_String: '2 s 23 ms', Duration_String5: '00:00:02.023' },
  { '@type': 'Video', Width: '1920', Height: '1080', colour_primaries: 'BT.709',
    extra: { CodecConfigurationBox: 'avcC' } },
  { '@type': 'Audio', Language: 'en', Language_String: 'English' },
  { '@type': 'Audio', Language: 'fr', Language_String: 'French' },
  { '@type': 'Text', Format: 'UTF-8' },
  { '@type': 'Menu', extra: { _00_00_01_200: 'Introduction' } },
  { '@type': 'Data', TestField: 'Additional data' }
))

eq('track groups keep their labels and stream numbering', tracks.map(group => group.title),
  ['File', 'Video', 'Audio 1', 'Audio 2', 'Subtitles', 'Chapters', 'Data'])
eq('a full JSON field fills the given MIME type', row(tracks, 'File', 'MIME type'), 'video/x-matroska')
eq('there is one formatted duration', tracks[0].rows.filter(item => /Duration/i.test(item.label)),
  [{ label: 'Duration', value: '2 s 23 ms' }])
eq('dimensions share one resolution row', row(tracks, 'Video', 'Resolution'), '1920x1080')
eq('color metadata survives', row(tracks, 'Video', 'Color primaries'), 'BT.709')
eq('extra codec metadata survives', row(tracks, 'Video', 'Codec Configuration Box'), 'avcC')
eq('the second audio track has its own display language', row(tracks, 'Audio 2', 'Language'), 'French')
eq('chapter times use timestamp formatting', row(tracks, 'Chapters', '00:00:01.200'), 'Introduction')
eq('metadata from a new track kind is retained', row(tracks, 'Data', 'Test Field'), 'Additional data')

section('lyric and artwork payloads are omitted')
const tagged = parse(
  { '@type': 'General', Title: 'Example song', ImageCount: '1', Lyrics: 'omitted caption',
    Cover_Type: 'Front', extra: { 'album-art': 'omitted image', AlbumArtist: 'Example artist',
      unsynced_lyrics_eng: 'omitted caption' } },
  { '@type': 'Audio', Format: 'FLAC' },
  { '@type': 'Image', Type: 'Cover', Title: 'omitted image' },
  { '@type': 'Text', Title: 'Unsynced lyrics', Format: 'UTF-8' }
)
const taggedSections = info.sections(tagged)

eq('payloads are also removed from the stored track data', JSON.stringify(tagged).includes('omitted'), false)
eq('album artist remains readable', row(taggedSections, 'File', 'Album Artist'), 'Example artist')
eq('embedded cover and lyrics streams do not add groups', taggedSections.map(group => group.title),
  ['File', 'Audio'])
eq('cover-only image count is absent', row(taggedSections, 'File', 'Image Count'), undefined)

section('standalone photos and unavailable metadata')
const photo = info.sections(parse(
  { '@type': 'General', Format: 'PNG' },
  { '@type': 'Image', Width: '800', Height: '600', Format_Compression: 'Deflate' }
))
eq('a normal image track still has its own details', row(photo, 'Image', 'Resolution'), '800x600')
eq('unreadable output stays unavailable', info.parse('not JSON'), null)
eq('an untyped record does not count as a track', parse({ Title: 'Incomplete' }), null)

finish()
