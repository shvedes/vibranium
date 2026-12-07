.pragma library

// Vim's editing model, separated from the TextEdit that paints it. The window
// converts key events to the logical names below, applies the returned text
// and cursor, and owns the undo snapshots and native input sessions. Keeping
// the grammar here means motions, counts, operators and the command line are
// drivable from a test without a window or a keyboard.

var WORD = 1
var SPACE = 0

function textOf(value) {
  return value === undefined || value === null ? "" : String(value)
}

function clamp(value, low, high) {
  return Math.max(low, Math.min(high, value))
}

function lineStarts(text) {
  const starts = [0]
  for (let i = 0; i < text.length; i++) {
    if (text.charCodeAt(i) === 10) starts.push(i + 1)
  }
  return starts
}

function lineFor(starts, offset) {
  let low = 0
  let high = starts.length - 1
  const at = clamp(Number(offset) || 0, 0, starts[starts.length - 1])
  while (low < high) {
    const mid = (low + high + 1) >> 1
    if (starts[mid] <= at) low = mid
    else high = mid - 1
  }
  return low
}

function lineStart(text, offset) {
  const at = clamp(offset, 0, text.length)
  const nl = text.lastIndexOf("\n", Math.max(0, at - 1))
  return nl < 0 ? 0 : nl + 1
}

function lineEndOffset(text, offset) {
  const at = clamp(offset, 0, text.length)
  const nl = text.indexOf("\n", at)
  return nl < 0 ? text.length : nl
}

function firstNonBlank(text, offset) {
  const start = lineStart(text, offset)
  const end = lineEndOffset(text, start)
  let at = start
  while (at < end && (text.charAt(at) === " " || text.charAt(at) === "\t")) at++
  return at
}

function lineCount(text) {
  return lineStarts(text).length
}

function offsetAtLine(text, line) {
  const starts = lineStarts(text)
  const at = clamp(Math.floor(line), 1, starts.length)
  return starts[at - 1]
}

function codeClass(text, at, big) {
  const ch = text.charAt(at)
  if (at >= text.length || ch === "" || /\s/.test(ch)) return SPACE
  if (big) return WORD
  return /[A-Za-z0-9_]/.test(ch) ? WORD : 2
}

function wordForward(text, at, count, big) {
  let p = clamp(at, 0, text.length)
  for (let n = 0; n < count && p < text.length; n++) {
    const first = codeClass(text, p, big)
    if (first !== SPACE) {
      while (p < text.length && codeClass(text, p, big) === first) p++
    }
    while (p < text.length && codeClass(text, p, big) === SPACE) p++
  }
  return p
}

function wordBackward(text, at, count, big) {
  let p = clamp(at, 0, text.length)
  for (let n = 0; n < count && p > 0; n++) {
    p--
    while (p > 0 && codeClass(text, p, big) === SPACE) p--
    const cls = codeClass(text, p, big)
    while (p > 0 && codeClass(text, p - 1, big) === cls) p--
  }
  return p
}

function wordEnd(text, at, count, big) {
  let p = clamp(at, 0, text.length)
  for (let n = 0; n < count && p < text.length; n++) {
    // Normal mode often leaves the caret on the last character of a word.
    // Vim's e moves on to the end of the next word from there, so step off
    // the current run before looking for the next end. Starting inside a
    // word still lands on that word's own end.
    const startClass = codeClass(text, p, big)
    if (startClass !== SPACE
        && (p + 1 >= text.length || codeClass(text, p + 1, big) !== startClass)) {
      p++
    }
    while (p < text.length && codeClass(text, p, big) === SPACE) p++
    if (p >= text.length) break
    const cls = codeClass(text, p, big)
    while (p + 1 < text.length && codeClass(text, p + 1, big) === cls) p++
    if (n + 1 < count) p++
  }
  return p
}

function previousWordEnd(text, at, count, big) {
  let p = clamp(at, 0, text.length)
  for (let n = 0; n < count && p > 0; n++) {
    p--
    while (p > 0 && codeClass(text, p, big) === SPACE) p--
    while (p > 0 && text.charAt(p) === "\n") p--
    p = wordEnd(text, p, 1, big)
    if (n + 1 < count) p = Math.max(0, p + 1)
  }
  return p
}

function columnOf(text, offset) {
  return offset - lineStart(text, offset)
}

function offsetForColumn(text, line, column) {
  const start = offsetAtLine(text, line)
  const end = lineEndOffset(text, start)
  return Math.min(end, start + Math.max(0, column))
}

function moveLine(text, offset, delta, desired) {
  const starts = lineStarts(text)
  const line = clamp(lineFor(starts, offset) + delta, 0, starts.length - 1)
  const col = desired >= 0 ? desired : columnOf(text, offset)
  return offsetForColumn(text, line + 1, col)
}

function paragraphForward(text, offset) {
  let p = offset
  while (p < text.length && text.charAt(p) !== "\n") p++
  while (p < text.length) {
    if (text.charAt(p) === "\n" && (p + 1 >= text.length || text.charAt(p + 1) === "\n")) {
      p++
      break
    }
    p++
  }
  return Math.min(text.length, p)
}

function paragraphBackward(text, offset) {
  let p = Math.max(0, offset - 1)
  while (p > 0 && text.charAt(p) === "\n") p--
  while (p > 0 && text.charAt(p) !== "\n") p--
  if (p > 0) p--
  while (p > 0 && text.charAt(p) === "\n") p--
  return p
}

var BRACKETS = "()[]{}"

// Bracket jumps for the { and } motions. The cursor lands on the bracket
// itself, so a count walks the document one bracket at a time and an
// operator sees the same range Visual mode extends to.
function bracketForward(text, offset, count) {
  let p = clamp(offset, 0, text.length)
  for (let n = 0; n < count; n++) {
    p++
    while (p < text.length && BRACKETS.indexOf(text.charAt(p)) === -1) p++
  }
  return Math.min(p, text.length)
}

function bracketBackward(text, offset, count) {
  let p = clamp(offset, 0, text.length)
  for (let n = 0; n < count; n++) {
    p--
    while (p > 0 && BRACKETS.indexOf(text.charAt(p)) === -1) p--
  }
  return Math.max(0, p)
}

function matchBracket(text, offset) {
  const open = "([{"
  const close = ")]}"
  let p = offset
  while (p < text.length && open.indexOf(text.charAt(p)) === -1
         && close.indexOf(text.charAt(p)) === -1) p++
  if (p >= text.length) return offset
  const ch = text.charAt(p)
  const isOpen = open.indexOf(ch) !== -1
  const pair = isOpen ? close.charAt(open.indexOf(ch)) : open.charAt(close.indexOf(ch))
  let depth = 0
  for (let i = p; i >= 0 && i < text.length; i += isOpen ? 1 : -1) {
    if (text.charAt(i) === ch) depth++
    else if (text.charAt(i) === pair) {
      depth--
      if (depth === 0) return i
    }
  }
  return offset
}

