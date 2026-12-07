.pragma library
.import "../../../common/math/Range.js" as Range
.import "../../../common/image/CanvasTheme.js" as Theme

// The native drawing document. Everything a drawing is lives in one plain
// JSON object: pages carry their camera, shapes carry their page-space
// position, size, rotation and the geometry their type needs. There is no
// encoded path and no schema migration layer; a file is the document.

var FORMAT = "vibranium.canvas"
var CLIP_FORMAT = "vibranium.canvas.clipboard"
var VERSION = 1
var FIRST_INDEX = 1

var strokeWidth = Theme.strokeWidth
var fontSize = Theme.fontSize
var labelSize = Theme.labelSize
var arrowLabelSize = Theme.arrowLabelSize
var arrowheadSize = Theme.arrowheadSize
var isHexColor = Theme.isHex
var shapeSwatch = Theme.swatch

var TYPES = ["geo", "draw", "highlight", "arrow", "line", "text", "note", "frame", "image", "group"]

// ---------------------------------------------------------------------------
// small helpers
// ---------------------------------------------------------------------------

function clone(value) {
  if (value === undefined) return undefined
  return JSON.parse(JSON.stringify(value))
}

function finite(value, fallback) {
  const n = Number(value)
  return Number.isFinite(n) ? n : fallback
}

function randomId() {
  const alphabet = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
  let body = ""
  for (let i = 0; i < 18; i++) body += alphabet[Math.floor(Math.random() * alphabet.length)]
  return body
}

function uid(kind) {
  return String(kind) + ":" + randomId()
}

function nowId() {
  return "shape:" + Date.now().toString(36) + Math.random().toString(36).slice(2, 8)
}

function shapeById(doc, id) {
  return doc && doc.shapes ? doc.shapes[id] || null : null
}

function pageById(doc, id) {
  const pages = doc.pages || []
  for (let i = 0; i < pages.length; i++) if (pages[i].id === id) return pages[i]
  return null
}

function currentPage(doc) {
  return pageById(doc, doc.currentPage) || doc.pages[0] || null
}

function sortByIndex(a, b) {
  return finite(a.index, 0) - finite(b.index, 0)
}

function nextIndex(doc, pageId, parentId) {
  let max = -1
  const shapes = doc.shapes || {}
  for (const id in shapes) {
    const s = shapes[id]
    if (s.page !== pageId) continue
    if (String(s.parent) !== String(parentId)) continue
    max = Math.max(max, finite(s.index, 0))
  }
  return max + 1
}

function minIndex(doc, pageId, parentId) {
  let min = 1
  let found = false
  const shapes = doc.shapes || {}
  for (const id in shapes) {
    const s = shapes[id]
    if (s.page !== pageId) continue
    if (String(s.parent) !== String(parentId)) continue
    if (!found) { min = finite(s.index, 0); found = true }
    else min = Math.min(min, finite(s.index, 0))
  }
  return found ? min - 1 : 0
}

// ---------------------------------------------------------------------------
// construction
// ---------------------------------------------------------------------------

function newPage(name, index) {
  return {
    id: uid("page"),
    name: String(name || "Page"),
    index: finite(index, 0),
    camera: { x: 0, y: 0, zoom: 1 }
  }
}

function newDrawing(options) {
  const opts = options || {}
  const page = newPage("Page 1", 0)
  return {
    format: FORMAT,
    version: VERSION,
    name: String(opts.name || "Untitled"),
    gridSize: 10,
    dark: opts.dark === true,
    currentPage: page.id,
    pages: [page],
    shapes: {},
    bindings: {},
    assets: {},
    meta: {}
  }
}

function defaultShape(type, pageId, options) {
  const opts = options || {}
  const s = {
    id: opts.id || uid("shape"),
    type: type,
    page: pageId,
    parent: opts.parent || pageId,
    index: finite(opts.index, 0),
    x: finite(opts.x, 0),
    y: finite(opts.y, 0),
    w: finite(opts.w, 100),
    h: finite(opts.h, 100),
    rotation: 0,
    opacity: 1,
    locked: false,
    color: "black",
    labelColor: "black",
    fill: "none",
    dash: "solid",
    size: "m",
    font: "draw",
    align: "middle",
    valign: "middle",
    textAlign: "start",
    text: "",
    autoSize: false,
    url: "",
    name: "",
    flipX: false,
    flipY: false,
    points: [],
    linePoints: [],
    isClosed: false,
    spline: "line",
    kind: "arc",
    headStart: "none",
    headEnd: "arrow",
    start: { x: 0, y: 0 },
    end: { x: 100, y: 0 },
    bend: 0,
    labelPosition: 0.5,
    elbowMidPoint: 0.5,
    assetId: "",
    crop: null,
    altText: ""
  }

  if (type === "geo") {
    s.geo = opts.geo || "rectangle"
    s.w = finite(opts.w, 100)
    s.h = finite(opts.h, 100)
  } else if (type === "draw" || type === "highlight") {
    s.w = 0
    s.h = 0
    s.dash = "solid"
    s.fill = "none"
  } else if (type === "arrow") {
    s.w = 100
    s.h = 0
    s.start = { x: finite(opts.x, 0), y: finite(opts.y, 0) }
    s.end = { x: s.start.x + 100, y: s.start.y }
    s.headStart = "none"
    s.headEnd = "arrow"
    s.kind = "arc"
    s.bend = 0
  } else if (type === "line") {
    s.w = 100
    s.h = 100
    s.spline = "line"
    s.linePoints = [
      { id: "a1", index: 0, x: s.x, y: s.y },
      { id: "a2", index: 1, x: s.x + 100, y: s.y + 100 }
    ]
  } else if (type === "text") {
    s.w = 8
    s.h = 32
    s.autoSize = true
    s.fontScale = 1
    s.textAlign = "start"
    s.size = "m"
  } else if (type === "note") {
    s.w = 200
    s.h = 200
    s.color = "yellow"
    s.align = "middle"
    s.valign = "middle"
  } else if (type === "frame") {
    s.w = 480
    s.h = 300
    s.name = "Frame"
    s.color = "black"
  } else if (type === "image") {
    s.w = 320
    s.h = 240
  } else if (type === "group") {
    s.w = 0
    s.h = 0
  }

  for (const key in opts) {
    if (key === "id" || key === "parent" || key === "index") continue
    s[key] = clone(opts[key])
  }
  return s
}

// ---------------------------------------------------------------------------
// serialization
// ---------------------------------------------------------------------------

function serializeShape(s) {
  const out = clone(s)
  delete out._draft
  delete out._selected
  delete out._hover
  return out
}

function serializeSort(a, b) {
  if (a.page !== b.page) return String(a.page) < String(b.page) ? -1 : 1
  if (a.parent !== b.parent) return String(a.parent) < String(b.parent) ? -1 : 1
  return sortByIndex(a, b)
}

// The document as it is written: sorted shape/binding/asset/page arrays with
// page cameras included unless the caller is comparing content only.
function documentObject(doc, omitCameras) {
  sync(doc)
  const shapes = []
  for (const id in doc.shapes) shapes.push(serializeShape(doc.shapes[id]))
  shapes.sort(serializeSort)
  const bindings = []
  for (const id in doc.bindings) bindings.push(clone(doc.bindings[id]))
  bindings.sort((a, b) => String(a.id) < String(b.id) ? -1 : String(a.id) > String(b.id) ? 1 : 0)
  const assets = []
  for (const id in doc.assets) assets.push(clone(doc.assets[id]))
  assets.sort((a, b) => String(a.id) < String(b.id) ? -1 : String(a.id) > String(b.id) ? 1 : 0)
  const pages = clone(doc.pages).sort(sortByIndex)
  if (omitCameras === true) for (let i = 0; i < pages.length; i++) delete pages[i].camera
  return {
    format: FORMAT,
    version: VERSION,
    name: doc.name,
    gridSize: finite(doc.gridSize, 10),
    dark: doc.dark === true,
    currentPage: doc.currentPage,
    pages: pages,
    shapes: shapes,
    bindings: bindings,
    assets: assets,
    meta: doc.meta || {}
  }
}

function stringify(doc, pretty) {
  return JSON.stringify(documentObject(doc, false),
    null, pretty === false ? 0 : 2)
}

// JSON with object keys sorted. A document read back from a QML var property
// has passed through QVariantMap, which reorders keys; equality of the saved
// state must not depend on that.
function canonicalJSON(value) {
  if (value === null || value === undefined || typeof value !== "object")
    return JSON.stringify(value)
  if (Array.isArray(value)) {
    const items = []
    for (let i = 0; i < value.length; i++) items.push(canonicalJSON(value[i]))
    return "[" + items.join(",") + "]"
  }
  const keys = Object.keys(value).sort()
  const fields = []
  for (let i = 0; i < keys.length; i++) {
    const v = value[keys[i]]
    if (v === undefined) continue
    fields.push(JSON.stringify(keys[i]) + ":" + canonicalJSON(v))
  }
  return "{" + fields.join(",") + "}"
}

// Compact, camera-free, canonical serialization for dirty/save-point
// comparisons. Where the user is looking is view state, and key order is not
// content: neither may make a saved document look edited.
function savedText(doc) { return canonicalJSON(documentObject(doc, true)) }

function normalizeShape(raw, pages) {
  if (!raw || typeof raw !== "object") return null
  const type = String(raw.type || "")
  if (TYPES.indexOf(type) === -1) return null
  const page = pages[String(raw.page)] ? String(raw.page) : (pages[raw.page] ? raw.page : null)
  if (!page) return null
  const s = defaultShape(type, page, { id: String(raw.id || nowId()) })
  for (const key in raw) {
    if (key === "points") {
      s.points = Array.isArray(raw.points) ? raw.points.map(p => ({
        x: finite(p.x, 0), y: finite(p.y, 0), p: finite(p.p, 0.5)
      })) : []
    } else if (key === "linePoints") {
      s.linePoints = Array.isArray(raw.linePoints) ? raw.linePoints.map((p, i) => ({
        id: String(p.id || ("p" + (i + 1))),
        index: finite(p.index, i),
        x: finite(p.x, 0),
        y: finite(p.y, 0)
      })) : []
    } else if (key === "start" || key === "end") {
      if (raw[key] && typeof raw[key] === "object")
        s[key] = { x: finite(raw[key].x, 0), y: finite(raw[key].y, 0) }
    } else if (key === "crop") {
      s.crop = raw.crop && typeof raw.crop === "object" ? clone(raw.crop) : null
    } else if (key === "meta" && raw.meta && typeof raw.meta === "object") {
      s.meta = clone(raw.meta)
    } else if (key === "id" || key === "type" || key === "page") {
      continue
    } else {
      s[key] = clone(raw[key])
    }
  }
  s.parent = String(s.parent || page)
  s.index = finite(s.index, 0)
  s.x = finite(s.x, 0)
  s.y = finite(s.y, 0)
  s.w = finite(s.w, 0)
  s.h = finite(s.h, 0)
  s.rotation = finite(s.rotation, 0)
  s.opacity = Range.clamp(finite(s.opacity, 1), 0, 1)
  s.locked = s.locked === true
  // "draw" was an old duplicate of Solid. Keep it renderable for documents
  // already on disk, but normalize it so the style panel shows the right chip.
  if (s.dash === "draw") s.dash = "solid"
  if (s.type === "draw" || s.type === "highlight" || s.type === "line") updatePointsBounds(s)
  if (s.type === "arrow") updateArrowBounds(s)
  if (s.type === "text" && s.autoSize !== true) autoSizeText(s)
  return s
}

