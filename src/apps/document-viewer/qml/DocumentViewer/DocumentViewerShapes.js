.pragma library

// The same shape families the Canvas tool offers, plus diagonal line and
// arrow so the document tool keeps its stroke tools. Every entry is drawn from
// one geometry helper so palette previews, the live draft and the stored
// custom appearance agree.

var sections = [
  { label: "Lines", geos: ["line", "arrow"] },
  { label: "Basic", geos: ["rectangle", "ellipse", "oval"] },
  { label: "Polygons", geos: ["triangle", "diamond", "rhombus", "trapezoid", "pentagon", "hexagon", "octagon", "star"] },
  { label: "Arrows", geos: ["arrow-left", "arrow-up", "arrow-right", "arrow-down"] },
  { label: "Marks", geos: ["x-box", "check-box", "cross"] },
  { label: "Decorative", geos: ["cloud", "heart"] }
]

var labels = {
  "line": "Line",
  "arrow": "Arrow",
  "rectangle": "Rectangle",
  "ellipse": "Ellipse",
  "oval": "Oval",
  "triangle": "Triangle",
  "diamond": "Diamond",
  "rhombus": "Rhombus",
  "trapezoid": "Trapezoid",
  "pentagon": "Pentagon",
  "hexagon": "Hexagon",
  "octagon": "Octagon",
  "star": "Star",
  "arrow-left": "Arrow left",
  "arrow-up": "Arrow up",
  "arrow-right": "Arrow right",
  "arrow-down": "Arrow down",
  "x-box": "X box",
  "check-box": "Check box",
  "cross": "Cross",
  "cloud": "Cloud",
  "heart": "Heart"
}

function labelFor(geo) {
  const id = String(geo ?? "")
  return labels[id] !== undefined ? labels[id] : id
}

function ellipsePath(ctx, cx, cy, rx, ry) {
  const k = 0.5522847498307936
  ctx.moveTo(cx + rx, cy)
  ctx.bezierCurveTo(cx + rx, cy + ry * k, cx + rx * k, cy + ry, cx, cy + ry)
  ctx.bezierCurveTo(cx - rx * k, cy + ry, cx - rx, cy + ry * k, cx - rx, cy)
  ctx.bezierCurveTo(cx - rx, cy - ry * k, cx - rx * k, cy - ry, cx, cy - ry)
  ctx.bezierCurveTo(cx + rx * k, cy - ry, cx + rx, cy - ry * k, cx + rx, cy)
  ctx.closePath()
}

function polygonPath(ctx, cx, cy, rx, ry, sides) {
  const n = Math.max(3, sides)
  for (let i = 0; i < n; i++) {
    const a = -Math.PI / 2 + i * 2 * Math.PI / n
    const x = cx + Math.cos(a) * rx
    const y = cy + Math.sin(a) * ry
    if (i === 0) ctx.moveTo(x, y)
    else ctx.lineTo(x, y)
  }
  ctx.closePath()
}

function starPath(ctx, cx, cy, outer, inner, points) {
  const n = Math.max(3, points)
  for (let i = 0; i < n * 2; i++) {
    const r = i % 2 === 0 ? outer : inner
    const a = -Math.PI / 2 + i * Math.PI / n
    const x = cx + Math.cos(a) * r
    const y = cy + Math.sin(a) * r
    if (i === 0) ctx.moveTo(x, y)
    else ctx.lineTo(x, y)
  }
  ctx.closePath()
}