function wordUnderCursor(text, offset) {
  if (text.length === 0) return ""
  let p = clamp(offset, 0, text.length - 1)
  if (codeClass(text, p, false) !== WORD) {
    while (p < text.length && codeClass(text, p, false) !== WORD) p++
  }
  const start = wordBackward(text, p + 1, 1, false)
  let end = start
  while (end < text.length && codeClass(text, end, false) === WORD) end++
  return text.slice(start, end)
}

function searchIn(text, query, from, direction, matchCase) {
  const needle = textOf(query)
  if (needle === "") return null
  const sensitive = matchCase === true || /[A-Z]/.test(needle)
  const specials = "\\^$.*+?()[]{}|"
  let escaped = ""
  for (let i = 0; i < needle.length; i++) {
    if (specials.indexOf(needle.charAt(i)) !== -1) escaped += "\\"
    escaped += needle.charAt(i)
  }
  // Regex matching keeps indices in the original string; lowercasing can
  // lengthen a character (İ) and shift every later match by a code unit.
  const pattern = new RegExp(escaped, sensitive ? "g" : "gi")
  if (direction >= 0) {
    pattern.lastIndex = clamp(from, 0, text.length)
    let match = pattern.exec(text)
    if (match === null && from > 0) {
      pattern.lastIndex = 0
      match = pattern.exec(text)
    }
    return match === null ? null : match.index
  }
  // Scan forward so the result is the last match before the cursor, then
  // wrap to the document end only when there is no earlier match.
  const start = clamp(from, 0, text.length)
  let match = null
  let found = null
  while ((match = pattern.exec(text)) !== null) {
    if (match.index >= start) break
    found = match
  }
  if (found === null && from < text.length) {
    pattern.lastIndex = start
    while ((match = pattern.exec(text)) !== null) found = match
  }
  return found === null ? null : found.index
}

function copyState(state) {
  const base = state || {}
  return {
    text: textOf(base.text),
    cursor: clamp(Number(base.cursor) || 0, 0, textOf(base.text).length),
    mode: base.mode || "normal",
    count: base.count || "",
    operator: base.operator || "",
    opCount: Number(base.opCount) || 1,
    pending: base.pending || "",
    pendingArg: base.pendingArg || "",
    anchor: clamp(Number(base.anchor) || 0, 0, textOf(base.text).length),
    desiredColumn: base.desiredColumn === undefined ? -1 : Number(base.desiredColumn),
    registerName: base.registerName || "",
    register: base.register || "",
    registerLinewise: base.registerLinewise === true,
    // A yank is the only operation that should reach the system clipboard.
    // The window watches this serial so delete/change, which also fill the
    // Vim register, never masquerade as a copy.
    clipboard: base.clipboard || "",
    yankSerial: Number(base.yankSerial) || 0,
    registers: base.registers ? Object.assign({}, base.registers) : {},
    command: base.command || "",
    commandCursor: Number(base.commandCursor) || 0,
    commandPrefix: base.commandPrefix || ":",
    lastSearch: base.lastSearch || "",
    lastSearchDirection: base.lastSearchDirection === -1 ? -1 : 1,
    // The pattern hlsearch keeps painted after the prompt closes. lastSearch
    // stays for n/N and :s; only the highlight is cleared by :noh, Escape or
    // entering insert mode.
    highlightSearch: base.highlightSearch || "",
    replace: base.replace === true,
    lastFind: base.lastFind ? Object.assign({}, base.lastFind) : null,
    message: "",
    action: null,
    viewTopLine: Number(base.viewTopLine) || 1,
    viewBottomLine: Number(base.viewBottomLine) || 1
  }
}

function initial(text, cursor) {
  return copyState({ text: text, cursor: cursor })
}

function output(state, edited) {
  // Insert mode has no search highlight: the prompt's match painting is a
  // normal/visual affordance, and the user asked for it to clear on insert.
  if (state.mode === "insert") state.highlightSearch = ""
  const out = {
    state: state,
    text: state.text,
    cursor: clamp(state.cursor, 0, state.text.length),
    mode: state.mode,
    message: state.message,
    action: state.action,
    edited: edited === true,
    snapshot: edited === true,
    beep: false,
    selectionStart: -1,
    selectionEnd: -1,
    linewise: false
  }
  if (state.mode === "visual" || state.mode === "visualLine") {
    const range = visualRange(state)
    out.selectionStart = range.start
    out.selectionEnd = range.end
    out.linewise = state.mode === "visualLine"
  }
  return out
}

function visualRange(state) {
  let start = Math.min(state.anchor, state.cursor)
  let end = Math.max(state.anchor, state.cursor)
  if (state.mode === "visualLine") {
    start = lineStart(state.text, start)
    const last = lineEndOffset(state.text, end)
    end = last < state.text.length ? last + 1 : last
  } else {
    end = Math.min(state.text.length, end + 1)
  }
  return { start: start, end: end }
}

function countOf(state) {
  const value = parseInt(state.count, 10)
  return isFinite(value) && value > 0 ? value : 1
}

function clearCount(state) {
  state.count = ""
}

function lineRange(text, firstLine, lastLine) {
  const starts = lineStarts(text)
  const a = clamp(firstLine, 0, starts.length - 1)
  const b = clamp(lastLine, 0, starts.length - 1)
  const start = starts[a]
  const end = lineEndOffset(text, starts[b])
  return { start: start, end: end < text.length ? end + 1 : end }
}

function normaliseCursor(state) {
  state.cursor = clamp(state.cursor, 0, state.text.length)
  if (state.text.length === 0) {
    state.cursor = 0
    return
  }
  if (state.mode === "normal" || state.mode === "visual" || state.mode === "visualLine") {
    if (state.cursor === state.text.length && state.text.charAt(state.text.length - 1) !== "\n") {
      state.cursor = state.text.length - 1
    }
  }
}

function setText(state, text, cursor) {
  state.text = text
  state.cursor = cursor
  normaliseCursor(state)
}

function deleteRange(state, start, end) {
  const a = clamp(start, 0, state.text.length)
  const b = clamp(end, 0, state.text.length)
  if (b <= a) return false
  setText(state, state.text.slice(0, a) + state.text.slice(b), a)
  return true
}

function yank(state, start, end, linewise) {
  const a = clamp(start, 0, state.text.length)
  const b = clamp(end, 0, state.text.length)
  if (b <= a) return false
  const value = state.text.slice(a, b)
  state.register = value
  state.registerLinewise = linewise === true
  state.registers["\""] = value
  state.registers["0"] = value
  if (state.registerName !== "") {
    const name = state.registerName
    if (/[A-Z]/.test(name)) {
      const lower = name.toLowerCase()
      const prior = state.registers[lower] || ""
      state.registers[lower] = prior + value
      state.register = state.registers[lower]
    } else {
      state.registers[name] = value
    }
    state.registerName = ""
  }
  return true
}