function parse(text) {
  let raw
  try { raw = JSON.parse(String(text)) } catch (e) { throw new Error("not valid JSON") }
  if (!raw || typeof raw !== "object") throw new Error("not a drawing")
  const format = String(raw.format || "")
  // Older drawings carry the app's former format name; their JSON shape is
  // unchanged, so they stay readable. New files always use FORMAT.
  if (format !== FORMAT && format !== "vibranium.draw") throw new Error("not a Canvas document")
  if (finite(raw.version, 0) > VERSION) throw new Error("document is from a newer Canvas version")
  const doc = newDrawing({ name: raw.name || "Untitled" })
  doc.gridSize = finite(raw.gridSize, 10)
  doc.dark = raw.dark === true
  doc.meta = raw.meta && typeof raw.meta === "object" ? clone(raw.meta) : {}
  doc.pages = []
  doc.shapes = {}
  doc.bindings = {}
  doc.assets = {}
  const pages = Array.isArray(raw.pages) ? raw.pages : []
  for (let i = 0; i < pages.length; i++) {
    const p = pages[i]
    if (!p || !p.id) continue
    const page = {
      id: String(p.id),
      name: String(p.name || ("Page " + (i + 1))),
      index: finite(p.index, i),
      camera: {
        x: finite(p.camera && p.camera.x, 0),
        y: finite(p.camera && p.camera.y, 0),
        zoom: Range.clamp(finite(p.camera && p.camera.zoom, 1), 0.02, 64)
      }
    }
    doc.pages.push(page)
  }
  doc.pages.sort(sortByIndex)
  if (doc.pages.length === 0) doc.pages = [newPage("Page 1", 0)]
  const pageMap = {}
  for (let i = 0; i < doc.pages.length; i++) pageMap[doc.pages[i].id] = doc.pages[i]
  const shapes = Array.isArray(raw.shapes) ? raw.shapes : []
  for (let i = 0; i < shapes.length; i++) {
    const s = normalizeShape(shapes[i], pageMap)
    if (s !== null) doc.shapes[s.id] = s
  }
  const bindings = Array.isArray(raw.bindings) ? raw.bindings : []
  for (let i = 0; i < bindings.length; i++) {
    const b = bindings[i]
    if (!b || !b.id || !b.from || !b.to) continue
    doc.bindings[String(b.id)] = {
      id: String(b.id), type: "arrow", from: String(b.from), to: String(b.to),
      terminal: b.terminal === "start" ? "start" : "end",
      anchor: { x: finite(b.anchor && b.anchor.x, 0.5), y: finite(b.anchor && b.anchor.y, 0.5) },
      snap: String(b.snap || "none")
    }
  }
  const assets = Array.isArray(raw.assets) ? raw.assets : []
  for (let i = 0; i < assets.length; i++) {
    const a = assets[i]
    if (!a || !a.id) continue
    doc.assets[String(a.id)] = {
      id: String(a.id), type: String(a.type || "image"),
      name: String(a.name || ""), mime: String(a.mime || ""),
      src: String(a.src || ""), w: finite(a.w, 0), h: finite(a.h, 0)
    }
  }
  doc.currentPage = pageMap[raw.currentPage] ? String(raw.currentPage) : doc.pages[0].id
  return doc
}

// A clipboard payload is deliberately the same shape as a document, minus
// pages and cameras: selected shapes keep absolute page-space geometry, and
// the assets they reference travel with them so a paste into another window
// does not lose an image. Foreign text is refused rather than guessed at.
function clipboardEnvelope(shapes, bindings, assets) {
  return {
    format: CLIP_FORMAT,
    version: VERSION,
    shapes: clone(shapes || {}),
    bindings: clone(bindings || {}),
    assets: clone(assets || {})
  }
}

function parseClipboard(text) {
  let raw
  try { raw = JSON.parse(String(text)) } catch (e) { return null }
  if (!raw || typeof raw !== "object" || String(raw.format || "") !== CLIP_FORMAT) return null
  if (finite(raw.version, 0) > VERSION) return null
  const source = raw.shapes && typeof raw.shapes === "object" ? raw.shapes : {}
  const shapes = {}
  for (const id in source) {
    const item = source[id]
    if (!item || typeof item !== "object") continue
    const s = normalizeShape(Object.assign({}, item, {
      id: String(item.id || id), page: "__clipboard__", parent: "__clipboard__"
    }), { __clipboard__: { id: "__clipboard__" } })
    if (s !== null) shapes[String(s.id)] = s
  }
  if (Object.keys(shapes).length === 0) return null
  const bindings = {}
  const sourceBindings = raw.bindings && typeof raw.bindings === "object" ? raw.bindings : {}
  for (const id in sourceBindings) {
    const b = sourceBindings[id]
    if (!b || typeof b !== "object") continue
    if (shapes[String(b.from)] === undefined || shapes[String(b.to)] === undefined) continue
    bindings[String(b.id || id)] = {
      id: String(b.id || id), type: "arrow",
      from: String(b.from), to: String(b.to),
      terminal: b.terminal === "start" ? "start" : "end",
      anchor: {
        x: finite(b.anchor && b.anchor.x, 0.5),
        y: finite(b.anchor && b.anchor.y, 0.5)
      },
      snap: String(b.snap || "none")
    }
  }
  const assets = {}
  const sourceAssets = raw.assets && typeof raw.assets === "object" ? raw.assets : {}
  for (const id in sourceAssets) {
    const a = sourceAssets[id]
    if (!a || typeof a !== "object") continue
    assets[String(a.id || id)] = {
      id: String(a.id || id), type: String(a.type || "image"),
      name: String(a.name || ""), mime: String(a.mime || ""),
      src: String(a.src || ""), w: finite(a.w, 0), h: finite(a.h, 0)
    }
  }
  return { shapes: shapes, bindings: bindings, assets: assets, pastes: 0 }
}

function snapshot(doc) { return stringify(doc, false) }

function restore(text) { return parse(text) }

// Update arrows once after a batch of edits; cheap because arrows are a
// small share of a typical document.
function sync(doc) {
  if (!doc || !doc.shapes) return
  updateBoundArrows(doc)
}

// ---------------------------------------------------------------------------
// pages
// ---------------------------------------------------------------------------

function addPage(doc, name) {
  const page = newPage(name || ("Page " + (doc.pages.length + 1)), doc.pages.length)
  doc.pages.push(page)
  doc.currentPage = page.id
  return page
}

function deletePage(doc, pageId) {
  if (doc.pages.length <= 1) return false
  const index = doc.pages.findIndex(p => p.id === pageId)
  if (index < 0) return false
  doc.pages.splice(index, 1)
  for (const id in doc.shapes) if (doc.shapes[id].page === pageId) delete doc.shapes[id]
  for (const id in doc.bindings) {
    if (!doc.shapes[doc.bindings[id].from] || !doc.shapes[doc.bindings[id].to]) delete doc.bindings[id]
  }
  if (doc.currentPage === pageId) doc.currentPage = doc.pages[Math.max(0, index - 1)].id
  return true
}

function renamePage(doc, pageId, name) {
  const page = pageById(doc, pageId)
  if (!page) return false
  page.name = String(name || page.name)
  return true
}

function switchPage(doc, pageId) {
  if (!pageById(doc, pageId)) return false
  doc.currentPage = pageId
  return true
}

function cameraFor(doc, pageId) {
  const page = pageById(doc, pageId)
  if (!page) return { x: 0, y: 0, zoom: 1 }
  if (!page.camera) page.camera = { x: 0, y: 0, zoom: 1 }
  return page.camera
}

// ---------------------------------------------------------------------------
// geometry
// ---------------------------------------------------------------------------

function center(s) { return { x: s.x + s.w / 2, y: s.y + s.h / 2 } }

function rotatePoint(x, y, cx, cy, angle) {
  if (!angle) return { x: x, y: y }
  const c = Math.cos(angle), sn = Math.sin(angle)
  const dx = x - cx, dy = y - cy
  return { x: cx + dx * c - dy * sn, y: cy + dx * sn + dy * c }
}

function localPoint(s, p) {
  const c = center(s)
  return rotatePoint(p.x, p.y, c.x, c.y, -finite(s.rotation, 0))
}

function worldFromLocal(s, p) {
  const c = center(s)
  return rotatePoint(p.x, p.y, c.x, c.y, finite(s.rotation, 0))
}

function shapeCorners(s) {
  const c = center(s)
  const pts = [
    { x: s.x, y: s.y }, { x: s.x + s.w, y: s.y },
    { x: s.x + s.w, y: s.y + s.h }, { x: s.x, y: s.y + s.h }
  ]
  if (!finite(s.rotation, 0)) return pts
  return pts.map(p => rotatePoint(p.x, p.y, c.x, c.y, s.rotation))
}

function updatePointsBounds(s) {
  const pts = s.type === "line" ? s.linePoints : s.points
  if (!pts || pts.length === 0) return
  let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity
  for (let i = 0; i < pts.length; i++) {
    const p = pts[i]
    if (p.x < minX) minX = p.x
    if (p.y < minY) minY = p.y
    if (p.x > maxX) maxX = p.x
    if (p.y > maxY) maxY = p.y
  }
  s.x = minX
  s.y = minY
  s.w = Math.max(0, maxX - minX)
  s.h = Math.max(0, maxY - minY)
}

function updateArrowBounds(s) {
  const start = s.start || { x: s.x, y: s.y }
  const end = s.end || { x: s.x + s.w, y: s.y + s.h }
  let minX = Math.min(start.x, end.x), maxX = Math.max(start.x, end.x)
  let minY = Math.min(start.y, end.y), maxY = Math.max(start.y, end.y)
  if (s.kind !== "elbow" && finite(s.bend, 0) !== 0) {
    const dx = end.x - start.x, dy = end.y - start.y
    const len = Math.hypot(dx, dy) || 1
    const nx = -dy / len, ny = dx / len
    const cx = (start.x + end.x) / 2 + nx * finite(s.bend, 0) * len
    const cy = (start.y + end.y) / 2 + ny * finite(s.bend, 0) * len
    minX = Math.min(minX, cx); maxX = Math.max(maxX, cx)
    minY = Math.min(minY, cy); maxY = Math.max(maxY, cy)
  }
  s.x = minX
  s.y = minY
  s.w = Math.max(0, maxX - minX)
  s.h = Math.max(0, maxY - minY)
}

function unionBounds(a, b) {
  if (a === null || a === undefined) return b
  if (b === null || b === undefined) return a
  const x = Math.min(a.x, b.x)
  const y = Math.min(a.y, b.y)
  const r = Math.max(a.x + a.w, b.x + b.w)
  const bo = Math.max(a.y + a.h, b.y + b.h)
  return { x: x, y: y, w: r - x, h: bo - y }
}

function childrenOf(doc, parentId) {
  const out = []
  const shapes = doc.shapes || {}
  for (const id in shapes) if (String(shapes[id].parent) === String(parentId)) out.push(shapes[id])
  out.sort(sortByIndex)
  return out
}

function topLevelShapes(doc, pageId) {
  const out = []
  const shapes = doc.shapes || {}
  for (const id in shapes) {
    const s = shapes[id]
    if (s.page !== pageId) continue
    if (String(s.parent) === String(pageId) || !shapeById(doc, s.parent)) out.push(s)
  }
  out.sort(sortByIndex)
  return out
}

function descendants(doc, id) {
  const out = []
  const visit = parent => {
    const kids = childrenOf(doc, parent)
    for (let i = 0; i < kids.length; i++) {
      out.push(kids[i].id)
      visit(kids[i].id)
    }
  }
  visit(id)
  return out
}

function shapeBounds(doc, s) {
  if (!s) return null
  if (s.type === "group") {
    let b = null
    const children = childrenOf(doc, s.id)
    for (let i = 0; i < children.length; i++) b = unionBounds(b, shapeBounds(doc, children[i]))
    return b || { x: s.x, y: s.y, w: s.w, h: s.h }
  }
  if (s.type === "draw" || s.type === "highlight") {
    if (!s.points || s.points.length === 0) return { x: s.x, y: s.y, w: 0, h: 0 }
    let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity
    for (let i = 0; i < s.points.length; i++) {
      const p = s.points[i]
      minX = Math.min(minX, p.x); minY = Math.min(minY, p.y)
      maxX = Math.max(maxX, p.x); maxY = Math.max(maxY, p.y)
    }
    return { x: minX, y: minY, w: maxX - minX, h: maxY - minY }
  }
  if (s.type === "line") {
    if (!s.linePoints || s.linePoints.length === 0) return { x: s.x, y: s.y, w: 0, h: 0 }
    let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity
    for (let i = 0; i < s.linePoints.length; i++) {
      const p = s.linePoints[i]
      minX = Math.min(minX, p.x); minY = Math.min(minY, p.y)
      maxX = Math.max(maxX, p.x); maxY = Math.max(maxY, p.y)
    }
    return { x: minX, y: minY, w: maxX - minX, h: maxY - minY }
  }
  if (s.type === "arrow") {
    const g = arrowGeometry(doc, s)
    let b = {
      x: Math.min(g.start.x, g.end.x), y: Math.min(g.start.y, g.end.y),
      w: Math.abs(g.end.x - g.start.x), h: Math.abs(g.end.y - g.start.y)
    }
    if (g.control) b = unionBounds(b, { x: g.control.x, y: g.control.y, w: 0, h: 0 })
    if (g.points) for (let i = 0; i < g.points.length; i++) b = unionBounds(b, { x: g.points[i].x, y: g.points[i].y, w: 0, h: 0 })
    return b
  }
  if (!finite(s.rotation, 0)) return { x: s.x, y: s.y, w: s.w, h: s.h }
  let b = null
  const corners = shapeCorners(s)
  for (let i = 0; i < corners.length; i++) b = unionBounds(b, { x: corners[i].x, y: corners[i].y, w: 0, h: 0 })
  return b
}

function selectionBounds(doc, ids) {
  let b = null
  for (let i = 0; i < ids.length; i++) b = unionBounds(b, shapeBounds(doc, shapeById(doc, ids[i])))
  return b
}

function pageBounds(doc, pageId) {
  let b = null
  const shapes = topLevelShapes(doc, pageId)
  for (let i = 0; i < shapes.length; i++) b = unionBounds(b, shapeBounds(doc, shapes[i]))
  return b
}

