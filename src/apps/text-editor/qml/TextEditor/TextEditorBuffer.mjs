import { lineStartsOf, lineForOffset } from "./TextEditorModel.mjs"

const CHUNK_SIZE = 16384
const LINES_PER_BLOCK = 512

// Offset tables for immutable string chunks. An edit copies only the chunks
// it intersects.
export class TextBuffer {
  constructor(text) {
    // An array installs as the buffer's own chunks (fetched parts), so a
    // large document never materializes a joined copy plus its slices.
    this.parts = Array.isArray(text) ? (text.length > 0 ? text.slice() : [""])
      : splitChunks(text)
    this.reindex()
    this.cached = Array.isArray(text) ? null : text
  }

  reindex() {
    this.starts = []
    let offset = 0
    for (const part of this.parts) {
      this.starts.push(offset)
      offset += part.length
    }
    this.length = offset
  }

  text() {
    if (this.cached === null) this.cached = this.parts.join("")
    return this.cached
  }

  slice(start, end) {
    if (start >= end) return ""
    const first = lineForOffset(this.starts, start) - 1
    const last = lineForOffset(this.starts, end) - 1
    if (first === last) return this.parts[first].slice(start - this.starts[first], end - this.starts[first])
    const parts = this.parts.slice(first, last + 1)
    parts[0] = parts[0].slice(start - this.starts[first])
    parts[parts.length - 1] = parts[parts.length - 1].slice(0, end - this.starts[last])
    return parts.join("")
  }

  replace(start, end, added) {
    const first = lineForOffset(this.starts, start) - 1
    const last = lineForOffset(this.starts, end) - 1
    const replacement = this.parts[first].slice(0, start - this.starts[first])
      + added + this.parts[last].slice(end - this.starts[last])
    this.parts = this.parts.slice(0, first)
      .concat(replacement === "" ? [] : splitChunks(replacement), this.parts.slice(last + 1))
    if (this.parts.length === 0) this.parts = [""]
    this.reindex()
    this.cached = null
  }

  equals(text) {
    if (this.length !== text.length) return false
    for (let i = 0; i < this.parts.length; i++) {
      if (this.parts[i] !== text.slice(this.starts[i], this.starts[i] + this.parts[i].length)) return false
    }
    return true
  }

  equalsParts(other) {
    if (!Array.isArray(other)) return false
    let mine = 0
    let theirs = 0
    let myAt = 0
    let theirAt = 0
    while (mine < this.parts.length && theirs < other.length) {
      const myPart = this.parts[mine]
      const theirPart = other[theirs]
      const take = Math.min(myPart.length - myAt, theirPart.length - theirAt)
      if (take > 0 && myPart.slice(myAt, myAt + take) !== theirPart.slice(theirAt, theirAt + take))
        return false
      myAt += take
      theirAt += take
      if (myAt >= myPart.length) { mine++; myAt = 0 }
      if (theirAt >= theirPart.length) { theirs++; theirAt = 0 }
    }
    return mine >= this.parts.length && theirs >= other.length
      && this.length === other.reduce((sum, part) => sum + part.length, 0)
  }
}

function splitChunks(text) {
  const parts = []
  for (let at = 0; at < text.length; at += CHUNK_SIZE) parts.push(text.slice(at, at + CHUNK_SIZE))
  return parts.length > 0 ? parts : [""]
}

// Later blocks share their original offsets and receive one displacement per
// edit, even when a change at the start shifts every line.
export class LineIndex {
  constructor(starts, blocks) {
    this.blocks = blocks || splitRows(starts)
    this.firstLines = []
    let count = 0
    for (const block of this.blocks) {
      this.firstLines.push(count)
      count += block.rows.length
    }
    this.length = count
    this.longest = 0
  }

  // Build a compact index directly from fetched parts. Large listings can
  // carry millions of newlines; a Uint32Array block keeps four bytes per line
  // and avoids the raw starts array plus its copied block slices. The scan
  // also measures the longest line, replacing a second whole-document walk.
  static fromParts(parts, totalLength) {
    const Kind = totalLength <= 0xFFFFFFFF ? Uint32Array : Float64Array
    const blocks = []
    let rows = new Kind(LINES_PER_BLOCK)
    let count = 0
    rows[count++] = 0
    let base = 0
    let lineStart = 0
    let longest = 0
    for (let p = 0; p < parts.length; p++) {
      const text = String(parts[p] ?? "")
      let at = -1
      while ((at = text.indexOf("\n", at + 1)) >= 0) {
        const position = base + at
        if (position - lineStart > longest) longest = position - lineStart
        lineStart = position + 1
        if (count === LINES_PER_BLOCK) {
          blocks.push({ rows, shift: 0 })
          rows = new Kind(LINES_PER_BLOCK)
          count = 0
        }
        rows[count++] = position + 1
      }
      base += text.length
    }
    if (totalLength - lineStart > longest) longest = totalLength - lineStart
    if (count > 0) {
      blocks.push({
        rows: count === LINES_PER_BLOCK ? rows : rows.slice(0, count), shift: 0
      })
    }
    const index = new LineIndex(null, blocks)
    index.longest = longest
    return index
  }

  at(index) {
    const i = lineForOffset(this.firstLines, index) - 1
    const block = this.blocks[i]
    return block.rows[index - this.firstLines[i]] + block.shift
  }

  replace(start, end, added) {
    const firstLine = lineForOffset(this, start) - 1
    const lastLine = lineForOffset(this, end) - 1
    const first = lineForOffset(this.firstLines, firstLine) - 1
    const last = lineForOffset(this.firstLines, lastLine) - 1
    const begin = this.blocks[first]
    const finish = this.blocks[last]
    const shift = added.length - (end - start)
    const inserted = lineStartsOf(added)
    if (firstLine === lastLine && shift === 0 && inserted.length === 1) return this
    // Blocks may be typed arrays after a large open; collect only the two
    // touched block fragments into a plain array for splitRows.
    const rows = []
    const keep = firstLine - this.firstLines[first] + 1
    for (let i = 0; i < keep; i++) rows.push(begin.rows[i] + begin.shift)
    for (let i = 1; i < inserted.length; i++) rows.push(start + inserted[i])
    for (let i = lastLine - this.firstLines[last] + 1; i < finish.rows.length; i++) {
      rows.push(finish.rows[i] + finish.shift + shift)
    }
    const blocks = this.blocks.slice(0, first)
      .concat(splitRows(rows), this.blocks.slice(last + 1).map(block => ({
        rows: block.rows, shift: block.shift + shift
      })))
    return new LineIndex(null, blocks)
  }
}

function splitRows(rows) {
  const blocks = []
  for (let at = 0; at < rows.length; at += LINES_PER_BLOCK) {
    blocks.push({ rows: rows.slice(at, at + LINES_PER_BLOCK), shift: 0 })
  }
  return blocks
}