function paste(state, before, linewise) {
  const name = state.registerName === "" ? "" : String(state.registerName)
  const lookup = name !== "" && /[A-Z]/.test(name) ? name.toLowerCase() : name
  const value = name === "" ? state.register : (state.registers[lookup] || "")
  // A register prefix belongs to the put it selects; never carry it into a
  // later yank or delete.
  state.registerName = ""
  if (value === "") return false
  // Named registers carry their own shape; the unnamed register keeps the
  // flag the yank/delete set.
  const asLinewise = name === "" ? linewise === true
    : value.charAt(value.length - 1) === "\n"
  let at = state.cursor
  if (asLinewise) {
    if (before) at = lineStart(state.text, at)
    else {
      const end = lineEndOffset(state.text, at)
      at = end < state.text.length ? end + 1 : end
    }
    if (at === state.text.length && state.text.length > 0
        && state.text.charAt(state.text.length - 1) !== "\n") {
      state.text += "\n"
      at = state.text.length
    }
    const body = value.charAt(value.length - 1) === "\n" ? value : value + "\n"
    const next = state.text.slice(0, at) + body + state.text.slice(at)
    setText(state, next, at)
    return true
  }
  at = before ? at : Math.min(state.text.length, at + 1)
  setText(state, state.text.slice(0, at) + value + state.text.slice(at), at)
  return true
}

function indentRange(state, start, end, outdent) {
  const text = state.text
  const starts = lineStarts(text)
  const first = lineFor(starts, start)
  const last = lineFor(starts, Math.max(start, end - 1))
  const lines = text.split("\n")
  for (let i = first; i <= last; i++) {
    if (outdent) {
      if (lines[i].charAt(0) === " ") lines[i] = lines[i].slice(1)
      if (lines[i].charAt(0) === " ") lines[i] = lines[i].slice(1)
    } else {
      lines[i] = "  " + lines[i]
    }
  }
  const next = lines.join("\n")
  const lineStartAt = offsetAtLine(next, first + 1)
  setText(state, next, lineStartAt)
  return next !== text
}

// Join the cursor's line with the next `joins` lines, Vim's J and gJ. Each
// join removes the newline and the next line's indent; J inserts one space.
// A count of n joins n lines, so plain J (count 1) joins one pair.
function joinLines(state, joins, withSpace) {
  let changed = false
  for (let n = 0; n < joins; n++) {
    const end = lineEndOffset(state.text, state.cursor)
    if (end >= state.text.length) break
    let next = end + 1
    while (next < state.text.length && (state.text.charAt(next) === " "
           || state.text.charAt(next) === "\t")) next++
    const before = state.text
    const spacer = withSpace === true && next < before.length ? " " : ""
    setText(state, before.slice(0, end) + spacer + before.slice(next), end)
    if (state.text === before) break
    changed = true
  }
  return changed
}

function toggleCase(text, start, end, upper) {
  let out = ""
  for (let i = start; i < end; i++) {
    const ch = text.charAt(i)
    out += upper === true ? ch.toUpperCase()
      : upper === false ? ch.toLowerCase()
      : ch === ch.toLowerCase() ? ch.toUpperCase() : ch.toLowerCase()
  }
  return text.slice(0, start) + out + text.slice(end)
}

// ---------------------------------------------------------------- motions

function motion(state, key) {
  const text = state.text
  const at = state.cursor
  const count = countOf(state)
  let pos = at
  let linewise = false
  let inclusive = false

  switch (key) {
    case "h":
    case "Left":
      for (let i = 0; i < count; i++) {
        const start = lineStart(text, pos)
        if (pos > start) pos--
        else break
      }
      break
    case "l":
    case "Right":
      for (let i = 0; i < count; i++) {
        const end = lineEndOffset(text, pos)
        if (pos < end) pos++
        else break
      }
      break
    case "j":
    case "Down":
      if (state.desiredColumn < 0) state.desiredColumn = columnOf(text, at)
      pos = moveLine(text, at, count, state.desiredColumn)
      linewise = true
      break
    case "k":
    case "Up":
      if (state.desiredColumn < 0) state.desiredColumn = columnOf(text, at)
      pos = moveLine(text, at, -count, state.desiredColumn)
      linewise = true
      break
    case "0":
    case "Home":
      pos = lineStart(text, at)
      break
    case "^":
      pos = firstNonBlank(text, at)
      break
    case "$":
    case "End":
      pos = lineEndOffset(text, at)
      if (pos > lineStart(text, at)) pos--
      inclusive = true
      break
    case "w":
      pos = wordForward(text, at, count, false)
      break
    case "W":
      pos = wordForward(text, at, count, true)
      break
    case "b":
      pos = wordBackward(text, at, count, false)
      break
    case "B":
      pos = wordBackward(text, at, count, true)
      break
    case "e":
      pos = wordEnd(text, at, count, false)
      inclusive = true
      break
    case "E":
      pos = wordEnd(text, at, count, true)
      inclusive = true
      break
    case "g":
      return null
    case "G":
      pos = offsetAtLine(text, state.count === "" ? lineCount(text) : count)
      pos = firstNonBlank(text, pos)
      linewise = true
      break
    case "{":
      pos = bracketBackward(text, at, count)
      break
    case "}":
      pos = bracketForward(text, at, count)
      break
    case "[":
      pos = paragraphBackward(text, at)
      break
    case "]":
      pos = paragraphForward(text, at)
      break
    case "%":
      pos = matchBracket(text, at)
      inclusive = true
      break
    case "PageDown":
    case "C-f":
      if (state.desiredColumn < 0) state.desiredColumn = columnOf(text, at)
      pos = moveLine(text, at, Math.max(1, Math.floor(state.viewBottomLine - state.viewTopLine)), state.desiredColumn)
      linewise = true
      break
    case "PageUp":
    case "C-b":
      if (state.desiredColumn < 0) state.desiredColumn = columnOf(text, at)
      pos = moveLine(text, at, -Math.max(1, Math.floor(state.viewBottomLine - state.viewTopLine)), state.desiredColumn)
      linewise = true
      break
    case "H":
      pos = offsetAtLine(text, state.viewTopLine)
      pos = firstNonBlank(text, pos)
      linewise = true
      break
    case "M":
      pos = offsetAtLine(text, Math.floor((state.viewTopLine + state.viewBottomLine) / 2))
      pos = firstNonBlank(text, pos)
      linewise = true
      break
    case "L":
      pos = offsetAtLine(text, state.viewBottomLine)
      pos = firstNonBlank(text, pos)
      linewise = true
      break
    default:
      return null
  }

  if (key !== "j" && key !== "k" && key !== "Down" && key !== "Up"
      && key !== "PageDown" && key !== "PageUp" && key !== "C-f" && key !== "C-b") {
    state.desiredColumn = -1
  }
  clearCount(state)
  return { pos: clamp(pos, 0, text.length), linewise: linewise, inclusive: inclusive }
}

