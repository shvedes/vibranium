.pragma library

// Placement for one dropdown panel inside the surface that owns both the
// trigger and the list.
//
// The panel unfolds BELOW its trigger whenever the surface has room for the
// whole desired height. It flips above only when the lower side cannot hold
// the panel and the upper side can. When neither side fits, the side that can
// hold at least one row wins; when both can, the roomier side wins. A side that
// cannot hold the panel caps the panel's height instead of spilling the panel
// onto the trigger - the list scrolls in the room it has.
//
// The result never overlaps the trigger except in the documented last resort:
// a trigger that leaves no room on either side of itself, where no placement
// can avoid the overlap. The height there is capped inside the surface so the
// panel stays usable.
//
// Records are plain objects so this file has no Qt imports and is unit
// testable without a window.

function _num(value, fallback) {
  return Number.isFinite(Number(value)) ? Number(value) : fallback
}

function _clamp(value, lo, hi) {
  if (hi < lo) return lo
  return Math.max(lo, Math.min(value, hi))
}

function place(spec) {
  const edge = Math.max(0, _num(spec.edge, 8))
  const gap = Math.max(0, _num(spec.gap, 6))
  const bounds = spec.bounds || ({ width: 0, height: 0 })
  const size = spec.size || ({ width: 0, height: 0 })
  const anchor = spec.anchor || ({ x: edge, y: edge, width: 0, height: 0 })

  const width = Math.max(0, Math.min(_num(size.width, 0),
    Math.max(0, bounds.width - 2 * edge)))
  const desired = Math.max(0, _num(size.height, 0))
  const minHeight = Math.max(0, Math.min(_num(spec.minHeight, desired), desired))

  const below = Math.max(0, bounds.height - (anchor.y + anchor.height) - gap - edge)
  const above = Math.max(0, anchor.y - gap - edge)

  let side
  if (below >= desired) side = "bottom"
  else if (above >= desired) side = "top"
  else if (below >= minHeight && above < minHeight) side = "bottom"
  else if (above >= minHeight && below < minHeight) side = "top"
  else side = below >= above ? "bottom" : "top"

  const room = side === "bottom" ? below : above
  let height = Math.min(desired, room)

  // No side has any room: the trigger spans the surface. Fit the panel inside
  // the surface and accept the overlap, which no side choice can avoid.
  if (height <= 0 && desired > 0) {
    height = Math.min(desired, Math.max(0, bounds.height - 2 * edge))
    return {
      x: Math.round(_clamp(anchor.x, edge, bounds.width - width - edge)),
      y: Math.round(_clamp(anchor.y + anchor.height + gap, edge,
        Math.max(edge, bounds.height - height - edge))),
      width: Math.round(width),
      height: Math.round(height),
      side: "bottom",
      above: above,
      below: below
    }
  }

  height = Math.max(0, Math.floor(height))
  const y = side === "bottom"
    ? anchor.y + anchor.height + gap
    : anchor.y - height - gap
  return {
    x: Math.round(_clamp(anchor.x, edge, bounds.width - width - edge)),
    y: Math.round(_clamp(y, edge, Math.max(edge, bounds.height - height - edge))),
    width: Math.round(width),
    height: Math.round(height),
    side: side,
    above: above,
    below: below
  }
}
