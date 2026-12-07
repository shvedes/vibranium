// The text editor's pure layer: line geometry, cursor arithmetic, search and
// the font ladder. Nothing here owns a widget, so the window's status bar and
// gutter share one definition of a line instead of each counting newlines.

export const MIN_FONT_SIZE = 6
export const MAX_FONT_SIZE = 96
export const FONT_STEPS = [6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24,
  28, 32, 36, 42, 48, 56, 64, 72, 84, 96]
export const FIND_LIMIT = 10000
export const DEFAULT_FONT_FAMILY = "monospace"
export const BOM = "\uFEFF"

export function textOf(value) {
  return value === undefined || value === null ? "" : String(value)
}

// Files saved on another platform arrive with CRLF or bare CR. The editor
// stores one newline spelling, so "dirty" is about content rather than the
// line-ending convention of the file it was read from.
export function normalize(value) {
  let text = textOf(value)
  if (text.charAt(0) === BOM) text = text.slice(1)
  return text.replace(/\r\n?/g, "\n")
}

// 1-based line that contains `offset`. `starts` is the array analyze()
// produced; the window keeps one so a cursor move does not rescan the file.
export function lineOffset(starts, index) {
  return Array.isArray(starts) ? starts[index] : starts.at(index)
}

export function lineForOffset(starts, offset) {
  const list = starts && starts.length > 0 ? starts : [0]
  const position = Math.max(0, Math.floor(Number(offset) || 0))
  let low = 0
  let high = list.length - 1
  while (low < high) {
    const mid = (low + high + 1) >> 1
    if (lineOffset(list, mid) <= position) low = mid
    else high = mid - 1
  }
  return low + 1
}

export function offsetForLineStarts(starts, line) {
  const list = starts && starts.length > 0 ? starts : [0]
  const wanted = Math.max(1, Math.min(list.length, Math.floor(Number(line) || 1)))
  return lineOffset(list, wanted - 1)
}

export function titleForPath(path) {
  const value = textOf(path).replace(/\/+$/, "")
  const at = value.lastIndexOf("/")
  const name = at >= 0 ? value.slice(at + 1) : value
  return name === "" ? "Untitled" : name
}

export function isModified(value, saved) {
  return textOf(value) !== textOf(saved)
}

// Find the single replacement spanning the differences. Compare chunks in
// the string engine so the unchanged part never needs a JS character loop.
export function changedRange(before, after) {
  const limit = Math.min(before.length, after.length)
  let start = 0
  for (let step = 16384; step > 0; step >>= 1) {
    while (start + step <= limit
        && before.slice(start, start + step) === after.slice(start, start + step)) {
      start += step
    }
  }
  if (start === before.length && start === after.length) return null

  let oldEnd = before.length
  let newEnd = after.length
  for (let step = 16384; step > 0; step >>= 1) {
    while (Math.min(oldEnd, newEnd) - step >= start
        && before.slice(oldEnd - step, oldEnd) === after.slice(newEnd - step, newEnd)) {
      oldEnd -= step
      newEnd -= step
    }
  }
  // Keep the boundaries outside surrogate pairs for both Qt's cursor and
  // the byte count of the replacement.
  if (splitsSurrogate(before, start) || splitsSurrogate(after, start)) start--
  if (splitsSurrogate(before, oldEnd) || splitsSurrogate(after, newEnd)) {
    oldEnd++
    newEnd++
  }
  return { start, oldEnd, newEnd }
}

function splitsSurrogate(text, at) {
  const high = text.charCodeAt(at - 1)
  const low = text.charCodeAt(at)
  return high >= 0xD800 && high <= 0xDBFF && low >= 0xDC00 && low <= 0xDFFF
}

export function updateLineStarts(starts, range, inserted) {
  const first = lineForOffset(starts, range.start)
  const last = lineForOffset(starts, range.oldEnd)
  const middle = lineStartsOf(inserted)
  const shift = range.newEnd - range.oldEnd
  if (first === last && middle.length === 1 && shift === 0) return starts
  const next = starts.slice(0, first)
  for (let i = 1; i < middle.length; i++) next.push(range.start + middle[i])
  for (let i = last; i < starts.length; i++) next.push(starts[i] + shift)
  return next
}

// The gutter marks an edit against the saved document:
//   "modified"   - this line replaced saved content
//   "added"      - this line has no saved counterpart
//   "deleted"    - saved lines were removed just above this line
//   "deletedEnd" - saved lines were removed after the last line
// The table is indexed like the document's own lines (0-based).
var DIFF_MIDDLE_LIMIT = 1200
var DIFF_EDIT_LIMIT = 300