function findCharacter(state, key, character, count, from) {
  const text = state.text
  const lineStartAt = lineStart(text, state.cursor)
  const lineEndAt = lineEndOffset(text, state.cursor)
  const step = key === "f" || key === "t" ? 1 : -1
  let at = from === undefined
    ? state.cursor : clamp(Number(from) || 0, 0, text.length)
  let found = -1
  for (let n = 0; n < count; n++) {
    found = -1
    at += step
    while (at >= lineStartAt && at <= lineEndAt) {
      if (text.charAt(at) === character) {
        found = at
        break
      }
      at += step
    }
    if (found < 0) {
      // A failed search still consumed the count the user typed before it.
      clearCount(state)
      return null
    }
  }
  const target = key === "t" ? found - 1 : key === "T" ? found + 1 : found
  state.cursor = target
  state.desiredColumn = -1
  clearCount(state)
  return { pos: clamp(target, 0, text.length), linewise: false,
    inclusive: key === "f" || key === "F" }
}

// ---------------------------------------------------------------- operators

function rangeForMotion(state, start, m, linewiseOverride) {
  let a = start
  let b = m.pos
  const linewise = linewiseOverride === true || m.linewise === true
  if (linewise) {
    a = lineStart(state.text, Math.min(a, b))
    const last = lineEndOffset(state.text, Math.max(a, b))
    b = last < state.text.length ? last + 1 : last
  } else {
    if (b < a) {
      const swap = a
      a = b
      b = swap
    }
    if (m.inclusive) b = Math.min(state.text.length, b + 1)
  }
  return { start: clamp(a, 0, state.text.length), end: clamp(b, 0, state.text.length), linewise: linewise }
}

function applyOperator(state, key, range) {
  const a = range.start
  const b = range.end
  if (b <= a && key !== "c" && key !== "s") return false
  if (key === "y") {
    yank(state, a, b, range.linewise)
    state.clipboard = state.text.slice(a, b)
    state.yankSerial = (Number(state.yankSerial) || 0) + 1
    state.cursor = a
    return false
  }
  if (key === "d") {
    yank(state, a, b, range.linewise)
    if (!deleteRange(state, a, b)) return false
    return true
  }
  if (key === "c") {
    yank(state, a, b, range.linewise)
    deleteRange(state, a, b)
    state.mode = "insert"
    state.cursor = a
    state.message = "-- INSERT --"
    return true
  }
  if (key === ">" || key === "<") {
    return indentRange(state, a, b, key === "<")
  }
  if (key === "gu" || key === "gU" || key === "g~") {
    const upper = key === "gU" ? true : key === "gu" ? false : null
    const before = state.text
    setText(state, toggleCase(before, a, b, upper), a)
    // Compare against the text from before setText: comparing with
    // state.text after the write always said "unchanged", which hid the
    // edit from the undo stack and the dirty flag.
    return state.text !== before
  }
  return false
}

function operatorKey(state, key) {
  const text = state.text
  if (key === "Escape") {
    state.operator = ""
    state.pending = ""
    state.count = ""
    return null
  }
  if (key === "i" || key === "a") {
    state.pending = "textObject"
    state.pendingArg = key
    return null
  }
  if (/^[1-9]$/.test(key) || (key === "0" && state.count !== "")) {
    state.count += key
    return null
  }
  if (key === "g" && (state.operator === "gu" || state.operator === "gU"
      || state.operator === "g~")) {
    return null
  }
  if (key === "g") {
    state.pending = "operatorG"
    return null
  }
  const count = countOf(state)
  let range = null
  if (key === state.operator.charAt(state.operator.length - 1)) {
    const line = lineFor(lineStarts(text), state.cursor)
    const last = line + count * state.opCount - 1
    if (state.operator === "c") {
      // cc keeps the line's newline, so the empty line is what insert mode
      // edits; dd deletes the newline and collapses the line.
      range = { start: lineStart(text, offsetAtLine(text, line + 1)),
        end: lineEndOffset(text, offsetAtLine(text, last + 1)), linewise: true }
    } else {
      range = lineRange(text, line, last)
      range.linewise = true
    }
  } else {
    const m = motion(state, key)
    if (m === null) {
      state.operator = ""
      state.count = ""
      return null
    }
    range = rangeForMotion(state, state.cursor, m)
  }
  const op = state.operator
  const start = range.start
  const changed = applyOperator(state, op, range)
  state.operator = ""
  state.count = ""
  state.pending = ""
  state.opCount = 1
  state.anchor = start
  if (state.mode !== "insert") normaliseCursor(state)
  return output(state, changed)
}

// Text objects: iw/aw, quotes, brackets and paragraphs. `around` includes one
// trailing separator where that is what makes the object repeatable.
function textObject(state, around, key) {
  const text = state.text
  const at = state.cursor
  let start = at
  let end = at
  if (key === "w") {
    if (text.length === 0) return null
    const cls = codeClass(text, at, false)
    if (cls === SPACE) {
      while (start > 0 && codeClass(text, start - 1, false) === SPACE) start--
      while (end < text.length && codeClass(text, end, false) === SPACE) end++
      if (around) {
        while (end < text.length && codeClass(text, end, false) !== SPACE) end++
      }
    } else {
      while (start > 0 && codeClass(text, start - 1, false) === cls) start--
      while (end < text.length && codeClass(text, end, false) === cls) end++
      if (around) {
        while (end < text.length && codeClass(text, end, false) === SPACE) end++
      }
    }
  } else if (key === "p") {
    let first = lineStart(text, at)
    start = first
    if (around) {
      while (start > 0 && text.charAt(start - 1) === "\n"
             && start - 1 > 0 && text.charAt(start - 2) === "\n") start--
    }
    while (end < text.length) {
      const nl = text.indexOf("\n", end)
      if (nl < 0) {
        end = text.length
        break
      }
      if (nl + 1 < text.length && text.charAt(nl + 1) === "\n") {
        end = around ? nl + 2 : nl
        break
      }
      end = nl + 1
    }
    if (end === at) end = text.length
  } else {
    const pairs = { "\"": "\"", "'": "'", "`": "`", "(": ")", "[": "]", "{": "}",
      "<": ">" }
    const open = key === "(" ? "(" : key === "[" ? "[" : key === "{" ? "{" : key
    const close = pairs[open]
    if (close === undefined) return null
    let left = at
    while (left >= 0 && text.charAt(left) !== open) left--
    let right = at
    while (right < text.length && text.charAt(right) !== close) right++
    if (left < 0 || right >= text.length) return null
    start = around ? left : left + 1
    end = around ? right + 1 : right
    if (key === "<" || key === ">") {
      start = around ? left : left + 1
      end = around ? right + 1 : right
    }
  }
  return { start: clamp(start, 0, text.length), end: clamp(end, 0, text.length), linewise: false }
}