function geoPath(ctx, s) {
  const w = s.w
  const h = s.h
  const cx = w / 2
  const cy = h / 2
  const geo = String(s.geo ?? "rectangle")
  if (geo === "ellipse" || geo === "oval" || geo === "circle") {
    ellipsePath(ctx, cx, cy, w / 2, h / 2)
  } else if (geo === "line" || geo === "arrow") {
    const x0 = w * 0.12
    const y0 = h * 0.82
    const x1 = w * 0.88
    const y1 = h * 0.18
    ctx.moveTo(x0, y0)
    ctx.lineTo(x1, y1)
    if (geo === "arrow") {
      const ang = Math.atan2(y1 - y0, x1 - x0)
      const head = Math.max(3, Math.min(w, h) * 0.26)
      ctx.moveTo(x1, y1)
      ctx.lineTo(x1 - head * Math.cos(ang - 0.5), y1 - head * Math.sin(ang - 0.5))
      ctx.moveTo(x1, y1)
      ctx.lineTo(x1 - head * Math.cos(ang + 0.5), y1 - head * Math.sin(ang + 0.5))
    }
  } else if (geo === "triangle") {
    ctx.moveTo(cx, 0); ctx.lineTo(w, h); ctx.lineTo(0, h); ctx.closePath()
  } else if (geo === "diamond" || geo === "rhombus") {
    ctx.moveTo(cx, 0); ctx.lineTo(w, cy); ctx.lineTo(cx, h); ctx.lineTo(0, cy); ctx.closePath()
  } else if (geo === "pentagon") {
    polygonPath(ctx, cx, cy, w / 2, h / 2, 5)
  } else if (geo === "hexagon") {
    polygonPath(ctx, cx, cy, w / 2, h / 2, 6)
  } else if (geo === "octagon") {
    polygonPath(ctx, cx, cy, w / 2, h / 2, 8)
  } else if (geo === "star") {
    starPath(ctx, cx, cy, Math.min(w, h) / 2, Math.min(w, h) / 4.5, 5)
  } else if (geo === "trapezoid") {
    ctx.moveTo(w * 0.18, 0); ctx.lineTo(w * 0.82, 0); ctx.lineTo(w, h); ctx.lineTo(0, h); ctx.closePath()
  } else if (geo === "cloud") {
    ctx.moveTo(w * 0.18, h * 0.62)
    ctx.bezierCurveTo(w * 0.02, h * 0.6, w * 0.02, h * 0.36, w * 0.2, h * 0.34)
    ctx.bezierCurveTo(w * 0.2, h * 0.14, w * 0.46, h * 0.1, w * 0.55, h * 0.24)
    ctx.bezierCurveTo(w * 0.68, h * 0.12, w * 0.9, h * 0.22, w * 0.88, h * 0.4)
    ctx.bezierCurveTo(w * 1.02, h * 0.45, w * 1.0, h * 0.66, w * 0.82, h * 0.7)
    ctx.bezierCurveTo(w * 0.8, h * 0.9, w * 0.5, h * 0.94, w * 0.42, h * 0.78)
    ctx.bezierCurveTo(w * 0.28, h * 0.88, w * 0.12, h * 0.8, w * 0.18, h * 0.62)
    ctx.closePath()
  } else if (geo === "x-box") {
    ctx.rect(0, 0, w, h)
    ctx.moveTo(w * 0.18, h * 0.18); ctx.lineTo(w * 0.82, h * 0.82)
    ctx.moveTo(w * 0.82, h * 0.18); ctx.lineTo(w * 0.18, h * 0.82)
  } else if (geo === "check-box") {
    ctx.rect(0, 0, w, h)
    ctx.moveTo(w * 0.18, h * 0.52); ctx.lineTo(w * 0.42, h * 0.76); ctx.lineTo(w * 0.84, h * 0.22)
  } else if (geo === "arrow-left" || geo === "arrow-right" || geo === "arrow-up" || geo === "arrow-down") {
    const shaft = 0.3
    if (geo === "arrow-left") {
      ctx.moveTo(0, cy); ctx.lineTo(w * 0.38, 0); ctx.lineTo(w * 0.38, h * shaft)
      ctx.lineTo(w, h * shaft); ctx.lineTo(w, h * (1 - shaft)); ctx.lineTo(w * 0.38, h * (1 - shaft))
      ctx.lineTo(w * 0.38, h); ctx.closePath()
    } else if (geo === "arrow-right") {
      ctx.moveTo(w, cy); ctx.lineTo(w * 0.62, 0); ctx.lineTo(w * 0.62, h * shaft)
      ctx.lineTo(0, h * shaft); ctx.lineTo(0, h * (1 - shaft)); ctx.lineTo(w * 0.62, h * (1 - shaft))
      ctx.lineTo(w * 0.62, h); ctx.closePath()
    } else if (geo === "arrow-up") {
      ctx.moveTo(cx, 0); ctx.lineTo(w, h * 0.38); ctx.lineTo(w * (1 - shaft), h * 0.38)
      ctx.lineTo(w * (1 - shaft), h); ctx.lineTo(w * shaft, h); ctx.lineTo(w * shaft, h * 0.38)
      ctx.lineTo(0, h * 0.38); ctx.closePath()
    } else {
      ctx.moveTo(cx, h); ctx.lineTo(w, h * 0.62); ctx.lineTo(w * (1 - shaft), h * 0.62)
      ctx.lineTo(w * (1 - shaft), 0); ctx.lineTo(w * shaft, 0); ctx.lineTo(w * shaft, h * 0.62)
      ctx.lineTo(0, h * 0.62); ctx.closePath()
    }
  } else if (geo === "heart") {
    ctx.moveTo(cx, h * 0.9)
    ctx.bezierCurveTo(w * 0.05, h * 0.55, w * 0.05, h * 0.1, w * 0.28, h * 0.1)
    ctx.bezierCurveTo(w * 0.42, h * 0.1, cx, h * 0.3, cx, h * 0.3)
    ctx.bezierCurveTo(cx, h * 0.3, w * 0.58, h * 0.1, w * 0.72, h * 0.1)
    ctx.bezierCurveTo(w * 0.95, h * 0.1, w * 0.95, h * 0.55, cx, h * 0.9)
    ctx.closePath()
  } else if (geo === "cross") {
    const a = 0.34, b = 0.66
    ctx.moveTo(w * a, 0); ctx.lineTo(w * b, 0); ctx.lineTo(w * b, h * a)
    ctx.lineTo(w, h * a); ctx.lineTo(w, h * b); ctx.lineTo(w * b, h * b)
    ctx.lineTo(w * b, h); ctx.lineTo(w * a, h); ctx.lineTo(w * a, h * b)
    ctx.lineTo(0, h * b); ctx.lineTo(0, h * a); ctx.lineTo(w * a, h * a)
    ctx.closePath()
  } else {
    ctx.rect(0, 0, w, h)
  }
}
