// Shared annotation painting and hit testing. The media player's canvas draws
// from this library and its eraser hit-tests through it, so the preview and
// the eraser agree about what a stroke covers.
//
// Coordinates are document pixels. A caller maps them onto its own canvas
// with either a context transform or opts.scale; every function here reads
// only the arguments, so the library stays unit-drivable.
.pragma library

.import "../capture/RectMath.js" as RectMath
.import "../math/Range.js" as Range

function _finite(value) {
  return RectMath.finite(value)
}

function _point(value) {
  return value !== null && value !== undefined
    && _finite(value.x) && _finite(value.y)
}

function normRect(x1, y1, x2, y2) {
  return RectMath.normRect(x1, y1, x2, y2)
}

function _segDist2(px, py, ax, ay, bx, by) {
  if (!_finite(px) || !_finite(py) || !_finite(ax) || !_finite(ay)
    || !_finite(bx) || !_finite(by)) return Infinity
  const dx = bx - ax
  const dy = by - ay
  const len2 = dx * dx + dy * dy
  let t = len2 > 0 ? ((px - ax) * dx + (py - ay) * dy) / len2 : 0
  t = Range.clamp01(t)
  const cx = ax + t * dx - px
  const cy = ay + t * dy - py
  return cx * cx + cy * cy
}

function pointToSegmentDist(px, py, ax, ay, bx, by) {
  return Math.sqrt(_segDist2(px, py, ax, ay, bx, by))
}

// Two head-line endpoints for an arrow shaft (x1,y1 -> x2,y2). Head
// length scales with the stroke width, lines splay at +/- 25 degrees.
function arrowHead(x1, y1, x2, y2, headLen) {
  if (!_finite(x1) || !_finite(y1) || !_finite(x2) || !_finite(y2)) {
    return [{ x: 0, y: 0 }, { x: 0, y: 0 }]
  }
  const len = _finite(headLen) ? headLen : 0
  const ang = Math.atan2(y2 - y1, x2 - x1)
  const spread = 25 * Math.PI / 180
  return [
    { x: x2 - len * Math.cos(ang - spread), y: y2 - len * Math.sin(ang - spread) },
    { x: x2 - len * Math.cos(ang + spread), y: y2 - len * Math.sin(ang + spread) }
  ]
}

// Elbow midpoint for the corner arrow: the turn follows the dominant drag
// axis, so the shape reacts to drag direction instead of always bending the
// same way.
function elbowMid(a, b) {
  if (!_point(a) || !_point(b)) return { x: 0, y: 0 }
  return Math.abs(b.x - a.x) >= Math.abs(b.y - a.y)
    ? { x: b.x, y: a.y }
    : { x: a.x, y: b.y }
}

function _corners(stroke) {
  const p = stroke !== null && stroke !== undefined ? stroke.points : null
  if (!Array.isArray(p) || p.length < 2 || !_point(p[0]) || !_point(p[p.length - 1])) {
    return { x: 0, y: 0, w: 0, h: 0 }
  }
  return normRect(p[0].x, p[0].y, p[p.length - 1].x, p[p.length - 1].y)
}

// Eraser hit test in document pixels. Brush/line/arrow test every segment,
// rect/ellipse test outline proximity, text tests its line box, and a blur
// region is a filled area.
function hitStroke(stroke, px, py, tolerance) {
  if (stroke === null || stroke === undefined || !_finite(px) || !_finite(py)) return false
  const tolBase = _finite(tolerance) && tolerance > 0 ? tolerance : 0
  const pts = Array.isArray(stroke.points) ? stroke.points : []
  if (pts.length === 0) return false
  for (let i = 0; i < pts.length; i++) {
    if (!_point(pts[i])) return false
  }
  const tool = stroke.tool
  if (tool === "text") {
    const lines = String(stroke.text || "").split("\n")
    const fs = _finite(stroke.fontSize) && stroke.fontSize > 0 ? stroke.fontSize : 24
    const widest = lines.reduce((m, l) => Math.max(m, l.length), 0)
    const bx = pts[0].x - tolBase
    const by = pts[0].y - tolBase
    return px >= bx && px <= bx + widest * fs * 0.6 + tolBase * 2
      && py >= by && py <= by + lines.length * fs * 1.2 + tolBase * 2
  }
  if (tool === "rect" || tool === "ellipse") {
    if (pts.length < 2) return false
    const r = _corners(stroke)
    if (tool === "rect") {
      const d = Math.min(
        pointToSegmentDist(px, py, r.x, r.y, r.x + r.w, r.y),
        pointToSegmentDist(px, py, r.x, r.y + r.h, r.x + r.w, r.y + r.h),
        pointToSegmentDist(px, py, r.x, r.y, r.x, r.y + r.h),
        pointToSegmentDist(px, py, r.x + r.w, r.y, r.x + r.w, r.y + r.h))
      return d <= tolBase
    }
    const rx = Math.max(1, r.w / 2)
    const ry = Math.max(1, r.h / 2)
    const nx = (px - (r.x + rx)) / rx
    const ny = (py - (r.y + ry)) / ry
    const radial = Math.abs(1 - Math.sqrt(nx * nx + ny * ny)) * Math.min(rx, ry)
    return radial <= tolBase
  }
  if (tool === "blur") {
    if (pts.length < 2) return false
    const r = _corners(stroke)
    return px >= r.x - tolBase && px <= r.x + r.w + tolBase
      && py >= r.y - tolBase && py <= r.y + r.h + tolBase
  }
  const width = _finite(stroke.width) && stroke.width > 0 ? stroke.width : 3
  const tol = width / 2 + tolBase
  if (tool === "arrowCorner" && pts.length >= 2) {
    const a = pts[0]
    const b = pts[pts.length - 1]
    const m = elbowMid(a, b)
    const r2 = Math.min(
      _segDist2(px, py, a.x, a.y, m.x, m.y),
      _segDist2(px, py, m.x, m.y, b.x, b.y))
    return r2 <= tol * tol
  }
  for (let i = 0; i + 1 < pts.length; i++) {
    if (_segDist2(px, py, pts[i].x, pts[i].y, pts[i + 1].x, pts[i + 1].y) <= tol * tol) return true
  }
  return pts.length === 1
    && _segDist2(px, py, pts[0].x, pts[0].y, pts[0].x, pts[0].y) <= tol * tol
}

