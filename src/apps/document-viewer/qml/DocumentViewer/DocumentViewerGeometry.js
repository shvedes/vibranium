.pragma library

function isList(v) {
  return v !== null && v !== undefined && typeof v.length === "number"
}

// Coordinate helpers shared by the document page view. Canonical ("fitz") page
// space is points with top-left origin and the document page rotation already
// applied. The view rotation is applied on top for display and input; all
// transforms here are 90-degree steps so rectangles stay axis aligned.

function normRot(rot) {
  const r = Math.round((Number(rot) || 0) / 90) * 90
  return ((r % 360) + 360) % 360
}

function rotatedDims(w, h, rot) {
  const r = normRot(rot)
  return (r === 90 || r === 270) ? [h, w] : [w, h]
}

// Canonical point (points) -> normalized [0..1] coordinates on the displayed
// (view-rotated) page.
function canonicalToNorm(x, y, bw, bh, rot) {
  const r = normRot(rot)
  const u = bw > 0 ? x / bw : 0
  const v = bh > 0 ? y / bh : 0
  if (r === 90) return [1 - v, u]
  if (r === 180) return [1 - u, 1 - v]
  if (r === 270) return [v, 1 - u]
  return [u, v]
}

// Normalized displayed-page coordinates -> canonical point (points).
function normToCanonical(u, v, bw, bh, rot) {
  const r = normRot(rot)
  let cu = u
  let cv = v
  if (r === 90) {
    cu = v
    cv = 1 - u
  } else if (r === 180) {
    cu = 1 - u
    cv = 1 - v
  } else if (r === 270) {
    cu = 1 - v
    cv = u
  }
  return [cu * bw, cv * bh]
}

// Canonical rect [x0,y0,x1,y1] -> normalized displayed rect [x0,y0,x1,y1].
function rectToDisplayNorm(rect, bw, bh, rot) {
  if (!isList(rect) || rect.length < 4) return [0, 0, 0, 0]
  const a = canonicalToNorm(rect[0], rect[1], bw, bh, rot)
  const b = canonicalToNorm(rect[2], rect[3], bw, bh, rot)
  const c = canonicalToNorm(rect[0], rect[3], bw, bh, rot)
  const d = canonicalToNorm(rect[2], rect[1], bw, bh, rot)
  const xs = [a[0], b[0], c[0], d[0]]
  const ys = [a[1], b[1], c[1], d[1]]
  return [
    Math.min.apply(null, xs), Math.min.apply(null, ys),
    Math.max.apply(null, xs), Math.max.apply(null, ys)
  ]
}

// Point in canonical space is inside a canonical rect.
function pointInRect(x, y, rect, pad) {
  if (!isList(rect) || rect.length < 4) return false
  const p = Number(pad) || 0
  const x0 = Math.min(rect[0], rect[2])
  const x1 = Math.max(rect[0], rect[2])
  const y0 = Math.min(rect[1], rect[3])
  const y1 = Math.max(rect[1], rect[3])
  return x >= x0 - p && x <= x1 + p && y >= y0 - p && y <= y1 + p
}

// Normalized canonical rect from two canonical points.
function rectFromPoints(ax, ay, bx, by) {
  return [Math.min(ax, bx), Math.min(ay, by), Math.max(ax, bx), Math.max(ay, by)]
}

// Transform an ink stroke list (each point [x,y] in canonical space) into
// displayed normalized points for the Canvas overlay.
function strokeToDisplay(points, bw, bh, rot) {
  const out = []
  if (!isList(points)) return out
  for (let i = 0; i < points.length; i++) {
    const p = points[i]
    if (!isList(p) || p.length < 2) continue
    const n = canonicalToNorm(Number(p[0]), Number(p[1]), bw, bh, rot)
    out.push(n)
  }
  return out
}

function pageLabel(index) {
  return String((Number(index) || 0) + 1)
}

function prettyBytes(bytes) {
  const n = Number(bytes) || 0
  if (n < 1024) return n + " B"
  if (n < 1024 * 1024) return (n / 1024).toFixed(1) + " KB"
  return (n / (1024 * 1024)).toFixed(1) + " MB"
}
