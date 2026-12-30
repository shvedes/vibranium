#!/usr/bin/env node

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const Playback = loadLib(path.join(SHELL_DIR,
  '../src/apps/yt-music/qml/YtMusic/YtMusicPlayback.js'))

suite('yt-music-playback', 'YT Music playback projection and track payload helpers')

section('snapshot projection')
eq('snapshot duration prefers the snapshot value',
  Playback.snapshotDuration({ durationSec: 120, track: { durationSec: 90 } }), 120)
eq('snapshot duration falls back to the track duration',
  Playback.snapshotDuration({ durationSec: 0, track: { durationSec: 90 } }), 90)
eq('clamp01 bounds levels',
  [Playback.clamp01(-2), Playback.clamp01(0.4), Playback.clamp01(9)],
  [0, 0.4, 1])
eq('repeat normalizes unknown modes',
  [Playback.normalizeRepeat('all'), Playback.normalizeRepeat('one'),
    Playback.normalizeRepeat('bogus')], ['all', 'one', 'off'])
eq('cycleRepeat walks off -> all -> one -> off',
  ['off', 'all', 'one'].map(Playback.cycleRepeat), ['all', 'one', 'off'])
eq('error scope labels are shared wording',
  [Playback.labelForErrorScope('track'), Playback.labelForErrorScope('provider'),
    Playback.labelForErrorScope('request'), Playback.labelForErrorScope('')],
  ['This track', 'Provider', 'Request', ''])
eq('playback error text prefixes the scope',
  Playback.errorText('No source', 'This track'), 'This track: No source')
eq('empty error text stays empty', Playback.errorText('', 'This track'), '')

section('account and capability copy')
eq('signed-in accounts need no sign-in reason',
  Playback.signInRequiredReason({ authenticated: true, state: 'invalid' }), '')
eq('invalid verification gives the retry wording',
  Playback.signInRequiredReason({ state: 'invalid', reason: 'verification-timeout' }),
  "Couldn't verify sign-in — sign in again in Settings")
eq('expired sessions give the expired wording',
  Playback.signInRequiredReason({ state: 'invalid', reason: '' }),
  'Session expired — sign in again in Settings')
eq('verifying gives the checking wording',
  Playback.signInRequiredReason({ state: 'verifying' }), 'Checking sign-in…')
eq('signed out gives the default wording',
  Playback.signInRequiredReason({ state: 'signedOut' }),
  'Sign in in Settings to use this')
eq('no-authorized-source has its own explanation',
  Playback.playbackUnavailableText({ playbackReason: 'no-authorized-source' })
    .startsWith('Playback is unavailable: YouTube Music offers no authorized'), true)
eq('fixture media has its own explanation',
  Playback.playbackUnavailableText({ playbackReason: 'fixture-media-unconfigured' }),
  'Playback is unavailable: no fixture media source is configured.')
eq('other reasons get the generic explanation',
  Playback.playbackUnavailableText({}), 'Playback is unavailable for this provider.')

section('position and buffered extent')
eq('paused position reads the anchor',
  Playback.position({ state: 'paused', positionSec: 42, _receivedAtMs: Date.now() }, -1, 200),
  42)
eq('a pending seek target overrides the anchor and clamps to duration',
  Playback.position({ state: 'playing', positionSec: 10 }, 250, 200), 200)
eq('buffered end combines live extent and high-water latch',
  Playback.bufferedEndSec(10, 1500, 30, 200), 30)
eq('buffered end clamps to duration',
  Playback.bufferedEndSec(190, 5000, 250, 200), 200)
eq('first intent is sent immediately',
  Playback.pendingValue(false, -1, 3), { inFlight: true, pending: -1, send: true })
eq('a second intent while in flight is deferred',
  Playback.pendingValue(true, -1, 7), { inFlight: true, pending: 7, send: false })

section('track payloads')
eq('credits strip junk and cap count and length',
  Playback.artistsPayload({ artists: Array.from({ length: 20 }, (_, i) =>
    ({ name: 'A' + i, id: 'UC' + i })) }).length, 16)
eq('credits keep only UC/MPSP ids',
  Playback.artistsPayload({ artists: [
    { name: ' One ', id: 'UC1' }, { name: 'Two', id: 'bad' },
    { name: '   ' }, { name: 'Three', id: 'MPSP1' }] }),
  [{ name: 'One', id: 'UC1' }, { name: 'Two' }, { name: 'Three', id: 'MPSP1' }])
eq('no valid credits omit the key', Playback.artistsPayload({}), null)
eq('duck-typed sequences survive queueing',
  Playback.artistsPayload({ artists: { length: 1, 0: { name: 'Solo', id: 'UC9' } } }),
  [{ name: 'Solo', id: 'UC9' }])
const base = Playback.trackPayload({ id: 'v1', subtitle: 'Sub', durationSec: '12' })
eq('base payload keeps identity and normalized fields', base,
  { id: 'v1', title: '', artist: 'Sub', album: '', artistId: '', albumId: '',
    durationSec: 12, artworkUrl: '', kind: 'track' })
const full = Playback.trackPayload({
  id: 'v2', title: 'Song', explicit: true, itemType: 'song', videoType: 'episode',
  podcastId: 'MPSP1', podcast: 'Show', episodeId: 'MPED1',
  artists: [{ name: 'A', id: 'UC1' }]
})
eq('extras survive queueing',
  [full.explicit, full.itemType, full.videoType, full.podcastId, full.podcast,
    full.episodeId, full.artists],
  [true, 'song', 'episode', 'MPSP1', 'Show', 'MPED1', [{ name: 'A', id: 'UC1' }]])
eq('invalid episode ids are dropped',
  Playback.trackPayload({ id: 'v3', podcastId: 'x', episodeId: 'x' }).episodeId, undefined)

section('item predicates')
eq('tracks default to kind track', Playback.isTrack({ id: 'v1' }), true)
eq('albums are not tracks', Playback.isTrack({ kind: 'album', id: 'm1' }), false)
eq('queueable requires an id and playable media',
  [Playback.queueable({ id: 'v1' }), Playback.queueable({ id: '' }),
    Playback.queueable({ id: 'v1', playable: false }),
    Playback.queueable({ kind: 'album', id: 'm1' })],
  [true, false, false, false])
eq('sameItem matches by id', Playback.sameItem({ id: 'v1' }, { id: 'v1', title: 'X' }), true)
eq('sameItem falls back to title and artist',
  Playback.sameItem({ title: 'A', artist: 'B' }, { title: 'A', subtitle: 'B' }), true)
eq('sameItem rejects distinct items',
  Playback.sameItem({ title: 'A', artist: 'B' }, { title: 'A', artist: 'C' }), false)
eq('actionsInclude is duck-typed',
  Playback.actionsInclude({ actions: { length: 1, 0: 'like' } }, 'like'), true)
eq('snapshotActionAvailable requires available and not hidden',
  [Playback.snapshotActionAvailable({ actions: { like: { available: true } } }, 'like'),
    Playback.snapshotActionAvailable(
      { actions: { like: { available: true, hidden: true } } }, 'like'),
    Playback.snapshotActionAvailable({ actions: {} }, 'like')],
  [true, false, false])

finish()
