.pragma library

// Overlay painter for the document page Canvas. Geometry, list and path helpers
// stay in DocumentViewerGeometry.js / DocumentViewerUtils.js / DocumentViewerShapes.js and are supplied through
// win._overlayTools (a JS library cannot import other script resources).
// Theme colors come from win._overlay*Css so the values match Ui.solid/tint.

// P14: named constants for raw overlay colors. Values are unchanged.
var REDACTION_FILL = "rgba(17,17,17,0.42)"
var REDACTION_STROKE = "rgba(229,72,77,0.95)"
var SEARCH_HIT_FILL = "rgba(255,213,74,0.38)"
var SEARCH_ACTIVE_FILL = "rgba(255,150,40,0.52)"
var SEARCH_ACTIVE_STROKE = "rgba(229,120,30,0.95)"
var FORM_HINT_STROKE = "rgba(124,196,255,0.42)"
var SELECTION_FILL = "rgba(124,196,255,0.34)"
var REDACT_DRAFT_FILL = "rgba(17,17,17,0.35)"

function fillPreviewCss(color) {
  let s = String(color ?? "#000000").trim()
  let r = 0, g = 0, b = 0
  if (s.charAt(0) === "#" && s.length >= 7) {
    r = parseInt(s.substr(1, 2), 16)
    g = parseInt(s.substr(3, 2), 16)
    b = parseInt(s.substr(5, 2), 16)
  }
  if (!isFinite(r)) r = 0
  if (!isFinite(g)) g = 0
  if (!isFinite(b)) b = 0
  const rr = Math.round(r * 0.35 + 255 * 0.65)
  const gg = Math.round(g * 0.35 + 255 * 0.65)
  const bb = Math.round(b * 0.35 + 255 * 0.65)
  return "rgba(" + rr + "," + gg + "," + bb + ",1.0)"
}

