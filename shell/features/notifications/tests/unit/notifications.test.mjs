#!/usr/bin/env node
// Suite: shell/features/notifications/NotificationsLib.js - the synchronous
// replace tag and the tag-aware history.
//
// A fixed `notify-send -r ID` cannot replace: Quickshell 0.3.x answers an
// unknown replaces_id with a fresh server id instead of echoing it,
// although a non-zero replaces_id is supposed to be echoed back, so every
// send is a new card.
// The tag is the daemon-side replacement that does not depend on server ids:
// a new arrival carrying the same tag retires the live card(s) carrying it
// (Notifications._admit), and the history keeps one row per tag instead of
// one per server-allocated id (pushHistory). What is asserted is the pure
// policy the QML owns the objects for:
//
// replaceTagOf the hint names read, their precedence, and the "" answers
// pushHistory the tag eviction alongside the existing id overwrite and
// bound - a volume drag keeps one row, not one per send.

import path from 'node:path'
import { loadLib } from '../../../../../tests/shell/lib/qmlloader.mjs'
import {
  suite, section, group, eq, finish, SHELL_DIR,
} from '../../../../../tests/shell/lib/assert.mjs'

const NL = loadLib(path.join(SHELL_DIR, 'features/notifications/NotificationsLib.js'))

suite('notifications', 'NotificationsLib.js: replaceTagOf, tag-aware pushHistory, vol lane')

// ---------------------------------------------------------------------------
section('volOf - the volume-lane level in percent, or -1')
// ---------------------------------------------------------------------------
group('nothing to read is no lane', () => {
  eq('null hints', NL.volOf(null), -1)
  eq('undefined hints', NL.volOf(undefined), -1)
  eq('a non-object', NL.volOf(42), -1)
  eq('empty hints', NL.volOf({}), -1)
  eq('unrelated hints only', NL.volOf({ value: 42 }), -1)
  eq('a boolean is no lane', NL.volOf({ 'x-vb-vol': true }), -1)
  eq('a blank string is no lane', NL.volOf({ 'x-vb-vol': '   ' }), -1)
  eq('a non-numeric string is no lane', NL.volOf({ 'x-vb-vol': 'loud' }), -1)
})

group('percent in, percent out', () => {
  eq('an int', NL.volOf({ 'x-vb-vol': 42 }), 42)
  eq('zero is a lane at silence, not no lane', NL.volOf({ 'x-vb-vol': 0 }), 0)
  eq('a double rounds', NL.volOf({ 'x-vb-vol': 42.6 }), 43)
  eq('a double rounds down', NL.volOf({ 'x-vb-vol': 42.4 }), 42)
  eq('a numeric string reads', NL.volOf({ 'x-vb-vol': '42' }), 42)
  eq('past a hundred clamps', NL.volOf({ 'x-vb-vol': 150 }), 100)
  eq('below zero clamps', NL.volOf({ 'x-vb-vol': -5 }), 0)
  eq('no fraction leg: a double 0.5 is half a percent', NL.volOf({ 'x-vb-vol': 0.5 }), 1)
})

// ---------------------------------------------------------------------------
section('volMutedOf - the mute flag, lenient about the wire type')
// ---------------------------------------------------------------------------
group('absent is unmuted', () => {
  eq('null hints', NL.volMutedOf(null), false)
  eq('empty hints', NL.volMutedOf({}), false)
  eq('an unrelated hint', NL.volMutedOf({ 'x-vb-vol': 42 }), false)
})

group('booleans and numbers', () => {
  eq('true', NL.volMutedOf({ 'x-vb-vol-muted': true }), true)
  eq('false', NL.volMutedOf({ 'x-vb-vol-muted': false }), false)
  eq('1', NL.volMutedOf({ 'x-vb-vol-muted': 1 }), true)
  eq('0', NL.volMutedOf({ 'x-vb-vol-muted': 0 }), false)
})

