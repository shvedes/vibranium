.pragma library

// Display-only grouping for the File Manager listing. The data rows stay in
// the shared sort order (FilePickerModel.sortRows / mergeRows); grouping
// partitions that order into bucket groups and emits synthetic group headers
// plus inert filler cells so the three uniform-geometry views keep their
// existing layout, hit-testing and virtualization contracts.
//
// Pure data in, data out: no Qt imports and no filesystem access, so the node
// test suite can load it through the same loader as the other .pragma files.

var KEYS = ["none", "name", "type", "size", "modified", "created"]
var CHUNK_SIZE = 128

var _DAY_MS = 24 * 60 * 60 * 1000
var _KIB = 1024
var _MIB = 1024 * 1024
var _GIB = 1024 * 1024 * 1024

function normalizeGroupKey(value) {
  const key = String(value ?? "")
  return KEYS.includes(key) ? key : "none"
}

function _text(value) {
  return String(value ?? "")
}

function _foldedCompare(a, b) {
  const x = _text(a).toLowerCase()
  const y = _text(b).toLowerCase()
  return x < y ? -1 : x > y ? 1 : 0
}

function _nameBucket(entry) {
  const name = _text(entry?.name)
  const first = name.length > 0 ? name.charAt(0).toUpperCase() : ""
  if (first >= "A" && first <= "Z")
    return { id: "letter:" + first, label: first,
      rank: 11 + first.charCodeAt(0) - "A".charCodeAt(0), unknown: false }
  if (first >= "0" && first <= "9")
    return { id: "digit:" + first, label: first,
      rank: 1 + Number(first), unknown: false }
  return { id: "symbol", label: "#", rank: 0, unknown: false }
}

function _typeBucket(entry) {
  const label = _text(entry?.typeLabel).trim()
  if (label === "" || label.toLowerCase() === "unknown")
    return { id: "type:unknown", label: "Unknown", rank: 0, unknown: true }
  return { id: "type:" + label.toLowerCase(), label: label, rank: 0, unknown: false }
}

function _sizeOf(entry) {
  if (entry === null || entry === undefined) return null
  if (entry.size === undefined || entry.size === null || entry.size === "") return null
  const size = Number(entry.size)
  return Number.isFinite(size) && size >= 0 ? size : null
}

function _sizeBucket(entry) {
  const size = _sizeOf(entry)
  if (size === null)
    return { id: "size:unspecified", label: "Unspecified", rank: 0, unknown: false }
  if (size === 0)
    return { id: "size:empty", label: "Empty", rank: 1, unknown: false }
  if (size < _KIB)
    return { id: "size:small", label: "Less than 1 KiB", rank: 2, unknown: false }
  if (size < _MIB)
    return { id: "size:kib", label: "1 KiB to 1 MiB", rank: 3, unknown: false }
  if (size < 16 * _MIB)
    return { id: "size:mib", label: "1 MiB to 16 MiB", rank: 4, unknown: false }
  if (size < 128 * _MIB)
    return { id: "size:medium", label: "16 MiB to 128 MiB", rank: 5, unknown: false }
  if (size < _GIB)
    return { id: "size:large", label: "128 MiB to 1 GiB", rank: 6, unknown: false }
  return { id: "size:huge", label: "1 GiB and larger", rank: 7, unknown: false }
}

function _startOfDay(date) {
  return new Date(date.getFullYear(), date.getMonth(), date.getDate()).getTime()
}

function _daysBack(date, days) {
  return new Date(date.getFullYear(), date.getMonth(), date.getDate() - days).getTime()
}

