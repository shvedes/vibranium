.pragma library

// Pure browse-page layout and projection helpers for YtMusicController and
// its sibling state objects. No Qt, backend or RequestGate access: every
// function is a value transform so the same invariants are unit-testable
// in node-vm (yt-music-page-layout).

var DETAILS_NUM_W = 28
var DETAILS_THUMB_W = 40
var DETAILS_ALBUM_W = 150
var DETAILS_DURATION_W = 64
var DETAILS_BUTTONS_W = 108
var DETAILS_STREAMS_W = 84
var DETAILS_YEAR_W = 52
var CARD_GAP = 14
var CARD_MIN_W = 168

function cardColumnsForWidth(w, gap, minW) {
  const g = gap === undefined ? CARD_GAP : Number(gap)
  const m = minW === undefined ? CARD_MIN_W : Number(minW)
  const width = Math.max(0, Number(w) || 0)
  return Math.max(1, Math.floor((width + g) / (m + g)))
}

function cardWidthForWidth(w, gap, minW) {
  const g = gap === undefined ? CARD_GAP : Number(gap)
  const width = Math.max(0, Number(w) || 0)
  const cols = cardColumnsForWidth(width, g, minW)
  return Math.max(120, (width - (cols - 1) * g) / cols)
}

// Data columns exist iff some track actually carries that fact; secondary
// columns additionally hide at or below 900px row width.
function trackColumns(tracks, rowWidth) {
  const cols = { album: false, year: false, streams: false, duration: false }
  const list = tracks !== null && tracks !== undefined
    && typeof tracks.length === "number" ? tracks : []
  for (let i = 0; i < list.length; i++) {
    const t = list[i] ?? {}
    if (String(t.album ?? "") !== "") cols.album = true
    if (Number(t.year ?? 0) > 0) cols.year = true
    if (Number(t.plays ?? 0) > 0 || String(t.playsText ?? "") !== "")
      cols.streams = true
    if (Number(t.durationSec ?? 0) > 0) cols.duration = true
    if (cols.album && cols.year && cols.streams && cols.duration) break
  }
  if (Number(rowWidth) <= 900) {
    cols.album = false
    cols.year = false
    cols.streams = false
  }
  return cols
}

function detailsTitleWidth(rowWidth, columns, extraW, widths) {
  const w = Number(rowWidth) || 0
  const cols = columns ?? {}
  const dims = widths ?? {}
  const numW = dims.numW === undefined ? DETAILS_NUM_W : Number(dims.numW)
  const thumbW = dims.thumbW === undefined ? DETAILS_THUMB_W : Number(dims.thumbW)
  const buttonsW = dims.buttonsW === undefined ? DETAILS_BUTTONS_W : Number(dims.buttonsW)
  const albumW = dims.albumW === undefined ? DETAILS_ALBUM_W : Number(dims.albumW)
  const yearW = dims.yearW === undefined ? DETAILS_YEAR_W : Number(dims.yearW)
  const streamsW = dims.streamsW === undefined ? DETAILS_STREAMS_W : Number(dims.streamsW)
  const durationW = dims.durationW === undefined ? DETAILS_DURATION_W : Number(dims.durationW)
  let used = 16 + numW + thumbW + buttonsW + 12 * 4
    + Math.max(0, Number(extraW) || 0)
  if (cols.album === true) used += 12 + albumW
  if (cols.year === true) used += 12 + yearW
  if (cols.streams === true) used += 12 + streamsW
  if (cols.duration === true) used += 12 + durationW
  return Math.max(80, w - used)
}

// Stable index order over one loaded track list. Ties keep loaded order.
function trackOrder(source, col, descending) {
  const list = source !== null && source !== undefined
    && typeof source.length === "number" ? source : []
  const order = Array.from({ length: list.length }, (_, index) => index)
  const key = String(col ?? "")
  if (key === "" || key === "index") return order
  const dir = descending === true ? -1 : 1
  order.sort(function(a, b) {
    const ta = list[a] ?? {}
    const tb = list[b] ?? {}
    let cmp = 0
    if (key === "duration") {
      cmp = (Number(ta.durationSec ?? 0) || 0)
        - (Number(tb.durationSec ?? 0) || 0)
    } else if (key === "year") {
      cmp = (Number(ta.year ?? 0) || 0) - (Number(tb.year ?? 0) || 0)
    } else if (key === "streams") {
      const pa = ta.plays === undefined || ta.plays === null
        ? null : Number(ta.plays) || 0
      const pb = tb.plays === undefined || tb.plays === null
        ? null : Number(tb.plays) || 0
      if (pa === null && pb === null) cmp = 0
      else if (pa === null) cmp = dir
      else if (pb === null) cmp = -dir
      else cmp = (pa - pb) * dir
      if (cmp !== 0) return cmp
      return a - b
    } else {
      const keyA = key === "title" ? String(ta.title ?? "")
        : key === "artist" ? String(ta.artist ?? ta.subtitle ?? "")
        : String(ta.album ?? "")
      const keyB = key === "title" ? String(tb.title ?? "")
        : key === "artist" ? String(tb.artist ?? tb.subtitle ?? "")
        : String(tb.album ?? "")
      const sa = keyA.toLowerCase()
      const sb = keyB.toLowerCase()
      cmp = sa < sb ? -1 : sa > sb ? 1 : 0
    }
    if (cmp !== 0) return cmp * dir
    return a - b
  })
  return order
}

