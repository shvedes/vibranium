.pragma library

// Pure paint-document helpers: formats, canvas geometry, monitor defaults,
// flood fill and bounded undo bookkeeping. The QML surface owns the Canvas
// context; everything that can be decided from numbers lives here so it is
// unit-drivable.

var MIN_SIZE = 1
var MAX_SIZE = 16384
var HISTORY_LIMIT = 48
var HISTORY_BYTES = 48 * 1024 * 1024

var FORMATS = [
  { id: "png", label: "PNG", ext: "png" },
  { id: "jpg", label: "JPG", ext: "jpg", also: ["jpeg"] },
  { id: "webp", label: "WebP", ext: "webp" },
  { id: "ppm", label: "PPM", ext: "ppm" }
]

var PROJECT_FORMAT = { id: "json", label: "Paint JSON", ext: "json", mime: "application/json" }

// Paint's editable project snapshot. The image is the transparent artwork;
// the paper is presentation owned by the live appearance, not the document,
// so it is deliberately absent from the stored project.
function projectObject(width, height, image, tool, ink, brushSize) {
  return {
    format: "vibranium-paint",
    version: 1,
    width: clampDimension(width),
    height: clampDimension(height),
    tool: String(tool ?? "brush"),
    ink: String(ink ?? "#000000"),
    brushSize: Math.max(1, Math.min(64, Math.round(Number(brushSize) || 6))),
    image: String(image ?? "")
  }
}

function isProjectPath(path) {
  return /\.json$/i.test(String(path === undefined || path === null ? "" : path))
}

function normalizeProject(data) {
  if (data === null || typeof data !== "object") return null
  if (String(data.format) !== "vibranium-paint") return null
  const width = clampDimension(data.width)
  const height = clampDimension(data.height)
  const image = String(data.image ?? "")
  if (!/^data:image\/[a-z+.-]+;base64,/i.test(image)) return null
  return {
    width: width,
    height: height,
    tool: String(data.tool ?? "brush"),
    ink: String(data.ink ?? "#000000"),
    brushSize: Math.max(1, Math.min(64, Math.round(Number(data.brushSize) || 6))),
    image: image
  }
}

function formatById(id) {
  const wanted = String(id === undefined || id === null ? "" : id).toLowerCase()
  for (let i = 0; i < FORMATS.length; i++) {
    if (FORMATS[i].id === wanted) return FORMATS[i]
  }
  return FORMATS[0]
}

function normalizeFormat(id) {
  return formatById(id).id
}

function extension(id) {
  return formatById(id).ext
}

function label(id) {
  return formatById(id).label
}

// The format a path names, or "" when its suffix is not one of the four.
function formatForPath(path) {
  const value = String(path === undefined || path === null ? "" : path)
  const dot = value.lastIndexOf(".")
  if (dot < 0) return ""
  const ext = value.substring(dot + 1).toLowerCase()
  for (let i = 0; i < FORMATS.length; i++) {
    const format = FORMATS[i]
    if (format.ext === ext) return format.id
    if (Array.isArray(format.also) && format.also.indexOf(ext) !== -1) return format.id
  }
  return ""
}

function _stripFormatSuffix(path) {
  const value = String(path)
  const dot = value.lastIndexOf(".")
  if (dot < 0) return value
  const ext = value.substring(dot + 1).toLowerCase()
  for (let i = 0; i < FORMATS.length; i++) {
    const format = FORMATS[i]
    if (format.ext === ext || (Array.isArray(format.also) && format.also.indexOf(ext) !== -1))
      return value.substring(0, dot)
  }
  return value
}

// A chosen path always carries the chosen format's suffix. A supported suffix
// is replaced; an unrelated one is kept as part of the name and the format is
// appended, so "study.v2" becomes "study.v2.png" rather than "study.png".
function withExtension(path, id) {
  const value = String(path === undefined || path === null ? "" : path)
  if (value === "") return ""
  const format = formatById(id)
  const lower = value.toLowerCase()
  if (lower.endsWith("." + format.ext)) return value
  return _stripFormatSuffix(value) + "." + format.ext
}