group('strings, case- and space-insensitive', () => {
  eq('"true"', NL.volMutedOf({ 'x-vb-vol-muted': 'true' }), true)
  eq('" True "', NL.volMutedOf({ 'x-vb-vol-muted': ' True ' }), true)
  eq('"1"', NL.volMutedOf({ 'x-vb-vol-muted': '1' }), true)
  eq('"yes"', NL.volMutedOf({ 'x-vb-vol-muted': 'YES' }), true)
  eq('"false"', NL.volMutedOf({ 'x-vb-vol-muted': 'false' }), false)
  eq('"0"', NL.volMutedOf({ 'x-vb-vol-muted': '0' }), false)
  eq('"no"', NL.volMutedOf({ 'x-vb-vol-muted': 'no' }), false)
  eq('blank', NL.volMutedOf({ 'x-vb-vol-muted': '  ' }), false)
  eq('anything else', NL.volMutedOf({ 'x-vb-vol-muted': 'loud' }), false)
})

// ---------------------------------------------------------------------------
section('hideMetaOf - the per-notification meta-line switch')
// ---------------------------------------------------------------------------
group('absent is shown', () => {
  eq('null hints', NL.hideMetaOf(null), false)
  eq('empty hints', NL.hideMetaOf({}), false)
  eq('an unrelated hint', NL.hideMetaOf({ 'x-vb-vol': 42 }), false)
  eq('the vol-muted flag is a different key', NL.hideMetaOf({ 'x-vb-vol-muted': true }), false)
})

group('the flag hides, through the same lenient reading', () => {
  eq('true', NL.hideMetaOf({ 'x-vb-hide-meta': true }), true)
  eq('false', NL.hideMetaOf({ 'x-vb-hide-meta': false }), false)
  eq('1', NL.hideMetaOf({ 'x-vb-hide-meta': 1 }), true)
  eq('0', NL.hideMetaOf({ 'x-vb-hide-meta': 0 }), false)
  eq('"true"', NL.hideMetaOf({ 'x-vb-hide-meta': 'true' }), true)
  eq('"false"', NL.hideMetaOf({ 'x-vb-hide-meta': 'false' }), false)
  eq('blank', NL.hideMetaOf({ 'x-vb-hide-meta': '  ' }), false)
})

// ---------------------------------------------------------------------------
section('previewOf - the image drawn as the notification body, or ""')
// The screenshots toast names its own capture here. It is a different slot
// from the D-Bus image-path, which stays the small artwork beside the body.
group('nothing to read is no preview', () => {
  eq('null hints', NL.previewOf(null), '')
  eq('empty hints', NL.previewOf({}), '')
  eq('a non-object', NL.previewOf(42), '')
  eq('an unrelated hint', NL.previewOf({ 'x-vb-vol': 42 }), '')
  eq('the D-Bus image hint is a different slot', NL.previewOf({ image: '/tmp/a.png' }), '')
  eq('a non-string is not an image', NL.previewOf({ 'x-vb-preview': 7 }), '')
  eq('blank is no image', NL.previewOf({ 'x-vb-preview': '   ' }), '')
})

group('a path is returned trimmed', () => {
  eq('a path', NL.previewOf({ 'x-vb-preview': '/tmp/shot.png' }), '/tmp/shot.png')
  eq('padded', NL.previewOf({ 'x-vb-preview': '  /tmp/shot.png ' }), '/tmp/shot.png')
  eq('a file URL', NL.previewOf({ 'x-vb-preview': 'file:///tmp/shot.png' }), 'file:///tmp/shot.png')
})

// ---------------------------------------------------------------------------
section('volIconFor / volDimTiersFor - the island thirds')
// ---------------------------------------------------------------------------
group('the icon follows silence and mute', () => {
  eq('zero is off', NL.volIconFor(0, false), 'volume-off')
  eq('the Audio silence threshold holds', NL.volIconFor(0.01, false), 'volume-off')
  eq('just above it is max', NL.volIconFor(0.02, false), 'volume-max')
  eq('muted wins over level', NL.volIconFor(0.9, true), 'volume-off')
  eq('non-finite is off', NL.volIconFor(NaN, false), 'volume-off')
})

