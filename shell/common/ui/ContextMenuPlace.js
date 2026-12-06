.pragma library

// Pure placement for pointer menus. Two modes:
//
// "point"  - the card's top-left starts at the pointer, then clamps inside
//            the bounds. This is the desktop/window menu contract.
// "anchor" - the card hangs off a rectangle (a bar module, a control), with
//            the preferred side tried first, then its opposite, then a clamp
//            against the nearest edge. This is the tray menu contract.
//
// Bounds, anchor and size are plain records so this file has no Qt imports and
// can be exercised without a window.

function _num(value, fallback) {
  return Number.isFinite(Number(value)) ? Number(value) : fallback
}

function _clamp(value, lo, hi) {
  if (hi < lo) return lo
  return Math.max(lo, Math.min(value, hi))
}

function _axisX(anchor, bounds, size, align, edge) {
  const maxX = bounds.width - size.width - edge
  let x
  if (align === "start") x = anchor.x
  else if (align === "end") x = anchor.x + anchor.width - size.width
  else x = anchor.x + anchor.width / 2 - size.width / 2
  return _clamp(x, edge, maxX)
}

function _axisY(anchor, bounds, size, align, edge) {
  const maxY = bounds.height - size.height - edge
  let y
  if (align === "start") y = anchor.y
  else if (align === "end") y = anchor.y + anchor.height - size.height
  else y = anchor.y + anchor.height / 2 - size.height / 2
  return _clamp(y, edge, maxY)
}

function pointPlace(spec) {
  const edge = _num(spec.edge, 8)
  const bounds = spec.bounds || ({ width: 0, height: 0 })
  const size = spec.size || ({ width: 0, height: 0 })
  const point = spec.point || ({ x: edge, y: edge })
  return {
    x: Math.round(_clamp(_num(point.x, edge), edge,
      bounds.width - size.width - edge)),
    y: Math.round(_clamp(_num(point.y, edge), edge,
      bounds.height - size.height - edge)),
    side: "point"
  }
}

function anchorPlace(spec) {
  const edge = _num(spec.edge, 8)
  const gap = _num(spec.gap, 6)
  const bounds = spec.bounds || ({ width: 0, height: 0 })
  const size = spec.size || ({ width: 0, height: 0 })
  const anchor = spec.anchor || ({ x: edge, y: edge, width: 0, height: 0 })
  const preferred = String(spec.preferred || "bottom")
  const align = String(spec.align || "center")
  const maxX = bounds.width - size.width - edge
  const maxY = bounds.height - size.height - edge
  const sides = preferred === "top" ? ["top", "bottom"]
    : preferred === "left" ? ["left", "right"]
      : preferred === "right" ? ["right", "left"] : ["bottom", "top"]

  for (let i = 0; i < sides.length; i++) {
    const side = sides[i]
    if (side === "top") {
      const y = anchor.y - size.height - gap
      if (y >= edge) return { x: Math.round(_axisX(anchor, bounds, size, align, edge)),
        y: Math.round(y), side: side }
    } else if (side === "bottom") {
      const y = anchor.y + anchor.height + gap
      if (y <= maxY) return { x: Math.round(_axisX(anchor, bounds, size, align, edge)),
        y: Math.round(y), side: side }
    } else if (side === "left") {
      const x = anchor.x - size.width - gap
      if (x >= edge) return { x: Math.round(x),
        y: Math.round(_axisY(anchor, bounds, size, align, edge)), side: side }
    } else {
      const x = anchor.x + anchor.width + gap
      if (x <= maxX) return { x: Math.round(x),
        y: Math.round(_axisY(anchor, bounds, size, align, edge)), side: side }
    }
  }

  // No side has room (a menu taller than its screen, or an anchor outside the
  // bounds): keep the preferred side and clamp, so the card is still on screen
  // instead of escaping off one edge.
  const side = sides[0]
  if (side === "left" || side === "right") {
    const raw = side === "left" ? anchor.x - size.width - gap
      : anchor.x + anchor.width + gap
    return { x: Math.round(_clamp(raw, edge, maxX)),
      y: Math.round(_axisY(anchor, bounds, size, align, edge)), side: side }
  }
  const rawY = side === "top" ? anchor.y - size.height - gap
    : anchor.y + anchor.height + gap
  return { x: Math.round(_axisX(anchor, bounds, size, align, edge)),
    y: Math.round(_clamp(rawY, edge, maxY)), side: side }
}

function place(spec) {
  if (!spec) return { x: 0, y: 0, side: "" }
  return String(spec.mode || "point") === "anchor"
    ? anchorPlace(spec) : pointPlace(spec)
}