function _dateBucket(value, now) {
  if (value === undefined || value === null || value === "") {
    return { id: "date:unknown", label: "Unknown", rank: 7, unknown: true }
  }
  const ms = Number(value)
  if (!Number.isFinite(ms) || ms <= 0)
    return { id: "date:unknown", label: "Unknown", rank: 7, unknown: true }
  const nowDate = new Date(Number.isFinite(Number(now)) ? Number(now) : Date.now())
  if (ms >= _startOfDay(nowDate))
    return { id: "date:today", label: "Today", rank: 6, unknown: false }
  if (ms >= _daysBack(nowDate, 1))
    return { id: "date:yesterday", label: "Yesterday", rank: 5, unknown: false }
  if (ms >= _daysBack(nowDate, 7))
    return { id: "date:week", label: "Previous 7 days", rank: 4, unknown: false }
  if (ms >= _daysBack(nowDate, 30))
    return { id: "date:month", label: "Previous 30 days", rank: 3, unknown: false }
  const date = new Date(ms)
  const year = nowDate.getFullYear()
  if (date.getFullYear() === year)
    return { id: "date:year", label: "This year", rank: 2, unknown: false }
  if (date.getFullYear() === year - 1)
    return { id: "date:last-year", label: "Last year", rank: 1, unknown: false }
  return { id: "date:older", label: "Older", rank: 0, unknown: false }
}

function _bucket(entry, key, now) {
  if (key === "name") return _nameBucket(entry)
  if (key === "type") return _typeBucket(entry)
  if (key === "size") return _sizeBucket(entry)
  if (key === "modified") return _dateBucket(entry?.modified, now)
  if (key === "created") return _dateBucket(entry?.created, now)
  return null
}

// Classify one row into its group. Grouping is purely the selected key's
// bucket: foldersFirst and hiddenLast are row-level sort rules already encoded
// in the sorted input order, so they apply inside every group instead of
// fragmenting one bucket into duplicate folder/file/hidden headers.
function groupOf(entry, key, now) {
  const normalized = normalizeGroupKey(key)
  if (normalized === "none") return null
  const clock = now && typeof now === "object" ? now.now : now
  const bucket = _bucket(entry, normalized, clock)
  return {
    id: bucket.id,
    bucketId: bucket.id,
    label: bucket.label,
    rank: bucket.rank,
    unknown: bucket.unknown === true
  }
}

function _compareGroups(a, b, groupKey, sortKey, descending) {
  if (a.unknown !== b.unknown) return a.unknown ? 1 : -1
  let result = groupKey === "type"
    ? _foldedCompare(a.label, b.label)
    : a.rank - b.rank
  if (result !== 0 && groupKey === sortKey && descending === true)
    result = -result
  if (result !== 0) return result
  return _foldedCompare(a.bucketId, b.bucketId)
}

function _collapsedSet(options) {
  const collapsed = options && typeof options === "object" ? options.collapsed : null
  return collapsed && typeof collapsed === "object" ? collapsed : {}
}

function _headerEntry(group, first, collapsed) {
  return {
    groupHeader: true,
    groupId: group.id,
    label: group.label,
    count: group.rows.length,
    first: first === true,
    collapsed: collapsed === true,
    path: "group:" + group.id
  }
}

function _sectionPlaceholder(group) {
  return {
    collapsedPlaceholder: true,
    groupId: group.id,
    path: "collapsed:" + group.id
  }
}

function _collectGroups(rows, groupKey, options) {
  const list = Array.isArray(rows) ? rows : []
  const key = normalizeGroupKey(groupKey)
  const opts = options && typeof options === "object" ? options : {}
  const sortKey = String(opts.sortKey ?? "name")
  const descending = opts.descending === true
  const now = Number.isFinite(Number(opts.now)) ? Number(opts.now) : Date.now()
  const map = Object.create(null)
  const groups = []
  for (let i = 0; i < list.length; i++) {
    const row = list[i]
    const info = groupOf(row, key, now)
    if (info === null) continue
    let group = map[info.id]
    if (group === undefined) {
      group = {
        id: info.id,
        bucketId: info.bucketId,
        label: info.label,
        rank: info.rank,
        unknown: info.unknown,
        rows: []
      }
      map[info.id] = group
      groups.push(group)
    }
    group.rows.push(row)
  }
  groups.sort((a, b) => _compareGroups(a, b, key, sortKey, descending))
  return { key: key, list: list, groups: groups }
}