group('the tiers read thirds', () => {
  eq('muted gets 0', NL.volDimTiersFor(0.9, true), 0)
  eq('silence gets 0', NL.volDimTiersFor(0, false), 0)
  eq('first third', NL.volDimTiersFor(0.2, false), 1)
  eq('second third', NL.volDimTiersFor(0.5, false), 2)
  eq('third third', NL.volDimTiersFor(0.9, false), 3)
  eq('full', NL.volDimTiersFor(1, false), 3)
})

// ---------------------------------------------------------------------------
section('replaceTagOf - the tag a notification carries, or ""')
// ---------------------------------------------------------------------------
group('nothing to read is no tag', () => {
  eq('null hints', NL.replaceTagOf(null), '')
  eq('undefined hints', NL.replaceTagOf(undefined), '')
  eq('a non-object', NL.replaceTagOf('x-dunst-stack-tag'), '')
  eq('empty hints', NL.replaceTagOf({}), '')
  eq('unrelated hints only', NL.replaceTagOf({ value: 42 }), '')
})

group('the standard stack tag is read', () => {
  eq('a plain tag', NL.replaceTagOf({ 'x-dunst-stack-tag': 'vb-window-volume' }), 'vb-window-volume')
  eq('surrounding whitespace is trimmed', NL.replaceTagOf({ 'x-dunst-stack-tag': '  vol  ' }), 'vol')
  eq('whitespace-only is no tag', NL.replaceTagOf({ 'x-dunst-stack-tag': '   ' }), '')
  eq('a non-string is not a tag', NL.replaceTagOf({ 'x-dunst-stack-tag': 42 }), '')
  eq('a null is not a tag', NL.replaceTagOf({ 'x-dunst-stack-tag': null }), '')
})

group('the aliases are read', () => {
  eq('the mako alias', NL.replaceTagOf({ 'x-canonical-private-synchronous': 'vb-brightness' }), 'vb-brightness')
  eq('the shell name', NL.replaceTagOf({ 'x-vb-tag': 'vb-foo' }), 'vb-foo')
  eq('the alias trims too', NL.replaceTagOf({ 'x-canonical-private-synchronous': '  b  ' }), 'b')
})

group('the first non-empty one wins', () => {
  eq('standard hint over the alias',
    NL.replaceTagOf({ 'x-dunst-stack-tag': 'a', 'x-canonical-private-synchronous': 'b' }), 'a')
  eq('standard hint over the shell name',
    NL.replaceTagOf({ 'x-dunst-stack-tag': 'a', 'x-vb-tag': 'c' }), 'a')
  eq('alias over the shell name',
    NL.replaceTagOf({ 'x-canonical-private-synchronous': 'b', 'x-vb-tag': 'c' }), 'b')
  eq('an empty standard tag falls through to the alias',
    NL.replaceTagOf({ 'x-dunst-stack-tag': '  ', 'x-canonical-private-synchronous': 'b' }), 'b')
  eq('a non-string standard value falls through to the alias',
    NL.replaceTagOf({ 'x-dunst-stack-tag': 7, 'x-canonical-private-synchronous': 'b' }), 'b')
})

// ---------------------------------------------------------------------------
section('pushHistory - one row per tag, not one per server id')
// ---------------------------------------------------------------------------
function row(id, tag) {
  const r = { id, summary: 's' + id, closedReason: 0 }
  if (tag !== undefined) r.replaceTag = tag
  return r
}

group('the untagged contract is unchanged', () => {
  eq('a new row unshifts',
    NL.pushHistory([row(1)], { id: 2, summary: 's2' }, 10).map((r) => r.id), [2, 1])
  eq('the same id overwrites where it stands',
    NL.pushHistory([row(1), row(2)], { id: 2, summary: 'new' }, 10).map((r) => [r.id, r.summary]),
    [[1, 's1'], [2, 'new']])
  eq('the bound drops from the tail',
    NL.pushHistory([row(1), row(2)], { id: 3, summary: 's3' }, 2).map((r) => r.id), [3, 1])
  eq('a non-object snapshot leaves the list alone',
    NL.pushHistory([row(1)], null, 10).map((r) => r.id), [1])
})