// A frame's title is painted above the frame box. This is both the hit target
// for its glyphs and the ink that export bounds must keep, even though it must
// not enlarge the selection handles around the frame itself. The width uses
// the same coarse estimate as text layout; the extra 20% keeps a long bold
// title from being clipped or narrowly missed by the pointer.
function frameTitleBounds(s) {
  if (!s || s.type !== "frame") return null
  const title = frameTitleMetrics(s)
  const width = approxTextWidth(String(s.name || "Frame"), title.size, "sans-serif") * 1.2
  return {
    x: s.x,
    y: s.y - title.top,
    w: Math.max(1, width),
    h: title.top
  }
}

function exportRoots(doc, pageId, ids) {
  if (!ids || ids.length === 0) return topLevelShapes(doc, pageId)
  return rootShapeIds(doc, ids).map(id => shapeById(doc, id))
    .filter(shape => shape !== null && shape.page === pageId).sort(sortByIndex)
}

function exportBounds(doc, pageId, ids) {
  const selected = Array.isArray(ids) && ids.length > 0
  let b = selected ? selectionBounds(doc, ids) : pageBounds(doc, pageId)
  // A frame's title can be wider than the frame, so union the text bounds too;
  // for frames that are wider, the frame bounds already cover that axis.
  const shapes = exportRoots(doc, pageId, ids)
  for (let i = 0; i < shapes.length; i++) {
    if (shapes[i] !== null && shapes[i].type === "frame")
      b = unionBounds(b, frameTitleBounds(shapes[i]))
  }
  return b
}

function boundsOfShapes(doc, ids) { return selectionBounds(doc, ids) }

function distanceToSegment(px, py, ax, ay, bx, by) {
  const dx = bx - ax, dy = by - ay
  const len = dx * dx + dy * dy
  if (len <= 0.000001) return Math.hypot(px - ax, py - ay)
  let t = ((px - ax) * dx + (py - ay) * dy) / len
  t = Range.clamp(t, 0, 1)
  return Math.hypot(px - (ax + t * dx), py - (ay + t * dy))
}

function distanceToPolyline(px, py, points) {
  if (!points || points.length === 0) return Infinity
  if (points.length === 1) return Math.hypot(px - points[0].x, py - points[0].y)
  let best = Infinity
  for (let i = 1; i < points.length; i++) {
    best = Math.min(best, distanceToSegment(px, py, points[i - 1].x, points[i - 1].y, points[i].x, points[i].y))
  }
  return best
}

function pointInRect(p, rect, pad) {
  const padv = finite(pad, 0)
  return p.x >= rect.x - padv && p.y >= rect.y - padv
    && p.x <= rect.x + rect.w + padv && p.y <= rect.y + rect.h + padv
}

function pointInShape(s, p, tolerance) {
  const tol = finite(tolerance, 4)
  const lp = localPoint(s, p)
  if (s.type === "draw" || s.type === "highlight") {
    return distanceToPolyline(p.x, p.y, s.points) <= Math.max(tol, 4)
  }
  if (s.type === "line") {
    return distanceToPolyline(p.x, p.y, s.linePoints) <= Math.max(tol, 4)
  }
  if (s.type === "arrow") {
    return distanceToPolyline(p.x, p.y, arrowSample(s, 24)) <= Math.max(tol, 6)
  }
  if (s.type === "group") return false
  const rect = { x: s.x, y: s.y, w: s.w, h: s.h }
  if (s.type === "frame") {
    if (pointInRect(lp, rect, tol)) return true
    // Titles are painted unrotated above the frame, so they are hit in page
    // space even when the frame body is rotated.
    const title = frameTitleBounds(s)
    return title !== null && pointInRect(p, title, tol)
  }
  return pointInRect(lp, rect, tol)
}

function hitShapeTree(doc, s, p, tolerance) {
  if (!s || s.locked) return null
  if (s.type === "group") {
    const kids = childrenOf(doc, s.id)
    for (let i = kids.length - 1; i >= 0; i--) {
      const hit = hitShapeTree(doc, kids[i], p, tolerance)
      if (hit !== null) return hit
    }
    return null
  }
  if (s.type === "frame") {
    const kids = childrenOf(doc, s.id)
    for (let i = kids.length - 1; i >= 0; i--) {
      const hit = hitShapeTree(doc, kids[i], p, tolerance)
      if (hit !== null && pointInRect(p, shapeBounds(doc, kids[i]), tolerance)) return hit
    }
    if (pointInShape(s, p, tolerance)) return s.id
    return null
  }
  return pointInShape(s, p, tolerance) ? s.id : null
}

function hitTest(doc, pageId, p, tolerance) {
  const tops = topLevelShapes(doc, pageId)
  for (let i = tops.length - 1; i >= 0; i--) {
    const hit = hitShapeTree(doc, tops[i], p, tolerance)
    if (hit !== null) return hit
  }
  return null
}

function rectsIntersect(a, b) {
  return !(a.x + a.w < b.x || b.x + b.w < a.x || a.y + a.h < b.y || b.y + b.h < a.y)
}

function marquee(doc, pageId, rect) {
  const out = []
  const tops = topLevelShapes(doc, pageId)
  for (let i = 0; i < tops.length; i++) {
    if (tops[i].locked) continue
    const b = shapeBounds(doc, tops[i])
    if (b && rectsIntersect(b, rect)) out.push(tops[i].id)
  }
  return out
}

// ---------------------------------------------------------------------------
// editing
// ---------------------------------------------------------------------------

function addShape(doc, type, options) {
  const opts = options || {}
  const pageId = opts.page || doc.currentPage
  const s = defaultShape(type, pageId, opts)
  if (opts.index === undefined) s.index = nextIndex(doc, pageId, s.parent)
  doc.shapes[s.id] = s
  return s
}

function removeShape(doc, id) {
  const s = shapeById(doc, id)
  if (!s) return false
  const ids = descendants(doc, id)
  ids.push(id)
  for (let i = 0; i < ids.length; i++) delete doc.shapes[ids[i]]
  for (const bid in doc.bindings) {
    if (ids.indexOf(doc.bindings[bid].from) !== -1 || ids.indexOf(doc.bindings[bid].to) !== -1) delete doc.bindings[bid]
  }
  return true
}

function removeShapes(doc, ids) {
  for (let i = 0; i < ids.length; i++) removeShape(doc, ids[i])
}

function translateShape(doc, s, dx, dy) {
  if (!s) return
  const kids = (s.type === "group" || s.type === "frame") ? childrenOf(doc, s.id) : []
  for (let i = 0; i < kids.length; i++) translateShape(doc, kids[i], dx, dy)
  offsetShape(s, dx, dy)
}

function offsetShape(s, dx, dy) {
  s.x += dx
  s.y += dy
  if (s.type === "draw" || s.type === "highlight") {
    for (let i = 0; i < s.points.length; i++) { s.points[i].x += dx; s.points[i].y += dy }
  } else if (s.type === "line") {
    for (let i = 0; i < s.linePoints.length; i++) { s.linePoints[i].x += dx; s.linePoints[i].y += dy }
  } else if (s.type === "arrow") {
    if (s.start) { s.start.x += dx; s.start.y += dy }
    if (s.end) { s.end.x += dx; s.end.y += dy }
  }
}

function translateShapes(doc, ids, dx, dy) {
  for (let i = 0; i < ids.length; i++) translateShape(doc, shapeById(doc, ids[i]), dx, dy)
  updateBoundArrows(doc)
}

function scaleShape(doc, s, anchor, sx, sy) {
  if (!s) return
  if (s.type === "group" || s.type === "frame") {
    const kids = childrenOf(doc, s.id)
    for (let i = 0; i < kids.length; i++) scaleShape(doc, kids[i], anchor, sx, sy)
  }
  if (s.type === "draw" || s.type === "highlight") {
    for (let i = 0; i < s.points.length; i++) {
      s.points[i].x = anchor.x + (s.points[i].x - anchor.x) * sx
      s.points[i].y = anchor.y + (s.points[i].y - anchor.y) * sy
    }
    updatePointsBounds(s)
    return
  }
  if (s.type === "line") {
    for (let i = 0; i < s.linePoints.length; i++) {
      s.linePoints[i].x = anchor.x + (s.linePoints[i].x - anchor.x) * sx
      s.linePoints[i].y = anchor.y + (s.linePoints[i].y - anchor.y) * sy
    }
    updatePointsBounds(s)
    return
  }
  if (s.type === "arrow") {
    s.start.x = anchor.x + (s.start.x - anchor.x) * sx
    s.start.y = anchor.y + (s.start.y - anchor.y) * sy
    s.end.x = anchor.x + (s.end.x - anchor.x) * sx
    s.end.y = anchor.y + (s.end.y - anchor.y) * sy
    updateArrowBounds(s)
    return
  }
  s.x = anchor.x + (s.x - anchor.x) * sx
  s.y = anchor.y + (s.y - anchor.y) * sy
  s.w *= sx
  s.h *= sy
  if (s.w < 0) { s.x += s.w; s.w = -s.w }
  if (s.h < 0) { s.y += s.h; s.h = -s.h }
}

function scaleShapes(doc, ids, anchor, sx, sy) {
  for (let i = 0; i < ids.length; i++) scaleShape(doc, shapeById(doc, ids[i]), anchor, sx, sy)
  updateBoundArrows(doc)
}

function setShapeRect(doc, s, x, y, w, h) {
  const oldW = s.w || 1, oldH = s.h || 1
  const sx = w / oldW, sy = h / oldH
  const anchor = { x: s.x, y: s.y }
  s.x = x
  s.y = y
  s.w = w
  s.h = h
  if (s.type === "draw" || s.type === "highlight") {
    for (let i = 0; i < s.points.length; i++) {
      s.points[i].x = x + (s.points[i].x - anchor.x) * sx
      s.points[i].y = y + (s.points[i].y - anchor.y) * sy
    }
  } else if (s.type === "line") {
    for (let i = 0; i < s.linePoints.length; i++) {
      s.linePoints[i].x = x + (s.linePoints[i].x - anchor.x) * sx
      s.linePoints[i].y = y + (s.linePoints[i].y - anchor.y) * sy
    }
  } else if (s.type === "arrow") {
    s.start.x = x + (s.start.x - anchor.x) * sx
    s.start.y = y + (s.start.y - anchor.y) * sy
    s.end.x = x + (s.end.x - anchor.x) * sx
    s.end.y = y + (s.end.y - anchor.y) * sy
  }
}

function groupShapes(doc, ids) {
  const members = []
  for (let i = 0; i < ids.length; i++) {
    const s = shapeById(doc, ids[i])
    if (s && s.type !== "group") members.push(s)
  }
  if (members.length < 2) return null
  const bounds = selectionBounds(doc, members.map(s => s.id))
  const pageId = members[0].page
  const commonParent = members[0].parent
  for (let i = 1; i < members.length; i++) if (members[i].page !== pageId) return null
  const group = addShape(doc, "group", {
    page: pageId, parent: commonParent,
    x: bounds.x, y: bounds.y, w: bounds.w, h: bounds.h,
    index: Math.max.apply(null, members.map(s => finite(s.index, 0))) + 0.5
  })
  for (let i = 0; i < members.length; i++) members[i].parent = group.id
  return group
}

function ungroup(doc, groupId) {
  const group = shapeById(doc, groupId)
  if (!group || group.type !== "group") return []
  const kids = childrenOf(doc, groupId)
  const ids = []
  for (let i = 0; i < kids.length; i++) {
    kids[i].parent = group.parent
    kids[i].index = finite(group.index, 0) + i * 0.001
    ids.push(kids[i].id)
  }
  delete doc.shapes[groupId]
  return ids
}

function alignShapes(doc, ids, mode) {
  const live = ids.map(id => shapeById(doc, id)).filter(s => s !== null)
  if (live.length < 2) return false
  const b = selectionBounds(doc, ids)
  for (let i = 0; i < live.length; i++) {
    const sb = shapeBounds(doc, live[i])
    let dx = 0, dy = 0
    if (mode === "left") dx = b.x - sb.x
    else if (mode === "center") dx = b.x + b.w / 2 - (sb.x + sb.w / 2)
    else if (mode === "right") dx = b.x + b.w - (sb.x + sb.w)
    else if (mode === "top") dy = b.y - sb.y
    else if (mode === "middle") dy = b.y + b.h / 2 - (sb.y + sb.h / 2)
    else if (mode === "bottom") dy = b.y + b.h - (sb.y + sb.h)
    if (dx !== 0 || dy !== 0) translateShape(doc, live[i], dx, dy)
  }
  updateBoundArrows(doc)
  return true
}

