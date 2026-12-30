pragma ComponentBehavior: Bound

import QtQml
import DocumentViewer 1.0
import "DocumentViewerUtils.js" as Utils

// Text-selection request queue, result application and markup
// conversions for the Document Viewer. All authoritative state stays
// on the window holder (win); this component owns only selection logic.

QtObject {
  id: selectionActions

  required property var win

  function _invalidateSelectionRequests() {
    win._selectionGeneration++
    win.selectionRequestId = ""
    win._selectionInFlight = false
    win._selectionQueued = null
    win._selectionMeta = null
    if (vbDocumentViewer !== null && vbDocumentViewer !== undefined)
      vbDocumentViewer.cancelSelection()
  }

  function _requestWordSelection(page, cx, cy, action, tool) {
    win._invalidateSelectionRequests()
    win._queueSelectionRequest({
      kind: "word",
      mode: action === "markup" ? "markupWord" : "select",
      tool: String(tool ?? ""),
      page: Number(page) || 0,
      x: Number(cx) || 0,
      y: Number(cy) || 0,
      generation: win._selectionGeneration
    })
  }

  function _queueSelectionRequest(request) {
    if (win._selectionInFlight) {
      win._selectionQueued = request
      return
    }
    win._selectionQueued = request
    win._pumpSelectionRequest()
  }

  function _pumpSelectionRequest() {
    if (win._selectionInFlight) return
    const req = win._selectionQueued
    if (req === null || req === undefined) return
    win._selectionQueued = null
    if (!win.hasDoc) return
    win._selectionInFlight = true
    win._selectionMeta = req
    let id = ""
    if (req.kind === "word") {
      id = String(vbDocumentViewer.requestWordSelection(Number(req.page) || 0,
        Number(req.x) || 0, Number(req.y) || 0))
    } else {
      id = String(vbDocumentViewer.requestTextSelection(Number(req.page) || 0,
        Number(req.ax) || 0, Number(req.ay) || 0,
        Number(req.bx) || 0, Number(req.by) || 0))
    }
    win.selectionRequestId = id
    if (id === "") {
      win._selectionInFlight = false
      win._selectionMeta = null
    }
  }

  function _handleSelectionFinished(requestId, result) {
    if (String(requestId) !== String(win.selectionRequestId)
        || !win._selectionInFlight)
      return
    const meta = win._selectionMeta
    win._selectionInFlight = false
    win._selectionMeta = null
    win.selectionRequestId = ""
    if (meta !== null && meta !== undefined
        && Number(meta.generation) === win._selectionGeneration)
      win._applySelectionResult(result, meta)
    win._pumpSelectionRequest()
  }

  function _applySelectionResult(res, meta) {
    const page = Number(meta.page) || 0
    const mode = String(meta.mode ?? "select")
    const ok = res !== null && res !== undefined && res.ok === true
    if (meta.kind === "word") {
      if (!ok) return
      const text = String(res.text ?? "")
      const rects = Utils.list(res.rects)
      const quads = Utils.list(res.quads)
      if (text.trim() === "" || rects.length === 0) return
      if (mode === "markupWord") {
        if (quads.length > 0)
          win._applyMarkupQuads(page, String(meta.tool ?? "highlight"), quads)
        return
      }
      const old = win.selection
      win.selectedAnnot = null
      win._pendingSelect = null
      win.selection = { page: page, text: text, quads: quads, rects: rects }
      win.bumpPageOverlay(page)
      if (old !== null && old !== undefined && Number(old.page) !== page)
        win.bumpPageOverlay(Number(old.page))
      if (win.copyOnSelect) win.copySelection()
      return
    }
    if (mode === "markupRelease") {
      win.bumpPageOverlay(page)
      const quads = ok ? Utils.list(res.quads) : []
      if (quads.length === 0) {
        win.notify("Select text to " + String(meta.tool ?? "highlight"))
        return
      }
      win._applyMarkupQuads(page, String(meta.tool ?? "highlight"), quads)
      return
    }
    if (!ok) return
    const text = String(res.text ?? "")
    const rects = Utils.list(res.rects)
    const quads = Utils.list(res.quads)
    const d = win.draft
    if (d !== null && d !== undefined && d.kind === "markup" && Number(d.page) === page) {
      win.draft = Object.assign({}, d, { quads: quads, rects: rects, text: text })
      win.bumpPageOverlay(page)
      return
    }
    const old = win.selection
    if (text.trim() === "" || rects.length === 0) {
      if (meta.final === true) win.selection = null
      win.bumpPageOverlay(page)
      if (old !== null && old !== undefined && Number(old.page) !== page)
        win.bumpPageOverlay(Number(old.page))
      return
    }
    win.selection = { page: page, text: text, quads: quads, rects: rects }
    win.bumpPageOverlay(page)
    if (old !== null && old !== undefined && Number(old.page) !== page)
      win.bumpPageOverlay(Number(old.page))
    if (meta.final === true && win.copyOnSelect) win.copySelection()
  }

  function _applyMarkupQuads(page, tool, quads) {
    const list = win._list(quads)
    if (list.length === 0) {
      win.notify("Select text to " + String(tool ?? "highlight"))
      return false
    }
    const opacity = tool === "highlight" ? 0.42 : 0.92
    const res = vbDocumentViewer.addMarkup(page, String(tool ?? "highlight"), list,
      String(win.markupColor), opacity)
    if (res?.ok === true) {
      win._noteRecentMarkup(page, list)
      const sel = win.selection
      win.selection = null
      if (res.unchanged === true) {
        win.bumpPageOverlay(page)
        if (sel !== null && sel !== undefined && Number(sel.page) !== page)
          win.bumpPageOverlay(Number(sel.page))
        return true
      }
      win._markPageEdited(page)
      win._refreshAfterPageMutation(page)
      return true
    }
    win.notifyError("Could not add annotation", String(res?.error ?? "Unknown error"))
    return false
  }

  function _flushSelectionPreview(final) {
    const pending = win._selectionPending
    if (pending === null || pending === undefined) return
    win._selectionPending = null
    if (!win.hasDoc) return
    const page = Number(pending.page) || 0
    win._queueSelectionRequest({
      kind: "range",
      mode: "select",
      page: page,
      ax: Number(pending.ax) || 0,
      ay: Number(pending.ay) || 0,
      bx: Number(pending.bx) || 0,
      by: Number(pending.by) || 0,
      final: final === true,
      generation: win._selectionGeneration
    })
  }

  function clearSelection() {
    const old = win.selection
    win._invalidateSelectionRequests()
    win.selection = null
    win._selectionPending = null
    win.selectionTimer.stop()
    if (old !== null && old !== undefined)
      win.bumpPageOverlay(Number(old.page))
    else
      win.bumpPageOverlay(win.currentPage)
  }

  function copySelection() {
    if (!win.hasSelectionText) return
    vbDocumentViewer.copyText(String(win.selection.text))
    win.notify("Copied " + String(win.selection.text).length + " characters")
  }

  function highlightSelection() {
    if (!win.hasSelectionText || win.selection === null) return
    const quads = win._list(win.selection.quads)
    if (quads.length === 0) return
    const page = Number(win.selection.page) || win.currentPage
    const res = vbDocumentViewer.addMarkup(page, "highlight", quads, String(win.markupColor), 0.42)
    if (res?.ok === true) {
      const sel = win.selection
      win.selection = null
      if (res.unchanged === true) {
        win.bumpPageOverlay(page)
        if (sel !== null && sel !== undefined && Number(sel.page) !== page)
          win.bumpPageOverlay(Number(sel.page))
      } else {
        win._markPageEdited(page)
        win._refreshAfterPageMutation(page)
      }
    } else {
      win.notifyError("Could not highlight", String(res?.error ?? "Unknown error"))
    }
  }

}