group('a tagged arrival evicts the tag\'s other rows', () => {
  eq('one row per tag across server ids',
    NL.pushHistory([row(1, 'vol'), row(9)], { id: 2, summary: 's2', replaceTag: 'vol' }, 10).map((r) => r.id),
    [2, 9])
  eq('rows with other tags stay',
    NL.pushHistory(
      [row(1, 'vol'), row(2, 'bright'), row(3)],
      { id: 4, summary: 's4', replaceTag: 'vol' }, 10).map((r) => r.id),
    [4, 2, 3])
  eq('several stale incarnations all go',
    NL.pushHistory(
      [row(1, 'vol'), row(2, 'vol'), row(3)],
      { id: 4, summary: 's4', replaceTag: 'vol' }, 10).map((r) => r.id),
    [4, 3])
  eq('the same id still overwrites rather than duplicating',
    NL.pushHistory([row(1, 'vol')], { id: 1, summary: 'new', replaceTag: 'vol' }, 10),
    [{ id: 1, summary: 'new', replaceTag: 'vol' }])
  eq('a retag overwrites by id and evicts the new tag\'s row',
    NL.pushHistory(
      [row(1, 'a'), row(2, 'b')],
      { id: 1, summary: 'new', replaceTag: 'b' }, 10).map((r) => r.id),
    [1])
})

group('tag comparison is trimmed and stable', () => {
  eq('padded tags match',
    NL.pushHistory([row(1, 'vol  ')], { id: 2, summary: 's2', replaceTag: '  vol' }, 10).map((r) => r.id),
    [2])
  eq('rows predating the field are untagged and kept',
    NL.pushHistory([{ id: 1, summary: 'old' }], { id: 2, summary: 's2', replaceTag: 'vol' }, 10).map((r) => r.id),
    [2, 1])
  eq('an empty tag evicts nothing',
    NL.pushHistory([row(1, 'vol')], { id: 2, summary: 's2', replaceTag: '  ' }, 10).map((r) => r.id),
    [2, 1])
  eq('a missing tag evicts nothing',
    NL.pushHistory([row(1, 'vol')], { id: 2, summary: 's2' }, 10).map((r) => r.id),
    [2, 1])
  eq('the bound still applies after an eviction',
    NL.pushHistory([row(1, 'vol'), row(2)], { id: 3, summary: 's3', replaceTag: 'vol' }, 2).map((r) => r.id),
    [3, 2])
})

// ---------------------------------------------------------------------------
section('islandOverlapsPile - only an island over the pile column moves it')

group('an island over the pile column overlaps it', () => {
  eq('the whole island inside the column', NL.islandOverlapsPile(900, 1000, 850, 1150), true)
  eq('an island crossing the column edge', NL.islandOverlapsPile(800, 900, 850, 1150), true)
  eq('a full-width island', NL.islandOverlapsPile(0, 1920, 850, 1150), true)
})

group('an island clear of the column does not overlap it', () => {
  eq('an island ending exactly at the column start', NL.islandOverlapsPile(700, 850, 850, 1150), false)
  eq('an island starting exactly at the column end', NL.islandOverlapsPile(1150, 1200, 850, 1150), false)
  eq('an island left of the column', NL.islandOverlapsPile(200, 500, 850, 1150), false)
  eq('an island right of the column', NL.islandOverlapsPile(1160, 1400, 850, 1150), false)
})

group('garbage and empty footprints never claim an overlap', () => {
  eq('a non-numeric island edge', NL.islandOverlapsPile('x', 1000, 850, 1150), false)
  eq('a missing pile edge', NL.islandOverlapsPile(900, 1000, undefined, 1150), false)
  eq('a NaN island', NL.islandOverlapsPile(NaN, 1000, 850, 1150), false)
  eq('a zero-width island', NL.islandOverlapsPile(900, 900, 850, 1150), false)
  eq('a closed record with no footprint', NL.islandOverlapsPile(0, 0, 850, 1150), false)
})