function distributeShapes(doc, ids, axis) {
  const live = ids.map(id => shapeById(doc, id)).filter(s => s !== null)
  if (live.length < 3) return false
  const rows = live.map(s => ({ s: s, b: shapeBounds(doc, s) }))
  rows.sort((a, b) => axis === "x" ? a.b.x - b.b.x : a.b.y - b.b.y)
  const first = rows[0].b
  const last = rows[rows.length - 1].b
  const span = axis === "x"
    ? (last.x + last.w) - first.x
    : (last.y + last.h) - first.y
  let used = 0
  for (let i = 0; i < rows.length; i++) used += axis === "x" ? rows[i].b.w : rows[i].b.h
  const gap = (span - used) / (rows.length - 1)
  let cursor = axis === "x" ? first.x : first.y
  for (let i = 0; i < rows.length; i++) {
    const size = axis === "x" ? rows[i].b.w : rows[i].b.h
    if (i > 0) {
      const current = axis === "x" ? rows[i].b.x : rows[i].b.y
      const delta = cursor - current
      if (delta !== 0) translateShape(doc, rows[i].s, axis === "x" ? delta : 0, axis === "y" ? delta : 0)
    }
    cursor += size + gap
  }
  updateBoundArrows(doc)
  return true
}

function reorderShapes(doc, ids, front) {
  for (let i = 0; i < ids.length; i++) {
    const s = shapeById(doc, ids[i])
    if (!s) continue
    if (front) s.index = nextIndex(doc, s.page, s.parent) + i
    else s.index = minIndex(doc, s.page, s.parent) - i
  }
}

function rootShapeIds(doc, ids) {
  const selected = new Set(ids)
  return Array.from(selected).filter(id => {
    const visited = new Set([id])
    let shape = shapeById(doc, id)
    while (shape !== null && !visited.has(shape.parent)) {
      if (selected.has(shape.parent)) return false
      visited.add(shape.parent)
      shape = shapeById(doc, shape.parent)
    }
    return shape === null
  })
}

function duplicateShapes(doc, ids, dx, dy) {
  const map = {}
  const created = []
  const make = (id, parentId) => {
    const s = shapeById(doc, id)
    if (!s) return null
    const copy = clone(s)
    copy.id = uid("shape")
    copy.parent = parentId
    copy.index = nextIndex(doc, s.page, parentId) + created.length * 0.001
    offsetShape(copy, finite(dx, 16), finite(dy, 16))
    doc.shapes[copy.id] = copy
    map[id] = copy.id
    created.push(copy.id)
    if (s.type === "group" || s.type === "frame") {
      const kids = childrenOf(doc, id)
      for (let i = 0; i < kids.length; i++) make(kids[i].id, copy.id)
    }
  }
  for (const id of rootShapeIds(doc, ids)) {
    const s = shapeById(doc, id)
    if (s !== null) make(id, s.parent)
  }
  // Bindings between duplicated arrows and duplicated targets.
  for (const bid in doc.bindings) {
    const b = doc.bindings[bid]
    if (!map[b.from] || !map[b.to]) continue
    const copy = clone(b)
    copy.id = uid("binding")
    copy.from = map[b.from]
    copy.to = map[b.to]
    doc.bindings[copy.id] = copy
  }
  return created
}

// ---------------------------------------------------------------------------
// arrows and bindings
// ---------------------------------------------------------------------------

function bindingFor(doc, arrowId, terminal) {
  const bindings = doc.bindings || {}
  for (const id in bindings) {
    const b = bindings[id]
    if (b.from === arrowId && b.terminal === terminal) return b
  }
  return null
}

function normalizedAnchor(s, p) {
  const lp = localPoint(s, p)
  return {
    x: Range.clamp((lp.x - s.x) / Math.max(0.0001, s.w), 0, 1),
    y: Range.clamp((lp.y - s.y) / Math.max(0.0001, s.h), 0, 1)
  }
}

function anchorPoint(s, anchor) {
  const local = { x: s.x + s.w * Range.clamp(finite(anchor.x, 0.5), 0, 1), y: s.y + s.h * Range.clamp(finite(anchor.y, 0.5), 0, 1) }
  return worldFromLocal(s, local)
}

function arrowEndpoints(doc, arrow) {
  let start = { x: arrow.start.x, y: arrow.start.y }
  let end = { x: arrow.end.x, y: arrow.end.y }
  const bs = bindingFor(doc, arrow.id, "start")
  if (bs) {
    const target = shapeById(doc, bs.to)
    if (target) start = anchorPoint(target, bs.anchor)
  }
  const be = bindingFor(doc, arrow.id, "end")
  if (be) {
    const target = shapeById(doc, be.to)
    if (target) end = anchorPoint(target, be.anchor)
  }
  return { start: start, end: end }
}

function quadraticPoint(p0, p1, p2, t) {
  const u = 1 - t
  return {
    x: u * u * p0.x + 2 * u * t * p1.x + t * t * p2.x,
    y: u * u * p0.y + 2 * u * t * p1.y + t * t * p2.y
  }
}

function elbowPoints(start, end, mid) {
  const t = Range.clamp(finite(mid, 0.5), 0.05, 0.95)
  const dx = end.x - start.x
  const dy = end.y - start.y
  if (Math.abs(dx) >= Math.abs(dy)) {
    const mx = start.x + dx * t
    return [start, { x: mx, y: start.y }, { x: mx, y: end.y }, end]
  }
  const my = start.y + dy * t
  return [start, { x: start.x, y: my }, { x: end.x, y: my }, end]
}

function polylinePoint(points, t) {
  if (!points || points.length === 0) return { x: 0, y: 0 }
  if (points.length === 1) return { x: points[0].x, y: points[0].y }
  let total = 0
  for (let i = 1; i < points.length; i++) total += Math.hypot(points[i].x - points[i - 1].x, points[i].y - points[i - 1].y)
  if (total <= 0.0001) return { x: points[0].x, y: points[0].y }
  let want = Range.clamp(t, 0, 1) * total
  for (let i = 1; i < points.length; i++) {
    const seg = Math.hypot(points[i].x - points[i - 1].x, points[i].y - points[i - 1].y)
    if (want <= seg) {
      const k = seg <= 0.0001 ? 0 : want / seg
      return { x: points[i - 1].x + (points[i].x - points[i - 1].x) * k, y: points[i - 1].y + (points[i].y - points[i - 1].y) * k }
    }
    want -= seg
  }
  return { x: points[points.length - 1].x, y: points[points.length - 1].y }
}

function arrowGeometry(doc, arrow) {
  const ends = arrowEndpoints(doc, arrow)
  const start = ends.start, end = ends.end
  if (arrow.kind === "elbow") {
    const points = elbowPoints(start, end, arrow.elbowMidPoint)
    return {
      start: start, end: end, kind: "elbow", points: points,
      control: null, label: polylinePoint(points, arrow.labelPosition)
    }
  }
  const dx = end.x - start.x, dy = end.y - start.y
  const len = Math.hypot(dx, dy) || 1
  const nx = -dy / len, ny = dx / len
  const bend = finite(arrow.bend, 0)
  const control = { x: (start.x + end.x) / 2 + nx * bend * len, y: (start.y + end.y) / 2 + ny * bend * len }
  return {
    start: start, end: end, kind: "arc", control: control,
    points: [start, control, end],
    label: quadraticPoint(start, control, end, arrow.labelPosition)
  }
}

function arrowSample(arrow, steps) {
  const n = Math.max(2, finite(steps, 16))
  const out = []
  if (arrow.kind === "elbow") {
    const points = elbowPoints(arrow.start, arrow.end, arrow.elbowMidPoint)
    for (let i = 0; i < points.length; i++) out.push(points[i])
    return out
  }
  const dx = arrow.end.x - arrow.start.x, dy = arrow.end.y - arrow.start.y
  const len = Math.hypot(dx, dy) || 1
  const nx = -dy / len, ny = dx / len
  const bend = finite(arrow.bend, 0)
  const c = {
    x: (arrow.start.x + arrow.end.x) / 2 + nx * bend * len,
    y: (arrow.start.y + arrow.end.y) / 2 + ny * bend * len
  }
  for (let i = 0; i <= n; i++) out.push(quadraticPoint(arrow.start, c, arrow.end, i / n))
  return out
}

function updateBoundArrows(doc) {
  const shapes = doc.shapes || {}
  for (const id in shapes) {
    const a = shapes[id]
    if (a.type !== "arrow") continue
    if (!bindingFor(doc, a.id, "start") && !bindingFor(doc, a.id, "end")) continue
    const ends = arrowEndpoints(doc, a)
    a.start = ends.start
    a.end = ends.end
    updateArrowBounds(a)
  }
}

function bindArrow(doc, arrowId, terminal, targetId, point) {
  const arrow = shapeById(doc, arrowId)
  const target = shapeById(doc, targetId)
  if (!arrow || arrow.type !== "arrow" || !target || target.id === arrowId) return null
  const existing = bindingFor(doc, arrowId, terminal)
  if (existing) delete doc.bindings[existing.id]
  const b = {
    id: uid("binding"), type: "arrow", from: arrowId, to: targetId,
    terminal: terminal, anchor: normalizedAnchor(target, point), snap: "none"
  }
  doc.bindings[b.id] = b
  const ends = arrowEndpoints(doc, arrow)
  arrow.start = ends.start
  arrow.end = ends.end
  updateArrowBounds(arrow)
  return b
}

function unbindArrow(doc, arrowId, terminal) {
  const b = bindingFor(doc, arrowId, terminal)
  if (!b) return false
  delete doc.bindings[b.id]
  return true
}

function bindingTargets(doc, arrow) {
  const out = []
  const s = bindingFor(doc, arrow.id, "start")
  const e = bindingFor(doc, arrow.id, "end")
  if (s) out.push(s.to)
  if (e) out.push(e.to)
  return out
}

// ---------------------------------------------------------------------------
// text
// ---------------------------------------------------------------------------

function textLines(text) {
  return String(text === undefined || text === null ? "" : text).split("\n")
}

// Inline rich text is Markdown-shaped, but deliberately small: double-star
// bold, single-star italic and double-underscore underline. Markers only
// disappear when they have a closing partner on the same line; an unpaired
// star in prose stays a star. The editor edits this source directly, which
// keeps selection handling native and the JSON readable.
var RICH_BOLD = "**"
var RICH_ITALIC = "*"
var RICH_UNDERLINE = "__"

function _richTokenAt(line, at) {
  if (line.substr(at, 2) === RICH_BOLD) return RICH_BOLD
  if (line.substr(at, 2) === RICH_UNDERLINE) return RICH_UNDERLINE
  if (line.charAt(at) === RICH_ITALIC) return RICH_ITALIC
  return ""
}

function parseRichLine(line) {
  const runs = []
  let buf = ""
  let bold = false, italic = false, underline = false
  const flush = () => {
    if (buf === "") return
    runs.push({ text: buf, bold: bold, italic: italic, underline: underline })
    buf = ""
  }
  for (let i = 0; i < line.length;) {
    if (line.charAt(i) === "\\" && i + 1 < line.length && _richTokenAt(line, i + 1) !== "") {
      buf += line.charAt(i + 1)
      i += 2
      continue
    }
    const token = _richTokenAt(line, i)
    if (token !== "") {
      const closes = (token === RICH_BOLD && bold)
        || (token === RICH_UNDERLINE && underline)
        || (token === RICH_ITALIC && italic)
      const opens = line.indexOf(token, i + token.length) >= 0
      if (closes || opens) {
        flush()
        if (token === RICH_BOLD) bold = !bold
        else if (token === RICH_UNDERLINE) underline = !underline
        else italic = !italic
        i += token.length
        continue
      }
    }
    buf += line.charAt(i)
    i++
  }
  flush()
  return runs
}

function richLines(text) {
  const raw = textLines(text)
  const out = []
  for (let i = 0; i < raw.length; i++) out.push(parseRichLine(raw[i]))
  return out
}

function richPlainText(text) {
  const lines = richLines(text)
  const out = []
  for (let i = 0; i < lines.length; i++) {
    let line = ""
    for (let r = 0; r < lines[i].length; r++) line += lines[i][r].text
    out.push(line)
  }
  return out.join("\n")
}

function _edgeCount(line, ch) {
  let n = 0
  while (n < line.length && line.charAt(n) === ch) n++
  return n
}

function _richWrapped(line, mark) {
  if (mark === RICH_ITALIC) {
    // A single star is italic, but two stars are bold. An odd leading run
    // means an italic layer is present on top of any bold layer.
    const lead = _edgeCount(line, "*")
    let tail = 0
    while (tail < line.length && line.charAt(line.length - 1 - tail) === "*") tail++
    return lead > 0 && tail > 0 && (lead % 2 === 1) && (tail % 2 === 1)
  }
  if (mark === RICH_BOLD) return line.startsWith(RICH_BOLD) && line.endsWith(RICH_BOLD)
  return line.startsWith(RICH_UNDERLINE) && line.endsWith(RICH_UNDERLINE)
}

function toggleRichMark(text, token) {
  const raw = String(text === undefined || text === null ? "" : text)
  const mark = String(token || "")
  if (mark === "") return raw
  const lines = raw.split("\n")
  let wrapped = true
  for (let i = 0; i < lines.length; i++) {
    if (lines[i] === "") continue
    if (!(lines[i].length >= 2 * mark.length && _richWrapped(lines[i], mark))) wrapped = false
  }
  return lines.map(line => {
    if (line === "") return line
    if (wrapped) return line.slice(mark.length, line.length - mark.length)
    return mark + line + mark
  }).join("\n")
}

