pragma ComponentBehavior: Bound

import QtQml
import DocumentViewer 1.0
import "DocumentViewerGeometry.js" as Geo
import "DocumentViewerUtils.js" as Utils

// Hit testing, hover/link comparison, resize geometry, snapping and
// live edit cancellation for the Document Viewer. All authoritative state
// stays on the window holder (win); this component owns only geometry helpers.

QtObject {
  id: hitTesting

  required property var win

  function _widgetHit(page, x, y) {
    const ov = win.pageOverlays[page]
    if (!ov || !win._isList(ov.widgets)) return null
    const pad = 2 / Math.max(0.2, win.zoom)
    for (let i = ov.widgets.length - 1; i >= 0; i--) {
      const w = ov.widgets[i]
      if (w && win._isList(w.rect) && Geo.pointInRect(x, y, w.rect, pad))
        return { index: i, widget: w }
    }
    return null
  }

  function _annotQuadHit(a, x, y) {
    if (a === null || a === undefined || !win._isList(a.quads)) return false
    const t = String(a.type ?? "")
    if (t !== "highlight" && t !== "underline" && t !== "strikeout"
        && t !== "squiggly" && t !== "redact") return false
    const vpad = 1 / Math.max(0.2, win.zoom)
    for (let j = 0; j < a.quads.length; j++) {
      const r = win._quadRect(a.quads[j])
      if (r === null) continue
      if (x >= r[0] && x <= r[2] && y >= r[1] - vpad && y <= r[3] + vpad)
        return true
    }
    return false
  }

  function _noteRecentMarkup(page, quads) {
    const list = win._list(quads)
    const rects = []
    for (let i = 0; i < list.length; i++) {
      const r = win._quadRect(list[i])
      if (r !== null) rects.push(r)
    }
    if (rects.length > 0) {
      win._recentMarkup = { page: Number(page) || 0, rects: rects }
      win.recentMarkupTimer.restart()
    } else {
      win._recentMarkup = null
      win.recentMarkupTimer.stop()
    }
  }

  function _recentMarkupAt(page, x, y) {
    const m = win._recentMarkup
    if (m === null || m === undefined) return false
    if (Number(m.page) !== page || !win._isList(m.rects)) return false
    const vpad = 1 / Math.max(0.2, win.zoom)
    for (let i = 0; i < m.rects.length; i++) {
      const r = m.rects[i]
      if (x >= r[0] && x <= r[2] && y >= r[1] - vpad && y <= r[3] + vpad)
        return true
    }
    return false
  }

  function _annotHit(page, x, y) {
    const ov = win.pageOverlays[page]
    if (!ov || !win._isList(ov.annots)) return null
    const pad = 3 / Math.max(0.2, win.zoom)
    for (let i = ov.annots.length - 1; i >= 0; i--) {
      const a = ov.annots[i]
      if (!a) continue
      const t = String(a.type ?? "")
      if (t === "highlight" || t === "underline" || t === "strikeout"
          || t === "squiggly" || t === "redact") {
        if (win._annotQuadHit(a, x, y))
          return { index: i, annot: a }
        if (win._isList(a.quads) && a.quads.length > 0)
          continue
      }
      if (win._isList(a.rect) && Geo.pointInRect(x, y, a.rect, pad))
        return { index: i, annot: a }
    }
    return null
  }

  function _hitWidget(page, x, y) {
    const hit = win._widgetHit(page, x, y)
    return hit === null ? -1 : hit.index
  }

  function _annotResizable(annot) {
    if (annot === null || annot === undefined) return false
    const t = String(annot.type ?? "")
    return t === "square" || t === "circle" || t === "line" || t === "freetext"
      || t === "ink" || t === "stamp"
  }

  function _sameLink(a, b) {
    if (a === b) return true
    if (a === null || a === undefined || b === null || b === undefined) return false
    if (String(a.uri ?? "") !== String(b.uri ?? "")) return false
    const pa = Number(a.page), pb = Number(b.page)
    if ((isFinite(pa) ? pa : -1) !== (isFinite(pb) ? pb : -1)) return false
    const ar = win._isList(a.rect) ? a.rect : null
    const br = win._isList(b.rect) ? b.rect : null
    if (ar === null || br === null || ar.length < 4 || br.length < 4) return false
    for (let i = 0; i < 4; i++) {
      if (Math.abs(Number(ar[i]) - Number(br[i])) > 0.6) return false
    }
    return true
  }

  function _setHoverLink(page, link, sx, sy) {
    const nextPage = link !== null && link !== undefined ? Number(page) : -1
    const uri = link !== null && link !== undefined ? String(link.uri ?? "") : ""
    const targetPage = link !== null && link !== undefined ? Number(link.page) : -1
    const externalUrl = isFinite(targetPage) && targetPage >= 0 ? false
      : /^(https?|ftp):\/\//i.test(uri)
    const tip = uri !== "" && externalUrl
      ? { text: uri, x: Number(sx) || 0, y: Number(sy) || 0 } : null
    if (win._sameLink(link, win.hoverLink)
        && Number(win.hoverLinkPage) === nextPage) {
      if (tip !== null) {
        const cur = win.hoverLinkTip
        if (cur === null || cur === undefined || String(cur.text) !== tip.text
            || Number(cur.x) !== tip.x || Number(cur.y) !== tip.y)
          win.hoverLinkTip = tip
      } else if (win.hoverLinkTip !== null && win.hoverLinkTip !== undefined) {
        win.hoverLinkTip = null
      }
      return
    }
    const oldPage = Number(win.hoverLinkPage)
    win.hoverLink = link
    win.hoverLinkPage = nextPage
    win.hoverLinkTip = tip
    win.hoverRev++
    win.bumpPageOverlay(oldPage)
    win.bumpPageOverlay(nextPage)
  }

  function _annotRect(annot) {
    return Utils.annotRect(annot)
  }

  function _resizeHandlePoints(rect) {
    const x0 = rect[0], y0 = rect[1], x1 = rect[2], y1 = rect[3]
    const mx = (x0 + x1) / 2, my = (y0 + y1) / 2
    return {
      nw: [x0, y0], n: [mx, y0], ne: [x1, y0], e: [x1, my],
      se: [x1, y1], s: [mx, y1], sw: [x0, y1], w: [x0, my]
    }
  }

  function _resizeHandleAt(page, cx, cy) {
    const sa = win.selectedAnnot
    if (sa === null || sa === undefined || Number(sa.page) !== page || !sa.annot) return ""
    if (!win._annotResizable(sa.annot)) return ""
    const pts = win._resizeHandlePoints(win._annotRect(sa.annot))
    const tol = 8 / Math.max(0.2, win.zoom)
    let best = ""
    let bestDist = tol
    const order = ["nw", "ne", "se", "sw", "n", "e", "s", "w"]
    for (let i = 0; i < order.length; i++) {
      const name = order[i]
      const p = pts[name]
      const dist = Math.hypot(cx - p[0], cy - p[1])
      const limit = name.length === 2 ? bestDist * 1.15 : bestDist
      if (dist <= limit && (best === "" || dist < bestDist)) {
        best = name
        bestDist = dist
      }
    }
    return best
  }

  function _annotAspectLocked(annot) {
    if (annot === null || annot === undefined) return false
    if (annot.signature === true) return true
    const t = String(annot.type ?? "")
    return t === "stamp" && annot.imageStamp === true
      && annot.imageStretch !== true
  }

  function _resizeRectFor(d, cx, cy) {
    const rect = d.rect0
    const handle = String(d.handle ?? "")
    const size = win._overlaySize(Number(d.page) || 0)
    let x0 = rect[0], y0 = rect[1], x1 = rect[2], y1 = rect[3]
    const w = Math.max(1, x1 - x0)
    const h = Math.max(1, y1 - y0)
    const aspect = w / h
    const minSize = 6
    const locked = win._annotAspectLocked(d.annot) || d.proportional === true
    if (handle.length === 2 || locked) {
      const west = handle.indexOf("w") >= 0
      const east = handle.indexOf("e") >= 0
      const north = handle.indexOf("n") >= 0
      const south = handle.indexOf("s") >= 0
      const isEdge = handle.length === 1
      let ax = 0, ay = 0
      if (isEdge && (handle === "e" || handle === "w")) {
        ax = handle === "w" ? x1 : x0
        ay = (y0 + y1) / 2
      } else if (isEdge && (handle === "n" || handle === "s")) {
        ax = (x0 + x1) / 2
        ay = handle === "n" ? y1 : y0
      } else {
        ax = west ? x1 : x0
        ay = north ? y1 : y0
      }
      const dirX = handle === "e" || (handle.length === 2 && east) ? 1
        : (handle === "w" || (handle.length === 2 && west) ? -1 : 0)
      const dirY = handle === "s" || (handle.length === 2 && south) ? 1
        : (handle === "n" || (handle.length === 2 && north) ? -1 : 0)
      const minScale = Math.max(minSize / w, minSize / h)
      let wantScale = 1
      let sMax = 1
      if (isEdge && dirX !== 0) {
        wantScale = Math.max(minSize / w, Math.abs(cx - ax) / w)
        const maxW = dirX > 0 ? size.w - ax : ax
        const maxH = 2 * Math.min(ay, size.h - ay)
        sMax = Math.min(maxW / w, Math.max(0.0001, maxH / h))
      } else if (isEdge && dirY !== 0) {
        wantScale = Math.max(minSize / h, Math.abs(cy - ay) / h)
        const maxH = dirY > 0 ? size.h - ay : ay
        const maxW = 2 * Math.min(ax, size.w - ax)
        sMax = Math.min(maxH / h, Math.max(0.0001, maxW / w))
      } else {
        wantScale = Math.max(Math.abs(cx - ax) / w, Math.abs(cy - ay) / h)
        const maxW = dirX > 0 ? size.w - ax : ax
        const maxH = dirY > 0 ? size.h - ay : ay
        sMax = Math.min(maxW / w, maxH / h)
      }
      let s = Math.min(Math.max(wantScale, minScale), Math.max(0.0001, sMax))
      const nw = w * s, nh = h * s
      if (isEdge && dirX !== 0) {
        x0 = dirX > 0 ? ax : ax - nw
        x1 = dirX > 0 ? ax + nw : ax
        y0 = ay - nh / 2
        y1 = ay + nh / 2
      } else if (isEdge && dirY !== 0) {
        y0 = dirY > 0 ? ay : ay - nh
        y1 = dirY > 0 ? ay + nh : ay
        x0 = ax - nw / 2
        x1 = ax + nw / 2
      } else {
        x0 = dirX > 0 ? ax : ax - nw
        x1 = dirX > 0 ? ax + nw : ax
        y0 = dirY > 0 ? ay : ay - nh
        y1 = dirY > 0 ? ay + nh : ay
      }
      x0 = Utils.clamp(x0, 0, size.w)
      x1 = Utils.clamp(x1, 0, size.w)
      y0 = Utils.clamp(y0, 0, size.h)
      y1 = Utils.clamp(y1, 0, size.h)
      if (x1 - x0 < 2 || y1 - y0 < 2) return rect
      return [x0, y0, x1, y1]
    }
    if (handle === "n") {
      y0 = Utils.clamp(cy, 0, Math.max(0, y1 - minSize))
    } else if (handle === "s") {
      y1 = Utils.clamp(cy, Math.min(size.h, y0 + minSize), size.h)
    } else if (handle === "w") {
      x0 = Utils.clamp(cx, 0, Math.max(0, x1 - minSize))
    } else if (handle === "e") {
      x1 = Utils.clamp(cx, Math.min(size.w, x0 + minSize), size.w)
    }
    return [Math.max(0, x0), Math.max(0, y0), Math.min(size.w, x1), Math.min(size.h, y1)]
  }

  // Map a pointer position on `fromPage` (local page coordinates) to a
  // canonical point on whichever page is nearest, so an annotation can be
  // dragged across page boundaries with the Select tool.
  function _dropTargetAt(fromPage, x, y) {
    const cw = Math.max(win.viewportFrame.viewWidth, win.maxDispWidth + 48)
    const dimFrom = win._pageDisplaySize(fromPage)
    const tops = win._list(win.pageTops)
    const lefts = win._list(win.pageLefts)
    const topFrom = Number(tops[fromPage]) || 0
    const leftFrom = Number(lefts[fromPage] ?? ((cw - dimFrom.w) / 2))
    const contentX = leftFrom + Number(x)
    const contentY = topFrom + 12 + Number(y)
    let p = fromPage
    if (tops.length > 0) {
      let bestDist = Infinity
      for (let i = 0; i < win.pageCount && i < tops.length; i++) {
        const top = Number(tops[i]) || 0
        const dim = win._pageDisplaySize(i)
        const left = Number(lefts[i] ?? ((cw - dim.w) / 2))
        const y0 = top + 12
        const y1 = y0 + dim.h
        const dy = contentY < y0 ? y0 - contentY : (contentY > y1 ? contentY - y1 : 0)
        const dx = contentX < left ? left - contentX
          : (contentX > left + dim.w ? contentX - left - dim.w : 0)
        const dist = dx + dy
        if (dist < bestDist) { bestDist = dist; p = i }
      }
    }
    p = Utils.clamp(p, 0, Math.max(0, win.pageCount - 1))
    const dim = win._pageDisplaySize(p)
    const top = tops.length > 0 ? Number(tops[p]) || 0 : 0
    const left = Number(lefts[p] ?? ((cw - dim.w) / 2))
    const localX = Utils.clamp(contentX - left, 0, dim.w)
    const localY = Utils.clamp(contentY - (top + 12), 0, dim.h)
    const size = win._overlaySize(p)
    const c = Geo.normToCanonical(localX / Math.max(1, dim.w), localY / Math.max(1, dim.h),
      size.w, size.h, win.viewRotation)
    return { page: p, x: c[0], y: c[1] }
  }

  // --- context menus and hover tips ------------------------------------------

  function _linkHit(page, x, y) {
    const ov = win.pageOverlays[page]
    if (!ov || !win._isList(ov.links)) return null
    const pad = 1 / Math.max(0.2, win.zoom)
    for (let i = ov.links.length - 1; i >= 0; i--) {
      const link = ov.links[i]
      if (link && win._isList(link.rect) && Geo.pointInRect(x, y, link.rect, pad))
        return link
    }
    return null
  }

  function _hasPendingRedactions() {
    const map = win.pendingRedactions
    if (map === null || map === undefined) return false
    for (const key in map) {
      const list = map[key]
      if (win._isList(list) && list.length > 0) return true
    }
    return false
  }

  function discardPendingRedactions() {
    if (!win.hasDoc || !win._hasPendingRedactions()) return false
    const res = vbDocumentViewer.discardRedactions()
    if (res?.ok !== true) {
      win.notifyError("Could not discard redactions", String(res?.error ?? "Unknown error"))
      return false
    }
    win.pendingRedactions = ({})
    win._refreshAfterMutation(true)
    return true
  }

  function _cancelLiveResize() {
    if (!win._resizeLive) return
    win._resizeLive = false
    win._liveRenderPending = false
    const res = vbDocumentViewer.cancelResizeAnnotation()
    if (res?.ok === true && win.hasDoc)
      win._refreshAfterMutation(true)
  }

  function _cancelLiveMove() {
    if (!win._moveLive) return
    win._moveLive = false
    win._liveRenderPending = false
    const res = vbDocumentViewer.cancelMoveAnnotation()
    if (res?.ok === true && win.hasDoc)
      win._refreshAfterMutation(true)
  }

  function recolorSelectedAnnot(color) {
    const sa = win.selectedAnnot
    if (sa === null || sa === undefined || !win.selectedAnnotRecolorable) return false
    const page = Number(sa.page) || 0
    const index = Number(sa.index) || 0
    const res = vbDocumentViewer.setAnnotationColor(page, index, String(color ?? ""))
    if (res?.ok !== true) {
      win.notifyError("Could not change the annotation color",
        String(res?.error ?? "Unknown error"))
      return false
    }
    const old = sa.annot ?? {}
    win._markPageEdited(page)
    win.selectedAnnot = { page: page, index: index,
      annot: Object.assign({}, old, { color: String(color ?? "") }) }
    win._refreshAfterPageMutation(page, true)
    return true
  }

  function _moveSnap(page, d, rawDx, rawDy) {
    const rect = win._annotRect(d.originAnnot)
    const size = win._overlaySize(page)
    const thr = 6 / Math.max(0.2, win.zoom)
    let dx = Utils.clamp(rawDx, -rect[0], Math.max(-rect[0], size.w - rect[2]))
    let dy = Utils.clamp(rawDy, -rect[1], Math.max(-rect[1], size.h - rect[3]))
    let gridX = null
    let gridY = null
    let bestX = thr + 0.01
    let bestY = thr + 0.01
    const tryX = function(delta, guide) {
      if (Math.abs(delta) < bestX) {
        bestX = Math.abs(delta)
        dx = Utils.clamp(rawDx + delta, -rect[0], Math.max(-rect[0], size.w - rect[2]))
        gridX = guide
      }
    }
    const tryY = function(delta, guide) {
      if (Math.abs(delta) < bestY) {
        bestY = Math.abs(delta)
        dy = Utils.clamp(rawDy + delta, -rect[1], Math.max(-rect[1], size.h - rect[3]))
        gridY = guide
      }
    }
    const x0 = rect[0] + dx
    const x1 = rect[2] + dx
    const cx = (x0 + x1) / 2
    const y0 = rect[1] + dy
    const y1 = rect[3] + dy
    const cy = (y0 + y1) / 2
    tryX(-x0, 0)
    tryX(size.w - x1, size.w)
    tryX(size.w / 2 - cx, size.w / 2)
    tryY(-y0, 0)
    tryY(size.h - y1, size.h)
    tryY(size.h / 2 - cy, size.h / 2)
    // Snap element edges or center to the drawn 8-column / 12-row grid.
    for (let c = 1; c < 8; c++) {
      const gx = size.w * c / 8
      tryX(gx - x0, gx)
      tryX(gx - cx, gx)
      tryX(gx - x1, gx)
    }
    for (let r = 1; r < 12; r++) {
      const gy = size.h * r / 12
      tryY(gy - y0, gy)
      tryY(gy - cy, gy)
      tryY(gy - y1, gy)
    }
    const ov = win.pageOverlays[page]
    if (ov && win._isList(ov.annots)) {
      for (let i = 0; i < ov.annots.length; i++) {
        if (i === Number(d.index)) continue
        const a = ov.annots[i]
        if (!a || !win._isList(a.rect)) continue
        const r = win._annotRect(a)
        tryX(r[0] - x0, r[0])
        tryX(r[2] - x1, r[2])
        tryY(r[1] - y0, r[1])
        tryY(r[3] - y1, r[3])
      }
    }
    return { dx: dx, dy: dy, gridX: gridX, gridY: gridY }
  }

}