// ---------------------------------------------------------------------------
section('pileDock - the pile clears an open island on its own screen')

group('no island is the bar dock unchanged', () => {
  eq('top', NL.pileDock(40, false, 500, 8), 40)
  eq('zero stays zero', NL.pileDock(0, false, 500, 8), 0)
  eq('garbage bar dock falls back to zero', NL.pileDock('x', false, 500, 8), 0)
})

group('an open island adopts its far edge plus one margin', () => {
  eq('top dock', NL.pileDock(40, true, 500, 8), 508)
  eq('a smaller island never pulls the pile into the bar', NL.pileDock(40, true, 20, 8), 40)
  eq('a tie holds the bar dock', NL.pileDock(40, true, 32, 8), 40)
})

group('garbage island numbers fall back to the bar dock', () => {
  eq('a non-numeric edge', NL.pileDock(40, true, 'x', 8), 40)
  eq('a negative edge', NL.pileDock(40, true, -5, 8), 40)
  eq('a non-numeric margin drops the rhythm', NL.pileDock(40, true, 500, 'x'), 500)
  eq('a negative bar dock reads as zero', NL.pileDock(-4, true, 500, 8), 508)
})

section('pileGeometry - one walk for every card offset and the stack height')
group('the offsets are the stack of card heights and gaps', () => {
  const cards = [
    { notifId: 1, cardHeight: 40 },
    { notifId: 2, cardHeight: 25 },
    { notifId: 3, cardHeight: 60 },
  ]
  const g = NL.pileGeometry(cards, 6)
  eq('the first card sits at the top', g.byId[1], 0)
  eq('the second clears the first and one gap', g.byId[2], 46)
  eq('the third clears both', g.byId[3], 77)
  eq('the total is the last bottom', g.total, 137)
  eq('the total is a number on the first card only', NL.pileGeometry([{ notifId: 9, cardHeight: 10 }], 6), { byId: { 9: 0 }, total: 10 })
  eq('an empty pile has no height', NL.pileGeometry([], 6).total, 0)
  eq('and no offsets', Object.keys(NL.pileGeometry([], 6).byId), [])
  eq('a non-array pile is empty', NL.pileGeometry(null, 6).total, 0)
  eq('a missing height is zero', NL.pileGeometry([{ notifId: 4 }, { notifId: 5, cardHeight: 10 }], 6).byId[5], 6)
  eq('a non-numeric gap is no gap', NL.pileGeometry(cards, 'x').byId[2], 40)
  eq('a null card takes its gap but writes no offset', Object.keys(NL.pileGeometry([null, { notifId: 6, cardHeight: 8 }], 4).byId), ['6'])
})

group('a vacating card frees its slot before it is gone', () => {
  const g = NL.pileGeometry([
    { notifId: 1, cardHeight: 40, vacating: true },
    { notifId: 2, cardHeight: 25 },
  ], 6)
  eq('the fading card keeps its own place', g.byId[1], 0)
  eq('the card after it starts at the freed slot', g.byId[2], 0)
  eq('the box still holds the fading card', g.total, 40)
})

group('a vacating card never shortens the box past a drawn card', () => {
  const mid = NL.pileGeometry([
    { notifId: 1, cardHeight: 100, vacating: true },
    { notifId: 2, cardHeight: 20 },
  ], 6)
  eq('the taller fading card sets the height', mid.total, 100)
  eq('the survivor is at the top', mid.byId[2], 0)
  const last = NL.pileGeometry([
    { notifId: 1, cardHeight: 25 },
    { notifId: 2, cardHeight: 100, vacating: true },
  ], 6)
  eq('a vacating last card still holds the box', last.total, 131)
  eq('and the card before it did not move', last.byId[1], 0)
})