function approxTextWidth(line, size, font) {
  const factor = font === "mono" ? 0.62 : font === "serif" ? 0.54 : 0.56
  return String(line).length * size * factor
}

// The four size steps are deliberately far apart: adjacent steps have to read
// as different weights at a glance, not as rounding noise.
// Text boxes scale as one object: the glyph size grows with the box instead of
// the box growing around a fixed font. The scale is stored on the shape so it
// survives save/load and the editor uses the same size as the painted glyphs.
function textFontSize(s) {
  return fontSize(s && s.size) * Range.clamp(finite(s && s.fontScale, 1), 0.05, 20)
}

// A frame's name is part of the frame, so it grows with the frame instead of
// staying a 13px label floating over a 960px board. Width is the useful axis:
// it is the room the name has. The floor keeps a tiny frame's title legible
// and the ceiling keeps a huge one from growing a poster.
function frameTitleSize(s) {
  // Qt's canvas font parser drops a fractional px size (the same reason
  // richFont rounds its size), which left arbitrary frame widths painting at
  // the previous font. Round here so paint, SVG and the rename popup agree.
  return Math.round(Math.max(9, Math.min(64, finite(s && s.w, 480) * 13 / 480)))
}

// Paint, the SVG exporter and the rename popup all need the same baseline and
// glyph-box offset; computing them together keeps those three call sites from
// drifting apart.
function frameTitleMetrics(s) {
  const size = frameTitleSize(s)
  return { size: size, lift: 6 * size / 13, top: 19 * size / 13 }
}

// Normalize text bounds when native font metrics are unavailable.
function autoSizeText(s) {
  if (s.type !== "text") return
  const size = textFontSize(s)
  const lines = richLines(s.text)
  let max = 8
  for (let i = 0; i < lines.length; i++) {
    let width = 0
    for (let r = 0; r < lines[i].length; r++)
      width += approxTextWidth(lines[i][r].text, size, s.font) * (lines[i][r].bold ? 1.08 : 1)
    max = Math.max(max, width)
  }
  s.w = max + 8
  s.h = Math.max(size, lines.length * size * 1.35)
  s.autoSize = true
}

function setText(doc, id, text, measured) {
  const s = shapeById(doc, id)
  if (!s) return false
  s.text = String(text === undefined || text === null ? "" : text)
  if (s.type === "text") {
    if (measured) {
      s.w = Math.max(8, finite(measured.w, s.w))
      s.h = Math.max(1, finite(measured.h, s.h))
    } else {
      autoSizeText(s)
    }
  }
  return true
}

// ---------------------------------------------------------------------------
// canvas painting
// ---------------------------------------------------------------------------

function viewTransform(view) {
  const zoom = finite(view.zoom, 1)
  return {
    zoom: zoom,
    ox: finite(view.width, 1) / 2 - finite(view.camX, 0) * zoom,
    oy: finite(view.height, 1) / 2 - finite(view.camY, 0) * zoom
  }
}

function screenToWorld(view, x, y) {
  const zoom = finite(view.zoom, 1)
  return {
    x: (x - finite(view.width, 1) / 2) / zoom + finite(view.camX, 0),
    y: (y - finite(view.height, 1) / 2) / zoom + finite(view.camY, 0)
  }
}

function worldToScreen(view, x, y) {
  const zoom = finite(view.zoom, 1)
  return {
    x: (x - finite(view.camX, 0)) * zoom + finite(view.width, 1) / 2,
    y: (y - finite(view.camY, 0)) * zoom + finite(view.height, 1) / 2
  }
}

function fontStack(kind, drawFamily) {
  if (kind === "draw") return "'" + (drawFamily || "Patrick Hand") + "', sans-serif"
  if (kind === "serif") return "serif"
  if (kind === "mono") return "monospace"
  return "sans-serif"
}

function setDash(ctx, dash, width) {
  if (typeof ctx.setLineDash !== "function") return
  const arr = Theme.dashArray(dash, width)
  // QPen interprets a dash pattern in multiples of the pen width, so Canvas
  // needs width-units here while the SVG exporter below needs document pixels.
  // Passing pixels to both made every gap grow with the square of the stroke,
  // which turned XL dots into the sparse trail this helper now prevents.
  const units = arr.map(value => value / Math.max(0.001, width))
  ctx.setLineDash(units)
  if ("lineDashOffset" in ctx) ctx.lineDashOffset = 0
}

