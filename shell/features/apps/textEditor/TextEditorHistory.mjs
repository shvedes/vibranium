import { byteLength } from "./TextEditorModel.mjs"

// Transactions are [cursorBefore, cursorAfter, [[offset, removed, inserted], ...]].
// Splice offsets are relative to the document at that step in the transaction.
export const diskLimit = 4 * 1024 * 1024
export const fileLimit = 512 * 1024
export const version = 1

export function cost(transaction) {
  let size = 32
  for (const edit of transaction[2]) size += 24 + edit[1].length + edit[2].length
  return size
}

export function trim(stack, limit, budget) {
  let start = stack.length
  for (; start > 0 && stack.length - start < limit; start--) {
    budget -= cost(stack[start - 1])
    if (budget < 0) break
  }
  return stack.slice(start)
}

export function append(transaction, edit, cursor) {
  const edits = transaction[2].slice()
  const last = edits[edits.length - 1]
  const [offset, removed, inserted] = edit
  if (last && offset === last[0] && removed === last[2]) {
    if (inserted === last[1]) edits.pop()
    else edits[edits.length - 1] = [offset, last[1], inserted]
  } else if (last && last[1] === "" && inserted === "" && offset >= last[0]
      && offset + removed.length === last[0] + last[2].length && last[2].endsWith(removed)) {
    edits[edits.length - 1] = [last[0], "", last[2].slice(0, -removed.length)]
  } else if (last && last[1] === "" && removed === "" && offset === last[0] + last[2].length) {
    edits[edits.length - 1] = [last[0], "", last[2] + inserted]
  } else if (last && last[2] === "" && inserted === "" && offset + removed.length === last[0]) {
    edits[edits.length - 1] = [offset, removed + last[1], ""]
  } else if (last && last[2] === "" && inserted === "" && offset === last[0]) {
    edits[edits.length - 1] = [offset, last[1] + removed, ""]
  } else {
    edits.push(edit)
  }
  return [transaction[0], cursor, edits]
}

function offset(value) {
  return Number.isSafeInteger(value) && value >= 0
}

export function validStack(stack) {
  return Array.isArray(stack) && stack.every(row =>
    Array.isArray(row) && row.length === 3 && offset(row[0]) && offset(row[1])
    && Array.isArray(row[2]) && row[2].length > 0 && row[2].every(edit =>
      Array.isArray(edit) && edit.length === 3 && offset(edit[0])
      && typeof edit[1] === "string" && typeof edit[2] === "string"
      && edit[1] !== edit[2]))
}

export function checkpoint(path, fingerprint, undo, redo) {
  const entry = [path, fingerprint, [], []]
  let remaining = fileLimit - byteLength(JSON.stringify(entry))
  let offsets = [undo.length - 1, redo.length - 1]
  const stacks = [undo, redo]
  // Retain a contiguous suffix on either side of the current document.
  while (offsets[0] >= 0 || offsets[1] >= 0) {
    for (let side = 0; side < 2; side++) {
      const index = offsets[side]
      if (index < 0) continue
      const record = stacks[side][index]
      const bytes = byteLength(JSON.stringify(record)) + 1
      if (bytes > remaining) {
        offsets[side] = -1
      } else {
        entry[side + 2].push(record)
        remaining -= bytes
        offsets[side]--
      }
    }
  }
  if (!(entry[2].length || entry[3].length)) return null
  entry[2].reverse()
  entry[3].reverse()
  return entry
}

export function serialize(entries) {
  const rows = []
  let bytes = 32
  for (const entry of entries) {
    const row = JSON.stringify(entry)
    const size = byteLength(row) + 1
    if (bytes + size > diskLimit) break
    rows.push(row)
    bytes += size
  }
  return '{"version":' + version + ',"files":[' + rows.join(",") + ']}'
}

// Validate all splices before touching the editor. Descending disjoint edits
// (Replace All) can be assembled from slices in a single pass in either direction.
export function replay(transaction, redo, length, read) {
  const edits = redo ? transaction[2] : transaction[2].slice().reverse()
  const old = redo ? 1 : 2
  const next = redo ? 2 : 1
  let low = length
  let high = 0
  let shrink = 0
  for (const edit of edits) {
    low = Math.min(low, edit[0])
    high = Math.max(high, edit[0] + edit[old].length)
    const delta = edit[next].length - edit[old].length
    shrink += Math.max(0, -delta)
  }
  if (edits.length === 1) {
    const [at] = edits[0]
    const end = at + edits[0][old].length
    return end <= length && read(at, end) === edits[0][old]
      ? [at, end, edits[0][next]] : null
  }

  if (transaction[2].every((edit, i, all) =>
    i === 0 || edit[0] + edit[1].length <= all[i - 1][0])) {
    const ascending = transaction[2].slice().reverse()
    const parts = []
    let shift = 0
    let cursor = ascending[0][0]
    const start = cursor
    for (const edit of ascending) {
      const at = edit[0] + (redo ? 0 : shift)
      const end = at + edit[old].length
      if (at < cursor || end > length || read(at, end) !== edit[old]) return null
      parts.push(read(cursor, at), edit[next])
      cursor = end
      shift += edit[2].length - edit[1].length
    }
    return [start, cursor, parts.join("")]
  }

  high = Math.min(length, high + shrink)
  if (low > high) return null
  let text = read(low, high)
  for (const edit of edits) {
    const start = edit[0] - low
    const end = start + edit[old].length
    if (start > text.length || end > text.length || text.slice(start, end) !== edit[old]) return null
    text = text.slice(0, start) + edit[next] + text.slice(end)
  }
  return [low, high, text]
}
