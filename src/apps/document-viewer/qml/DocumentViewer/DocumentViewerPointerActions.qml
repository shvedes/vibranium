pragma ComponentBehavior: Bound

import QtQml
import DocumentViewer 1.0
import "DocumentViewerUtils.js" as Utils

// Pointer interaction handlers and tool activation for the Document
// Viewer. All authoritative state stays on the window holder (win);
// this component owns only pointer/tool action logic.

QtObject {
  id: pointerActions

  required property var win

  function pageRightClicked(page, x, y, sx, sy) {
    win.hoverNote = null
    win._setHoverLink(-1, null)
    if (!win.hasDoc || win.activeDialog !== "" || win.menuOpen
        || win.externalPickerOpen) return
    const p = win._toCanonical(page, x, y)
    const ah = win._annotHit(page, p[0], p[1])
    if (ah !== null) {
      win.selectedAnnot = { page: page, index: ah.index, annot: ah.annot }
      win.bumpPageOverlay(page)
      win._openContextMenu(sx, sy, win._annotMenuEntries(page, ah.index, ah.annot))
      return
    }
    const link = win._linkHit(page, p[0], p[1])
    if (link !== null && String(link.uri ?? "") !== "") {
      win._openContextMenu(sx, sy, win._linkMenuEntries(link))
      return
    }
    if (win.hasSelectionText) {
      win._openContextMenu(sx, sy, win._selectionMenuEntries())
      return
    }
    if (page >= 0 && page < win.pageCount) {
      if (win.currentPage !== page) {
        win.currentPage = page
        win._syncPageField()
        win.bumpPageOverlay(page)
      }
      win._openContextMenu(sx, sy, win._pageMenuEntries(page))
    } else if (win.contextMenuOpen) {
      win.closeContextMenus()
    }
  }

  function pageHovered(page, x, y, sx, sy) {
    if (!win.hasDoc || win.modalOpen || win.draft !== null) {
      if (win.hoverNote !== null) {
        win.hoverNote = null
        win.bumpPageOverlay(page)
      }
      win._setHoverLink(-1, null)
      return
    }
    const p = win._toCanonical(page, x, y)
    const link = win.tool === "select" ? win._linkHit(page, p[0], p[1]) : null
    win._setHoverLink(page, link, sx, sy)
    const ah = win._annotHit(page, p[0], p[1])
    if (ah !== null && String(ah.annot.type ?? "") === "note") {
      const text = String(ah.annot.text ?? "").trim()
      if (text !== "") {
        const cur = win.hoverNote
        if (cur !== null && cur !== undefined && cur.text === text
            && Number(cur.x) === Number(sx) && Number(cur.y) === Number(sy))
          return
        win.hoverNote = { text: text, x: Number(sx) || 0, y: Number(sy) || 0 }
        win.bumpPageOverlay(page)
        return
      }
    }
    if (win.hoverNote !== null) {
      win.hoverNote = null
      win.bumpPageOverlay(page)
    }
  }

  function pageHoverExited() {
    if (win.hoverNote !== null) {
      win.hoverNote = null
      win.bumpPageOverlay(win.currentPage)
    }
    win._setHoverLink(-1, null)
  }

  function _followLink(link) {
    if (link === null || link === undefined) return
    const targetPage = Number(link.page)
    if (isFinite(targetPage) && targetPage >= 0 && targetPage < win.pageCount) {
      win.goToPage(targetPage)
      return
    }
    const uri = String(link.uri ?? "")
    if (uri === "") return
    if (uri.charAt(0) === "#") {
      const at = uri.indexOf("page=")
      if (at >= 0) {
        const n = parseInt(uri.substring(at + 5), 10)
        if (!isNaN(n)) {
          win.goToPage(Math.max(0, n - 1))
          return
        }
      }
      return
    }
    Qt.openUrlExternally(uri)
  }

  function setTool(id) {
    win._applyTool(id, false)
  }

  function _applyTool(id, keepSelection) {
    const next = String(id ?? "select")
    let valid = false
    for (let i = 0; i < win.tools.length; i++) {
      if (win.tools[i].id === next) { valid = true; break }
    }
    if (!valid) return
    if (next === "signature" && win.hasDoc && !win.editableDocument) return
    const keep = keepSelection === true
    const discard = next !== "redact" && win._hasPendingRedactions()
    if (win._resizeLive) win._cancelLiveResize()
    if (win._moveLive) win._cancelLiveMove()
    if (!keep) win._pendingSelect = null
    win.tool = next
    win.draft = null
    win.drag = null
    win._selectionPending = null
    win.selectionTimer.stop()
    win._invalidateSelectionRequests()
    win.spaceHeld = false
    if (!keep) {
      win.selectedAnnot = null
      win.selection = null
    }
    win.hoverLink = null
    win.hoverLinkPage = -1
    if (discard) win.discardPendingRedactions()
    win.overlayRev++
    if (win.content !== null && win.content !== undefined)
      win.content.forceActiveFocus()
  }

  function pagePressed(page, x, y) {
    if (!win.hasDoc || win.modalOpen || win.spaceHeld || win.tool === "hand") return
    if (win.metadata?.isPdf === false && win.tool !== "select") {
      win.notify("This document format is view-only")
      return
    }
    if (win.hoverNote !== null) win.hoverNote = null
    const p = win._toCanonical(page, x, y)
    const cx = p[0]
    const cy = p[1]
    const tool = win.tool
    if (tool !== "select" && win.selectedAnnot !== null) {
      const selPage = Number(win.selectedAnnot.page)
      win.selectedAnnot = null
      win._pendingSelect = null
      win.bumpPageOverlay(selPage)
    }

    if (tool === "select") {
      const handle = win._resizeHandleAt(page, cx, cy)
      if (handle !== "") {
        const sa = win.selectedAnnot
        const rect0 = win._annotRect(sa.annot)
        const d0 = { kind: "resizeAnnot", page: page, index: Number(sa.index) || 0,
          annot: sa.annot, rect0: rect0, handle: handle, proportional: handle.length === 2 }
        win._resizeLive = false
        win.draft = Object.assign(d0, { rect: win._resizeRectFor(d0, cx, cy),
          bx: cx, by: cy, live: false })
        win.bumpPageOverlay(page)
        return
      }
      const wh = win._widgetHit(page, cx, cy)
      if (wh !== null) {
        win.activateWidget(page, wh.index)
        return
      }
      const ah = win._annotHit(page, cx, cy)
      if (ah !== null) {
        win._pendingSelect = null
        win.selectedAnnot = { page: page, index: ah.index, annot: ah.annot }
        const r = win._annotRect(ah.annot)
        const x0 = r[0], y0 = r[1], x1 = r[2], y1 = r[3]
        win._moveLive = false
        win.draft = { kind: "moveAnnot", page: page, index: ah.index,
          startX: cx, startY: cy, dx: 0, dy: 0,
          toPage: page, toX: cx, toY: cy,
          grabX: cx - x0, grabY: cy - y0,
          ghostW: Math.max(1, x1 - x0), ghostH: Math.max(1, y1 - y0),
          originAnnot: ah.annot, liveMove: false, liveDx: 0, liveDy: 0,
          gridX: null, gridY: null }
        const oldSel = win.selection
        win.selection = null
        win._invalidateSelectionRequests()
        win.bumpPageOverlay(page)
        if (oldSel !== null && oldSel !== undefined && Number(oldSel.page) !== page)
          win.bumpPageOverlay(Number(oldSel.page))
        return
      }
      win.selectedAnnot = null
      win._pendingSelect = null
      const oldSel = win.selection
      win.selection = null
      win._selectionPending = null
      win._invalidateSelectionRequests()
      win._pendingLink = win._linkHit(page, cx, cy)
      win.draft = { kind: "select", page: page, ax: cx, ay: cy, bx: cx, by: cy }
      win.bumpPageOverlay(page)
      if (oldSel !== null && oldSel !== undefined && Number(oldSel.page) !== page)
        win.bumpPageOverlay(Number(oldSel.page))
      return
    }

    // Tools that stay active after applying should select an existing
    // element instead of creating another one on top of it.
    if (tool === "highlight" || tool === "underline" || tool === "strikeout"
        || tool === "squiggly" || tool === "ink" || tool === "text"
        || tool === "note" || tool === "redact") {
      const markupTool = tool === "highlight" || tool === "underline"
        || tool === "strikeout" || tool === "squiggly"
      const existing = markupTool && win._recentMarkupAt(page, cx, cy)
        ? null : win._annotHit(page, cx, cy)
      if (existing !== null) {
        win.selectedAnnot = { page: page, index: existing.index, annot: existing.annot }
        win._applyTool("select", true)
        win.bumpPageOverlay(page)
        return
      }
    }

    if (tool === "eraser") {
      const ah = win._annotHit(page, cx, cy)
      if (ah !== null) {
        win.selectedAnnot = { page: page, index: ah.index, annot: ah.annot }
        win.deleteSelectedAnnot()
      }
      return
    }

    if (tool === "highlight" || tool === "underline" || tool === "strikeout" || tool === "squiggly") {
      win._selectionPending = null
      win.selectionTimer.stop()
      win._invalidateSelectionRequests()
      win.draft = { kind: "markup", page: page, tool: tool, ax: cx, ay: cy, bx: cx, by: cy,
        quads: [], rects: [], text: "" }
      win.bumpPageOverlay(page)
      return
    }

    if (tool === "ink") {
      win.draft = { kind: "ink", page: page, points: [[cx, cy]] }
      win.bumpPageOverlay(page)
      return
    }

    if (tool === "shape") {
      win.draft = { kind: "shape", page: page, ax: cx, ay: cy, bx: cx, by: cy,
        shapeType: win.shapeType }
      win.bumpPageOverlay(page)
      return
    }

    if (tool === "redact") {
      win.draft = { kind: "redact", page: page, ax: cx, ay: cy, bx: cx, by: cy }
      win.bumpPageOverlay(page)
      return
    }

    if (tool === "text") {
      win.draft = { kind: "textBox", page: page, ax: cx, ay: cy, bx: cx, by: cy }
      win.bumpPageOverlay(page)
      return
    }

    if (tool === "note") {
      win.dialogData = { page: page, x: cx, y: cy }
      win.dlgText = ""
      win.dlgAuthor = win.defaultNoteAuthor
      win.dlgColor = win.noteColor
      win.activeDialog = "note"
      return
    }

    if (tool === "signature") {
      if (!win.hasSignature) {
        win._sigPlace = { page: page, x: cx, y: cy }
        win.pendingSignatureWidget = null
        win.openSignatureDialog(false, true)
      } else {
        win._placeSignature(page, cx, cy)
      }
      return
    }

    if (tool === "image") {
      if (String(win.stampImagePath) === "") {
        win.openImagePicker()
        return
      }
      win._pasteImageAt(page, cx, cy, String(win.stampImagePath))
    }
  }

  function pageMoved(page, x, y) {
    if (!win.hasDoc || win.draft === null || win.draft === undefined) return
    if (Number(win.draft.page) !== page) return
    const p = win._toCanonical(page, x, y)
    const cx = p[0]
    const cy = p[1]
    const d = win.draft
    if (d.kind === "ink") {
      const pts = win._isList(d.points) ? d.points : []
      const last = pts.length > 0 ? pts[pts.length - 1] : null
      const minDist = 1.1 / Math.max(0.2, win.zoom)
      if (last !== null && Math.hypot(cx - last[0], cy - last[1]) < minDist) return
      const next = pts.slice()
      next.push([cx, cy])
      win.draft = Object.assign({}, d, { points: next })
      win.bumpPageOverlay(page)
      return
    }
    if (d.kind === "resizeAnnot") {
      const rect = win._resizeRectFor(d, cx, cy)
      let live = d.live === true
      if (!live) {
        const changed = win._isList(d.rect)
          && (Math.abs(rect[0] - d.rect[0]) > 0.01
            || Math.abs(rect[1] - d.rect[1]) > 0.01
            || Math.abs(rect[2] - d.rect[2]) > 0.01
            || Math.abs(rect[3] - d.rect[3]) > 0.01)
        if (changed) {
          const begun = vbDocumentViewer.beginResizeAnnotation(page, Number(d.index) || 0)
          if (begun?.ok === true) {
            live = true
            win._resizeLive = true
          }
        }
      }
      win.draft = Object.assign({}, d, { rect: rect, bx: cx, by: cy,
        live: live, liveRect: d.liveRect !== undefined ? d.liveRect : null })
      if (live && !win._liveRenderPending)
        win._applyLiveResizeStep(page)
      win.bumpPageOverlay(page)
      return
    }
    if (d.kind === "moveAnnot") {
      const drop = win._dropTargetAt(page, x, y)
      const same = drop.page === page
      const appliedX = Number(d.liveDx) || 0
      const appliedY = Number(d.liveDy) || 0
      let ddx = appliedX
      let ddy = appliedY
      let gridX = null
      let gridY = null
      let live = d.liveMove === true
      if (same) {
        const snap = win._moveSnap(page, d, drop.x - d.startX, drop.y - d.startY)
        ddx = snap.dx
        ddy = snap.dy
        gridX = snap.gridX
        gridY = snap.gridY
        const incX = ddx - appliedX
        const incY = ddy - appliedY
        if (Math.abs(incX) > 0.001 || Math.abs(incY) > 0.001) {
          if (!live) {
            const begun = vbDocumentViewer.beginMoveAnnotation(page, Number(d.index) || 0)
            if (begun?.ok === true) {
              live = true
              win._moveLive = true
            }
          }
        }
      }
      const oldToPage = Number(d.toPage)
      win.draft = Object.assign({}, d, {
        toPage: drop.page, toX: drop.x, toY: drop.y,
        dx: ddx, dy: ddy, gridX: gridX, gridY: gridY,
        liveMove: live, liveDx: appliedX, liveDy: appliedY
      })
      if (same && live && !win._liveRenderPending)
        win._applyLiveMoveStep(page)
      win.bumpPageOverlay(page)
      win.bumpPageOverlay(drop.page)
      if (isFinite(oldToPage) && oldToPage !== Number(drop.page))
        win.bumpPageOverlay(oldToPage)
      return
    }
    if (d.kind === "select" || d.kind === "markup" || d.kind === "shape"
        || d.kind === "redact" || d.kind === "textBox") {
      win.draft = Object.assign({}, d, { bx: cx, by: cy })
      if (d.kind === "select" || d.kind === "markup") {
        win._selectionPending = { page: page, ax: d.ax, ay: d.ay, bx: cx, by: cy }
        if (!win.selectionTimer.running) win.selectionTimer.start()
      }
      win.bumpPageOverlay(page)
    }
  }

  function pageReleased(page, x, y) {
    if (!win.hasDoc || win.draft === null || win.draft === undefined) return
    const d = win.draft
    if (Number(d.page) !== page) return
    const p = win._toCanonical(page, x, y)
    const cx = p[0]
    const cy = p[1]
    const dx = cx - (d.ax !== undefined ? d.ax : cx)
    const dy = cy - (d.ay !== undefined ? d.ay : cy)
    const dragLen = Math.hypot(dx, dy)

    if (d.kind === "select") {
      const clickThreshold = 2 / Math.max(0.2, win.zoom)
      const link = win._pendingLink
      win._pendingLink = null
      win.selectionTimer.stop()
      win._selectionPending = null
      win.draft = null
      if (dragLen < clickThreshold) {
        // A plain click must not select the character under the cursor;
        // word selection stays on double-click and range selection on drag.
        const oldSel = win.selection
        win._invalidateSelectionRequests()
        win.selection = null
        win.bumpPageOverlay(page)
        if (oldSel !== null && oldSel !== undefined && Number(oldSel.page) !== page)
          win.bumpPageOverlay(Number(oldSel.page))
        if (link !== null && link !== undefined)
          win._followLink(link)
        return
      }
      win._selectionPending = { page: page, ax: d.ax, ay: d.ay, bx: cx, by: cy }
      win._flushSelectionPreview(true)
      win.bumpPageOverlay(page)
      return
    }

    if (d.kind === "resizeAnnot") {
      const rect = win._isList(d.rect) ? d.rect : win._resizeRectFor(d, cx, cy)
      if (d.live === true || win._resizeLive) {
        win._resizeLive = false
        win._liveRenderPending = false
        win.draft = null
        win.bumpPageOverlay(page)
        if (d.live === true) {
          const applied = d.liveRect
          let same = win._isList(applied) && applied.length >= 4
          if (same) {
            for (let i = 0; i < 4; i++) {
              if (Math.abs(Number(rect[i]) - Number(applied[i])) > 0.001) {
                same = false
                break
              }
            }
          }
          if (!same) {
            const proportional = win._annotAspectLocked(d.annot) || d.proportional === true
            vbDocumentViewer.resizeAnnotationLive(page, Number(d.index) || 0,
              rect[0], rect[1], rect[2], rect[3], proportional)
          }
        }
        const ended = vbDocumentViewer.endResizeAnnotation()
        if (ended?.ok === true) {
          const sa = win.selectedAnnot
          if (sa !== null && sa !== undefined && Number(sa.page) === page)
            win.selectedAnnot = { page: page, index: Number(sa.index) || 0,
              annot: Object.assign({}, sa.annot ?? {}, { rect: rect }) }
          win._markPageEdited(page)
          win._refreshAfterPageMutation(page, true)
        } else {
          win.notifyError("Could not resize annotation",
            String(ended?.error ?? "Unknown error"))
        }
        return
      }
      const sa = win.selectedAnnot
      if (sa !== null && sa !== undefined && Number(sa.page) === page)
        win.selectedAnnot = { page: page, index: Number(sa.index) || 0,
          annot: Object.assign({}, sa.annot ?? {}, { rect: rect }) }
      win.draft = null
      win.bumpPageOverlay(page)
      const proportional = win._annotAspectLocked(d.annot) || d.proportional === true
      const res = vbDocumentViewer.resizeAnnotation(page, Number(d.index) || 0,
        rect[0], rect[1], rect[2], rect[3], proportional)
      if (res?.ok === true) {
        win._markPageEdited(page)
        win._refreshAfterPageMutation(page, true)
      } else {
        win.notifyError("Could not resize annotation", String(res?.error ?? "Unknown error"))
      }
      return
    }

    if (d.kind === "moveAnnot") {
      win.draft = null
      const drop = win._dropTargetAt(page, x, y)
      const index = Number(d.index) || 0
      if (drop.page !== page) {
        if (win._moveLive || d.liveMove === true) {
          win._moveLive = false
          win._liveRenderPending = false
          vbDocumentViewer.cancelMoveAnnotation()
        }
        win.bumpPageOverlay(page)
        win.bumpPageOverlay(drop.page)
        const size = win._overlaySize(drop.page)
        const nx = Utils.clamp(drop.x - Number(d.grabX || 0), 0,
          Math.max(0, size.w - Number(d.ghostW || 0)))
        const ny = Utils.clamp(drop.y - Number(d.grabY || 0), 0,
          Math.max(0, size.h - Number(d.ghostH || 0)))
        const res = vbDocumentViewer.moveAnnotationToPage(page, index, drop.page, nx, ny)
        if (res?.ok === true) {
          win._pendingSelect = { page: drop.page, index: index }
          win._markPageEdited(page)
          win._markPageEdited(drop.page)
          win._refreshAfterPageMutation([page, drop.page])
          win.notify("Moved to page " + (drop.page + 1))
        } else {
          win.notifyError("Could not move annotation", String(res?.error ?? "Unknown error"))
        }
        return
      }
      const mdx = Number(d.dx) || 0
      const mdy = Number(d.dy) || 0
      const minDist = 0.5 / Math.max(0.2, win.zoom)
      if (d.liveMove === true || win._moveLive) {
        win._moveLive = false
        win._liveRenderPending = false
        win.bumpPageOverlay(page)
        if (Math.hypot(mdx, mdy) < minDist) {
          const cancelled = vbDocumentViewer.cancelMoveAnnotation()
          if (cancelled?.ok === true) {
            win._refreshAfterPageMutation(page, true)
            win.ensurePageRender(page)
          }
          return
        }
        const incX = mdx - (Number(d.liveDx) || 0)
        const incY = mdy - (Number(d.liveDy) || 0)
        if (Math.abs(incX) > 0.001 || Math.abs(incY) > 0.001)
          vbDocumentViewer.moveAnnotationLive(page, index, incX, incY)
        const ended = vbDocumentViewer.endMoveAnnotation()
        if (ended?.ok === true) {
          const sa = win.selectedAnnot
          if (sa !== null && sa !== undefined && Number(sa.page) === page) {
            const r0 = win._annotRect(d.originAnnot)
            const nr = [r0[0] + mdx, r0[1] + mdy, r0[2] + mdx, r0[3] + mdy]
            win.selectedAnnot = { page: page, index: index,
              annot: Object.assign({}, sa.annot ?? d.originAnnot ?? {}, { rect: nr }) }
          }
          win._markPageEdited(page)
          win._refreshAfterPageMutation(page, true)
        } else {
          win.notifyError("Could not move annotation", String(ended?.error ?? "Unknown error"))
        }
        return
      }
      if (Math.hypot(mdx, mdy) < minDist) {
        win.bumpPageOverlay(page)
        return
      }
      const res = vbDocumentViewer.moveAnnotation(page, index, mdx, mdy)
      if (res?.ok === true) {
        const sa = win.selectedAnnot
        if (sa !== null && sa !== undefined && Number(sa.page) === page) {
          const r0 = win._annotRect(d.originAnnot)
          const nr = [r0[0] + mdx, r0[1] + mdy, r0[2] + mdx, r0[3] + mdy]
          win.selectedAnnot = { page: page, index: index,
            annot: Object.assign({}, sa.annot ?? d.originAnnot ?? {}, { rect: nr }) }
        }
        win._markPageEdited(page)
        win._refreshAfterPageMutation(page, true)
      } else {
        win.bumpPageOverlay(page)
        win.notifyError("Could not move annotation", String(res?.error ?? "Unknown error"))
      }
      return
    }

    if (d.kind === "markup") {
      win.selectionTimer.stop()
      win._selectionPending = null
      win.draft = null
      const minDist = 2 / Math.max(0.2, win.zoom)
      if (dragLen < minDist) {
        // Plain clicks do not highlight a word; drag a range or double-click
        // a word to apply markup.
        const oldSel = win.selection
        win._invalidateSelectionRequests()
        win.selection = null
        win.bumpPageOverlay(page)
        if (oldSel !== null && oldSel !== undefined && Number(oldSel.page) !== page)
          win.bumpPageOverlay(Number(oldSel.page))
        return
      }
      win._invalidateSelectionRequests()
      win.bumpPageOverlay(page)
      win._queueSelectionRequest({
        kind: "range",
        mode: "markupRelease",
        tool: d.tool,
        page: page,
        ax: d.ax,
        ay: d.ay,
        bx: cx,
        by: cy,
        final: true,
        generation: win._selectionGeneration
      })
      return
    }

    if (d.kind === "ink") {
      win.draft = null
      const pts = win._isList(d.points) ? d.points.slice() : []
      if (pts.length > 0) {
        const last = pts[pts.length - 1]
        if (Math.hypot(cx - last[0], cy - last[1]) > 0.01) pts.push([cx, cy])
      }
      win.bumpPageOverlay(page)
      if (pts.length < 2) return
      const width = Math.max(0.4, Number(win.inkWidth) / Math.max(0.2, win.zoom))
      const res = vbDocumentViewer.addInk(page, [pts], String(win.drawingColor), width, 0.95)
      if (res?.ok === true) {
        win._markPageEdited(page)
        win._refreshAfterPageMutation(page)
      } else {
        win.notifyError("Could not draw", String(res?.error ?? "Unknown error"))
      }
      return
    }

    if (d.kind === "shape") {
      win.draft = null
      const type = String(d.shapeType ?? win.shapeType)
      const minDist = 2 / Math.max(0.2, win.zoom)
      win.bumpPageOverlay(page)
      if (type !== "line" && type !== "arrow" && (Math.abs(dx) < minDist || Math.abs(dy) < minDist))
        return
      if (dragLen < minDist) return
      const width = Math.max(0.4, Number(win.inkWidth) / Math.max(0.2, win.zoom))
      const res = vbDocumentViewer.addShape(page, type, d.ax, d.ay, cx, cy,
        String(win.drawingColor), width, 1.0, win.shapeFill === true)
      if (res?.ok === true) {
        if (win.tool !== "select") win._applyTool("select", true)
        win._markPageEdited(page)
        win._refreshAfterPageMutation(page)
      } else {
        win.notifyError("Could not draw shape", String(res?.error ?? "Unknown error"))
      }
      return
    }

    if (d.kind === "redact") {
      win.draft = null
      const minDist = 2 / Math.max(0.2, win.zoom)
      win.bumpPageOverlay(page)
      if (Math.abs(dx) < minDist || Math.abs(dy) < minDist) return
      const x0 = Math.min(d.ax, cx)
      const y0 = Math.min(d.ay, cy)
      const x1 = Math.max(d.ax, cx)
      const y1 = Math.max(d.ay, cy)
      const res = vbDocumentViewer.addRedaction(page, x0, y0, x1, y1)
      if (res?.ok === true) {
        const next = Object.assign({}, win.pendingRedactions)
        const list = win._isList(next[page]) ? next[page].slice() : []
        list.push([x0, y0, x1, y1])
        next[page] = list
        win.pendingRedactions = next
        win._markPageEdited(page)
        win._refreshAfterPageMutation(page)
        win.notify("Redaction marked — choose Apply redactions to remove the content")
      } else {
        win.notifyError("Could not mark redaction", String(res?.error ?? "Unknown error"))
      }
      return
    }

    if (d.kind === "textBox") {
      win.draft = null
      win.bumpPageOverlay(page)
      const minDist = 3 / Math.max(0.2, win.zoom)
      let data = { page: page, x: d.ax, y: d.ay }
      let dragFontSize = win.fontSize > 0 ? win.fontSize : 16
      if (Math.hypot(cx - d.ax, cy - d.ay) >= minDist) {
        const w = Math.abs(cx - d.ax)
        const h = Math.abs(cy - d.ay)
        if (w >= 12 && h >= 10) {
          data = {
            page: page,
            x: Math.min(d.ax, cx), y: Math.min(d.ay, cy),
            w: Math.max(20, w), h: Math.max(16, h)
          }
          dragFontSize = Utils.clamp(Math.round(data.h / 1.9), 6, 144)
        }
      }
      win.dialogData = data
      win.dlgText = ""
      win.dlgFontSize = dragFontSize
      win.dlgColor = win.textColor
      win.activeDialog = "text"
      return
    }

    win.draft = null
    win.bumpPageOverlay(page)
  }

  function pageCanceled() {
    const affected = []
    if (win.draft !== null && win.draft !== undefined) {
      const dp = Number(win.draft.page)
      if (isFinite(dp)) affected.push(dp)
      const tp = Number(win.draft.toPage)
      if (isFinite(tp) && tp !== dp) affected.push(tp)
    }
    if (win.hoverLinkPage >= 0) affected.push(Number(win.hoverLinkPage))
    if (win._resizeLive) win._cancelLiveResize()
    if (win._moveLive) win._cancelLiveMove()
    win._invalidateSelectionRequests()
    win.draft = null
    win.drag = null
    win._pendingLink = null
    win._selectionPending = null
    win.selectionTimer.stop()
    win.hoverLink = null
    win.hoverLinkPage = -1
    win.bumpPageOverlays(affected)
  }

  function pageDoubleClicked(page, x, y) {
    if (!win.hasDoc || win.modalOpen) return
    const p = win._toCanonical(page, x, y)
    const wh = win._widgetHit(page, p[0], p[1])
    if (wh !== null) {
      win.activateWidget(page, wh.index)
      return
    }
    const tool = win.tool
    const markupTool = tool === "highlight" || tool === "underline"
      || tool === "strikeout" || tool === "squiggly"
    if (!(markupTool && win._recentMarkupAt(page, p[0], p[1]))) {
      const ah = win._annotHit(page, p[0], p[1])
      if (ah !== null) {
        win.openEditAnnot(page, ah.index, ah.annot)
        return
      }
    }
    if (tool === "select") {
      win.draft = null
      win._selectionPending = null
      win.selectionTimer.stop()
      win.bumpPageOverlay(page)
      win._requestWordSelection(page, p[0], p[1], "select", "")
      return
    }
    if (tool === "highlight" || tool === "underline" || tool === "strikeout"
        || tool === "squiggly") {
      win.draft = null
      win._selectionPending = null
      win.selectionTimer.stop()
      win.bumpPageOverlay(page)
      win._requestWordSelection(page, p[0], p[1], "markup", tool)
      return
    }
  }

}