function roundedRectPath(ctx, x, y, w, h, r) {
  const radius = Math.max(0, Math.min(Math.min(w, h) / 2, finite(r, 0)))
  ctx.moveTo(x + radius, y)
  ctx.lineTo(x + w - radius, y)
  ctx.quadraticCurveTo(x + w, y, x + w, y + radius)
  ctx.lineTo(x + w, y + h - radius)
  ctx.quadraticCurveTo(x + w, y + h, x + w - radius, y + h)
  ctx.lineTo(x + radius, y + h)
  ctx.quadraticCurveTo(x, y + h, x, y + h - radius)
  ctx.lineTo(x, y + radius)
  ctx.quadraticCurveTo(x, y, x + radius, y)
  ctx.closePath()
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

function starPath(ctx, cx, cy, outer, inner, points) {
  const n = Math.max(3, finite(points, 5))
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

function polygonPath(ctx, cx, cy, rx, ry, sides) {
  const n = Math.max(3, finite(sides, 5))
  for (let i = 0; i < n; i++) {
    const a = -Math.PI / 2 + i * 2 * Math.PI / n
    const x = cx + Math.cos(a) * rx
    const y = cy + Math.sin(a) * ry
    if (i === 0) ctx.moveTo(x, y)
    else ctx.lineTo(x, y)
  }
  ctx.closePath()
}

function geoPath(ctx, s) {
  const x = 0, y = 0, w = s.w, h = s.h
  const cx = w / 2, cy = h / 2
  const geo = s.geo || "rectangle"
  if (geo === "ellipse" || geo === "oval") {
    ellipsePath(ctx, cx, cy, w / 2, h / 2)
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

function strokeColor(s, palette) {
  const sw = shapeSwatch(palette, s.color)
  return sw.solid
}

function fillColor(s, palette) {
  const sw = shapeSwatch(palette, s.color)
  if (s.fill === "semi") return sw.semi
  if (s.fill === "solid") return sw.solid
  if (s.fill === "pattern") return sw.pattern
  if (s.fill === "fill") return sw.fill
  return "transparent"
}

function richFont(size, family, run) {
  // Qt's canvas font parser keeps the previous font when the size is
  // fractional (scaled text can easily be 159.5px), which would measure every
  // glyph at the default 10px. Whole pixels keep the measured box and the
  // painted glyphs in agreement.
  const px = Math.max(1, Math.round(size))
  return (run.bold ? "bold " : "") + (run.italic ? "italic " : "") + px + "px " + family
}

// Same run loop paintText uses, but without painting: the selection frame and
// the text editor need the painted extent before anything is drawn.
function measureRichText(ctx, text, size, family) {
  const lines = richLines(text)
  let width = 0
  for (let i = 0; i < lines.length; i++) {
    let lineWidth = 0
    for (let r = 0; r < lines[i].length; r++) {
      ctx.font = richFont(size, family, lines[i][r])
      lineWidth += ctx.measureText(lines[i][r].text).width
    }
    width = Math.max(width, lineWidth)
  }
  return { width: width, height: Math.max(size, lines.length * size * 1.35) }
}

// A diagonal hatch tile for the pattern fill. It is loaded once by the Canvas
// item and then repeated with createPattern, so a filled shape costs one fill
// instead of one stroke per hatch line on every frame.
//
// The tile is proportional to the shape's short edge rather than fixed in
// world units. A 12px tile reads as a few huge stripes on a small shape and
// as a fine texture on a large one; tying it to the short edge keeps the
// hatch density stable as the shape is drawn or resized. The 6..36 clamp
// keeps the stroke legible on tiny shapes and the SVG cheap on huge ones.
var _patternUrls = {}

function patternTile(w, h) {
  const aw = Math.abs(finite(w, 12))
  const ah = Math.abs(finite(h, 12))
  return Math.max(6, Math.min(36, Math.round(Math.min(aw, ah) / 12)))
}

function patternUrl(hex, tile) {
  const key = String(hex)
  const size = Math.max(6, Math.min(36,
    Math.round(finite(tile, 12))))
  const cacheKey = key + "|" + size
  const cached = _patternUrls[cacheKey]
  if (cached !== undefined) return cached
  const half = size / 2
  const quarter = size / 4
  const svg = "<svg xmlns='http://www.w3.org/2000/svg' width='" + size
    + "' height='" + size + "'>"
    + "<path d='M" + num(-quarter) + "," + num(quarter)
    + " l" + num(half) + "," + num(-half)
    + " M0," + num(size) + " l" + num(size) + "," + num(-size)
    + " M" + num(size * 0.75) + "," + num(size * 1.25)
    + " l" + num(half) + "," + num(-half)
    + "' stroke='" + key + "' stroke-width='" + num(size * 1.6 / 12)
    + "' stroke-opacity='0.6'/></svg>"
  const url = "data:image/svg+xml;utf8," + encodeURIComponent(svg)
  _patternUrls[cacheKey] = url
  return url
}

function paintText(ctx, text, x, y, w, h, s, palette, drawFamily, align, valign, color, sizeOverride) {
  const size = finite(sizeOverride, s.type === "text" ? fontSize(s.size) : labelSize(s.size))
  const family = fontStack(s.font, drawFamily)
  ctx.fillStyle = color
  ctx.strokeStyle = color
  ctx.textAlign = "start"
  ctx.textBaseline = "top"
  const lines = richLines(text)
  const widths = []
  let maxWidth = 0
  for (let i = 0; i < lines.length; i++) {
    let width = 0
    for (let r = 0; r < lines[i].length; r++) {
      ctx.font = richFont(size, family, lines[i][r])
      width += ctx.measureText(lines[i][r].text).width
    }
    widths.push(width)
    maxWidth = Math.max(maxWidth, width)
  }
  const lineHeight = size * 1.35
  const total = lines.length * lineHeight
  let ty = y
  if (valign === "middle") ty = y + (h - total) / 2
  else if (valign === "end") ty = y + h - total
  for (let i = 0; i < lines.length; i++) {
    let tx = x
    if (align === "middle") tx = x + (w - widths[i]) / 2
    else if (align === "end") tx = x + w - widths[i]
    let cx = tx
    for (let r = 0; r < lines[i].length; r++) {
      const run = lines[i][r]
      ctx.font = richFont(size, family, run)
      const runWidth = ctx.measureText(run.text).width
      ctx.fillText(run.text, cx, ty + i * lineHeight)
      if (run.underline) {
        ctx.beginPath()
        ctx.moveTo(cx, ty + i * lineHeight + size * 1.02)
        ctx.lineTo(cx + runWidth, ty + i * lineHeight + size * 1.02)
        ctx.strokeStyle = color
        ctx.lineWidth = Math.max(1, size / 14)
        ctx.stroke()
      }
      cx += runWidth
    }
  }
  return { width: maxWidth, height: total }
}

function paintArrowhead(ctx, x, y, angle, kind, size, color) {
  if (!kind || kind === "none") return
  ctx.save()
  ctx.translate(x, y)
  ctx.rotate(angle)
  ctx.fillStyle = color
  ctx.strokeStyle = color
  ctx.lineCap = "round"
  ctx.lineJoin = "round"
  ctx.lineWidth = Math.max(1.5, size / 7)
  ctx.beginPath()
  if (kind === "arrow") {
    // A filled barbed head, not two open strokes: the barbs stay symmetric at
    // every angle, and its notch swallows the shaft instead of leaving the
    // shaft's round cap poking out past the point as a stray dot.
    ctx.moveTo(0, 0)
    ctx.lineTo(-size, -size * 0.46)
    ctx.lineTo(-size * 0.64, 0)
    ctx.lineTo(-size, size * 0.46)
    ctx.closePath()
    ctx.fill()
  } else if (kind === "triangle") {
    ctx.moveTo(0, 0); ctx.lineTo(-size, -size * 0.5); ctx.lineTo(-size, size * 0.5); ctx.closePath(); ctx.fill()
  } else if (kind === "inverted") {
    ctx.moveTo(-size, 0); ctx.lineTo(0, -size * 0.5); ctx.lineTo(0, size * 0.5); ctx.closePath(); ctx.fill()
  } else if (kind === "square") {
    ctx.fillRect(-size * 0.6, -size * 0.3, size * 0.6, size * 0.6)
  } else if (kind === "dot") {
    ctx.arc(0, 0, size * 0.28, 0, Math.PI * 2); ctx.fill()
  } else if (kind === "pipe") {
    ctx.moveTo(0, -size * 0.5); ctx.lineTo(0, size * 0.5); ctx.stroke()
  } else if (kind === "diamond") {
    ctx.moveTo(0, 0); ctx.lineTo(-size * 0.5, -size * 0.35); ctx.lineTo(-size, 0)
    ctx.lineTo(-size * 0.5, size * 0.35); ctx.closePath(); ctx.fill()
  }
  ctx.restore()
}

function imageCropBox(s, iw, ih) {
  const c = s.crop
  if (!c || !c.topLeft || !c.bottomRight) return { x: 0, y: 0, w: iw, h: ih, full: true }
  const ax = Range.clamp(finite(c.topLeft.x, 0), 0, 1)
  const ay = Range.clamp(finite(c.topLeft.y, 0), 0, 1)
  const bx = Range.clamp(finite(c.bottomRight.x, 1), 0, 1)
  const by = Range.clamp(finite(c.bottomRight.y, 1), 0, 1)
  const x = Math.min(ax, bx) * iw
  const y = Math.min(ay, by) * ih
  const w = Math.abs(bx - ax) * iw
  const h = Math.abs(by - ay) * ih
  if (w <= 0.001 || h <= 0.001) return { x: 0, y: 0, w: iw, h: ih, full: true }
  return { x: x, y: y, w: w, h: h, full: x <= 0.001 && y <= 0.001 && w >= iw - 0.001 && h >= ih - 0.001 }
}

function paintShape(ctx, doc, s, palette, drawFamily, hooks) {
  if (!s || s.type === "group") return
  // The inline editor draws the text while it is open. Painting the stored
  // text underneath as well would show a doubled, slightly offset copy.
  const suppressText = hooks !== undefined && hooks !== null
    && String(hooks.editingId || "") === String(s.id)
  ctx.save()
  ctx.globalAlpha *= Range.clamp(finite(s.opacity, 1), 0, 1)
  const c = center(s)
  if (finite(s.rotation, 0) !== 0) {
    ctx.translate(c.x, c.y)
    ctx.rotate(s.rotation)
    ctx.translate(-c.x, -c.y)
  }
  if (s.flipX === true || s.flipY === true) {
    ctx.translate(c.x, c.y)
    ctx.scale(s.flipX === true ? -1 : 1, s.flipY === true ? -1 : 1)
    ctx.translate(-c.x, -c.y)
  }
  const width = strokeWidth(s.size)
  const color = strokeColor(s, palette)
  ctx.strokeStyle = color
  ctx.fillStyle = color
  ctx.lineWidth = width
  ctx.lineCap = "round"
  ctx.lineJoin = "round"

  if (s.type === "geo") {
    ctx.save()
    ctx.translate(s.x, s.y)
    ctx.beginPath()
    geoPath(ctx, s)
    if (s.fill !== "none") {
      ctx.fillStyle = fillColor(s, palette)
      if (s.fill === "pattern") {
        const sw = shapeSwatch(palette, s.color)
        ctx.fillStyle = sw.semi
        ctx.fill()
        const tile = patternTile(s.w, s.h)
        const pattern = hooks !== undefined && hooks !== null
          && typeof hooks.patternFor === "function" ? hooks.patternFor(sw.solid, tile) : null
        if (pattern !== null && pattern !== undefined) {
          ctx.fillStyle = pattern
          ctx.fill()
        }
      } else ctx.fill()
    }
    ctx.beginPath()
    geoPath(ctx, s)
    setDash(ctx, s.dash, width)
    ctx.stroke()
    ctx.restore()
    if (s.text !== "" && !suppressText) {
      paintText(ctx, s.text, s.x + 12, s.y + 12, s.w - 24, s.h - 24, s, palette, drawFamily,
        s.align, s.valign, shapeSwatch(palette, s.labelColor).solid,
        labelSize(s.size))
    }
  } else if (s.type === "note") {
    const sw = shapeSwatch(palette, s.color)
    ctx.save()
    ctx.translate(s.x, s.y)
    ctx.beginPath(); roundedRectPath(ctx, 0, 0, s.w, s.h, 8)
    ctx.fillStyle = sw.noteFill
    ctx.shadowColor = "#00000033"
    ctx.shadowBlur = 8
    ctx.shadowOffsetY = 3
    ctx.fill()
    ctx.shadowColor = "transparent"
    ctx.restore()
    if (s.text !== "" && !suppressText) {
      paintText(ctx, s.text, s.x + 16, s.y + 16, s.w - 32, s.h - 32, s, palette, drawFamily,
        s.align, s.valign, sw.noteText, labelSize(s.size))
    }
  } else if (s.type === "frame") {
    const sw = shapeSwatch(palette, s.color)
    ctx.save()
    ctx.translate(s.x, s.y)
    ctx.beginPath(); ctx.rect(0, 0, s.w, s.h)
    ctx.fillStyle = sw.frameFill
    ctx.fill()
    ctx.strokeStyle = sw.frameStroke
    ctx.lineWidth = 1.5
    ctx.setLineDash([])
    ctx.stroke()
    ctx.restore()
    const title = frameTitleMetrics(s)
    ctx.font = "600 " + title.size + "px sans-serif"
    ctx.fillStyle = sw.frameText
    ctx.textBaseline = "bottom"
    ctx.fillText(s.name || "Frame", s.x, s.y - title.lift)
  } else if (s.type === "text") {
    if (suppressText) {
      ctx.restore()
      return
    }
    paintText(ctx, s.text, s.x, s.y, s.w, s.h, s, palette, drawFamily,
      s.textAlign, "start", color, textFontSize(s))
  } else if (s.type === "image") {
    const asset = doc.assets[s.assetId]
    const src = asset ? asset.src : s.url
    const loaded = src !== "" && hooks !== undefined && hooks !== null
      && typeof hooks.imageLoaded === "function" && hooks.imageLoaded(src) === true
    if (loaded) {
      ctx.save()
      const iw = asset ? finite(asset.w, s.w) : s.w
      const ih = asset ? finite(asset.h, s.h) : s.h
      const crop = imageCropBox(s, iw, ih)
      // An uncropped image takes the five-argument form: the browser scales
      // the whole source, without the extra source-rect sampling path that
      // made full-resolution photos expensive on every camera move.
      if (crop.full) ctx.drawImage(src, s.x, s.y, s.w, s.h)
      else ctx.drawImage(src, crop.x, crop.y, Math.max(0.001, crop.w), Math.max(0.001, crop.h),
        s.x, s.y, s.w, s.h)
      ctx.restore()
    } else {
      if (src !== "" && hooks !== undefined && hooks !== null
          && typeof hooks.loadImage === "function") hooks.loadImage(src)
      ctx.save()
      ctx.translate(s.x, s.y)
      ctx.fillStyle = palette.dark ? "#202024" : "#eceff2"
      ctx.fillRect(0, 0, s.w, s.h)
      ctx.strokeStyle = palette.dark ? "#3a3a42" : "#c7ccd2"
      ctx.lineWidth = 1
      ctx.strokeRect(0.5, 0.5, s.w - 1, s.h - 1)
      ctx.fillStyle = palette.dark ? "#9aa0a8" : "#6c737b"
      ctx.font = "12px sans-serif"
      ctx.textAlign = "center"
      ctx.textBaseline = "middle"
      ctx.fillText(s.altText || "Image", s.w / 2, s.h / 2)
      ctx.restore()
      ctx.textAlign = "start"
    }
  } else if (s.type === "draw" || s.type === "highlight") {
    if (s.points.length > 1) {
      const isHi = s.type === "highlight"
      ctx.save()
      if (isHi) {
        ctx.globalAlpha *= 0.35
        ctx.lineWidth = Math.max(12, width * 3)
        ctx.strokeStyle = shapeSwatch(palette, s.color).highlight
        ctx.lineCap = "round"
        ctx.lineJoin = "round"
      } else {
        setDash(ctx, s.dash, width)
      }
      ctx.beginPath()
      ctx.moveTo(s.points[0].x, s.points[0].y)
      for (let i = 1; i < s.points.length - 1; i++) {
        const mx = (s.points[i].x + s.points[i + 1].x) / 2
        const my = (s.points[i].y + s.points[i + 1].y) / 2
        ctx.quadraticCurveTo(s.points[i].x, s.points[i].y, mx, my)
      }
      const last = s.points[s.points.length - 1]
      ctx.lineTo(last.x, last.y)
      ctx.stroke()
      ctx.restore()
    }
  } else if (s.type === "line") {
    if (s.linePoints.length > 1) {
      ctx.beginPath()
      ctx.moveTo(s.linePoints[0].x, s.linePoints[0].y)
      if (s.spline === "cubic") {
        for (let i = 1; i < s.linePoints.length - 1; i++) {
          const mx = (s.linePoints[i].x + s.linePoints[i + 1].x) / 2
          const my = (s.linePoints[i].y + s.linePoints[i + 1].y) / 2
          ctx.quadraticCurveTo(s.linePoints[i].x, s.linePoints[i].y, mx, my)
        }
        // The midpoint loop stops at the last midpoint. Without this final
        // leg a two-point line has no segment at all, and a longer one stops
        // short of its last point (turning "Curved" made the line vanish).
        const last = s.linePoints[s.linePoints.length - 1]
        ctx.lineTo(last.x, last.y)
      } else {
        for (let i = 1; i < s.linePoints.length; i++) ctx.lineTo(s.linePoints[i].x, s.linePoints[i].y)
      }
      setDash(ctx, s.dash, width)
      ctx.stroke()
    }
    for (let i = 0; i < s.linePoints.length; i++) {
      ctx.beginPath()
      ctx.arc(s.linePoints[i].x, s.linePoints[i].y, Math.max(3, width), 0, Math.PI * 2)
      ctx.fillStyle = palette.dark ? "#17171a" : "#ffffff"
      ctx.fill()
      ctx.strokeStyle = color
      ctx.lineWidth = 1.5
      ctx.stroke()
    }
  } else if (s.type === "arrow") {
    const g = arrowGeometry(doc, s)
    const hs = arrowheadSize(s.size)
    // Stop the shaft inside the head rather than at the point: a filled head
    // hides the joint, and the stub keeps the tip from reading as a blob. A
    // dot or pipe sits on the point itself, so those heads keep the full
    // shaft or a gap would open between the line and its terminal.
    const trims = kind => kind === "arrow" || kind === "triangle" || kind === "inverted"
      || kind === "square" || kind === "diamond" ? hs * 0.55 : 0
    const trimStart = trims(s.headStart)
    const trimEnd = trims(s.headEnd)
    setDash(ctx, s.dash, width)
    ctx.beginPath()
    if (g.kind === "elbow") {
      const pts = g.points.map(p => ({ x: p.x, y: p.y }))
      const n = pts.length
      if (n > 1) {
        const ax = pts[0].x - pts[1].x, ay = pts[0].y - pts[1].y
        const al = Math.hypot(ax, ay) || 1
        const s0 = Math.min(trimStart, al * 0.5)
        pts[0].x += ax / al * s0
        pts[0].y += ay / al * s0
        const bx = pts[n - 1].x - pts[n - 2].x, by = pts[n - 1].y - pts[n - 2].y
        const bl = Math.hypot(bx, by) || 1
        const s1 = Math.min(trimEnd, bl * 0.5)
        pts[n - 1].x -= bx / bl * s1
        pts[n - 1].y -= by / bl * s1
      }
      ctx.moveTo(pts[0].x, pts[0].y)
      for (let i = 1; i < pts.length; i++) ctx.lineTo(pts[i].x, pts[i].y)
      ctx.stroke()
    } else {
      const a0 = Math.atan2(g.control.y - g.start.y, g.control.x - g.start.x)
      const a1 = Math.atan2(g.end.y - g.control.y, g.end.x - g.control.x)
      ctx.moveTo(g.start.x + Math.cos(a0) * trimStart, g.start.y + Math.sin(a0) * trimStart)
      ctx.quadraticCurveTo(g.control.x, g.control.y,
        g.end.x - Math.cos(a1) * trimEnd, g.end.y - Math.sin(a1) * trimEnd)
      ctx.stroke()
    }
    let startAngle = 0, endAngle = 0
    if (g.kind === "elbow") {
      startAngle = Math.atan2(g.points[0].y - g.points[1].y, g.points[0].x - g.points[1].x)
      const n = g.points.length
      endAngle = Math.atan2(g.points[n - 1].y - g.points[n - 2].y, g.points[n - 1].x - g.points[n - 2].x)
    } else {
      startAngle = Math.atan2(g.control.y - g.start.y, g.control.x - g.start.x)
      endAngle = Math.atan2(g.end.y - g.control.y, g.end.x - g.control.x)
    }
    paintArrowhead(ctx, g.start.x, g.start.y, startAngle, s.headStart, hs, color)
    paintArrowhead(ctx, g.end.x, g.end.y, endAngle, s.headEnd, hs, color)
    if (s.text !== "") {
      const size = arrowLabelSize(s.size)
      ctx.font = size + "px " + fontStack(s.font, drawFamily)
      const tw = ctx.measureText(s.text).width
      const lx = g.label.x - tw / 2 - 6
      const ly = g.label.y - size / 2 - 4
      ctx.fillStyle = palette.dark ? "#101012" : "#ffffff"
      ctx.beginPath(); roundedRectPath(ctx, lx, ly, tw + 12, size + 8, 4); ctx.fill()
      ctx.fillStyle = shapeSwatch(palette, s.labelColor).solid
      ctx.textBaseline = "top"
      ctx.fillText(s.text, g.label.x - tw / 2, g.label.y - size / 2)
    }
  }

  ctx.restore()
}

function paintChildren(ctx, doc, parent, palette, drawFamily, hooks) {
  const kids = childrenOf(doc, parent.id)
  for (const shape of kids) paintBranch(ctx, doc, shape, palette, drawFamily, hooks)
}

function paintBranch(ctx, doc, shape, palette, drawFamily, hooks) {
  if (shape.type === "group") {
    paintChildren(ctx, doc, shape, palette, drawFamily, hooks)
    return
  }
  paintShape(ctx, doc, shape, palette, drawFamily, hooks)
  if (shape.type === "frame") {
    ctx.save()
    ctx.beginPath()
    ctx.rect(shape.x, shape.y, shape.w, shape.h)
    ctx.clip()
    paintChildren(ctx, doc, shape, palette, drawFamily, hooks)
    ctx.restore()
  }
}

function paint(ctx, doc, pageId, view, palette, options) {
  const opts = options || {}
  const t = viewTransform(view)
  ctx.save()
  ctx.setTransform(1, 0, 0, 1, 0, 0)
  if (opts.background !== false) {
    ctx.fillStyle = palette.background
    ctx.fillRect(0, 0, finite(view.width, 1), finite(view.height, 1))
  }
  ctx.setTransform(t.zoom, 0, 0, t.zoom, t.ox, t.oy)
  for (const shape of exportRoots(doc, pageId, opts.ids))
    paintBranch(ctx, doc, shape, palette, opts.drawFamily, opts)
  ctx.restore()
}

// ---------------------------------------------------------------------------
// SVG export
// ---------------------------------------------------------------------------

function esc(value) {
  return String(value === undefined || value === null ? "" : value)
    .replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;").replace(/'/g, "&apos;")
}

function num(value) {
  const n = finite(value, 0)
  return Math.abs(n - Math.round(n)) < 0.0001 ? String(Math.round(n)) : n.toFixed(2)
}

function svgRichLine(line) {
  let out = ""
  for (let i = 0; i < line.length; i++) {
    const run = line[i]
    let attrs = ""
    if (run.bold) attrs += ' font-weight="700"'
    if (run.italic) attrs += ' font-style="italic"'
    if (run.underline) attrs += ' text-decoration="underline"'
    out += '<tspan' + attrs + '>' + esc(run.text) + '</tspan>'
  }
  return out
}

function svgTextBlock(text, x, y, w, h, s, palette, align, valign, color, size) {
  const lines = richLines(text)
  const lineHeight = size * 1.35
  let ty = y + size
  if (valign === "middle") ty = y + (h - lines.length * lineHeight) / 2 + size * 0.85
  else if (valign === "end") ty = y + h - lines.length * lineHeight + size * 0.85
  let out = ""
  for (let i = 0; i < lines.length; i++) {
    let tx = x
    let anchor = "start"
    if (align === "middle") { tx = x + w / 2; anchor = "middle" }
    else if (align === "end") { tx = x + w; anchor = "end" }
    out += '<text x="' + num(tx) + '" y="' + num(ty + i * lineHeight) + '" fill="' + esc(color)
      + '" font-family="' + esc(fontStack(s.font, "Patrick Hand")) + '" font-size="' + num(size)
      + '" text-anchor="' + anchor + '" xml:space="preserve">' + svgRichLine(lines[i]) + '</text>'
  }
  return out
}

function svgGeoPath(s) {
  const w = s.w, h = s.h, cx = w / 2, cy = h / 2
  const geo = s.geo || "rectangle"
  if (geo === "ellipse" || geo === "oval")
    return 'M ' + num(w) + ' ' + num(cy) + ' C ' + num(w) + ' ' + num(cy + h * 0.276)
      + ' ' + num(cx + w * 0.276) + ' ' + num(h) + ' ' + num(cx) + ' ' + num(h)
      + ' C ' + num(cx - w * 0.276) + ' ' + num(h) + ' 0 ' + num(cy + h * 0.276) + ' 0 ' + num(cy)
      + ' C 0 ' + num(cy - h * 0.276) + ' ' + num(cx - w * 0.276) + ' 0 ' + num(cx) + ' 0'
      + ' C ' + num(cx + w * 0.276) + ' 0 ' + num(w) + ' ' + num(cy - h * 0.276) + ' ' + num(w) + ' ' + num(cy) + ' Z'
  if (geo === "triangle") return 'M ' + num(cx) + ' 0 L ' + num(w) + ' ' + num(h) + ' L 0 ' + num(h) + ' Z'
  if (geo === "diamond" || geo === "rhombus") return 'M ' + num(cx) + ' 0 L ' + num(w) + ' ' + num(cy) + ' L ' + num(cx) + ' ' + num(h) + ' L 0 ' + num(cy) + ' Z'
  if (geo === "pentagon" || geo === "hexagon" || geo === "octagon") {
    const sides = geo === "pentagon" ? 5 : geo === "hexagon" ? 6 : 8
    let d = ""
    for (let i = 0; i < sides; i++) {
      const a = -Math.PI / 2 + i * 2 * Math.PI / sides
      const x = cx + Math.cos(a) * w / 2
      const y = cy + Math.sin(a) * h / 2
      d += (i === 0 ? "M " : " L ") + num(x) + ' ' + num(y)
    }
    return d + ' Z'
  }
  if (geo === "star") {
    let d = ""
    for (let i = 0; i < 10; i++) {
      const r = i % 2 === 0 ? Math.min(w, h) / 2 : Math.min(w, h) / 4.5
      const a = -Math.PI / 2 + i * Math.PI / 5
      d += (i === 0 ? "M " : " L ") + num(cx + Math.cos(a) * r) + ' ' + num(cy + Math.sin(a) * r)
    }
    return d + ' Z'
  }
  if (geo === "trapezoid") return 'M ' + num(w * 0.18) + ' 0 L ' + num(w * 0.82) + ' 0 L ' + num(w) + ' ' + num(h) + ' L 0 ' + num(h) + ' Z'
  if (geo === "heart") return 'M ' + num(cx) + ' ' + num(h * 0.9) + ' C ' + num(w * 0.05) + ' ' + num(h * 0.55) + ' ' + num(w * 0.05) + ' ' + num(h * 0.1) + ' ' + num(w * 0.28) + ' ' + num(h * 0.1) + ' C ' + num(w * 0.42) + ' ' + num(h * 0.1) + ' ' + num(cx) + ' ' + num(h * 0.3) + ' ' + num(cx) + ' ' + num(h * 0.3) + ' C ' + num(cx) + ' ' + num(h * 0.3) + ' ' + num(w * 0.58) + ' ' + num(h * 0.1) + ' ' + num(w * 0.72) + ' ' + num(h * 0.1) + ' C ' + num(w * 0.95) + ' ' + num(h * 0.1) + ' ' + num(w * 0.95) + ' ' + num(h * 0.55) + ' ' + num(cx) + ' ' + num(h * 0.9) + ' Z'
  if (geo === "x-box") return 'M 0 0 H ' + num(w) + ' V ' + num(h) + ' H 0 Z M ' + num(w * 0.18) + ' ' + num(h * 0.18) + ' L ' + num(w * 0.82) + ' ' + num(h * 0.82) + ' M ' + num(w * 0.82) + ' ' + num(h * 0.18) + ' L ' + num(w * 0.18) + ' ' + num(h * 0.82)
  if (geo === "check-box") return 'M 0 0 H ' + num(w) + ' V ' + num(h) + ' H 0 Z M ' + num(w * 0.18) + ' ' + num(h * 0.52) + ' L ' + num(w * 0.42) + ' ' + num(h * 0.76) + ' L ' + num(w * 0.84) + ' ' + num(h * 0.22)
  if (geo === "cross") {
    return 'M ' + num(w * 0.34) + ' 0 H ' + num(w * 0.66) + ' V ' + num(h * 0.34) + ' H ' + num(w) + ' V ' + num(h * 0.66) + ' H ' + num(w * 0.66) + ' V ' + num(h) + ' H ' + num(w * 0.34) + ' V ' + num(h * 0.66) + ' H 0 V ' + num(h * 0.34) + ' H ' + num(w * 0.34) + ' Z'
  }
  if (geo === "cloud") return 'M ' + num(w * 0.18) + ' ' + num(h * 0.62) + ' C ' + num(w * 0.02) + ' ' + num(h * 0.6) + ' ' + num(w * 0.02) + ' ' + num(h * 0.36) + ' ' + num(w * 0.2) + ' ' + num(h * 0.34) + ' C ' + num(w * 0.2) + ' ' + num(h * 0.14) + ' ' + num(w * 0.46) + ' ' + num(h * 0.1) + ' ' + num(w * 0.55) + ' ' + num(h * 0.24) + ' C ' + num(w * 0.68) + ' ' + num(h * 0.12) + ' ' + num(w * 0.9) + ' ' + num(h * 0.22) + ' ' + num(w * 0.88) + ' ' + num(h * 0.4) + ' C ' + num(w * 1.02) + ' ' + num(h * 0.45) + ' ' + num(w * 1.0) + ' ' + num(h * 0.66) + ' ' + num(w * 0.82) + ' ' + num(h * 0.7) + ' C ' + num(w * 0.8) + ' ' + num(h * 0.9) + ' ' + num(w * 0.5) + ' ' + num(h * 0.94) + ' ' + num(w * 0.42) + ' ' + num(h * 0.78) + ' C ' + num(w * 0.28) + ' ' + num(h * 0.88) + ' ' + num(w * 0.12) + ' ' + num(h * 0.8) + ' ' + num(w * 0.18) + ' ' + num(h * 0.62) + ' Z'
  if (geo === "arrow-left") return 'M 0 ' + num(cy) + ' L ' + num(w * 0.38) + ' 0 L ' + num(w * 0.38) + ' ' + num(h * 0.3) + ' H ' + num(w) + ' V ' + num(h * 0.7) + ' H ' + num(w * 0.38) + ' V ' + num(h) + ' Z'
  if (geo === "arrow-right") return 'M ' + num(w) + ' ' + num(cy) + ' L ' + num(w * 0.62) + ' 0 L ' + num(w * 0.62) + ' ' + num(h * 0.3) + ' H 0 V ' + num(h * 0.7) + ' H ' + num(w * 0.62) + ' V ' + num(h) + ' Z'
  if (geo === "arrow-up") return 'M ' + num(cx) + ' 0 L ' + num(w) + ' ' + num(h * 0.38) + ' L ' + num(w * 0.7) + ' ' + num(h * 0.38) + ' V ' + num(h) + ' H ' + num(w * 0.3) + ' V ' + num(h * 0.38) + ' L 0 ' + num(h * 0.38) + ' Z'
  if (geo === "arrow-down") return 'M ' + num(cx) + ' ' + num(h) + ' L ' + num(w) + ' ' + num(h * 0.62) + ' L ' + num(w * 0.7) + ' ' + num(h * 0.62) + ' V 0 H ' + num(w * 0.3) + ' V ' + num(h * 0.62) + ' L 0 ' + num(h * 0.62) + ' Z'
  return 'M 0 0 H ' + num(w) + ' V ' + num(h) + ' H 0 Z'
}

function svgDash(s, width) {
  const arr = Theme.dashArray(s.dash, width)
  return arr.length === 0 ? "" : ' stroke-dasharray="' + arr.map(num).join(" ") + '"'
}

function svgArrowPath(doc, s) {
  const g = arrowGeometry(doc, s)
  if (g.kind === "elbow") {
    let d = "M " + num(g.points[0].x) + " " + num(g.points[0].y)
    for (let i = 1; i < g.points.length; i++) d += " L " + num(g.points[i].x) + " " + num(g.points[i].y)
    return d
  }
  return "M " + num(g.start.x) + " " + num(g.start.y) + " Q " + num(g.control.x) + " " + num(g.control.y) + " " + num(g.end.x) + " " + num(g.end.y)
}

function svgArrowheads(doc, s, color) {
  const g = arrowGeometry(doc, s)
  const size = arrowheadSize(s.size)
  let startAngle, endAngle
  if (g.kind === "elbow") {
    startAngle = Math.atan2(g.points[0].y - g.points[1].y, g.points[0].x - g.points[1].x)
    endAngle = Math.atan2(g.points[g.points.length - 1].y - g.points[g.points.length - 2].y, g.points[g.points.length - 1].x - g.points[g.points.length - 2].x)
  } else {
    startAngle = Math.atan2(g.control.y - g.start.y, g.control.x - g.start.x)
    endAngle = Math.atan2(g.end.y - g.control.y, g.end.x - g.control.x)
  }
  const head = (p, angle, kind) => {
    if (!kind || kind === "none") return ""
    const a = angle * 180 / Math.PI
    if (kind === "arrow") return '<path d="M 0 0 L ' + num(-size) + ' ' + num(-size * 0.46) + ' L ' + num(-size * 0.64) + ' 0 L ' + num(-size) + ' ' + num(size * 0.46) + ' Z" fill="' + esc(color) + '" transform="translate(' + num(p.x) + ' ' + num(p.y) + ') rotate(' + num(a) + ')"/>'
    if (kind === "triangle") return '<path d="M 0 0 L ' + num(-size) + ' ' + num(-size * 0.5) + ' L ' + num(-size) + ' ' + num(size * 0.5) + ' Z" fill="' + esc(color) + '" transform="translate(' + num(p.x) + ' ' + num(p.y) + ') rotate(' + num(a) + ')"/>'
    if (kind === "inverted") return '<path d="M ' + num(-size) + ' 0 L 0 ' + num(-size * 0.5) + ' L 0 ' + num(size * 0.5) + ' Z" fill="' + esc(color) + '" transform="translate(' + num(p.x) + ' ' + num(p.y) + ') rotate(' + num(a) + ')"/>'
    if (kind === "square") return '<rect x="' + num(-size * 0.6) + '" y="' + num(-size * 0.3) + '" width="' + num(size * 0.6) + '" height="' + num(size * 0.6) + '" fill="' + esc(color) + '" transform="translate(' + num(p.x) + ' ' + num(p.y) + ') rotate(' + num(a) + ')"/>'
    if (kind === "dot") return '<circle cx="0" cy="0" r="' + num(size * 0.28) + '" fill="' + esc(color) + '" transform="translate(' + num(p.x) + ' ' + num(p.y) + ')"/>'
    if (kind === "pipe") return '<path d="M 0 ' + num(-size * 0.5) + ' L 0 ' + num(size * 0.5) + '" stroke="' + esc(color) + '" stroke-width="' + num(Math.max(1.5, size / 7)) + '" transform="translate(' + num(p.x) + ' ' + num(p.y) + ')"/>'
    if (kind === "diamond") return '<path d="M 0 0 L ' + num(-size * 0.5) + ' ' + num(-size * 0.35) + ' L ' + num(-size) + ' 0 L ' + num(-size * 0.5) + ' ' + num(size * 0.35) + ' Z" fill="' + esc(color) + '" transform="translate(' + num(p.x) + ' ' + num(p.y) + ') rotate(' + num(a) + ')"/>'
    return ""
  }
  return head(g.start, startAngle, s.headStart) + head(g.end, endAngle, s.headEnd)
}

function svgShape(doc, s, palette, clipId, renderChild) {
  if (!s || s.type === "group") return { body: "", children: "" }
  const sw = shapeSwatch(palette, s.color)
  const color = sw.solid
  const width = strokeWidth(s.size)
  const opacity = Range.clamp(finite(s.opacity, 1), 0, 1)
  const cx = s.x + s.w / 2, cy = s.y + s.h / 2
  const transforms = []
  if (finite(s.rotation, 0) !== 0)
    transforms.push("rotate(" + num(s.rotation * 180 / Math.PI) + " " + num(cx) + " " + num(cy) + ")")
  if (s.flipX === true || s.flipY === true) {
    transforms.push("translate(" + num(cx) + " " + num(cy) + ")")
    transforms.push("scale(" + num(s.flipX === true ? -1 : 1) + " " + num(s.flipY === true ? -1 : 1) + ")")
    transforms.push("translate(" + num(-cx) + " " + num(-cy) + ")")
  }
  const transform = transforms.length > 0 ? ' transform="' + transforms.join(" ") + '"' : ""
  const open = '<g opacity="' + num(opacity) + '"' + transform + '>'
  let body = ""
  let children = ""
  if (s.type === "geo") {
    const fill = s.fill === "none" ? "none" : fillColor(s, palette)
    body += '<path d="' + svgGeoPath(s) + '" transform="translate(' + num(s.x) + ' ' + num(s.y) + ')" fill="' + esc(fill) + '" stroke="' + esc(color) + '" stroke-width="' + num(width) + '"' + svgDash(s, width) + ' stroke-linejoin="round" stroke-linecap="round"/>'
    if (s.text) body += svgTextBlock(s.text, s.x + 12, s.y + 12, s.w - 24, s.h - 24, s, palette, s.align, s.valign, shapeSwatch(palette, s.labelColor).solid, labelSize(s.size))
  } else if (s.type === "note") {
    body += '<rect x="' + num(s.x) + '" y="' + num(s.y) + '" width="' + num(s.w) + '" height="' + num(s.h) + '" rx="8" fill="' + esc(sw.noteFill) + '"/>'
    if (s.text) body += svgTextBlock(s.text, s.x + 16, s.y + 16, s.w - 32, s.h - 32, s, palette, s.align, s.valign, sw.noteText, labelSize(s.size))
  } else if (s.type === "frame") {
    body += '<rect x="' + num(s.x) + '" y="' + num(s.y) + '" width="' + num(s.w) + '" height="' + num(s.h) + '" fill="' + esc(sw.frameFill) + '" stroke="' + esc(sw.frameStroke) + '" stroke-width="1.5"/>'
    const title = frameTitleMetrics(s)
    body += '<text x="' + num(s.x) + '" y="' + num(s.y - title.lift) + '" fill="' + esc(sw.frameText) + '" font-family="sans-serif" font-size="' + num(title.size) + '" font-weight="600">' + esc(s.name || "Frame") + '</text>'
    if (clipId) {
      children = '<g clip-path="url(#' + clipId + ')">'
      const kids = childrenOf(doc, s.id)
      for (const child of kids) children += renderChild ? renderChild(child) : svgShape(doc, child, palette, "").body
      children += '</g>'
    }
  } else if (s.type === "text") {
    body += svgTextBlock(s.text, s.x, s.y, s.w, s.h, s, palette, s.textAlign, "start", color, textFontSize(s))
  } else if (s.type === "image") {
    const asset = doc.assets[s.assetId]
    const src = asset ? asset.src : s.url
    body += '<rect x="' + num(s.x) + '" y="' + num(s.y) + '" width="' + num(s.w) + '" height="' + num(s.h) + '" fill="' + esc(palette.dark ? "#202024" : "#eceff2") + '"/>'
    if (src) {
      const iw = asset ? finite(asset.w, s.w) : s.w
      const ih = asset ? finite(asset.h, s.h) : s.h
      const crop = imageCropBox(s, iw, ih)
      if (crop.full) {
        body += '<image href="' + esc(src) + '" x="' + num(s.x) + '" y="' + num(s.y) + '" width="' + num(s.w) + '" height="' + num(s.h) + '" preserveAspectRatio="none"/>'
      } else {
        // A nested SVG is the clean crop: its viewBox is the source rect that
        // fills the shape, and its viewport clips the rest of the image.
        body += '<svg x="' + num(s.x) + '" y="' + num(s.y) + '" width="' + num(s.w) + '" height="' + num(s.h)
          + '" viewBox="' + num(crop.x) + ' ' + num(crop.y) + ' ' + num(crop.w) + ' ' + num(crop.h)
          + '" preserveAspectRatio="none"><image href="' + esc(src) + '" x="0" y="0" width="' + num(iw) + '" height="' + num(ih) + '" preserveAspectRatio="none"/></svg>'
      }
    }
  } else if (s.type === "draw" || s.type === "highlight") {
    if (s.points.length > 1) {
      let d = "M " + num(s.points[0].x) + " " + num(s.points[0].y)
      for (let i = 1; i < s.points.length - 1; i++) {
        const mx = (s.points[i].x + s.points[i + 1].x) / 2
        const my = (s.points[i].y + s.points[i + 1].y) / 2
        d += " Q " + num(s.points[i].x) + " " + num(s.points[i].y) + " " + num(mx) + " " + num(my)
      }
      const last = s.points[s.points.length - 1]
      d += " L " + num(last.x) + " " + num(last.y)
      const hi = s.type === "highlight"
      body += '<path d="' + d + '" fill="none" stroke="' + esc(hi ? sw.highlight : color) + '" stroke-width="' + num(hi ? Math.max(12, width * 3) : width) + '" stroke-opacity="' + num(hi ? 0.35 : 1) + '" stroke-linecap="round" stroke-linejoin="round"' + (hi ? "" : svgDash(s, width)) + '/>'
    }
  } else if (s.type === "line") {
    if (s.linePoints.length > 1) {
      let d = "M " + num(s.linePoints[0].x) + " " + num(s.linePoints[0].y)
      if (s.spline === "cubic") {
        for (let i = 1; i < s.linePoints.length - 1; i++) {
          const mx = (s.linePoints[i].x + s.linePoints[i + 1].x) / 2
          const my = (s.linePoints[i].y + s.linePoints[i + 1].y) / 2
          d += " Q " + num(s.linePoints[i].x) + " " + num(s.linePoints[i].y) + " " + num(mx) + " " + num(my)
        }
        // Close the curve at the final point, matching the canvas renderer.
        const last = s.linePoints[s.linePoints.length - 1]
        d += " L " + num(last.x) + " " + num(last.y)
      } else {
        for (let i = 1; i < s.linePoints.length; i++) d += " L " + num(s.linePoints[i].x) + " " + num(s.linePoints[i].y)
      }
      body += '<path d="' + d + '" fill="none" stroke="' + esc(color) + '" stroke-width="' + num(width) + '"' + svgDash(s, width) + ' stroke-linecap="round" stroke-linejoin="round"/>'
    }
  } else if (s.type === "arrow") {
    body += '<path d="' + svgArrowPath(doc, s) + '" fill="none" stroke="' + esc(color) + '" stroke-width="' + num(width) + '"' + svgDash(s, width) + ' stroke-linecap="round" stroke-linejoin="round"/>'
    body += svgArrowheads(doc, s, color)
    if (s.text) {
      const g = arrowGeometry(doc, s)
      body += svgTextBlock(s.text, g.label.x - 40, g.label.y - 10, 80, 20, s, palette, "middle", "middle", shapeSwatch(palette, s.labelColor).solid, arrowLabelSize(s.size))
    }
  }
  return { body: open + body + '</g>', children: children }
}

function toSvg(doc, pageId, ids, palette, options) {
  const opts = options || {}
  const b = exportBounds(doc, pageId, ids)
  const pad = finite(opts.padding, 24)
  const box = b === null ? { x: 0, y: 0, w: 800, h: 600 } : { x: b.x - pad, y: b.y - pad, w: Math.max(1, b.w + pad * 2), h: Math.max(1, b.h + pad * 2) }
  let defs = ""
  let body = ""
  if (opts.background !== false) body += '<rect x="' + num(box.x) + '" y="' + num(box.y) + '" width="' + num(box.w) + '" height="' + num(box.h) + '" fill="' + esc(palette.background) + '"/>'
  let clipSeq = 0
  function render(shape) {
    if (shape.type === "group") return childrenOf(doc, shape.id).map(render).join("")
    if (shape.type !== "frame") return svgShape(doc, shape, palette, "").body
    const clipId = "clip" + (++clipSeq)
    defs += '<clipPath id="' + clipId + '"><rect x="' + num(shape.x) + '" y="' + num(shape.y)
      + '" width="' + num(shape.w) + '" height="' + num(shape.h) + '"/></clipPath>'
    const frame = svgShape(doc, shape, palette, clipId, render)
    return frame.body + frame.children
  }
  body += exportRoots(doc, pageId, ids).map(render).join("")
  return '<?xml version="1.0" encoding="UTF-8"?>\n'
    + '<svg xmlns="http://www.w3.org/2000/svg" width="' + num(box.w) + '" height="' + num(box.h) + '" viewBox="' + num(box.x) + ' ' + num(box.y) + ' ' + num(box.w) + ' ' + num(box.h) + '">\n'
    + '<defs>' + defs + '</defs>\n' + body + '\n</svg>\n'
}

// ---------------------------------------------------------------------------
// minimap support
// ---------------------------------------------------------------------------

// `zoom` is the live canvas zoom, not a separate minimap zoom: the map's
// content scales with the editor and, once zoomed in, stays centred on the
// camera while the viewport rectangle keeps its screen size. At or below 100%
// the page itself stays centred, so the map remains the old full-page overview
// and only the viewport rectangle tracks a pan.
function minimapProjection(doc, pageId, width, height, padding, zoom, camX, camY) {
  const pad = finite(padding, 8)
  const b = pageBounds(doc, pageId)
  const box = b === null ? { x: -400, y: -300, w: 800, h: 600 } : b
  const sx = (finite(width, 1) - pad * 2) / Math.max(1, box.w)
  const sy = (finite(height, 1) - pad * 2) / Math.max(1, box.h)
  const z = Math.max(0.05, finite(zoom, 1))
  const scale = Math.min(sx, sy) * z
  const pageCenterX = box.x + box.w / 2
  const pageCenterY = box.y + box.h / 2
  const centerX = z > 1 ? finite(camX, pageCenterX) : pageCenterX
  const centerY = z > 1 ? finite(camY, pageCenterY) : pageCenterY
  return {
    scale: scale,
    x: finite(width, 1) / 2 - centerX * scale,
    y: finite(height, 1) / 2 - centerY * scale
  }
}
