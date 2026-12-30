// Pure horizontal geometry for the media player's folder filmstrip. The strip
// item owns contentX and its single scroll animation; these helpers compute
// the target offset from uniform cell metrics and the live viewport width,
// and keep a stray offset inside the row's extent. No input is mutated.
.pragma library

// The contentX that centres row `index`. Every cell has the same width and
// spacing, so this is arithmetic rather than a delegate lookup that would
// force every cell between here and the target to be built.
function centerX(index, cellW, gap, viewportW) {
  if (!Number.isFinite(index) || !Number.isFinite(viewportW) || viewportW <= 0)
    return 0
  return index * (cellW + gap) + cellW / 2 - viewportW / 2
}

// Clamp a horizontal offset to the row's scrollable extent. A horizontal list
// has no vertical axis; contentX can outlive the width it was clamped against
// when a dock opens or closes, so both ends are checked against a tolerance.
function clampState(contentX, contentY, scrollEnd) {
  const maxX = Number.isFinite(scrollEnd) ? Math.max(0, scrollEnd) : 0
  const x = Number.isFinite(contentX)
    ? Math.max(0, Math.min(maxX, contentX)) : 0
  return {
    x: x,
    badX: Math.abs(contentX - x) > 0.5,
    badY: Math.abs(contentY) > 0.5
  }
}

// A wheel notch targets the offset before the current one, clamped to the
// live extent. Positive delta browses toward earlier rows.
function wheelTarget(contentX, delta, scrollEnd) {
  const maxX = Number.isFinite(scrollEnd) ? Math.max(0, scrollEnd) : 0
  const from = Number.isFinite(contentX) ? contentX : 0
  return Math.max(0, Math.min(maxX, from - delta))
}
