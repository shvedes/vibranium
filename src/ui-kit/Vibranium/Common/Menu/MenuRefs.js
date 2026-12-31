.pragma library

// Stable row-reference registry for the menu IPC gateway, as pure functions
// over plain objects.
//
// A ref names an object identity, never a label or index. A page gets a fresh
// ordinal when the object under its id is replaced, and a row gets a fresh
// ordinal when the item object or its search-projection role changes, so a
// recycled uid or a re-ranked result can never inherit a stale ref. A
// re-ranked projection retires its search refs wholesale.
//
// The singleton owns the four maps/counters; this module only computes their
// next copy-on-write state. Callers publish the returned state when it differs
// from the input (or unconditionally, since the maps are replaced, never
// mutated) so bindings observe one authoritative write. `makeRef` is the
// caller's ref formatter (MenuIpc.ref), keeping the wire syntax in one owner.

function empty() {
  return {
    refPages: {},
    pageOrdinalSeq: 0,
    rowOrdinalSeq: 0,
    refsByValue: {}
  }
}

// Ordinal record for `page`, minting one when the page object is new or has
// been replaced under the same id.
function pageOrdinal(state, page) {
  if (!page || typeof page.id !== "string") return { state: state, rec: null }
  const rec = state.refPages[page.id]
  if (rec && rec.page === page) return { state: state, rec: rec }
  const ordinal = (Number(state.pageOrdinalSeq) || 0) + 1
  const next = { page: page, ordinal: ordinal, rows: Object.create(null) }
  const pages = Object.assign({}, state.refPages)
  pages[page.id] = next
  return {
    state: {
      refPages: pages,
      pageOrdinalSeq: ordinal,
      rowOrdinalSeq: state.rowOrdinalSeq,
      refsByValue: state.refsByValue
    },
    rec: next
  }
}

// Mint or refresh the ref for one row on `page`. Returns { state, ref }.
// `makeRef(incarnation, openGeneration, pageOrdinal, rowOrdinal)` formats the
// ref string and returns null when the generations are not valid.
function mintRowRef(state, item, page, ancestors, searchHit,
                    incarnation, openGeneration, makeRef) {
  if (!item || !item.uid || !page) return { state: state, ref: null }
  const step = pageOrdinal(state, page)
  let rec = step.rec
  if (!rec) return { state: state, ref: null }
  let row = rec.rows[item.uid]
  const isSearch = searchHit === true
  if (!row || row.item !== item || (isSearch && row.search !== true)) {
    const ordinal = (Number(step.state.rowOrdinalSeq) || 0) + 1
    row = { ordinal: ordinal, item: item, search: isSearch,
      ancestors: (ancestors || []).slice() }
    const rows = Object.assign(Object.create(null), rec.rows)
    rows[item.uid] = row
    const updatedRec = { page: rec.page, ordinal: rec.ordinal, rows: rows }
    const pages = Object.assign({}, step.state.refPages)
    pages[page.id] = updatedRec
    step.state = {
      refPages: pages,
      pageOrdinalSeq: step.state.pageOrdinalSeq,
      rowOrdinalSeq: ordinal,
      refsByValue: step.state.refsByValue
    }
    rec = updatedRec
  }
  const ref = makeRef(incarnation, openGeneration, rec.ordinal, row.ordinal)
  if (!ref) return { state: step.state, ref: null }
  const refs = Object.assign({}, step.state.refsByValue)
  refs[ref] = {
    item: item, page: page, pageId: page.id, uid: item.uid,
    ancestors: row.ancestors.slice(), ref: ref, search: isSearch
  }
  return {
    state: {
      refPages: step.state.refPages,
      pageOrdinalSeq: step.state.pageOrdinalSeq,
      rowOrdinalSeq: step.state.rowOrdinalSeq,
      refsByValue: refs
    },
    ref: ref
  }
}


// Begin a mutable draft of `state` for a listing that mints many row refs.
// The input state and its nested maps are not mutated; the draft owns copied
// top-level maps and per-page row maps, so one batch pays the copy once
// instead of once per row.
function begin(state) {
  const refPages = {}
  for (const id in state.refPages) {
    const rec = state.refPages[id]
    refPages[id] = {
      page: rec.page,
      ordinal: rec.ordinal,
      rows: Object.assign(Object.create(null), rec.rows)
    }
  }
  return {
    refPages: refPages,
    pageOrdinalSeq: state.pageOrdinalSeq,
    rowOrdinalSeq: state.rowOrdinalSeq,
    refsByValue: Object.assign({}, state.refsByValue),
    _dirty: false
  }
}

// Mint a row ref into a draft from begin(). Returns the ref string or null.
function mintRowRefDraft(state, item, page, ancestors, searchHit,
                         incarnation, openGeneration, makeRef) {
  if (!item || !item.uid || !page || typeof page.id !== "string") return null
  let rec = state.refPages[page.id]
  if (!rec || rec.page !== page) {
    const ordinal = (Number(state.pageOrdinalSeq) || 0) + 1
    rec = { page: page, ordinal: ordinal, rows: Object.create(null) }
    state.refPages[page.id] = rec
    state.pageOrdinalSeq = ordinal
    state._dirty = true
  }
  let row = rec.rows[item.uid]
  const isSearch = searchHit === true
  if (!row || row.item !== item || (isSearch && row.search !== true)) {
    const ordinal = (Number(state.rowOrdinalSeq) || 0) + 1
    row = { ordinal: ordinal, item: item, search: isSearch,
      ancestors: (ancestors || []).slice() }
    rec.rows[item.uid] = row
    state.rowOrdinalSeq = ordinal
    state._dirty = true
  }
  const ref = makeRef(incarnation, openGeneration, rec.ordinal, row.ordinal)
  if (!ref) return null
  const prev = state.refsByValue[ref]
  if (!prev || prev.item !== item || prev.search !== isSearch
      || prev.ancestors.length !== row.ancestors.length
      || prev.ancestors.some((v, i) => v !== row.ancestors[i])) {
    state.refsByValue[ref] = {
      item: item, page: page, pageId: page.id, uid: item.uid,
      ancestors: row.ancestors.slice(), ref: ref, search: isSearch
    }
    state._dirty = true
  }
  return ref
}

// Retire every search-projection ref. A re-ranked result set is a new
// projection: refs minted from the previous query must not address a hit in
// it even when the same uid comes back.
function retireSearchRefs(state) {
  let changed = false
  const pages = {}
  for (const id in state.refPages) {
    const rec = state.refPages[id]
    const rows = {}
    let pageChanged = false
    for (const uid in rec.rows) {
      if (rec.rows[uid].search === true) pageChanged = true
      else rows[uid] = rec.rows[uid]
    }
    if (pageChanged) changed = true
    pages[id] = pageChanged
      ? { page: rec.page, ordinal: rec.ordinal, rows: rows }
      : rec
  }
  const refs = {}
  for (const ref in state.refsByValue) {
    if (state.refsByValue[ref].search === true) changed = true
    else refs[ref] = state.refsByValue[ref]
  }
  if (!changed) return state
  return {
    refPages: pages,
    pageOrdinalSeq: state.pageOrdinalSeq,
    rowOrdinalSeq: state.rowOrdinalSeq,
    refsByValue: refs
  }
}

// .pragma library exports functions implicitly.