// Paint one committed or preview stroke. opts:
//   viewRect   - document view; when set, the default offset is its origin
//   offsetX/Y  - additional translation in document pixels
//   scale      - stroke width and font size multiplier
//   fontFamily - family list head for text strokes
//
// Blur is a region drawn by its owner from a blurred plate, not ink, so it is
// skipped here.
function paintStroke(ctx, stroke, opts) {
  if (ctx === null || ctx === undefined) return false
  if (stroke === null || stroke === undefined) return false
  const pts = stroke.points || []
  if (pts.length === 0) return false
  if (stroke.tool === "blur") return false
  const o = opts !== null && opts !== undefined ? opts : ({})
  const vr = o.viewRect
  const ox = o.offsetX === undefined ? (vr ? -vr.x : 0) : Number(o.offsetX)
  const oy = o.offsetY === undefined ? (vr ? -vr.y : 0) : Number(o.offsetY)
  const rawScale = Number(o.scale)
  const scale = Number.isFinite(rawScale) && rawScale > 0 ? rawScale : 1
  const family = o.fontFamily === undefined || o.fontFamily === null
    ? "sans-serif" : String(o.fontFamily)
  const width = (stroke.width || 3) * scale
  ctx.save()
  ctx.strokeStyle = stroke.color
  ctx.fillStyle = stroke.color
  ctx.lineWidth = width
  ctx.lineCap = "round"
  ctx.lineJoin = "round"
  if (stroke.tool === "brush") {
    ctx.beginPath()
    ctx.moveTo(pts[0].x + ox, pts[0].y + oy)
    for (let i = 1; i < pts.length; i++) ctx.lineTo(pts[i].x + ox, pts[i].y + oy)
    ctx.stroke()
  } else if (stroke.tool === "line" || stroke.tool === "arrow") {
    const a = pts[0]
    const b = pts[pts.length - 1]
    const headLen = Math.max(14 * scale, width * 5)
    if (stroke.tool === "arrow") {
      // Shaft stops inside the head: round caps extend past endpoints, so a
      // full-length shaft pokes through the chevron.
      const dx = b.x - a.x
      const dy = b.y - a.y
      const len = Math.sqrt(dx * dx + dy * dy)
      const bx = len > 0 ? b.x - dx / len * headLen * 0.85 : b.x
      const by = len > 0 ? b.y - dy / len * headLen * 0.85 : b.y
      ctx.beginPath()
      ctx.moveTo(a.x + ox, a.y + oy)
      ctx.lineTo(bx + ox, by + oy)
      ctx.stroke()
      const head = arrowHead(a.x, a.y, b.x, b.y, headLen)
      ctx.beginPath()
      ctx.moveTo(b.x + ox, b.y + oy)
      ctx.lineTo(head[0].x + ox, head[0].y + oy)
      ctx.lineTo(head[1].x + ox, head[1].y + oy)
      ctx.closePath()
      ctx.fill()
    } else {
      ctx.beginPath()
      ctx.moveTo(a.x + ox, a.y + oy)
      ctx.lineTo(b.x + ox, b.y + oy)
      ctx.stroke()
    }
  } else if (stroke.tool === "arrowCorner") {
    // Elbow arrow: dominant-axis-first from the anchor, then to the release
    // point. The head rides the final segment.
    const a = pts[0]
    const b = pts[pts.length - 1]
    const m = elbowMid(a, b)
    const headLen = Math.max(14 * scale, width * 5)
    const dx = b.x - m.x
    const dy = b.y - m.y
    const len = Math.sqrt(dx * dx + dy * dy)
    const hx = len > 0 ? dx / len : (b.x >= a.x ? 1 : -1)
    const hy = len > 0 ? dy / len : 0
    const tipBase = { x: b.x - hx * headLen * 0.85, y: b.y - hy * headLen * 0.85 }
    ctx.beginPath()
    ctx.moveTo(a.x + ox, a.y + oy)
    ctx.lineTo(m.x + ox, m.y + oy)
    ctx.lineTo(tipBase.x + ox, tipBase.y + oy)
    ctx.stroke()
    const head = arrowHead(tipBase.x, tipBase.y, b.x, b.y, headLen)
    ctx.beginPath()
    ctx.moveTo(b.x + ox, b.y + oy)
    ctx.lineTo(head[0].x + ox, head[0].y + oy)
    ctx.lineTo(head[1].x + ox, head[1].y + oy)
    ctx.closePath()
    ctx.fill()
  } else if (stroke.tool === "rect") {
    const n = normRect(pts[0].x, pts[0].y, pts[pts.length - 1].x, pts[pts.length - 1].y)
    // Square corners on purpose: round joins read as a rounded box, and
    // strokeRect takes its joins from the context.
    ctx.lineJoin = "miter"
    ctx.strokeRect(n.x + ox, n.y + oy, n.w, n.h)
  } else if (stroke.tool === "ellipse") {
    const n = normRect(pts[0].x, pts[0].y, pts[pts.length - 1].x, pts[pts.length - 1].y)
    const cx = n.x + n.w / 2 + ox
    const cy = n.y + n.h / 2 + oy
    const rx = Math.max(0.5, n.w / 2)
    const ry = Math.max(0.5, n.h / 2)
    const k = 0.5522848
    ctx.beginPath()
    ctx.moveTo(cx - rx, cy)
    ctx.bezierCurveTo(cx - rx, cy - k * ry, cx - k * rx, cy - ry, cx, cy - ry)
    ctx.bezierCurveTo(cx + k * rx, cy - ry, cx + rx, cy - k * ry, cx + rx, cy)
    ctx.bezierCurveTo(cx + rx, cy + k * ry, cx + k * rx, cy + ry, cx, cy + ry)
    ctx.bezierCurveTo(cx - k * rx, cy + ry, cx - rx, cy + k * ry, cx - rx, cy)
    ctx.closePath()
    ctx.stroke()
  } else if (stroke.tool === "text") {
    const fs = (stroke.fontSize || 24) * scale
    ctx.font = fs + "px " + family + ", monospace"
    ctx.textBaseline = "top"
    const lines = String(stroke.text || "").split("\n")
    for (let i = 0; i < lines.length; i++) {
      ctx.fillText(lines[i], pts[0].x + ox, pts[0].y + oy + i * fs * 1.2)
    }
  } else {
    ctx.restore()
    return false
  }
  ctx.restore()
  return true
}