function _shortestEdit(a, b, limit) {
  const n = a.length
  const m = b.length
  const max = n + m
  const offset = max
  const v = new Int32Array(2 * max + 1)
  const trace = []
  const cap = Math.min(max, limit)
  for (let d = 0; d <= cap; d++) {
    trace.push(v.slice(0))
    for (let k = -d; k <= d; k += 2) {
      let x = 0
      if (k === -d || (k !== d && v[offset + k - 1] < v[offset + k + 1])) {
        x = v[offset + k + 1]
      } else {
        x = v[offset + k - 1] + 1
      }
      let y = x - k
      while (x < n && y < m && a[x] === b[y]) {
        x += 1
        y += 1
      }
      v[offset + k] = x
      if (x >= n && y >= m) return trace
    }
  }
  return null
}

function _backtrace(trace, n, m, offset) {
  let x = n
  let y = m
  const ops = []
  for (let d = trace.length - 1; d >= 0; d--) {
    const v = trace[d]
    const k = x - y
    let prevK = 0
    if (k === -d || (k !== d && v[offset + k - 1] < v[offset + k + 1])) {
      prevK = k + 1
    } else {
      prevK = k - 1
    }
    const prevX = v[offset + prevK]
    const prevY = prevX - prevK
    while (x > prevX && y > prevY) {
      ops.push({ op: "equal", ai: x - 1, bi: y - 1 })
      x -= 1
      y -= 1
    }
    if (d > 0) {
      if (x === prevX) {
        ops.push({ op: "insert", bi: y - 1 })
        y -= 1
      } else {
        ops.push({ op: "delete", ai: x - 1 })
        x -= 1
      }
    }
  }
  ops.reverse()
  return ops
}

export function lineDiff(saved, value) {
  const beforeText = textOf(saved)
  const afterText = textOf(value)
  const before = beforeText.split("\n")
  const after = afterText.split("\n")
  const marks = new Array(after.length)
  for (let i = 0; i < marks.length; i++) marks[i] = ""
  if (beforeText === afterText) return marks
  if (beforeText === "") {
    // Nothing is saved yet, so every line with content is a new line.
    for (let i = 0; i < after.length; i++) {
      if (after[i] !== "") marks[i] = "added"
    }
    return marks
  }

  // The common head and tail never need aligning; only the middle does.
  let head = 0
  while (head < before.length && head < after.length
      && before[head] === after[head]) head += 1
  let tail = 0
  while (tail < before.length - head && tail < after.length - head
      && before[before.length - 1 - tail] === after[after.length - 1 - tail]) tail += 1

  const a = before.slice(head, before.length - tail)
  const b = after.slice(head, after.length - tail)
  const trace = a.length + b.length <= DIFF_MIDDLE_LIMIT
    ? _shortestEdit(a, b, DIFF_EDIT_LIMIT) : null

  if (trace === null) {
    // Too different to align cheaply: the middle is one wholesale edit.
    for (let i = 0; i < b.length; i++) marks[head + i] = "modified"
    if (b.length === 0) {
      if (head < after.length) marks[head] = "deleted"
      else if (marks[after.length - 1] === "") marks[after.length - 1] = "deletedEnd"
    }
    return marks
  }

  const ops = _backtrace(trace, a.length, b.length, Math.max(0, a.length + b.length))
  let i = 0
  while (i < ops.length) {
    if (ops[i].op === "equal") {
      i += 1
      continue
    }
    const inserted = []
    let deleted = 0
    while (i < ops.length && ops[i].op !== "equal") {
      if (ops[i].op === "insert") inserted.push(ops[i].bi)
      else deleted += 1
      i += 1
    }
    // A saved line replaced by a new one is an edit; extra new lines are
    // additions, and leftover saved lines are a deletion at the boundary.
    const paired = Math.min(inserted.length, deleted)
    for (let j = 0; j < inserted.length; j++) {
      marks[head + inserted[j]] = j < paired ? "modified" : "added"
    }
    if (deleted > inserted.length) {
      const next = i < ops.length ? ops[i].bi : b.length
      const at = head + next
      if (at < after.length) {
        if (marks[at] === "") marks[at] = "deleted"
      } else if (marks[after.length - 1] === "") {
        marks[after.length - 1] = "deletedEnd"
      }
    }
  }
  return marks
}

export function diffRunMark(runs, line) {
  let low = 0
  let high = runs.length - 1
  while (low <= high) {
    const mid = (low + high) >> 1
    const run = runs[mid]
    if (line < run[0]) high = mid - 1
    else if (line >= run[1]) low = mid + 1
    else return run[2]
  }
  return ""
}