function applyTextObject(state, around, key) {
  const range = textObject(state, around, key)
  if (range === null || range.end <= range.start) {
    state.operator = ""
    state.pending = ""
    state.count = ""
    return null
  }
  const changed = applyOperator(state, state.operator, range)
  state.operator = ""
  state.pending = ""
  state.count = ""
  state.opCount = 1
  if (state.mode !== "insert") normaliseCursor(state)
  return output(state, changed)
}

// ---------------------------------------------------------------- insert

function enterInsert(state, command) {
  const text = state.text
  const at = state.cursor
  let target = at
  if (command === "a") {
    const end = lineEndOffset(text, at)
    target = Math.min(end, at + 1)
  } else if (command === "I") {
    target = firstNonBlank(text, at)
  } else if (command === "A") {
    target = lineEndOffset(text, at)
  } else if (command === "o") {
    // Always open a real line below: inserting at the next line's start
    // without a newline only looked like a move, so the empty line vim
    // creates was missing mid-document.
    const end = lineEndOffset(text, at)
    setText(state, text.slice(0, end) + "\n" + text.slice(end), end + 1)
    target = state.cursor
  } else if (command === "O") {
    const start = lineStart(text, at)
    const prefix = start > 0 || text.length > 0 ? "\n" : ""
    setText(state, text.slice(0, start) + prefix + text.slice(start), start)
    target = start
  }
  state.mode = "insert"
  state.replace = false
  state.anchor = target
  state.cursor = target
  state.desiredColumn = -1
  clearCount(state)
  state.message = "-- INSERT --"
  return output(state, command === "o" || command === "O")
}

function insertEscape(state) {
  state.mode = "normal"
  state.replace = false
  state.anchor = state.cursor
  // Leave the cursor where the insertion caret stood. Vim's one-column
  // backstep is disorienting when the editor paints the insertion point
  // instead of the character before it. normaliseCursor still clamps a caret
  // that sat past the final character back onto it.
  normaliseCursor(state)
  state.desiredColumn = -1
  state.message = ""
  return output(state, false)
}

// ---------------------------------------------------------------- visual

function visualKey(state, key) {
  if (key === "v" || key === "V") {
    state.mode = "normal"
    state.anchor = state.cursor
    state.message = ""
    return output(state, false)
  }
  if (key === "o") {
    const swap = state.anchor
    state.anchor = state.cursor
    state.cursor = swap
    return output(state, false)
  }
  if (key === "x" || key === "d") {
    const range = visualRange(state)
    yank(state, range.start, range.end, state.mode === "visualLine")
    deleteRange(state, range.start, range.end)
    state.mode = "normal"
    state.anchor = state.cursor
    normaliseCursor(state)
    return output(state, true)
  }
  if (key === "y") {
    const range = visualRange(state)
    yank(state, range.start, range.end, state.mode === "visualLine")
    state.clipboard = state.text.slice(range.start, range.end)
    state.yankSerial = (Number(state.yankSerial) || 0) + 1
    state.cursor = range.start
    state.mode = "normal"
    state.anchor = state.cursor
    return output(state, false)
  }
  if (key === "c") {
    const range = visualRange(state)
    yank(state, range.start, range.end, state.mode === "visualLine")
    deleteRange(state, range.start, range.end)
    state.mode = "insert"
    state.cursor = range.start
    state.anchor = state.cursor
    state.message = "-- INSERT --"
    return output(state, true)
  }
  if (key === "~" || key === "u" || key === "U") {
    const range = visualRange(state)
    const upper = key === "U" ? true : key === "u" ? false : null
    setText(state, toggleCase(state.text, range.start, range.end, upper), range.start)
    state.mode = "normal"
    state.anchor = state.cursor
    return output(state, true)
  }
  if (key === ">" || key === "<") {
    const range = visualRange(state)
    const changed = indentRange(state, range.start, range.end, key === "<")
    state.mode = "normal"
    state.anchor = state.cursor
    return output(state, changed)
  }
  if (key === "J") {
    const range = visualRange(state)
    const original = state.text.slice(range.start, range.end)
    const joined = original.replace(/\n\s*/g, " ")
    setText(state, state.text.slice(0, range.start) + joined + state.text.slice(range.end), range.start)
    state.mode = "normal"
    state.anchor = state.cursor
    return output(state, joined !== original)
  }
  const m = motion(state, key)
  if (m === null) return null
  state.cursor = m.pos
  return output(state, false)
}

// ---------------------------------------------------------------- command line

function startCommand(state, prefix) {
  state.mode = "command"
  state.commandPrefix = prefix
  state.command = ""
  state.commandCursor = 0
  state.operator = ""
  state.pending = ""
  state.count = ""
  return output(state, false)
}

// :s/pattern/replacement/[gi] and :%s/.../g. Line ranges are deliberately
// limited to a number pair and the whole file; that covers the common edit
// without pretending to be Vim's full ex parser.
function substitute(state, command) {
  const parsed = /^(%|\d+(?:,\d+)?)?s(.)(.*)$/.exec(command)
  if (parsed === null) return null
  const delimiter = parsed[2]
  if (delimiter === "" || /[A-Za-z0-9\\]/.test(delimiter)) return null
  const rest = parsed[3]
  const parts = []
  let current = ""
  for (let i = 0; i < rest.length; i++) {
    const ch = rest.charAt(i)
    if (ch === "\\" && i + 1 < rest.length) {
      current += ch + rest.charAt(++i)
    } else if (ch === delimiter) {
      parts.push(current)
      current = ""
    } else {
      current += ch
    }
  }
  parts.push(current)
  if (parts.length < 2) return null
  const pattern = parts[0] !== "" ? parts[0] : state.lastSearch
  if (pattern === "") {
    state.message = "E35: No previous regular expression"
    return output(state, false)
  }
  const replacement = parts[1]
  const flags = parts.length > 2 ? parts[2].replace(/[^gi]/g, "") : ""
  let expression
  try {
    expression = new RegExp(pattern, flags)
  } catch (error) {
    state.message = "E486: Pattern not found: " + pattern
    return output(state, false)
  }

  const lines = state.text.split("\n")
  const currentLine = lineFor(lineStarts(state.text), state.cursor)
  let first = currentLine
  let last = currentLine
  if (parsed[1] === "%") {
    first = 0
    last = lines.length - 1
  } else if (parsed[1]) {
    const range = parsed[1].split(",")
    first = clamp(parseInt(range[0], 10) - 1, 0, lines.length - 1)
    last = clamp(parseInt(range[1], 10) - 1, 0, lines.length - 1)
  }
  let changed = 0
  for (let i = first; i <= last; i++) {
    expression.lastIndex = 0
    lines[i] = lines[i].replace(expression, function() {
      changed++
      return replacement
    })
  }
  if (changed === 0) {
    state.message = "E486: Pattern not found: " + pattern
    return output(state, false)
  }
  const next = lines.join("\n")
  setText(state, next, offsetAtLine(next, first + 1))
  state.cursor = firstNonBlank(state.text, state.cursor)
  state.message = changed + (changed === 1 ? " substitution" : " substitutions")
  return output(state, true)
}

