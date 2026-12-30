.pragma library

// Pure geometry for the File Manager sidebar. Both functions are evaluated
// eagerly from live geometry and row lists; neither reads back the y or width
// binding it feeds, so resize and drag cues never form a feedback loop.

// A sidebar drag is clamped to the same 140..360px band the persisted
// preference uses, so a resize and a restored session agree on the limits.
function clampSidebarWidth(x) {
  const value = Number(x)
  if (!Number.isFinite(value)) return 140
  return Math.max(140, Math.min(360, value))
}

// The bookmark drop cue is a single insertion line at a row boundary in the
// bookmarks section's own coordinates. `section` and `column` are scene-space
// rectangles, `rowRects` are column-local `{ y, height }` entries (each may be
// null when a delegate is not yet instantiated), `rowCount` is the
// authoritative bookmark list length and `point` is the pointer in scene
// coordinates. Outside the section there is no index and no line.
function bookmarkDrop(section, column, headerHeight, rowCount, rowRects, point) {
  const outside = { inside: false, index: -1, lineY: -1 }
  if (!section || !column || !point) return outside
  const sx = Number(section.x) || 0
  const sy = Number(section.y) || 0
  const sw = Number(section.width) || 0
  const sh = Number(section.height) || 0
  const px = Number(point.x) || 0
  const py = Number(point.y) || 0
  if (px < sx || px > sx + sw || py < sy || py > sy + sh) return outside

  const localY = py - ((Number(column.y) || 0))
  const rects = Array.isArray(rowRects) ? rowRects : []
  const count = Math.max(0, Number(rowCount) || 0)
  let index = count
  for (let i = 0; i < rects.length; i++) {
    const row = rects[i]
    if (!row) continue
    if (localY < (Number(row.y) || 0) + (Number(row.height) || 0) / 2) {
      index = i
      break
    }
  }

  const header = Math.max(0, Number(headerHeight) || 0)
  let lineY = header
  if (count === 0) {
    // No rows yet: the first bookmark lands directly under the heading.
  } else if (index < rects.length && rects[index]) {
    lineY += (Number(rects[index].y) || 0) - 1
  } else {
    lineY += (Number(column.height) || 0) - 1
  }
  lineY = Math.max(header, Math.min(sh - 2, lineY))
  return { inside: true, index: index, lineY: lineY }
}
