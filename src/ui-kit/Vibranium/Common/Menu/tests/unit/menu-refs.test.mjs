#!/usr/bin/env node
// Suite: MenuRefs.js - the pure row-reference ordinal state machine.
//
// These tests never load QML. They pin the identity rules that the menu
// singleton's IPC gateway relies on: object-identity page ordinals, stable
// row refs for unchanged items, fresh ordinals on replacement or search
// re-projection, and wholesale retirement of search refs without touching
// normal page rows.

import path from 'node:path'
import { loadLib } from '../../../../../../../tests/shell/lib/qmlloader.mjs'
import {
  suite, section, group, eq, is, finish, SHELL_DIR,
} from '../../../../../../../tests/shell/lib/assert.mjs'

suite('menu-refs')

const R = loadLib(path.join(SHELL_DIR, '../src/ui-kit/Vibranium/Common/Menu/MenuRefs.js'))
const I = loadLib(path.join(SHELL_DIR, '../src/ui-kit/Vibranium/Common/Menu/MenuIpc.js'))

const makeRef = I.ref
const page = { id: 'main', items: [] }
const rowA = { uid: 'a', type: 'action', label: 'A' }
const rowB = { uid: 'b', type: 'action', label: 'B' }

section('page ordinals')
group('a page keeps its ordinal while the same object is present', () => {
  const first = R.pageOrdinal(R.empty(), page)
  eq('minted ordinal', 1, first.rec.ordinal)
  const second = R.pageOrdinal(first.state, page)
  is('same ordinal record', first.rec === second.rec, v => v)
  is('same state object', first.state === second.state, v => v)
})

group('replacing the object under an id mints a new ordinal', () => {
  const first = R.pageOrdinal(R.empty(), page)
  const replacement = { id: 'main', items: [] }
  const second = R.pageOrdinal(first.state, replacement)
  eq('new ordinal', 2, second.rec.ordinal)
  eq('published sequence', 2, second.state.pageOrdinalSeq)
  eq('old state is untouched', first.rec.page, page)
  eq('old ordinal still holds the old object', 1, first.state.refPages.main.ordinal)
})

group('invalid pages are refused without a write', () => {
  const state = R.empty()
  eq('null page', null, R.pageOrdinal(state, null).rec)
  eq('missing id', null, R.pageOrdinal(state, {}).rec)
  eq('non-string id', null, R.pageOrdinal(state, { id: 3 }).rec)
  is('state unchanged', R.pageOrdinal(state, null).state === state, v => v)
})

section('row refs')
group('a row ref is stable for the same item object', () => {
  const first = R.mintRowRef(R.empty(), rowA, page, [], false, 'host', 1, makeRef)
  eq('first ref', 'rhost.1.1.1', first.ref)
  const second = R.mintRowRef(first.state, rowA, page, [], false, 'host', 1, makeRef)
  eq('same ref', first.ref, second.ref)
  eq('one row ordinal', 1, second.state.rowOrdinalSeq)
  eq('recorded item', rowA, second.state.refsByValue[first.ref].item)
  eq('recorded page', 'main', second.state.refsByValue[first.ref].pageId)
})

group('a different item under the same uid gets a fresh ordinal', () => {
  const first = R.mintRowRef(R.empty(), rowA, page, [], false, 'host', 1, makeRef)
  const clone = { uid: 'a', type: 'action', label: 'A' }
  const second = R.mintRowRef(first.state, clone, page, [], false, 'host', 1, makeRef)
  eq('new ordinal', 'rhost.1.1.2', second.ref)
  eq('published sequence', 2, second.state.rowOrdinalSeq)
  eq('old ref still names the old object', rowA,
    second.state.refsByValue[first.ref].item)
  eq('new ref names the new object', clone,
    second.state.refsByValue[second.ref].item)
})

group('search hits are a distinct projection from page rows', () => {
  const plain = R.mintRowRef(R.empty(), rowA, page, [], false, 'host', 1, makeRef)
  const hit = R.mintRowRef(plain.state, rowA, page, [], true, 'host', 1, makeRef)
  eq('search ordinal', 'rhost.1.1.2', hit.ref)
  eq('search flag', true, hit.state.refsByValue[hit.ref].search)
  eq('plain flag', false, hit.state.refsByValue[plain.ref].search)
  const again = R.mintRowRef(hit.state, rowA, page, [], true, 'host', 1, makeRef)
  eq('repeat search hit reuses its ordinal', hit.ref, again.ref)
})

group('ancestors are copied so later mutations cannot change a ref', () => {
  const ancestors = [{ uid: 'g' }]
  const first = R.mintRowRef(R.empty(), rowA, page, ancestors, false, 'host', 1, makeRef)
  ancestors.push({ uid: 'h' })
  eq('one ancestor recorded', 1, first.state.refsByValue[first.ref].ancestors.length)
  eq('ancestor uid', 'g', first.state.refsByValue[first.ref].ancestors[0].uid)
})

group('invalid ref generations mint nothing', () => {
  const state = R.empty()
  eq('no open generation', null,
    R.mintRowRef(state, rowA, page, [], false, 'host', 0, makeRef).ref)
  eq('no ref published', 0,
    Object.keys(R.mintRowRef(state, rowA, page, [], false, 'host', 0, makeRef)
      .state.refsByValue).length)
})

section('draft batching')
group('a draft mints refs without touching the source state', () => {
  const base = R.empty()
  const draft = R.begin(base)
  const first = R.mintRowRefDraft(draft, rowA, page, [], false, 'host', 1, makeRef)
  const second = R.mintRowRefDraft(draft, rowB, page, [], false, 'host', 1, makeRef)
  eq('first draft ref', 'rhost.1.1.1', first)
  eq('second draft ref', 'rhost.1.1.2', second)
  eq('draft page ordinal', 1, draft.refPages.main.ordinal)
  eq('draft row sequence', 2, draft.rowOrdinalSeq)
  eq('draft records both refs', 2, Object.keys(draft.refsByValue).length)
  eq('source pages untouched', 0, Object.keys(base.refPages).length)
  eq('source refs untouched', 0, Object.keys(base.refsByValue).length)
  eq('source sequence untouched', 0, base.rowOrdinalSeq)
})

section('retiring search refs')
group('a re-ranked projection retires search rows and refs only', () => {
  const plain = R.mintRowRef(R.empty(), rowA, page, [], false, 'host', 1, makeRef)
  const other = R.mintRowRef(plain.state, rowB, page, [], false, 'host', 1, makeRef)
  const hit = R.mintRowRef(other.state, rowA, page, [], true, 'host', 1, makeRef)
  const retired = R.retireSearchRefs(hit.state)
  eq('search ref gone', undefined, retired.refsByValue[hit.ref])
  eq('plain ref kept', plain.ref, retired.refsByValue[plain.ref].ref)
  eq('second plain ref kept', other.ref, retired.refsByValue[other.ref].ref)
  eq('search row gone', undefined, retired.refPages.main.rows.a)
  eq('page ordinal preserved', retired.refPages.main.ordinal,
    hit.state.refPages.main.ordinal)
  eq('ordinal sequences preserved', hit.state.pageOrdinalSeq, retired.pageOrdinalSeq)
  eq('row ordinal sequence preserved', hit.state.rowOrdinalSeq, retired.rowOrdinalSeq)
})

group('retiring with no search refs is a no-op', () => {
  const plain = R.mintRowRef(R.empty(), rowA, page, [], false, 'host', 1, makeRef)
  is('same state object', R.retireSearchRefs(plain.state) === plain.state, v => v)
})

finish()