// Enter/Shift+Enter in a / or ? prompt accepts the query, jumps to the first
// match and returns to normal mode. A later Enter in normal mode walks the
// same search forward; Shift+Enter walks it backward. This is the Vim feel:
// the prompt is a one-shot accept, not a mode you have to Escape out of.
function searchCommand(state, backward) {
  const query = state.command
  if (query === "") {
    state.message = "E35: No previous regular expression"
    return output(state, false)
  }
  const direction = backward === true ? -1 : 1
  const at = searchIn(state.text, query, direction > 0
    ? state.cursor + 1 : state.cursor, direction, false)
  state.lastSearch = query
  state.lastSearchDirection = direction
  state.mode = "normal"
  state.command = ""
  state.commandCursor = 0
  if (at === null) {
    state.message = "E486: Pattern not found: " + query
    return output(state, false)
  }
  state.highlightSearch = query
  state.cursor = at
  state.anchor = at
  state.message = (direction > 0 ? "/" : "?") + query
  return output(state, false)
}

// Enter outside the prompt repeats the remembered search, like n/N. Used by
// the normal-mode dispatcher so accepting a search then pressing Enter again
// cycles instead of reopening the prompt.
function repeatSearch(state, backward) {
  if (state.lastSearch === "") {
    state.message = "E35: No previous regular expression"
    return output(state, false)
  }
  let direction = state.lastSearchDirection
  if (backward === true) direction = -direction
  const count = countOf(state)
  // No document holds more matches than it has characters; the cap keeps a
  // run of repeated digits from turning a wrap into a long spin.
  const times = Math.min(count, state.text.length + 1)
  let moved = 0
  for (let i = 0; i < times; i++) {
    const at = searchIn(state.text, state.lastSearch,
      direction > 0 ? state.cursor + 1 : state.cursor, direction, false)
    if (at === null) break
    state.cursor = at
    moved++
  }
  if (moved === 0) {
    state.message = "E486: Pattern not found: " + state.lastSearch
    return output(state, false)
  }
  state.anchor = state.cursor
  state.highlightSearch = state.lastSearch
  state.message = (direction > 0 ? "/" : "?") + state.lastSearch
  return output(state, false)
}

function executeCommand(state) {
  const command = state.command.trim()
  const prefix = state.commandPrefix
  state.command = ""
  state.commandCursor = 0
  state.mode = "normal"
  state.action = null

  if (prefix === "/" || prefix === "?") {
    if (command === "") return output(state, false)
    state.commandCursor = command.length
    const direction = prefix === "/" ? 1 : -1
    const at = searchIn(state.text, command, direction > 0
      ? state.cursor + 1 : state.cursor, direction, false)
    state.lastSearch = command
    state.lastSearchDirection = direction
    if (at === null) {
      state.message = "E486: Pattern not found: " + command
      return output(state, false)
    }
    state.highlightSearch = command
    state.cursor = at
    state.anchor = at
    state.message = prefix + command
    return output(state, false)
  }

  if (/^\d+$/.test(command)) {
    state.cursor = firstNonBlank(state.text, offsetAtLine(state.text, parseInt(command, 10)))
    return output(state, false)
  }
  if (/^(%|\d+(?:,\d+)?)?s([^A-Za-z0-9\\])/.test(command)) {
    const replaced = substitute(state, command)
    if (replaced !== null) return replaced
  }
  if (command === "w" || command === "write") {
    state.action = { type: "save" }
    return output(state, false)
  }
  if (command.indexOf("w ") === 0 || command.indexOf("write ") === 0) {
    const path = command.slice(command.indexOf(" ") + 1).trim()
    state.action = { type: "saveAs", path: path }
    return output(state, false)
  }
  if (command === "q" || command === "quit" || command === "qa"
      || command === "qall") {
    state.action = { type: "quit", force: false }
    return output(state, false)
  }
  if (command === "q!" || command === "quit!" || command === "qa!"
      || command === "qall!") {
    state.action = { type: "quit", force: true }
    return output(state, false)
  }
  if (command === "wq" || command === "x" || command === "xit") {
    state.action = { type: "saveQuit" }
    return output(state, false)
  }
  if (command.indexOf("e ") === 0 || command.indexOf("edit ") === 0) {
    const path = command.slice(command.indexOf(" ") + 1).trim()
    state.action = { type: "open", path: path }
    return output(state, false)
  }
  if (command.indexOf("set ") === 0) {
    const option = command.slice(4).trim()
    const numeric = /^(scrolloff|so|undolevels|ul)=(\d+)$/.exec(option)
    if (numeric !== null) {
      const name = numeric[1] === "so" ? "scrolloff"
        : numeric[1] === "ul" ? "undolevels" : numeric[1]
      const high = name === "scrolloff" ? 20 : 500
      state.action = { type: "option", name: name,
        value: clamp(parseInt(numeric[2], 10), 0, high) }
      return output(state, false)
    }
    const map = {
      number: ["lineNumbers", true], nonumber: ["lineNumbers", false],
      wrap: ["wrap", true], nowrap: ["wrap", false],
      list: ["ruledLines", true], nolist: ["ruledLines", false],
      cursorline: ["cursorLine", true], nocursorline: ["cursorLine", false]
    }
    if (map[option]) {
      state.action = { type: "option", name: map[option][0], value: map[option][1] }
    } else {
      state.message = "E518: Unknown option: " + option
    }
    return output(state, false)
  }
  if (command === "noh" || command === "nohlsearch") {
    // Vim only drops the highlight here; the pattern stays for n/N and :s.
    state.highlightSearch = ""
    state.message = ""
    return output(state, false)
  }
  state.message = "E492: Not an editor command: " + command
  return output(state, false)
}

// ---------------------------------------------------------------- dispatcher