function paint(ctx, win, page, width, height) {
  if (!win || !win.hasDoc || page < 0 || page >= win.pageCount) return
  const P = win._overlayTools
  const size = win._overlaySize(page)
  const bw = size.w
  const bh = size.h
  const rot = win.viewRotation
  const w = Math.max(1, width)
  const h = Math.max(1, height)
  const zoom = Math.max(0.05, win.zoom)
  const accent = win._overlayAccentCss
  const accentHalf = win._overlayAccentHalfCss
  const accentFaint = win._overlayAccentFaintCss
  const background0 = win._overlayBackground0Css

  function rectPx(rect) {
    const n = P.rectToDisplayNorm(rect, bw, bh, rot)
    return [n[0] * w, n[1] * h, n[2] * w, n[3] * h]
  }
  function pointPx(x, y) {
    const n = P.canonicalToNorm(x, y, bw, bh, rot)
    return [n[0] * w, n[1] * h]
  }
  function paintSelectionRects(rects) {
    if (!P.isList(rects)) return
    ctx.fillStyle = SELECTION_FILL
    for (let i = 0; i < rects.length; i++) {
      const n = P.rectToDisplayNorm(rects[i], bw, bh, rot)
      const x0 = n[0] * w
      const y0 = n[1] * h
      const x1 = n[2] * w
      const y1 = n[3] * h
      ctx.fillRect(x0, y0, Math.max(1, x1 - x0), Math.max(1, y1 - y0))
    }
  }

  // Pending redaction marks on this page.
  const pending = win.pendingRedactions[page]
  if (P.isList(pending)) {
    for (let i = 0; i < pending.length; i++) {
      const r = rectPx(pending[i])
      ctx.fillStyle = REDACTION_FILL
      ctx.fillRect(r[0], r[1], Math.max(1, r[2] - r[0]), Math.max(1, r[3] - r[1]))
      ctx.strokeStyle = REDACTION_STROKE
      ctx.lineWidth = 1.5
      ctx.strokeRect(r[0], r[1], Math.max(1, r[2] - r[0]), Math.max(1, r[3] - r[1]))
    }
  }

  // Search hits (active hit painted last and stronger). Only the hits on
  // this page are visited; searchByPage is built from searchMatches.
  const hits = win.searchByPage && P.isList(win.searchByPage[page])
    ? win.searchByPage[page] : []
  if (hits.length > 0) {
    for (let pass = 0; pass < 2; pass++) {
      for (let i = 0; i < hits.length; i++) {
        const entry = hits[i]
        const m = entry && entry.match !== undefined ? entry.match : entry
        if (!m || Number(m.page) !== page) continue
        const isActive = entry && entry.index !== undefined
          ? Number(entry.index) === Number(win.activeMatch)
          : Number(m.index) === Number(win.activeMatch)
        if ((pass === 1) !== isActive) continue
        const rects = P.isList(m.rects) ? m.rects : []
        for (let j = 0; j < rects.length; j++) {
          const r = rectPx(rects[j])
          ctx.fillStyle = isActive ? SEARCH_ACTIVE_FILL : SEARCH_HIT_FILL
          ctx.fillRect(r[0], r[1], Math.max(1, r[2] - r[0]), Math.max(1, r[3] - r[1]))
          if (isActive) {
            ctx.strokeStyle = SEARCH_ACTIVE_STROKE
            ctx.lineWidth = 1.2
            ctx.strokeRect(r[0], r[1], Math.max(1, r[2] - r[0]), Math.max(1, r[3] - r[1]))
          }
        }
      }
    }
  }

  // Underline in-document links only while the pointer is over them.
  const ov = win.pageOverlays[page]
  const hl = win.hoverLink
  if (ov && P.isList(ov.links) && hl !== null && hl !== undefined
      && Number(win.hoverLinkPage) === page) {
    ctx.save()
    ctx.strokeStyle = accent
    ctx.lineWidth = Math.max(1, 1.0 * zoom)
    ctx.lineCap = "round"
    for (let i = 0; i < ov.links.length; i++) {
      const link = ov.links[i]
      if (!win._sameLink(link, hl)) continue
      if (!link || !P.isList(link.rect) || link.rect.length < 4) continue
      const r = rectPx(link.rect)
      if (Math.abs(r[2] - r[0]) < 1) continue
      const yy = r[3] - 0.5
      ctx.beginPath()
      ctx.moveTo(r[0], yy)
      ctx.lineTo(r[2], yy)
      ctx.stroke()
    }
    ctx.restore()
  }

  // Alignment grid while dragging an annotation by its rectangle.
  const dragDraft = win.draft
  if (dragDraft && dragDraft.kind === "moveAnnot" && Number(dragDraft.page) === page) {
    ctx.save()
    ctx.strokeStyle = accentHalf
    ctx.lineWidth = 1.5
    for (let c = 1; c < 8; c++) {
      const gx = Math.round(w * c / 8) + 0.5
      ctx.beginPath()
      ctx.moveTo(gx, 0)
      ctx.lineTo(gx, h)
      ctx.stroke()
    }
    for (let r = 1; r < 12; r++) {
      const gy = Math.round(h * r / 12) + 0.5
      ctx.beginPath()
      ctx.moveTo(0, gy)
      ctx.lineTo(w, gy)
      ctx.stroke()
    }
    if (dragDraft.gridX !== undefined && dragDraft.gridX !== null) {
      const g = pointPx(Number(dragDraft.gridX), 0)
      ctx.strokeStyle = accent
      ctx.lineWidth = 2
      ctx.beginPath()
      ctx.moveTo(g[0], 0)
      ctx.lineTo(g[0], h)
      ctx.stroke()
    }
    if (dragDraft.gridY !== undefined && dragDraft.gridY !== null) {
      const g = pointPx(0, Number(dragDraft.gridY))
      ctx.strokeStyle = accent
      ctx.lineWidth = 2
      ctx.beginPath()
      ctx.moveTo(0, g[1])
      ctx.lineTo(w, g[1])
      ctx.stroke()
    }
    ctx.restore()
  }

  // Subtle hints around editable form fields.
  if (ov && P.isList(ov.widgets)) {
    for (let i = 0; i < ov.widgets.length; i++) {
      const widget = ov.widgets[i]
      if (!widget || !P.isList(widget.rect) || widget.readonly === true) continue
      const r = rectPx(widget.rect)
      ctx.strokeStyle = FORM_HINT_STROKE
      ctx.lineWidth = 1
      ctx.strokeRect(r[0], r[1], Math.max(1, r[2] - r[0]), Math.max(1, r[3] - r[1]))
    }
  }

  // Text selection (preview or committed).
  const sel = win.selection
  if (sel && Number(sel.page) === page)
    paintSelectionRects(sel.rects)

  const draft = win.draft
  if (draft && Number(draft.page) === page) {
    if (draft.kind === "markup") {
      // Live glyph preview: the same text quads that will become the
      // PDF markup annotation, never a dragged rubber-band rectangle.
      // Hide parts already covered by an annotation of the same type.
      const rects = P.isList(draft.rects) ? draft.rects : []
      const tool = String(draft.tool ?? win.tool)
      const col = String(win.markupColor)
      const covers = []
      const pov = win.pageOverlays[page]
      if (pov && P.isList(pov.annots)) {
        for (let i = 0; i < pov.annots.length; i++) {
          const a = pov.annots[i]
          if (!a || String(a.type ?? "") !== tool) continue
          const qs = P.isList(a.quads) ? a.quads : []
          if (qs.length > 0) {
            for (let j = 0; j < qs.length; j++) {
              const qr = P.quadRect(qs[j])
              if (qr !== null) covers.push(qr)
            }
          } else if (P.isList(a.rect) && a.rect.length >= 4) {
            covers.push(P.annotRect(a))
          }
        }
      }
      const drawRects = covers.length > 0 ? P.trimRects(rects, covers) : rects
      for (let i = 0; i < drawRects.length; i++) {
        const r = rectPx(drawRects[i])
        const x0 = r[0]
        const y0 = r[1]
        const x1 = r[2]
        const y1 = r[3]
        if (tool === "highlight") {
          ctx.fillStyle = P.colorToCss(col, 0.42)
          ctx.fillRect(x0, y0, Math.max(1, x1 - x0), Math.max(1, y1 - y0))
        } else if (tool === "squiggly") {
          ctx.strokeStyle = P.colorToCss(col, 0.92)
          ctx.lineWidth = Math.max(0.5, 1.0 * zoom)
          const step = Math.max(0.5, 3.4 * zoom)
          const inc = Math.max(0.25, step * 0.5)
          const amp = Math.max(0.5, 1.1 * zoom)
          const base = y1 - Math.max(0.5, 1.1 * zoom)
          ctx.beginPath()
          let started = false
          for (let x = x0; x <= x1 + inc; x += inc) {
            const px = Math.min(x, x1)
            const yy = base + Math.sin(((px - x0) / step) * Math.PI) * amp
            if (!started) { ctx.moveTo(px, yy); started = true }
            else ctx.lineTo(px, yy)
            if (px >= x1) break
          }
          ctx.stroke()
        } else {
          const yy = tool === "strikeout" ? (y0 + y1) / 2
            : y1 - Math.max(0.5, 1.1 * zoom)
          ctx.strokeStyle = P.colorToCss(col, 0.92)
          ctx.lineWidth = Math.max(0.5, 1.0 * zoom)
          ctx.beginPath()
          ctx.moveTo(x0, yy)
          ctx.lineTo(x1, yy)
          ctx.stroke()
        }
      }
    } else if (draft.kind === "ink") {
      const pts = P.isList(draft.points) ? draft.points : []
      if (pts.length > 0) {
        ctx.strokeStyle = String(win.drawingColor)
        ctx.lineWidth = Math.max(1, Number(win.inkWidth) || 2)
        ctx.lineCap = "round"
        ctx.lineJoin = "round"
        ctx.beginPath()
        for (let i = 0; i < pts.length; i++) {
          const q = pointPx(Number(pts[i][0]), Number(pts[i][1]))
          if (i === 0) ctx.moveTo(q[0], q[1])
          else ctx.lineTo(q[0], q[1])
        }
        ctx.stroke()
      }
    } else if (draft.kind === "shape") {
      const a = pointPx(draft.ax, draft.ay)
      const b = pointPx(draft.bx, draft.by)
      const type = String(draft.shapeType ?? win.shapeType)
      const col = String(win.drawingColor)
      const lw = Math.max(1, Number(win.inkWidth) || 2)
      ctx.strokeStyle = P.colorToCss(col, 1.0)
      ctx.lineWidth = lw
      ctx.lineCap = type === "line" || type === "arrow" ? "round" : "butt"
      ctx.lineJoin = "miter"
      if (type === "line" || type === "arrow") {
        ctx.beginPath()
        ctx.moveTo(a[0], a[1])
        ctx.lineTo(b[0], b[1])
        ctx.stroke()
        if (type === "arrow") {
          const ang = Math.atan2(b[1] - a[1], b[0] - a[0])
          const head = Math.max(8, 4 * lw)
          ctx.fillStyle = P.colorToCss(col, 1.0)
          ctx.beginPath()
          ctx.moveTo(b[0], b[1])
          ctx.lineTo(b[0] - head * Math.cos(ang - 0.42), b[1] - head * Math.sin(ang - 0.42))
          ctx.lineTo(b[0] - head * Math.cos(ang + 0.42), b[1] - head * Math.sin(ang + 0.42))
          ctx.closePath()
          ctx.fill()
        }
      } else {
        const x0 = Math.min(a[0], b[0])
        const y0 = Math.min(a[1], b[1])
        const x1 = Math.max(a[0], b[0])
        const y1 = Math.max(a[1], b[1])
        if (x1 - x0 > 0.5 && y1 - y0 > 0.5) {
          ctx.save()
          ctx.translate(x0, y0)
          ctx.beginPath()
          P.geoPath(ctx, { geo: type, w: x1 - x0, h: y1 - y0 })
          if (win.shapeFill) {
            ctx.fillStyle = fillPreviewCss(col)
            ctx.fill()
          }
          ctx.stroke()
          ctx.restore()
        }
      }
    } else if (draft.kind === "textBox") {
      const r = rectPx(P.rectFromPoints(draft.ax, draft.ay, draft.bx, draft.by))
      ctx.fillStyle = P.colorToCss(String(win.textColor), 0.12)
      ctx.fillRect(r[0], r[1], Math.max(1, r[2] - r[0]), Math.max(1, r[3] - r[1]))
      ctx.strokeStyle = accent
      ctx.lineWidth = 1.4
      ctx.strokeRect(r[0], r[1], Math.max(1, r[2] - r[0]), Math.max(1, r[3] - r[1]))
    } else if (draft.kind === "redact") {
      const r = rectPx(P.rectFromPoints(draft.ax, draft.ay, draft.bx, draft.by))
      ctx.fillStyle = REDACT_DRAFT_FILL
      ctx.fillRect(r[0], r[1], Math.max(1, r[2] - r[0]), Math.max(1, r[3] - r[1]))
      ctx.strokeStyle = REDACTION_STROKE
      ctx.lineWidth = 1.5
      ctx.strokeRect(r[0], r[1], Math.max(1, r[2] - r[0]), Math.max(1, r[3] - r[1]))
    }
  }

  // Selected annotation outline with resize handles (and live move or
  // resize offset).
  const sa = win.selectedAnnot
  if (sa && Number(sa.page) === page && sa.annot) {
    let rect = sa.annot.rect
    if (draft && draft.kind === "resizeAnnot" && Number(draft.page) === page
        && P.isList(draft.rect)) {
      rect = draft.rect
    } else if (draft && draft.kind === "moveAnnot" && Number(draft.page) === page
        && Number(draft.toPage) === page) {
      const base = draft.originAnnot && P.isList(draft.originAnnot.rect)
        ? draft.originAnnot.rect : rect
      rect = [base[0] + (draft.dx || 0), base[1] + (draft.dy || 0),
        base[2] + (draft.dx || 0), base[3] + (draft.dy || 0)]
    }
    if (P.isList(rect)) {
      const rr = P.annotRect({ rect: rect })
      const x0 = rr[0], y0 = rr[1], x1 = rr[2], y1 = rr[3]
      const mx = (x0 + x1) / 2, my = (y0 + y1) / 2
      const corners = [pointPx(x0, y0), pointPx(x1, y0), pointPx(x1, y1), pointPx(x0, y1)]
      ctx.strokeStyle = accent
      ctx.lineWidth = 1.6
      ctx.beginPath()
      ctx.moveTo(corners[0][0], corners[0][1])
      for (let i = 1; i < corners.length; i++)
        ctx.lineTo(corners[i][0], corners[i][1])
      ctx.closePath()
      ctx.stroke()
      const hs = [
        pointPx(x0, y0), pointPx(mx, y0), pointPx(x1, y0),
        pointPx(x1, my), pointPx(x1, y1), pointPx(mx, y1),
        pointPx(x0, y1), pointPx(x0, my)
      ]
      const hsSize = 7
      if (win._annotResizable(sa.annot)) {
        ctx.fillStyle = background0
        for (let i = 0; i < hs.length; i++) {
          const hx = hs[i][0] - hsSize / 2
          const hy = hs[i][1] - hsSize / 2
          ctx.fillRect(hx, hy, hsSize, hsSize)
          ctx.strokeRect(hx, hy, hsSize, hsSize)
        }
      }
    }
  }

  // Ghost outline on the target page while dragging an annotation there.
  if (draft && draft.kind === "moveAnnot" && Number(draft.toPage) === page
      && Number(draft.page) !== page && draft.ghostW !== undefined) {
    const gx = Number(draft.toX) - Number(draft.grabX || 0)
    const gy = Number(draft.toY) - Number(draft.grabY || 0)
    const gr = rectPx([gx, gy, gx + Number(draft.ghostW), gy + Number(draft.ghostH)])
    ctx.fillStyle = accentFaint
    ctx.fillRect(gr[0], gr[1], Math.max(2, gr[2] - gr[0]), Math.max(2, gr[3] - gr[1]))
    ctx.strokeStyle = accent
    ctx.lineWidth = 1.6
    ctx.strokeRect(gr[0], gr[1], Math.max(2, gr[2] - gr[0]), Math.max(2, gr[3] - gr[1]))
  }
}