section('entryById / pileSummaries - the tracked and drawn lookups')
group('entryById resolves a server id, never NaN', () => {
  const tracked = [{ notifId: 3, summary: 'a' }, { notifId: '7', summary: 'b' }]
  eq('a numeric hit', NL.entryById(tracked, 3).summary, 'a')
  eq('a numeric string id still matches', NL.entryById(tracked, 7).summary, 'b')
  eq('a miss', NL.entryById(tracked, 9), null)
  eq('a non-numeric id', NL.entryById(tracked, 'x'), null)
  eq('a null id is no entry', NL.entryById(tracked, null), null)
  eq('a null list', NL.entryById(null, 3), null)
  eq('a null row is skipped', NL.entryById([null, { notifId: 1 }], 1).notifId, 1)
})

group('pileSummaries reads the drawn order', () => {
  eq('top to bottom', NL.pileSummaries([
    { snapshot: { summary: 'first' } }, { snapshot: { summary: 'second' } },
  ]), ['first', 'second'])
  eq('a missing summary is empty', NL.pileSummaries([{ snapshot: {} }]), [''])
  eq('a missing snapshot is empty', NL.pileSummaries([null]), [''])
  eq('an empty pile', NL.pileSummaries([]), [])
  eq('a non-array pile', NL.pileSummaries(null), [])
  eq('a numeric summary is stringified', NL.pileSummaries([{ snapshot: { summary: 7 } }]), ['7'])
})

section('deadlineMs - the sender\'s own deadline, x-vb-timeout')
// A client that waits for an action (`notify-send -A`) bounds its wait by the
// D-Bus expire_timeout and exits at that mark, so a hover pause leaves a card
// whose buttons have nobody left to answer them. The hint moves the deadline
// onto the daemon's clock, which pauses; `-t 0` removes the client's timer.
group('a positive hint is the deadline', () => {
  eq('an int', NL.deadlineMs(0, false, 5000, { 'x-vb-timeout': 3000 }), 3000)
  eq('a numeric string reads too', NL.deadlineMs(0, false, 5000, { 'x-vb-timeout': '3000' }), 3000)
  eq('the hint beats the D-Bus figure', NL.deadlineMs(600000, false, 5000, { 'x-vb-timeout': 3000 }), 3000)
})

group('without a hint the ordinary policy answers', () => {
  eq('the D-Bus figure', NL.deadlineMs(4000, false, 5000, {}), 4000)
  eq('the server default for -1', NL.deadlineMs(-1, false, 5000, { 'x-vb-timeout': 0 }), 5000)
  eq('0 never expires', NL.deadlineMs(0, false, 5000, null), 0)
  eq('an unreadable hint is no hint', NL.deadlineMs(0, false, 5000, { 'x-vb-timeout': 'soon' }), 0)
  eq('a negative hint is no hint', NL.deadlineMs(0, false, 5000, { 'x-vb-timeout': -5 }), 0)
})

group('critical urgency is persistent whatever the hint says', () => {
  eq('the hint does not outrank urgency', NL.deadlineMs(0, true, 5000, { 'x-vb-timeout': 3000 }), 0)
})

// ---------------------------------------------------------------------------
section('urgencyOf - the urgency an in-process send asks for')
// ---------------------------------------------------------------------------
group('the three wire words, in any case', () => {
  eq('low', NL.urgencyOf('low'), 0)
  eq('normal', NL.urgencyOf('normal'), 1)
  eq('critical', NL.urgencyOf('critical'), 2)
  eq('spaces and capitals', NL.urgencyOf(' CRITICAL '), 2)
})

group('numbers pass through only inside the enum', () => {
  eq('0 low', NL.urgencyOf(0), 0)
  eq('1 normal', NL.urgencyOf(1), 1)
  eq('2 critical', NL.urgencyOf(2), 2)
  eq('outside the enum is normal', NL.urgencyOf(7), 1)
  eq('a fraction is not an urgency', NL.urgencyOf(1.5), 1)
})

group('nothing else is a claim, so the default answers', () => {
  eq('undefined', NL.urgencyOf(undefined), 1)
  eq('null', NL.urgencyOf(null), 1)
  eq('an unknown word', NL.urgencyOf('urgent'), 1)
  eq('a boolean', NL.urgencyOf(true), 1)
  eq('an object', NL.urgencyOf({}), 1)
  eq('an array', NL.urgencyOf([]), 1)
})