function sortTrackItems(items, column, descending) {
  const source = Array.isArray(items) ? items : []
  if (String(column ?? "") === "" || column === "index") return source
  return trackOrder(source, column, descending).map(index => source[index])
}

// Apply MusicBrainz disc counts ([13, 13]) to album track rows when the
// total matches; otherwise return the detail untouched.
function withDiscs(detail, layout) {
  if (detail === null || detail === undefined || !Array.isArray(layout) || layout.length < 2
      || !Array.isArray(detail.sections)) return detail
  const total = layout.reduce((sum, n) => sum + Number(n), 0)
  let count = 0
  for (const section of detail.sections)
    for (const item of (section.items ?? []))
      if (String(item.kind ?? "track") === "track") count++
  if (count !== total) return detail
  let running = 0
  const sections = detail.sections.map(function(section) {
    const items = (section.items ?? []).map(function(item) {
      if (String(item.kind ?? "track") !== "track") return item
      running++
      const global = Number(item.trackNumber) > 0 ? Number(item.trackNumber) : running
      let disc = 0
      let before = 0
      while (disc < layout.length && global > before + Number(layout[disc])) {
        before += Number(layout[disc])
        disc++
      }
      if (disc >= layout.length) return item
      return Object.assign({}, item, { discNumber: disc + 1, trackNumber: global - before })
    })
    return Object.assign({}, section, { items: items })
  })
  return Object.assign({}, detail, { sections: sections })
}

// True when the explore landing reply itself links the canonical targets.
function exploreLinksCanonical(sections) {
  const targets = ["FEmusic_charts", "FEmusic_new_releases",
    "FEmusic_moods_and_genres"]
  const list = Array.isArray(sections) ? sections : []
  for (let s = 0; s < list.length; s++) {
    const section = list[s]
    const more = section.more
    if (more !== null && more !== undefined
        && targets.indexOf(String(more.id ?? "")) >= 0) return true
    const title = String(section.title ?? "").toLowerCase()
    if (title.indexOf("chart") >= 0 || title.indexOf("new release") >= 0
        || title.indexOf("mood") >= 0) return true
    const items = Array.isArray(section.items) ? section.items : []
    for (let i = 0; i < items.length; i++) {
      if (targets.indexOf(String(items[i].id ?? "")) >= 0) return true
    }
  }
  return false
}

function podcastEpisodes(reply) {
  const out = []
  const sections = reply?.sections ?? []
  for (let i = 0; i < sections.length; i++) {
    const items = sections[i].items ?? []
    for (let j = 0; j < items.length; j++) {
      if (String(items[j].kind ?? "track") === "track")
        out.push(items[j])
    }
  }
  return out
}

function countAlbumTracks(detail) {
  let count = 0
  for (const section of detail?.sections ?? []) {
    for (const item of section.items ?? []) {
      if (String(item.kind ?? "track") === "track") count++
    }
  }
  return count
}

// Incrementally sync the HomePage ListModel backing array: report whether
// the change was a pure append and the rendered array to publish.
function syncHomeSections(sections, prev) {
  const secs = Array.isArray(sections) ? sections : []
  const before = Array.isArray(prev) ? prev : []
  let appendOnly = secs.length >= before.length
  for (let i = 0; appendOnly && i < before.length; i++)
    appendOnly = secs[i] === before[i]
  return {
    appendOnly: appendOnly,
    from: appendOnly ? before.length : 0,
    sections: secs,
    rendered: secs.slice()
  }
}

function tappedHomeChips(info, chip) {
  const wasSelected = chip.selected === true
  const chips = Array.isArray(info?.chips) ? info.chips : []
  const sameChip = function(c) {
    return String(c.params ?? "") === String(chip.params ?? "")
      && String(c.title ?? "") === String(chip.title ?? "")
  }
  return {
    params: wasSelected ? String(chip.deselectParams ?? "")
      : String(chip.params ?? ""),
    info: Object.assign({}, info, {
      chips: chips.map(function(c) {
        return Object.assign({}, c,
          { selected: !wasSelected && sameChip(c) })
      })
    })
  }
}
