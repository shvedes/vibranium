#!/usr/bin/env node

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import { suite, section, eq, finish, SHELL_DIR } from '../../../../../tests/shell/lib/assert.mjs'

const D = loadLib(path.join(SHELL_DIR,
  '../src/apps/yt-music/qml/YtMusic/YtMusicDownloads.js'))

suite('yt-music-downloads', 'YT Music download state projections')

section('counts and summaries')
eq('finite numbers are kept', D.num('3.5', 1), 3.5)
eq('non-finite numbers use the fallback', D.num('nope', 7), 7)
eq('countsOf normalizes every field',
  D.countsOf({ queued: '2', active: 'x', done: 4 },
    { queued: 0, active: 1, done: 0, failed: 2 }),
  { queued: 2, active: 1, done: 4, failed: 2 })
eq('countsOf tolerates null', D.countsOf(null, { queued: 1 }),
  { queued: 1, active: 0, done: 0, failed: 0 })
eq('countsChanged detects a single field move',
  D.countsChanged({ queued: 0, active: 0, done: 0, failed: 0 },
    { queued: 0, active: 0, done: 1, failed: 0 }), true)
eq('countsChanged is false for equal maps',
  D.countsChanged({ queued: 1, active: 0 }, { queued: 1, active: 0 }), false)
eq('summary for one queued download',
  D.summary({ queued: 1, skipped: [] }), 'Queued 1 download')
eq('summary for many queued with skips',
  D.summary({ queued: 3, skipped: [{}, {}] }), 'Queued 3 downloads (2 skipped)')
eq('summary for an empty queue', D.summary(null), 'No downloads queued')

section('active sets and collections')
eq('activeInLists finds the id in active or queued',
  D.activeInLists('t2', [[{ trackId: 't1' }], [{ trackId: 't2' }]]), true)
eq('activeInLists returns false when absent',
  D.activeInLists('t3', [[{ trackId: 't1' }], []]), false)
eq('activeIdsFromLists collects unique ids',
  D.activeIdsFromLists([[{ trackId: 'a' }, { trackId: 'b' }], [{ trackId: 'a' }]]),
  { a: true, b: true })
eq('anyCollectionRunning detects preparing',
  D.anyCollectionRunning({ VL1: { preparing: true, running: false } }), true)
eq('anyCollectionRunning detects running',
  D.anyCollectionRunning({ VL1: { preparing: false, running: true } }), true)
eq('anyCollectionRunning is false when settled',
  D.anyCollectionRunning({ VL1: { preparing: false, running: false } }), false)
eq('anyCollectionRunning tolerates null', D.anyCollectionRunning(null), false)
eq('batchToast singular', D.batchToast(1, 0), 'Downloaded 1 track')
eq('batchToast plural with failures', D.batchToast(3, 1), 'Downloaded 3 tracks (1 failed)')

section('live patch bookkeeping')
eq('activeSetPatch adds and removes by terminal state',
  D.activeSetPatch({ a: true },
    [{ trackId: 'a', state: 'done' }, { trackId: 'b', state: 'transferring' }]),
  { b: true })
eq('activeSetPatch returns null when nothing moved',
  D.activeSetPatch({ a: true }, [{ trackId: 'x', state: '' }]), null)
eq('panelPatches keeps the event job on count change',
  D.panelPatches({ a: { state: 'queued' } }, [{ trackId: 'b', state: 'done' }], true),
  { b: { trackId: 'b', state: 'done' } })
eq('panelPatches merges changed jobs otherwise',
  D.panelPatches({ a: { state: 'queued' } }, [{ trackId: 'b', state: 'done' }], false),
  { a: { state: 'queued' }, b: { trackId: 'b', state: 'done' } })
eq('mergeDoneItems dedupes by trackId',
  D.mergeDoneItems([{ trackId: 'a' }], [{ trackId: 'a' }, { trackId: 'b' }]),
  [{ trackId: 'a' }, { trackId: 'b' }])
eq('downloadedLiveFromItems returns null when already known',
  D.downloadedLiveFromItems([{ trackId: 'a' }], { a: true }), null)
eq('downloadedLiveFromItems seeds new ids immutably',
  D.downloadedLiveFromItems([{ trackId: 'a' }], {}), { a: true })

finish()
