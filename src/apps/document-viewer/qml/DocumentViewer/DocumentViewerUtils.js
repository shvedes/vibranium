.pragma library

function isList(v) {
  if (v === null || v === undefined) return false
  if (typeof v === "string") return false
  return typeof v.length === "number"
}

function list(v) {
  if (!isList(v)) return []
  if (Array.isArray(v)) return v
  const out = []
  for (let i = 0; i < v.length; i++) out.push(v[i])
  return out
}

// Recursive copy only when the list contains nested lists; flat lists are
// passed through so read-only hot paths avoid copying.
function deepList(v) {
  if (!isList(v)) return []
  if (!Array.isArray(v)) {
    const out = []
    for (let i = 0; i < v.length; i++) {
      const item = v[i]
      out.push(isList(item) ? deepList(item) : item)
    }
    return out
  }
  let copied = false
  const out = new Array(v.length)
  for (let i = 0; i < v.length; i++) {
    const item = v[i]
    if (isList(item)) {
      out[i] = deepList(item)
      copied = true
    } else {
      out[i] = item
    }
  }
  return copied ? out : v
}

function quadRect(q) {
  if (!isList(q) || q.length < 3) return null
  let x0 = Infinity, y0 = Infinity, x1 = -Infinity, y1 = -Infinity
  for (let i = 0; i < q.length; i++) {
    const p = q[i]
    if (!isList(p) || p.length < 2) continue
    const x = Number(p[0]), y = Number(p[1])
    if (!isFinite(x) || !isFinite(y)) continue
    if (x < x0) x0 = x
    if (x > x1) x1 = x
    if (y < y0) y0 = y
    if (y > y1) y1 = y
  }
  return isFinite(x0) && isFinite(y0) && x1 > x0 && y1 > y0 ? [x0, y0, x1, y1] : null
}

function annotRect(annot) {
  const r = annot && isList(annot.rect) ? annot.rect : [0, 0, 1, 1]
  const x0 = Math.min(Number(r[0]) || 0, Number(r[2]) || 0)
  const y0 = Math.min(Number(r[1]) || 0, Number(r[3]) || 0)
  const x1 = Math.max(Number(r[0]) || 0, Number(r[2]) || 0)
  const y1 = Math.max(Number(r[1]) || 0, Number(r[3]) || 0)
  return [x0, y0, Math.max(x0 + 1, x1), Math.max(y0 + 1, y1)]
}

function subtractRect(r, cover) {
  if (cover[0] >= r[2] || cover[2] <= r[0] || cover[1] >= r[3] || cover[3] <= r[1])
    return [r]
  const out = []
  if (cover[1] > r[1]) out.push([r[0], r[1], r[2], cover[1]])
  if (cover[3] < r[3]) out.push([r[0], cover[3], r[2], r[3]])
  const my0 = Math.max(r[1], cover[1])
  const my1 = Math.min(r[3], cover[3])
  if (cover[0] > r[0] && my1 > my0) out.push([r[0], my0, cover[0], my1])
  if (cover[2] < r[2] && my1 > my0) out.push([cover[2], my0, r[2], my1])
  return out
}

function trimRects(rects, covers) {
  let list = rects
  for (let i = 0; i < covers.length; i++) {
    const cover = covers[i]
    const next = []
    for (let j = 0; j < list.length; j++) {
      const parts = subtractRect(list[j], cover)
      for (let k = 0; k < parts.length; k++) next.push(parts[k])
    }
    list = next
    if (list.length === 0) break
  }
  return list
}

function paperColor(inverted) {
  return inverted ? "#15171a" : "#ffffff"
}

function mutedPageTextColor(inverted) {
  return inverted ? "#8b929c" : "#8a8f98"
}

function fileName(path) {
  const text = String(path ?? "")
  if (text === "") return "Untitled"
  const cut = text.lastIndexOf("/")
  return cut >= 0 && cut + 1 < text.length ? text.substring(cut + 1) : text
}