function normalKey(state, key) {
  if (key === "i" || key === "a" || key === "I" || key === "A"
      || key === "o" || key === "O") {
    return enterInsert(state, key)
  }
  if (key === "R") {
    state.mode = "insert"
    state.replace = true
    state.message = "-- REPLACE --"
    return output(state, false)
  }
  if (key === ":") return startCommand(state, ":")
  if (key === "/" || key === "?") return startCommand(state, key)
  if (key === "v") {
    state.mode = "visual"
    state.anchor = state.cursor
    state.message = "-- VISUAL --"
    return output(state, false)
  }
  if (key === "V") {
    state.mode = "visualLine"
    state.anchor = state.cursor
    state.message = "-- VISUAL LINE --"
    return output(state, false)
  }
  if (key === "u") {
    state.action = { type: "undo", count: countOf(state) }
    clearCount(state)
    return output(state, false)
  }
  if (key === "C-r" || key === "C-R") {
    state.action = { type: "redo", count: countOf(state) }
    clearCount(state)
    return output(state, false)
  }
  if (key === "n" || key === "N") {
    // n/N and Enter share one repeat path; N is the reversed direction.
    return repeatSearch(state, key === "N")
  }
  if (key === "Enter" || key === "S-Enter") {
    return repeatSearch(state, key === "S-Enter")
  }
  if (key === "*" || key === "#") {
    const word = wordUnderCursor(state.text, state.cursor)
    if (word === "") return null
    state.lastSearch = word
    state.lastSearchDirection = key === "*" ? 1 : -1
    const count = countOf(state)
    const times = Math.min(count, state.text.length + 1)
    let moved = 0
    for (let i = 0; i < times; i++) {
      const at = searchIn(state.text, word,
        state.lastSearchDirection > 0 ? state.cursor + 1 : state.cursor,
        state.lastSearchDirection, false)
      if (at === null) break
      state.cursor = at
      moved++
    }
    if (moved === 0) {
      state.message = "E486: Pattern not found: " + word
      return output(state, false)
    }
    state.message = "/" + word
    state.highlightSearch = word
    return output(state, false)
  }
  if (key === "x") {
    const count = countOf(state)
    const end = Math.min(state.text.length, state.cursor + count)
    if (!deleteRange(state, state.cursor, end)) return null
    clearCount(state)
    return output(state, true)
  }
  if (key === "X") {
    const count = countOf(state)
    const start = Math.max(lineStart(state.text, state.cursor), state.cursor - count)
    if (!deleteRange(state, start, state.cursor)) return null
    clearCount(state)
    return output(state, true)
  }
  if (key === "D" || key === "C") {
    const count = countOf(state)
    const line = lineFor(lineStarts(state.text), state.cursor)
    // D and C count lines: the range ends at the end of the line count-1
    // rows down, crossing the newlines between them.
    const end = lineEndOffset(state.text,
      offsetAtLine(state.text, line + count))
    const changed = end > state.cursor
    if (changed) {
      yank(state, state.cursor, end, false)
      deleteRange(state, state.cursor, end)
    }
    if (key === "C") {
      state.mode = "insert"
      state.message = "-- INSERT --"
    } else {
      normaliseCursor(state)
    }
    clearCount(state)
    return output(state, changed)
  }
  if (key === "s") {
    const count = countOf(state)
    const end = Math.min(state.text.length, state.cursor + count)
    yank(state, state.cursor, end, false)
    deleteRange(state, state.cursor, end)
    state.mode = "insert"
    state.message = "-- INSERT --"
    clearCount(state)
    return output(state, true)
  }
  if (key === "S") {
    const line = lineFor(lineStarts(state.text), state.cursor)
    const count = countOf(state)
    // Like cc: replace the line contents a count spans but keep the newline
    // after the last one, so the following line stays on its own row. S on
    // an empty line only enters insert.
    const range = { start: lineStart(state.text, offsetAtLine(state.text, line + 1)),
      end: lineEndOffset(state.text, offsetAtLine(state.text, line + count)),
      linewise: true }
    yank(state, range.start, range.end, true)
    const changed = deleteRange(state, range.start, range.end)
    state.cursor = range.start
    state.mode = "insert"
    state.message = "-- INSERT --"
    clearCount(state)
    return output(state, changed)
  }
  if (key === "Y") {
    const line = lineFor(lineStarts(state.text), state.cursor)
    const range = lineRange(state.text, line, line + countOf(state) - 1)
    yank(state, range.start, range.end, true)
    state.clipboard = state.text.slice(range.start, range.end)
    state.yankSerial = (Number(state.yankSerial) || 0) + 1
    clearCount(state)
    return output(state, false)
  }
  if (key === "p" || key === "P") {
    if (state.register === "" && state.registerName === "") return null
    const changed = paste(state, key === "P", state.registerLinewise)
    return changed ? output(state, true) : null
  }
  if (key === "J") {
    const changed = joinLines(state, Math.max(1, countOf(state) - 1), true)
    clearCount(state)
    return output(state, changed)
  }
  if (key === "~") {
    const count = countOf(state)
    const end = Math.min(state.text.length, state.cursor + count)
    setText(state, toggleCase(state.text, state.cursor, end, null), end)
    clearCount(state)
    return output(state, true)
  }
  if (key === "r") {
    state.pending = "replace"
    return null
  }
  if (key === "Z") {
    state.pending = "Z"
    return null
  }
  if (key === "\"") {
    state.pending = "register"
    return null
  }
  if (key === "g") {
    state.pending = "g"
    return null
  }
  if (key === "f" || key === "F" || key === "t" || key === "T") {
    state.pending = "find"
    state.pendingArg = key
    return null
  }
  if (key === ";" || key === ",") {
    if (!state.lastFind) return null
    const backward = (state.lastFind.key === "f" || state.lastFind.key === "t")
    const nextKey = key === ";" ? state.lastFind.key
      : backward
        ? (state.lastFind.key === "f" ? "F" : state.lastFind.key === "t" ? "T" : state.lastFind.key)
        : (state.lastFind.key === "F" ? "f" : state.lastFind.key === "T" ? "t" : state.lastFind.key)
    // A repeat leaves the caret at the previous stop. For t/T that stop is
    // the character next to the caret, so the scan must start one step past
    // it; otherwise ; re-finds the same character and never advances.
    const repeatFrom = (state.lastFind.key === "t" || state.lastFind.key === "T")
      ? state.cursor + (nextKey === "t" ? 1 : -1)
      : state.cursor
    return findCharacter(state, nextKey, state.lastFind.char, countOf(state),
      repeatFrom) === null ? null : output(state, false)
  }
  if (key === "d" || key === "c" || key === "y" || key === ">" || key === "<") {
    state.operator = key
    state.opCount = countOf(state)
    clearCount(state)
    return null
  }
  const m = motion(state, key)
  if (m === null) return null
  state.cursor = m.pos
  return output(state, false)
}