// Partition the already-sorted rows into group blocks for the grid views.
// Headers are ordinary single-cell entries; the model content does not depend
// on the live column/row geometry, so native views reflow on resize for free.
// Rows keep their input order inside each group, so foldersFirst/hiddenLast
// sort rules remain visible inside every group.
// Returns { display, groups }. With groupKey "none" display is the input
// array by reference and groups is empty, so callers can keep the ungrouped
// fast path byte-identical.
function projectDisplay(rows, groupKey, options) {
  const collected = _collectGroups(rows, groupKey, options)
  if (collected.key === "none") return { display: collected.list, groups: [] }
  const collapsed = _collapsedSet(options)
  const display = []
  const outGroups = []
  for (let i = 0; i < collected.groups.length; i++) {
    const group = collected.groups[i]
    const first = i === 0
    const folded = collapsed[group.id] === true
    const firstDisplayIndex = display.length
    display.push(_headerEntry(group, first, folded))
    if (!folded) {
      for (let r = 0; r < group.rows.length; r++) display.push(group.rows[r])
    }
    outGroups.push({
      id: group.id,
      label: group.label,
      count: group.rows.length,
      first: first,
      collapsed: folded,
      firstDisplayIndex: firstDisplayIndex,
      lastDisplayIndex: display.length - 1
    })
  }
  return { display: display, groups: outGroups }
}

// Details view uses native ListView sections: rows stay data-only, reordered
// into group blocks, with a parallel section label per row. Every group keeps
// one zero-height placeholder row so its section header survives collapse; a
// collapsed group hides its real rows while the section itself stays alive.
function projectSections(rows, groupKey, options) {
  const collected = _collectGroups(rows, groupKey, options)
  if (collected.key === "none") return { rows: collected.list, labels: [], groups: [] }
  const collapsed = _collapsedSet(options)
  const ordered = []
  const labels = []
  const outGroups = []
  for (let i = 0; i < collected.groups.length; i++) {
    const group = collected.groups[i]
    const folded = collapsed[group.id] === true
    const firstRowIndex = ordered.length
    ordered.push(_sectionPlaceholder(group))
    labels.push(group.label)
    if (!folded) {
      for (let r = 0; r < group.rows.length; r++) {
        ordered.push(group.rows[r])
        labels.push(group.label)
      }
    }
    outGroups.push({
      id: group.id,
      label: group.label,
      count: group.rows.length,
      first: i === 0,
      collapsed: folded,
      firstRowIndex: firstRowIndex,
      lastRowIndex: ordered.length - 1
    })
  }
  return { rows: ordered, labels: labels, groups: outGroups }
}

// Produce scalar chunk descriptors for the grouped grid views. Each chunk is
// a fixed-size slice of one group; the first chunk carries the group header.
// firstDisplayIndex points at the chunk's first real row in projectDisplay's
// flat array (which still contains one header slot per group).
function projectChunks(rows, groupKey, options) {
  const collected = _collectGroups(rows, groupKey, options)
  if (collected.key === "none") return []
  const collapsed = _collapsedSet(options)
  const chunks = []
  let flatIndex = 0
  for (let i = 0; i < collected.groups.length; i++) {
    const group = collected.groups[i]
    const folded = collapsed[group.id] === true
    const headerIndex = flatIndex
    flatIndex++
    const count = group.rows.length
    if (folded) {
      chunks.push({
        path: "chunk:" + group.id + ":0",
        groupId: group.id,
        label: group.label,
        count: count,
        collapsed: true,
        first: i === 0,
        showHeader: true,
        chunkCount: 0,
        firstDisplayIndex: headerIndex
      })
      continue
    }
    flatIndex += count
    const totalChunks = Math.max(1, Math.ceil(count / CHUNK_SIZE))
    for (let c = 0; c < totalChunks; c++) {
      const start = c * CHUNK_SIZE
      chunks.push({
        path: "chunk:" + group.id + ":" + c,
        groupId: group.id,
        label: group.label,
        count: count,
        collapsed: false,
        first: i === 0,
        showHeader: c === 0,
        chunkCount: Math.min(CHUNK_SIZE, count - start),
        firstDisplayIndex: headerIndex + 1 + start
      })
    }
  }
  return chunks
}

// Date-bucket helper exported for tests and future schedule-based refreshes.
function dateBucket(value, now) {
  return _dateBucket(value, now)
}