function abbreviateHome(path, home) {
  const text = String(path ?? "")
  let root = String(home ?? "").replace(/\/+$/, "")
  if (text === "" || root === "") return text
  if (text === root) return "~"
  if (text.startsWith(root + "/")) return "~" + text.substring(root.length)
  return text
}

function flattenOutline(items, depth) {
  let out = []
  if (!isList(items)) return out
  const level = Number(depth) || 0
  for (let i = 0; i < items.length; i++) {
    const item = items[i]
    if (item === null || typeof item !== "object") continue
    out.push({
      title: String(item.title ?? "Untitled"),
      page: Number(item.page ?? -1),
      uri: String(item.uri ?? ""),
      depth: level,
      open: item.open === true
    })
    if (isList(item.children)) {
      const children = flattenOutline(item.children, level + 1)
      for (let j = 0; j < children.length; j++)
        out.push(children[j])
    }
  }
  return out
}

function formatPageSize(size) {
  if (size === null || size === undefined) return ""
  const w = Number(size.width)
  const h = Number(size.height)
  if (!isFinite(w) || !isFinite(h)) return ""
  return Math.round(w) + " × " + Math.round(h) + " pt"
}

function cursorForTool(tool) {
  const t = String(tool ?? "select")
  if (t === "hand") return Qt.OpenHandCursor
  if (t === "select") return Qt.IBeamCursor
  if (t === "highlight" || t === "underline" || t === "strikeout" || t === "squiggly")
    return Qt.IBeamCursor
  if (t === "ink" || t === "shape" || t === "redact") return Qt.CrossCursor
  return Qt.PointingHandCursor
}

function toolHint(tool, signatureText, stampImagePath, shapeType) {
  const t = String(tool ?? "select")
  if (t === "select") return "Drag to select text · Click an annotation or field to edit"
  if (t === "hand") return "Drag to move the page · Scroll to browse"
  if (t === "highlight") return "Drag across text to highlight"
  if (t === "underline") return "Drag across text to underline"
  if (t === "strikeout") return "Drag across text to strike out"
  if (t === "squiggly") return "Drag across text to add a squiggly underline"
  if (t === "ink") return "Draw on the page with the pointer"
  if (t === "eraser") return "Click an annotation to remove it"
  if (t === "text") return "Click or drag to set the text box size"
  if (t === "note") return "Click the page to add a sticky note"
  if (t === "signature") {
    return String(signatureText ?? "").trim() === ""
      ? "Set up a signature first" : "Click the page to place your signature"
  }
  if (t === "image") {
    return String(stampImagePath ?? "") === ""
      ? "Choose an image first" : "Click the page to place the image"
  }
  if (t === "shape") return "Drag on the page to draw a " + String(shapeType ?? "rectangle").replace(/-/g, " ")
  if (t === "redact") return "Drag over sensitive content, then choose Apply redactions"
  return ""
}

function clamp(v, lo, hi) {
  if (hi < lo) return lo
  return Math.max(lo, Math.min(hi, v))
}

function colorToCss(color, alpha) {
  let s = String(color ?? "#000000").trim()
  let r = 0, g = 0, b = 0, a = 1
  if (s.charAt(0) === "#") {
    if (s.length === 9) {
      a = parseInt(s.substr(1, 2), 16) / 255
      r = parseInt(s.substr(3, 2), 16)
      g = parseInt(s.substr(5, 2), 16)
      b = parseInt(s.substr(7, 2), 16)
    } else if (s.length === 7) {
      r = parseInt(s.substr(1, 2), 16)
      g = parseInt(s.substr(3, 2), 16)
      b = parseInt(s.substr(5, 2), 16)
    }
  }
  const al = alpha === undefined ? a : Number(alpha)
  return "rgba(" + (isFinite(r) ? r : 0) + "," + (isFinite(g) ? g : 0) + ","
    + (isFinite(b) ? b : 0) + "," + clamp(isFinite(al) ? al : 1, 0, 1) + ")"
}