// ---------------------------------------------------------------------------
section('hintsFor - the hint map an in-process send carries')
// ---------------------------------------------------------------------------
group('an absent options object is no hints', () => {
  eq('null', NL.hintsFor(null), {})
  eq('undefined', NL.hintsFor(undefined), {})
  eq('no options', NL.hintsFor({}), {})
  eq('a non-object options value', NL.hintsFor('hints'), {})
})

group('the caller map is copied, never adopted', () => {
  const source = { value: 0.5, 'x-vb-vol': 20 }
  const hints = NL.hintsFor({ hints: source })
  eq('the values', hints, { value: 0.5, 'x-vb-vol': 20 })
  hints.value = 0.9
  eq('the caller map did not move', source.value, 0.5)
})

group('named options map onto the hint names the card reads', () => {
  eq('progress is value', NL.hintsFor({ progress: 0.4 }), { value: 0.4 })
  eq('vol is x-vb-vol', NL.hintsFor({ vol: 42 }), { 'x-vb-vol': 42 })
  eq('mute is x-vb-vol-muted', NL.hintsFor({ volMuted: false }), { 'x-vb-vol-muted': false })
  eq('hideMeta is x-vb-hide-meta', NL.hintsFor({ hideMeta: true }), { 'x-vb-hide-meta': true })
  eq('preview is a string', NL.hintsFor({ preview: 7 }), { 'x-vb-preview': '7' })
  eq('iconColor is a palette key', NL.hintsFor({ iconColor: 'orange' }), { 'x-vb-icon-color': 'orange' })
  eq('tag is trimmed into x-vb-tag', NL.hintsFor({ tag: ' slot ' }), { 'x-vb-tag': 'slot' })
})

group('a named option wins over the same key in the caller map', () => {
  eq('progress', NL.hintsFor({ hints: { value: 0.1 }, progress: 0.9 }), { value: 0.9 })
  eq('vol', NL.hintsFor({ hints: { 'x-vb-vol': 10 }, vol: 60 }), { 'x-vb-vol': 60 })
})

group('an absent option adds no key', () => {
  eq('a blank tag is no tag', NL.hintsFor({ tag: '   ' }), {})
  eq('explicit nulls add nothing', NL.hintsFor({ progress: null, vol: null }), {})
  eq('a non-object hints value', NL.hintsFor({ hints: 'value' }), {})
  eq('an array hints value', NL.hintsFor({ hints: [1, 2] }), {})
})

// ---------------------------------------------------------------------------
section('urgencyOf - the enumeration edges')
// ---------------------------------------------------------------------------
group('the enum boundaries are exact', () => {
  eq('-0 is Low, not "no urgency"', NL.urgencyOf(-0), 0)
  eq('0.0 is Low', NL.urgencyOf(0.0), 0)
  eq('3 is outside the enum', NL.urgencyOf(3), 1)
  eq('-1 is outside the enum', NL.urgencyOf(-1), 1)
  eq('2.0000001 is not Critical', NL.urgencyOf(2.0000001), 1)
  eq('NaN is not an urgency', NL.urgencyOf(NaN), 1)
  eq('Infinity is not an urgency', NL.urgencyOf(Infinity), 1)
  eq('-Infinity is not an urgency', NL.urgencyOf(-Infinity), 1)
})

group('the words are trimmed and case-folded', () => {
  eq('tab and newline around low', NL.urgencyOf('\tlow\n'), 0)
  eq('mixed-case critical', NL.urgencyOf('CrItIcAl'), 2)
  eq('normal is Normal', NL.urgencyOf('normal'), 1)
  eq('"NORMAL" is Normal', NL.urgencyOf(' NORMAL '), 1)
  eq('a numeric string is not an enum number', NL.urgencyOf('2'), 1)
  eq('an empty string is Normal', NL.urgencyOf(''), 1)
  eq('a blank string is Normal', NL.urgencyOf('   '), 1)
})