// Paint the first `count` strokes in one pass; the live preview is a separate
// call so the owner can keep it out of the committed history.
function paintStrokes(ctx, strokes, count, opts) {
  if (!Array.isArray(strokes)) return 0
  const n = Number.isFinite(count) ? Math.max(0, Math.min(count, strokes.length)) : strokes.length
  let painted = 0
  for (let i = 0; i < n; i++) {
    if (paintStroke(ctx, strokes[i], opts)) painted++
  }
  return painted
}

// ---- blur plate geometry ----
// The plate is the document downscaled so its long side fits `maxSide`; a
// document already inside the bound keeps scale 1. Blur is low-frequency, so a
// plate at this size upscales without visible loss and the blur shader works on
// a bounded texture rather than the full photograph.
function blurPlateScale(imageWidth, imageHeight, maxSide) {
  const w = Number(imageWidth)
  const h = Number(imageHeight)
  const m = Number(maxSide)
  if (!(w > 0) || !(h > 0) || !(m > 0)) return 1
  return Range.clamp01(m / Math.max(w, h))
}

// One plate side at scale k, never below one pixel: a zero-sized texture is not
// a plate, and Qt would decode nothing into it. A missing or non-finite input
// is the same no-texture answer rather than a NaN the caller would paint with.
function blurPlateSide(size, k) {
  const side = Number(size) * Number(k)
  if (!Number.isFinite(side) || side <= 0) return 1
  return Math.max(1, Math.round(side))
}