// Show the affected rows from a splice while the saved-text diff is pending.
// Both indexes contain the splice start. Leave any intact endpoint lines and
// their marks in place, shifting the marks below the edit by the row delta.
export function projectDiffRuns(runs, before, after, edit, length) {
  const [offset, removed, added] = edit
  const oldOffset = offset + removed.length
  const newOffset = offset + added.length
  let first = lineForOffset(before, offset) - 1
  let oldEnd = lineForOffset(before, oldOffset)
  let newEnd = lineForOffset(after, newOffset)
  if (oldOffset === lineOffset(before, oldEnd - 1)
      && newOffset === lineOffset(after, newEnd - 1)) {
    oldEnd--
    newEnd--
  } else if (removed === "" && added.startsWith("\n")
      && (oldOffset === lineOffset(before, first + 1) - 1
          || oldOffset === length - added.length)) {
    first++
  }

  const mark = diffRunMark(runs, first)
  if (oldEnd === first + 1 && newEnd === oldEnd
      && (mark === "modified" || mark === "added")) return runs

  const next = []
  function append(start, end, kind) {
    if (start >= end) return
    const last = next[next.length - 1]
    if (last && last[1] === start && last[2] === kind) last[1] = end
    else next.push([start, end, kind])
  }
  for (const [start, end, kind] of runs) {
    if (start >= first) break
    append(start, Math.min(end, first), kind)
  }
  const paired = Math.min(oldEnd, newEnd)
  append(first, paired, oldEnd === first + 1 && mark === "added" ? mark : "modified")
  append(paired, newEnd, "added")
  const shift = newEnd - oldEnd
  if (shift < 0 && newEnd < after.length && diffRunMark(runs, oldEnd) === "") {
    append(newEnd, newEnd + 1, "deleted")
  }
  for (const [start, end, kind] of runs) {
    if (end > oldEnd) append(Math.max(start, oldEnd) + shift, end + shift, kind)
  }
  return next
}

export function clampFontSize(value) {
  const size = Math.round(Number(value))
  if (!isFinite(size)) return 13
  return Math.max(MIN_FONT_SIZE, Math.min(MAX_FONT_SIZE, size))
}

export function stepFontSize(current, direction) {
  const value = clampFontSize(current)
  if (Number(direction) > 0) {
    for (let i = 0; i < FONT_STEPS.length; i++) {
      if (FONT_STEPS[i] > value) return FONT_STEPS[i]
    }
    return MAX_FONT_SIZE
  }
  for (let i = FONT_STEPS.length - 1; i >= 0; i--) {
    if (FONT_STEPS[i] < value) return FONT_STEPS[i]
  }
  return MIN_FONT_SIZE
}

// The editor's font list always starts with the generic monospace family, so
// a fresh profile and a host without Qt.fontFamilies() still get a usable
// choice. A saved family that is no longer installed resolves to that default.
function _familyList(families) {
  return families !== null && families !== undefined && typeof families.length === "number"
    ? families : []
}

export function fontChoices(families) {
  const available = _familyList(families)
  const out = [DEFAULT_FONT_FAMILY]
  for (let i = 0; i < available.length; i++) {
    const name = textOf(available[i])
    if (name !== "" && out.indexOf(name) === -1) out.push(name)
  }
  out.sort((a, b) => a === DEFAULT_FONT_FAMILY ? -1
    : b === DEFAULT_FONT_FAMILY ? 1 : a.localeCompare(b))
  return out
}

// A text editor's selector is a monospace list. Qt.fontFamilies() also returns
// aliases and proportional faces (Qt reports ~1,900 families here), which would
// make the menu unusable in a Repeater. Names are a hint, not a metric: the
// fallback resolver still accepts any installed family for a saved preference.
const MONOSPACE_HINT = /(mono|code|console|courier|fixed|terminal|iosevka|hack|fira|jetbrains|cascadia|menlo|consolas|inconsolata|anonymous|victor|openmono|monaco|andale|pragmata|geist|maple|commit)/i

export function monospaceFontChoices(families) {
  return fontChoices(families).filter(function(family) {
    return family === DEFAULT_FONT_FAMILY || MONOSPACE_HINT.test(family)
  })
}

export function resolveFontFamily(value, families) {
  const name = textOf(value)
  if (name === "" || name === DEFAULT_FONT_FAMILY) return DEFAULT_FONT_FAMILY
  const available = _familyList(families)
  return available.indexOf(name) === -1 ? DEFAULT_FONT_FAMILY : name
}