group('non-primitive values never claim an urgency', () => {
  eq('a boxed Number', NL.urgencyOf(new Number(2)), 1)
  eq('a one-element array', NL.urgencyOf([2]), 1)
  eq('an array of all three', NL.urgencyOf([0, 1, 2]), 1)
  eq('a function', NL.urgencyOf(() => 2), 1)
  eq('a symbol does not throw', NL.urgencyOf(Symbol('critical')), 1)
})

// ---------------------------------------------------------------------------
section('hintsFor - copy, precedence and the option edges')
// ---------------------------------------------------------------------------
group('the copy is shallow and own-key only', () => {
  const source = Object.create({ inherited: 1 })
  source.own = 2
  eq('inherited keys are not copied', NL.hintsFor({ hints: source }), { own: 2 })
  const sym = Symbol('hidden')
  const withSymbol = { own: 1, [sym]: 2 }
  eq('symbol keys are not hint names', NL.hintsFor({ hints: withSymbol }), { own: 1 })
  const nested = { deep: { a: 1 } }
  const copy = NL.hintsFor({ hints: nested })
  eq('a nested value keeps its reference', copy.deep === nested.deep, true)
  copy.deep.a = 2
  eq('so the documented copy is shallow', nested.deep.a, 2)
})

group('every named option has a zero/false spelling', () => {
  eq('progress 0', NL.hintsFor({ progress: 0 }), { value: 0 })
  eq('vol 0', NL.hintsFor({ vol: 0 }), { 'x-vb-vol': 0 })
  eq('volMuted false', NL.hintsFor({ volMuted: false }), { 'x-vb-vol-muted': false })
  eq('hideMeta false', NL.hintsFor({ hideMeta: false }), { 'x-vb-hide-meta': false })
  eq('preview empty is still a key', NL.hintsFor({ preview: '' }), { 'x-vb-preview': '' })
  eq('iconColor empty is still a key', NL.hintsFor({ iconColor: '' }), { 'x-vb-icon-color': '' })
  eq('preview 0 stringifies', NL.hintsFor({ preview: 0 }), { 'x-vb-preview': '0' })
  eq('iconColor 0 stringifies', NL.hintsFor({ iconColor: 0 }), { 'x-vb-icon-color': '0' })
})

group('the tag is stringified and trimmed', () => {
  eq('a number', NL.hintsFor({ tag: 0 }), { 'x-vb-tag': '0' })
  eq('a boolean', NL.hintsFor({ tag: false }), { 'x-vb-tag': 'false' })
  eq('a padded word', NL.hintsFor({ tag: '\n vol \t' }), { 'x-vb-tag': 'vol' })
  eq('null adds nothing', NL.hintsFor({ tag: null }), {})
  eq('undefined adds nothing', NL.hintsFor({ tag: undefined }), {})
})

group('the source and the options object are not mutated', () => {
  const source = { value: 0.1, 'x-vb-vol': 10, extra: 'kept' }
  const options = { hints: source, progress: 0.9, vol: 60, tag: ' slot ' }
  const hints = NL.hintsFor(options)
  eq('the caller map keeps its own value', source.value, 0.1)
  eq('the caller map keeps its own volume', source['x-vb-vol'], 10)
  eq('the caller map keeps its unrelated key', source.extra, 'kept')
  eq('the options object keeps its keys', Object.keys(options).sort(), ['hints', 'progress', 'tag', 'vol'])
  eq('the result keeps the unrelated hint', hints.extra, 'kept')
  eq('the result carries both overrides', [hints.value, hints['x-vb-vol'], hints['x-vb-tag']], [0.9, 60, 'slot'])
})

group('a null-prototype hint map is copied normally', () => {
  const source = Object.create(null)
  source.value = 0.25
  source.custom = 'x'
  eq('null-prototype keys', NL.hintsFor({ hints: source }), { value: 0.25, custom: 'x' })
})

group('a hostile __proto__ key cannot pollute Object.prototype', () => {
  const source = JSON.parse('{"__proto__":{"polluted":true},"safe":1}')
  const hints = NL.hintsFor({ hints: source })
  eq('the global prototype is untouched', ({}).polluted, undefined)
  eq('the safe own key survives', hints.safe, 1)
})

finish()