function fileNameFor(name, id) {
  const base = _stripFormatSuffix(String(name === undefined || name === null ? "" : name))
    .replace(/^.*\//, "")
  return (base === "" ? "Untitled" : base) + "." + extension(id)
}

function titleForPath(path) {
  const value = String(path === undefined || path === null ? "" : path)
  const slash = value.lastIndexOf("/")
  return slash < 0 ? value : value.substring(slash + 1)
}

// ---------------------------------------------------------------- dimensions

function clampDimension(value) {
  const n = Math.round(Number(value))
  if (!isFinite(n)) return MIN_SIZE
  return Math.max(MIN_SIZE, Math.min(MAX_SIZE, n))
}

// The drawing area starts at the largest connected output's current
// resolution. Quickshell's HyprlandMonitor publishes logical width/height;
// invalid or zero-sized entries are skipped, and the first valid screen is the
// fallback on a host without Hyprland. Returns the record the window stores.
function largestMonitorSize(monitors, fallbackWidth, fallbackHeight) {
  const list = monitors && typeof monitors.length === "number" ? monitors : []
  let best = null
  for (let i = 0; i < list.length; i++) {
    const w = Math.round(Number(list[i] && list[i].width))
    const h = Math.round(Number(list[i] && list[i].height))
    if (!(w > 0) || !(h > 0)) continue
    if (best === null || w * h > best.width * best.height
        || (w * h === best.width * best.height && w > best.width))
      best = { width: w, height: h }
  }
  if (best !== null)
    return { width: clampDimension(best.width), height: clampDimension(best.height) }
  return {
    width: clampDimension(Number(fallbackWidth) || 1920),
    height: clampDimension(Number(fallbackHeight) || 1080)
  }
}

// ---------------------------------------------------------------- geometry

function normRect(x0, y0, x1, y1) {
  const x = Math.min(x0, x1)
  const y = Math.min(y0, y1)
  return {
    x: x,
    y: y,
    w: Math.max(1, Math.abs(x1 - x0)),
    h: Math.max(1, Math.abs(y1 - y0))
  }
}

// Bounds of a polyline in document pixels. A single point still has a
// one-pixel box, so a click can capture its round cap for undo.
function pointsBounds(points) {
  if (!Array.isArray(points) || points.length === 0) return null
  let minX = Infinity
  let minY = Infinity
  let maxX = -Infinity
  let maxY = -Infinity
  for (let i = 0; i < points.length; i++) {
    const p = points[i]
    if (!p || p.length < 2) continue
    minX = Math.min(minX, p[0])
    minY = Math.min(minY, p[1])
    maxX = Math.max(maxX, p[0])
    maxY = Math.max(maxY, p[1])
  }
  if (!isFinite(minX)) return null
  return { x: minX, y: minY, w: Math.max(1, maxX - minX), h: Math.max(1, maxY - minY) }
}

function rectUnion(a, b) {
  if (a === null) return b
  if (b === null) return a
  const x = Math.min(a.x, b.x)
  const y = Math.min(a.y, b.y)
  return {
    x: x,
    y: y,
    w: Math.max(a.x + a.w, b.x + b.w) - x,
    h: Math.max(a.y + a.h, b.y + b.h) - y
  }
}

function expandRect(rect, pad) {
  if (rect === null) return null
  const p = Math.max(0, Number(pad) || 0)
  return { x: rect.x - p, y: rect.y - p, w: rect.w + p * 2, h: rect.h + p * 2 }
}

// A rect inside the document. A draw at the edge must capture only pixels
// that exist; getImageData with an out-of-range origin returns nothing. A
// rectangle that lies entirely outside the document has no pixels at all and
// is null, not a one-pixel phantom at the nearest edge.
function clampRect(rect, width, height) {
  if (rect === null) return null
  const x = Math.max(0, Math.floor(rect.x))
  const y = Math.max(0, Math.floor(rect.y))
  const right = Math.min(width, Math.ceil(rect.x + rect.w))
  const bottom = Math.min(height, Math.ceil(rect.y + rect.h))
  if (right <= x || bottom <= y) return null
  return { x: x, y: y, w: right - x, h: bottom - y }
}

// Shift-constrained line: the pointer is projected onto the nearest 45 degree
// ray, preserving the pressed point.
function constrainLine(x0, y0, x1, y1) {
  const dx = x1 - x0
  const dy = y1 - y0
  const len = Math.sqrt(dx * dx + dy * dy)
  if (len < 0.0001) return { x: x1, y: y1 }
  const step = Math.PI / 4
  const angle = Math.round(Math.atan2(dy, dx) / step) * step
  return { x: x0 + Math.cos(angle) * len, y: y0 + Math.sin(angle) * len }
}

// Shift-constrained rectangle or ellipse: the longer side becomes the side of
// the square, in the direction the pointer travelled.
function squareCorner(x0, y0, x1, y1) {
  const dx = x1 - x0
  const dy = y1 - y0
  const side = Math.max(Math.abs(dx), Math.abs(dy))
  return {
    x: x0 + (dx < 0 ? -side : side),
    y: y0 + (dy < 0 ? -side : side)
  }
}

// Deterministic spray dabs for one pointer sample. The seed is a property of
// the surface's stroke queue, not Math.random, so a replay and a test produce
// the same dots. Points are uniform in the disk around their point on the
// segment, which keeps the density even when the pointer moves fast.
function sprayPoints(x0, y0, x1, y1, radius, count, seed) {
  const ax = Number(x0) || 0
  const ay = Number(y0) || 0
  const bx = Number(x1) || 0
  const by = Number(y1) || 0
  const r = Math.max(0.5, Math.abs(Number(radius)) || 0.5)
  const n = Math.max(0, Math.min(1000, Math.floor(Number(count) || 0)))
  let state = (Number(seed) >>> 0) || 0x9e3779b9
  const random = function() {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0
    return state / 4294967296
  }
  const points = []
  for (let i = 0; i < n; i++) {
    const t = random()
    const angle = random() * Math.PI * 2
    const distance = Math.sqrt(random()) * r
    points.push({
      x: ax + (bx - ax) * t + Math.cos(angle) * distance,
      y: ay + (by - ay) * t + Math.sin(angle) * distance,
      size: random() < 0.3 ? 2 : 1
    })
  }
  return points
}

// ---------------------------------------------------------------- pixels

function hexToRgba(value) {
  const s = String(value === undefined || value === null ? "" : value).trim()
  const h = s.charAt(0) === "#" ? s.substring(1) : s
  if (/^[0-9a-fA-F]{3,4}$/.test(h)) {
    const r = parseInt(h.charAt(0) + h.charAt(0), 16)
    const g = parseInt(h.charAt(1) + h.charAt(1), 16)
    const b = parseInt(h.charAt(2) + h.charAt(2), 16)
    return [r, g, b, 255]
  }
  if (/^[0-9a-fA-F]{6}([0-9a-fA-F]{2})?$/.test(h)) {
    return [
      parseInt(h.substring(0, 2), 16),
      parseInt(h.substring(2, 4), 16),
      parseInt(h.substring(4, 6), 16),
      255
    ]
  }
  return [0, 0, 0, 255]
}

function rgbaToHex(r, g, b) {
  function byte(n) {
    const v = Math.max(0, Math.min(255, Math.round(Number(n) || 0)))
    const s = v.toString(16)
    return s.length < 2 ? "0" + s : s
  }
  return "#" + byte(r) + byte(g) + byte(b)
}

// Scanline flood fill over a CanvasImageData-shaped object. Mutates `data` in
// place and reports the changed bounding box, which is what the undo stack
// captures. `tolerance` is a per-channel byte difference; 0 fills only pixels
// exactly equal to the seed. `grow` expands the result by that many boundary
// pixels: Canvas antialiasing leaves a one-pixel ink/paper fringe that an
// exact flood fill otherwise leaves as a visible seam under a shape outline.
//
// Filling a blank 4K sheet used to spend nine seconds in per-pixel function
// calls. This version keeps the same scanline result but compares a packed
// 32-bit pixel first, inlines the tolerance check, and writes each run with a
// typed-array fill instead of one JS store per channel. The visible mask also
// doubles as the grow ring marker, so no second full-document byte array is
// allocated for the seam pass.
function floodFill(image, x, y, color, tolerance, grow) {
  const width = image ? Math.floor(Number(image.width)) : 0
  const height = image ? Math.floor(Number(image.height)) : 0
  const data = image ? image.data : null
  if (!(width > 0) || !(height > 0) || !data || data.length < width * height * 4)
    return { changed: 0, bounds: null }
  const sx = Math.floor(Number(x))
  const sy = Math.floor(Number(y))
  if (!(sx >= 0 && sy >= 0 && sx < width && sy < height))
    return { changed: 0, bounds: null }

  const seed = (sy * width + sx) * 4
  const tr = data[seed]
  const tg = data[seed + 1]
  const tb = data[seed + 2]
  const ta = data[seed + 3]
  const fill = hexToRgba(color)
  if (tr === fill[0] && tg === fill[1] && tb === fill[2] && ta === 255)
    return { changed: 0, bounds: null }

  const tol = Math.max(0, Math.min(255, Number(tolerance) || 0))
  const pixels = width * height
  const seen = new Uint8Array(pixels)
  const canFill = typeof seen.fill === "function"

  // A packed view turns the common exact match into one comparison. Canvas
  // data is RGBA bytes, so the packed order depends on the host's endianness.
  let view = null
  if (data.byteOffset === 0 && data.buffer && data.length >= pixels * 4) {
    try { view = new Uint32Array(data.buffer, 0, pixels) } catch (e) { view = null }
  }
  const littleEndian = new Uint8Array(new Uint32Array([1]).buffer)[0] === 1
  const fillPacked = littleEndian
    ? ((255 << 24) | (fill[2] << 16) | (fill[1] << 8) | fill[0]) >>> 0
    : ((fill[0] << 24) | (fill[1] << 16) | (fill[2] << 8) | 255) >>> 0
  const targetPacked = littleEndian
    ? ((ta << 24) | (tb << 16) | (tg << 8) | tr) >>> 0
    : ((tr << 24) | (tg << 16) | (tb << 8) | ta) >>> 0

  const stack = [sx, sy]
  let changed = 0
  let minX = width
  let minY = height
  let maxX = -1
  let maxY = -1

  while (stack.length > 0) {
    const py = stack.pop()
    const px = stack.pop()
    if (py < 0 || py >= height || px < 0 || px >= width) continue
    const row = py * width
    const pixel = row + px
    if (seen[pixel]) continue
    let ok = view === null ? false : view[pixel] === targetPacked
    if (!ok) {
      const i = pixel << 2
      ok = data[i] - tr <= tol && tr - data[i] <= tol
        && data[i + 1] - tg <= tol && tg - data[i + 1] <= tol
        && data[i + 2] - tb <= tol && tb - data[i + 2] <= tol
        && data[i + 3] - ta <= tol && ta - data[i + 3] <= tol
    }
    if (!ok) continue

    let left = px
    while (left > 0) {
      const p = row + left - 1
      if (seen[p]) break
      if (view !== null && view[p] === targetPacked) { left--; continue }
      const i = p << 2
      if (!(data[i] - tr <= tol && tr - data[i] <= tol
        && data[i + 1] - tg <= tol && tg - data[i + 1] <= tol
        && data[i + 2] - tb <= tol && tb - data[i + 2] <= tol
        && data[i + 3] - ta <= tol && ta - data[i + 3] <= tol)) break
      left--
    }
    let right = px
    while (right < width - 1) {
      const p = row + right + 1
      if (seen[p]) break
      if (view !== null && view[p] === targetPacked) { right++; continue }
      const i = p << 2
      if (!(data[i] - tr <= tol && tr - data[i] <= tol
        && data[i + 1] - tg <= tol && tg - data[i + 1] <= tol
        && data[i + 2] - tb <= tol && tb - data[i + 2] <= tol
        && data[i + 3] - ta <= tol && ta - data[i + 3] <= tol)) break
      right++
    }
    if (left > right) continue

    const count = right - left + 1
    if (canFill) seen.fill(1, row + left, row + right + 1)
    else {
      for (let cx = left; cx <= right; cx++) seen[row + cx] = 1
    }
    if (view !== null && canFill) view.fill(fillPacked, row + left, row + right + 1)
    else {
      for (let cx = left; cx <= right; cx++) {
        const i = (row + cx) << 2
        data[i] = fill[0]
        data[i + 1] = fill[1]
        data[i + 2] = fill[2]
        data[i + 3] = 255
      }
    }
    changed += count
    if (left < minX) minX = left
    if (right > maxX) maxX = right
    if (py < minY) minY = py
    if (py > maxY) maxY = py

    // Queue the contiguous matching spans above and below this run, not every
    // matching pixel: a wide fill costs one stack entry per span per row.
    for (let r = 0; r < 2; r++) {
      const ny = r === 0 ? py - 1 : py + 1
      if (ny < 0 || ny >= height) continue
      const nrow = ny * width
      let cx = left
      while (cx <= right) {
        while (cx <= right) {
          const p = nrow + cx
          if (seen[p]) { cx++; continue }
          if (view !== null && view[p] === targetPacked) break
          const i = p << 2
          if (data[i] - tr <= tol && tr - data[i] <= tol
            && data[i + 1] - tg <= tol && tg - data[i + 1] <= tol
            && data[i + 2] - tb <= tol && tb - data[i + 2] <= tol
            && data[i + 3] - ta <= tol && ta - data[i + 3] <= tol) break
          cx++
        }
        if (cx > right) break
        stack.push(cx, ny)
        while (cx <= right) {
          const p = nrow + cx
          if (seen[p]) break
          if (view !== null && view[p] === targetPacked) { cx++; continue }
          const i = p << 2
          if (!(data[i] - tr <= tol && tr - data[i] <= tol
            && data[i + 1] - tg <= tol && tg - data[i + 1] <= tol
            && data[i + 2] - tb <= tol && tb - data[i + 2] <= tol
            && data[i + 3] - ta <= tol && ta - data[i + 3] <= tol)) break
          cx++
        }
      }
    }
  }

  // Canvas antialiasing leaves a fringe between the fill and an outline. Grow
  // only over the immediate boundary of the original mask, one pixel per pass:
  // this closes a one-pixel seam without crossing a solid one-pixel stroke.
  const ring = Math.max(0, Math.min(2, Math.floor(Number(grow) || 0)))
  for (let pass = 0; pass < ring; pass++) {
    // Only the filled bounds plus one pixel can contribute to this pass. A
    // small fill should not touch the whole document twice for the seam.
    const scanX = Math.max(0, minX - 1)
    const scanY = Math.max(0, minY - 1)
    const scanRight = Math.min(width - 1, maxX + 1)
    const scanBottom = Math.min(height - 1, maxY + 1)
    // Mark the ring in `seen` (2) as it is discovered, then write the queued
    // pixels. The old pass allocated a second width*height mask per fill.
    const edge = []
    for (let py = scanY; py <= scanBottom; py++) {
      const row = py * width
      for (let px = scanX; px <= scanRight; px++) {
        const pixel = row + px
        if (seen[pixel] !== 1) continue
        if (px > 0 && seen[pixel - 1] === 0) { seen[pixel - 1] = 2; edge.push(pixel - 1) }
        if (px + 1 < width && seen[pixel + 1] === 0) { seen[pixel + 1] = 2; edge.push(pixel + 1) }
        if (py > 0 && seen[pixel - width] === 0) { seen[pixel - width] = 2; edge.push(pixel - width) }
        if (py + 1 < height && seen[pixel + width] === 0) { seen[pixel + width] = 2; edge.push(pixel + width) }
      }
    }
    for (let e = 0; e < edge.length; e++) {
      const pixel = edge[e]
      seen[pixel] = 1
      if (view !== null) view[pixel] = fillPacked
      else {
        const i = pixel << 2
        data[i] = fill[0]
        data[i + 1] = fill[1]
        data[i + 2] = fill[2]
        data[i + 3] = 255
      }
      changed++
      const px = pixel % width
      const py = (pixel - px) / width
      if (px < minX) minX = px
      if (px > maxX) maxX = px
      if (py < minY) minY = py
      if (py > maxY) maxY = py
    }
  }

  return changed === 0 ? { changed: 0, bounds: null } : {
    changed: changed,
    bounds: { x: minX, y: minY, w: maxX - minX + 1, h: maxY - minY + 1 }
  }
}

// ---------------------------------------------------------------- history

function tileBytes(tile) {
  let bytes = 0
  if (tile && tile.before && tile.before.data) bytes += tile.before.data.length
  if (tile && tile.after && tile.after.data) bytes += tile.after.data.length
  return bytes
}

function entryBytes(entry) {
  if (!entry) return 0
  let bytes = 0
  // A committed operation keeps its before-tiles and one after snapshot in
  // separate fields; both stay alive until the entry leaves the stack.
  if (entry.after && entry.after.data) bytes += entry.after.data.length
  if (!Array.isArray(entry.tiles)) return bytes
  for (let i = 0; i < entry.tiles.length; i++) bytes += tileBytes(entry.tiles[i])
  return bytes
}

// Push one operation and drop the oldest entries until both the count and the
// byte budget fit. The newest entry is never dropped.
function pushHistory(stack, entry, limit, maxBytes) {
  stack.push(entry)
  const cap = Math.max(1, Math.floor(Number(limit) || HISTORY_LIMIT))
  const budget = Math.max(0, Number(maxBytes) || HISTORY_BYTES)
  let bytes = 0
  for (let i = 0; i < stack.length; i++) bytes += entryBytes(stack[i])
  while (stack.length > cap || (bytes > budget && stack.length > 1)) {
    bytes -= entryBytes(stack[0])
    stack.shift()
  }
  return stack
}