function pendingKey(state, key) {
  const pending = state.pending
  state.pending = ""
  if (pending === "find") {
    if (key === "Escape") {
      clearCount(state)
      return output(state, false)
    }
    const found = findCharacter(state, state.pendingArg, key, countOf(state))
    if (found === null) return null
    state.lastFind = { key: state.pendingArg, char: key }
    return output(state, false)
  }
  if (pending === "replace") {
    if (key === "Escape") {
      clearCount(state)
      return output(state, false)
    }
    const count = countOf(state)
    const end = Math.min(lineEndOffset(state.text, state.cursor), state.cursor + count)
    if (end <= state.cursor) return null
    const replacement = String(key).charAt(0)
    const next = state.text.slice(0, state.cursor)
      + replacement.repeat(end - state.cursor)
      + state.text.slice(end)
    setText(state, next, end - 1)
    clearCount(state)
    return output(state, true)
  }
  if (pending === "Z") {
    if (key === "Q") {
      state.action = { type: "quit", force: true }
      return output(state, false)
    }
    if (key === "Z") {
      state.action = { type: "saveQuit" }
      return output(state, false)
    }
    return null
  }
  if (pending === "register") {
    if (/^[a-zA-Z0-9"]$/.test(key)) {
      state.registerName = key === "\"" ? "" : key
      return output(state, false)
    }
    return null
  }
  if (pending === "g") {
    if (key === "g") {
      const line = state.count === "" ? 1 : clamp(parseInt(state.count, 10), 1,
        lineCount(state.text))
      state.cursor = firstNonBlank(state.text, offsetAtLine(state.text, line))
      state.count = ""
      return output(state, false)
    }
    if (key === "e") {
      state.cursor = previousWordEnd(state.text, state.cursor, countOf(state), false)
      clearCount(state)
      return output(state, false)
    }
    if (key === "E") {
      state.cursor = previousWordEnd(state.text, state.cursor, countOf(state), true)
      clearCount(state)
      return output(state, false)
    }
    if (key === "J") {
      const changed = joinLines(state, Math.max(1, countOf(state) - 1), false)
      clearCount(state)
      return output(state, changed)
    }
    if (key === "u" || key === "U" || key === "~") {
      state.operator = "g" + key
      state.opCount = countOf(state)
      clearCount(state)
      return null
    }
    return null
  }
  if (pending === "textObject") {
    return applyTextObject(state, state.pendingArg === "a", key)
  }
  if (pending === "operatorG") {
    if (state.operator === "d" || state.operator === "c" || state.operator === "y") {
      const line = lineFor(lineStarts(state.text), state.cursor)
      const count = countOf(state)
      const lastLine = key === "g" ? 0 : lineCount(state.text) - 1
      const range = key === "g" ? lineRange(state.text, 0, count * state.opCount - 1)
        : lineRange(state.text, line, lastLine)
      const changed = applyOperator(state, state.operator, range)
      state.operator = ""
      clearCount(state)
      return output(state, changed)
    }
    return null
  }
  return null
}

function press(state, key) {
  const s = copyState(state)
  const wasInsert = s.mode === "insert"
  if (s.mode === "insert") {
    if (key === "Escape") {
      const out = insertEscape(s)
      return out
    }
    return output(s, false)
  }
  if (s.mode === "command") {
    if (key === "Escape") {
      s.mode = "normal"
      s.command = ""
      s.commandCursor = 0
      s.message = ""
      return output(s, false)
    }
    if (key === "Enter" || key === "S-Enter") {
      if (s.commandPrefix === "/" || s.commandPrefix === "?") {
        return searchCommand(s, key === "S-Enter")
      }
      return executeCommand(s)
    }
    // The command line owns a real caret: editing, word erasure and the
    // readline motions act at commandCursor instead of only appending.
    const at = clamp(Number(s.commandCursor) || 0, 0, s.command.length)
    s.commandCursor = at
    if (key === "Backspace") {
      if (at > 0) s.command = s.command.slice(0, at - 1) + s.command.slice(at)
      s.commandCursor = Math.max(0, at - 1)
      return output(s, false)
    }
    if (key === "Delete") {
      if (at < s.command.length) s.command = s.command.slice(0, at) + s.command.slice(at + 1)
      return output(s, false)
    }
    if (key === "Left" || key === "C-b") {
      s.commandCursor = Math.max(0, at - 1)
      return output(s, false)
    }
    if (key === "Right" || key === "C-f") {
      s.commandCursor = Math.min(s.command.length, at + 1)
      return output(s, false)
    }
    if (key === "Home" || key === "C-a") {
      s.commandCursor = 0
      return output(s, false)
    }
    if (key === "End" || key === "C-e") {
      s.commandCursor = s.command.length
      return output(s, false)
    }
    if (key === "C-w" || key === "C-d") {
      let start = at
      while (start > 0 && /\s/.test(s.command.charAt(start - 1))) start--
      while (start > 0 && !/\s/.test(s.command.charAt(start - 1))) start--
      s.command = s.command.slice(0, start) + s.command.slice(at)
      s.commandCursor = start
      return output(s, false)
    }
    if (key === "A-b" || key === "A-a") {
      let start = at
      while (start > 0 && /\s/.test(s.command.charAt(start - 1))) start--
      while (start > 0 && !/\s/.test(s.command.charAt(start - 1))) start--
      s.commandCursor = start
      return output(s, false)
    }
    if (key === "A-f") {
      let end = at
      while (end < s.command.length && /\s/.test(s.command.charAt(end))) end++
      while (end < s.command.length && !/\s/.test(s.command.charAt(end))) end++
      s.commandCursor = end
      return output(s, false)
    }
    if (key.length === 1) {
      s.command = s.command.slice(0, at) + key + s.command.slice(at)
      s.commandCursor = at + key.length
    }
    return output(s, false)
  }

  s.message = ""
  if (key === "Escape") {
    s.mode = "normal"
    s.operator = ""
    s.pending = ""
    s.count = ""
    s.highlightSearch = ""
    s.anchor = s.cursor
    return output(s, false)
  }
  if (s.pending !== "") {
    const out = pendingKey(s, key)
    return out === null ? output(s, false) : out
  }
  if (s.operator !== "") {
    const out = operatorKey(s, key)
    if (out !== null) return out
    return output(s, false)
  }
  if (/^[1-9]$/.test(key) || (key === "0" && s.count !== "")) {
    s.count += key
    return output(s, false)
  }

  if (s.mode === "visual" || s.mode === "visualLine") {
    const out = visualKey(s, key)
    if (out !== null) {
      clearCount(s)
      return out
    }
  }

  const out = normalKey(s, key)
  if (out !== null) {
    normaliseCursor(s)
    if (s.mode === "normal") s.anchor = s.cursor
    // A finished normal-mode command owns its count even when it does not
    // act on one; otherwise `3p` leaves the 3 to surprise the next motion.
    clearCount(s)
    return output(s, out.edited)
  }
  return output(s, false)
}

if (typeof module !== "undefined") {
  module.exports = {
    initial: initial,
    press: press
  }
}