// UTF-8 byte length without a platform encoder: the status bar reports the
// document's real on-disk size, and a surrogate pair has to count as four
// bytes rather than two UTF-16 code units.
// JavaScript's \s set, as code units. One scan produces line starts, words and
// UTF-8 bytes together, so filling the status bar costs one pass per edit
// instead of three. The common ASCII checks stay inline because a helper call
// costs more than the few extra comparisons in this per-character loop.
function _isSpaceCode(code) {
  return code === 0x00A0 || code === 0x1680
    || (code >= 0x2000 && code <= 0x200A)
    || code === 0x2028 || code === 0x2029 || code === 0x202F
    || code === 0x205F || code === 0x3000 || code === 0xFEFF
}

// Line starts, found natively. indexOf walks the document in the engine and
// reports 29,608 positions for a 2.2 MB file in 4 ms, where reading the same
// text one character at a time costs 81 ms (measured in this engine).
export function lineStartsOf(value) {
  const text = textOf(value)
  const starts = [0]
  let at = -1
  while ((at = text.indexOf("\n", at + 1)) >= 0) starts.push(at + 1)
  return starts
}

export function isAscii(text) {
  return !/[^\x00-\x7F]/.test(text)
}

export function byteLength(text) {
  return isAscii(text) ? text.length : utf8BytesOf(text)
}

// UTF-8 length of a document that carries at least one non-ASCII character.
// Pure ASCII is `text.length`, which every caller takes as a fast path; the
// regex test that decides it is 2 ms on 2.2 MB.
export function utf8BytesOf(text) {
  let bytes = 0
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i)
    if (code < 0x80) bytes += 1
    else if (code < 0x800) bytes += 2
    else if (code >= 0xD800 && code <= 0xDBFF && i + 1 < text.length) {
      const low = text.charCodeAt(i + 1)
      if (low >= 0xDC00 && low <= 0xDFFF) {
        bytes += 4
        i++
      } else bytes += 3
    } else bytes += 3
  }
  return bytes
}

// The line index and the byte count alone: what an editor needs on every
// keystroke so the gutter and the caret stay true. 6 ms at 2.2 MB, against
// 205 ms for the whole analysis (measured).
export function scanLines(value) {
  const text = textOf(value)
  const starts = lineStartsOf(text)
  let longest = 0
  let columns = 0
  let tabs = 0
  let tab = text.indexOf("\t")
  for (let i = 0; i < starts.length; i++) {
    const end = i + 1 < starts.length ? starts[i + 1] - 1 : text.length
    const length = end - starts[i]
    if (length > longest) longest = length
    // At most eight columns per tab. Keep the bound per line so tab-heavy
    // documents do not get a scrollbar wider than their actual content.
    let extra = 0
    while (tab >= 0 && tab < end) {
      extra += 7
      tabs++
      tab = text.indexOf("\t", tab + 1)
    }
    columns = Math.max(columns, length + extra)
  }
  return {
    lineStarts: starts,
    longestLine: longest,
    columns: columns,
    tabs: tabs,
    bytes: byteLength(text)
  }
}

// Words are the one part of the analysis no native shortcut beats: matching
// /\S+/g costs 211 ms at 2.2 MB and splitting every whitespace run 78 ms,
// against 122 ms for this loop, which also keeps the exact definition of a
// word the status bar has always shown.
export function countWords(value) {
  const text = textOf(value)
  let words = 0
  let inWord = false
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i)
    const space = code === 32 || (code >= 9 && code <= 13)
      || (code > 127 && _isSpaceCode(code))
    if (space) inWord = false
    else if (!inWord) {
      words++
      inWord = true
    }
  }
  return words
}

export function analyze(value) {
  const text = textOf(value)
  const scan = scanLines(text)
  return {
    lineStarts: scan.lineStarts,
    lineCount: scan.lineStarts.length,
    longestLine: scan.longestLine,
    tabs: scan.tabs,
    words: countWords(text),
    bytes: scan.bytes
  }
}

export function formatBytes(value) {
  const bytes = Math.max(0, Math.floor(Number(value) || 0))
  if (bytes < 1024) return bytes + " B"
  const units = ["KB", "MB", "GB", "TB"]
  let size = bytes / 1024
  let unit = 0
  while (size >= 1024 && unit < units.length - 1) {
    size /= 1024
    unit++
  }
  const rounded = size >= 10 ? Math.round(size) : Math.round(size * 10) / 10
  return rounded + " " + units[unit]
}

