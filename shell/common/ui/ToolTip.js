.pragma library

// TOOLTIP PLACEMENT
// =================
//
// Pure geometry for one tooltip bubble. The caller supplies the anchor's
// untransformed box in the bounds' coordinate space, the bounds the bubble must
// stay inside, and the bubble's own natural size; this picks a side and a
// top-left corner that stays inside those bounds.
//
// The preferred side is a request, not a promise. A bubble below a toolbar at
// the top of a window opens below; the same bubble at the bottom of a short
// window opens above. When neither the preferred side nor its opposite has
// room, the perpendicular sides are tried in their natural order and the
// preferred side is clamped as a last resort. The cross axis is always
// clamped, so an anchor near a left or right edge still yields a whole bubble
// rather than one that hangs off the window.
//
// Everything here returns rounded window coordinates. No Behavior belongs on
// those values: a flip or clamp is a correction, not an animation.

var TOP = "top"
var BOTTOM = "bottom"
var LEFT = "left"
var RIGHT = "right"

var START = "start"
var CENTER = "center"
var END = "end"

function number(value, fallback) {
  var n = Number(value)
  return isFinite(n) ? n : fallback
}

function clamp(value, lo, hi) {
  if (!(hi >= lo)) return lo
  return value < lo ? lo : value > hi ? hi : value
}

function side(value, fallback) {
  if (value === TOP || value === BOTTOM || value === LEFT || value === RIGHT)
    return value
  return fallback
}

function alignment(value) {
  if (value === START || value === END) return value
  return CENTER
}

function opposite(value) {
  if (value === TOP) return BOTTOM
  if (value === BOTTOM) return TOP
  if (value === LEFT) return RIGHT
  return LEFT
}

// The sides to try, in order: the request, the side that keeps the same axis,
// then the perpendicular pair. Duplicates collapse so a preference that is
// already the natural fallback does not consume a turn.
function candidates(preferred) {
  var first = side(preferred, BOTTOM)
  var list = [first, opposite(first)]
  var cross = (first === TOP || first === BOTTOM) ? [RIGHT, LEFT] : [BOTTOM, TOP]
  for (var i = 0; i < cross.length; i++) {
    if (list.indexOf(cross[i]) < 0) list.push(cross[i])
  }
  return list
}

// The coordinate on the cross axis, before clamping: the anchor's leading
// edge, its centre, or its trailing edge minus the bubble.
function aligned(start, extent, size, align) {
  if (align === START) return start
  if (align === END) return start + extent - size
  return start + (extent - size) / 2
}

function origin(side, anchor, width, height, gap, align) {
  var x = aligned(anchor.x, anchor.width, width, align)
  var y = aligned(anchor.y, anchor.height, height, align)
  if (side === TOP) return { x: x, y: anchor.y - height - gap }
  if (side === BOTTOM) return { x: x, y: anchor.y + anchor.height + gap }
  if (side === LEFT) return { x: anchor.x - width - gap, y: y }
  return { x: anchor.x + anchor.width + gap, y: y }
}

// Whether the side has room along the axis it opens on. The cross axis does
// not decide the side: clamping a centred bubble sideways keeps it readable,
// while clamping it through the anchor does not.
function fits(side, x, y, width, height, bounds, edge) {
  if (side === TOP || side === BOTTOM)
    return y >= edge && y + height <= bounds.height - edge
  return x >= edge && x + width <= bounds.width - edge
}

function normalizeRect(rect) {
  var r = rect !== null && rect !== undefined ? rect : {}
  return {
    x: number(r.x, 0),
    y: number(r.y, 0),
    width: Math.max(0, number(r.width, 0)),
    height: Math.max(0, number(r.height, 0))
  }
}

function normalizeSize(size) {
  var s = size !== null && size !== undefined ? size : {}
  return {
    width: Math.max(0, number(s.width, 0)),
    height: Math.max(0, number(s.height, 0))
  }
}

// Place one bubble.
//
// spec:
//   anchor     {x, y, width, height} in bounds coordinates
//   bounds     {width, height} the bubble must stay inside
//   size       {width, height} the bubble's natural size
//   preferred  "top" | "bottom" | "left" | "right"  (default bottom)
//   align      "start" | "center" | "end"           (default center)
//   gap        distance between anchor and bubble    (default 6)
//   edge       inset from the bounds' edges          (default 10)
//
// Returns {side, x, y, width, height}. The width and height are the fitted
// size, so a caller can apply them before positioning.
function place(spec) {
  var s = spec !== null && spec !== undefined ? spec : {}
  var anchor = normalizeRect(s.anchor)
  var bounds = normalizeRect(s.bounds)
  var wanted = normalizeSize(s.size)
  var preferred = side(s.preferred, BOTTOM)
  var align = alignment(s.align)
  var gap = Math.max(0, number(s.gap, 6))
  var edge = Math.max(0, number(s.edge, 10))

  var roomW = Math.max(0, bounds.width - 2 * edge)
  var roomH = Math.max(0, bounds.height - 2 * edge)
  var width = wanted.width
  var height = wanted.height
  if (roomW > 0) width = Math.min(width, roomW)
  if (roomH > 0) height = Math.min(height, roomH)

  var order = candidates(preferred)
  var chosen = preferred
  var point = origin(preferred, anchor, width, height, gap, align)

  if (bounds.width > 0 && bounds.height > 0) {
    for (var i = 0; i < order.length; i++) {
      var candidate = origin(order[i], anchor, width, height, gap, align)
      if (fits(order[i], candidate.x, candidate.y, width, height, bounds, edge)) {
        chosen = order[i]
        point = candidate
        break
      }
    }
  }

  var maxX = Math.max(edge, bounds.width - width - edge)
  var maxY = Math.max(edge, bounds.height - height - edge)
  return {
    side: chosen,
    x: Math.round(clamp(point.x, edge, maxX)),
    y: Math.round(clamp(point.y, edge, maxY)),
    width: Math.round(width),
    height: Math.round(height)
  }
}

// The width a bubble may use inside bounds, before its own cap. Kept separate
// so a caller sizing content (a wrapped label, a row list) does not have to
// repeat the inset arithmetic.
function availableWidth(bounds, edge) {
  var b = normalizeRect(bounds)
  var e = Math.max(0, number(edge, 10))
  return Math.max(0, b.width - 2 * e)
}

function availableHeight(bounds, edge) {
  var b = normalizeRect(bounds)
  var e = Math.max(0, number(edge, 10))
  return Math.max(0, b.height - 2 * e)
}