// The status bar shows the home directory as `~`, the same abbreviation every
// shell prompt uses. Only a complete path segment is replaced, so `/home/user2`
// never becomes `~2`.
export function displayPath(path, home) {
  const value = textOf(path)
  const base = textOf(home).replace(/\/+$/, "")
  if (base === "") return value
  if (value === base) return "~"
  if (value.indexOf(base + "/") === 0) return "~" + value.slice(base.length)
  return value
}

// One wheel step as a clamped viewport offset. `delta` is the distance to
// subtract in the caller's unit — the window passes eight text rows per angle
// detent or a touchpad's pixel stream — and `unit` scales a caller that works
// in rows rather than pixels.
export function scrollOffset(contentY, contentHeight, viewHeight, delta, unit) {
  const maxY = Math.max(0, (Number(contentHeight) || 0) - (Number(viewHeight) || 0))
  const travel = Number(delta) * Math.max(1, Number(unit) || 1)
  const next = (Number(contentY) || 0) - travel
  return Math.max(0, Math.min(maxY, next))
}

// One frame of the viewport's approach toward the wheel target. Exponential
// easing retargets without restarting or overshooting, and the small velocity
// floor finishes the asymptotic tail. Pure so the burst behavior can be
// pinned without a live animation.
export function scrollStep(currentY, targetY, seconds, rate, minSpeed) {
  const current = Number(currentY) || 0
  const target = Number(targetY) || 0
  const diff = target - current
  if (Math.abs(diff) < 0.5) return target
  const dt = Math.max(0, Number(seconds) || 0)
  if (dt === 0) return current
  const factor = Math.min(0.6, dt * (Number(rate) || 30))
  let step = diff * factor
  const floor = Math.max(0, Number(minSpeed) || 0) * dt
  if (Math.abs(step) < floor) {
    step = Math.sign(diff) * Math.min(Math.abs(diff), floor)
  }
  return current + step
}

// A literal needle as a global RegExp. The editor's find and Vim's search
// both scan through this rule, so a query that looks like pattern syntax
// matches itself in either surface. A regex is used instead of lowercasing
// the document: lowercasing can change string length (for example `İ`), which
// would shift every later match index away from the original text and select
// the wrong rune.
export function literalPattern(query, matchCase) {
  const value = textOf(query)
  const specials = "\\^$.*+?()[]{}|"
  let escaped = ""
  for (let i = 0; i < value.length; i++) {
    if (specials.indexOf(value.charAt(i)) !== -1) escaped += "\\"
    escaped += value.charAt(i)
  }
  return new RegExp(escaped, matchCase === true ? "g" : "gi")
}

export function findNext(value, needle, from, matchCase) {
  const text = textOf(value)
  const query = textOf(needle)
  if (query === "") return null
  const pattern = literalPattern(query, matchCase)
  const start = Math.max(0, Math.min(text.length, Math.floor(Number(from) || 0)))
  pattern.lastIndex = start
  let match = pattern.exec(text)
  let wrapped = false
  if (match === null && start > 0) {
    pattern.lastIndex = 0
    match = pattern.exec(text)
    wrapped = match !== null
  }
  return match === null ? null
    : { start: match.index, length: match[0].length, wrapped: wrapped }
}

export function findPrevious(value, needle, from, matchCase) {
  const text = textOf(value)
  const query = textOf(needle)
  if (query === "") return null
  const pattern = literalPattern(query, matchCase)
  const before = Math.max(0, Math.min(text.length, Math.floor(Number(from) || 0)))
  let match = null
  let found = null
  while ((match = pattern.exec(text)) !== null) {
    if (match.index >= before) break
    found = match
  }
  let wrapped = false
  if (found === null && before < text.length) {
    pattern.lastIndex = before
    while ((match = pattern.exec(text)) !== null) found = match
    wrapped = found !== null
  }
  return found === null ? null
    : { start: found.index, length: found[0].length, wrapped: wrapped }
}

// Every non-overlapping match, in document order. Replace-all mutates from
// the end so an earlier replacement cannot move a later match.
export function findAll(value, needle, matchCase, limit) {
  const text = textOf(value)
  const query = textOf(needle)
  const out = []
  if (query === "") return out
  const pattern = literalPattern(query, matchCase)
  const cap = Math.max(1, Math.floor(Number(limit) || FIND_LIMIT))
  let match = null
  while (out.length < cap && (match = pattern.exec(text)) !== null) {
    out.push({ start: match.index, length: match[0].length, wrapped: false })
  }
  return out
}
