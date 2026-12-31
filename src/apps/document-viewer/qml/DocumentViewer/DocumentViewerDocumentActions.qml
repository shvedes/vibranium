pragma ComponentBehavior: Bound

import QtQml
import DocumentViewer 1.0
import "DocumentViewerGeometry.js" as Geo
import "DocumentViewerUtils.js" as Utils

// Page operations, undo/redo, redaction application, search and
// outline navigation verbs for the Document Viewer. All authoritative
// state stays on the window holder (win); this component owns only actions.

QtObject {
  id: documentActions

  required property var win

  function rotatePageBy(delta) {
    if (!win.hasDoc) return false
    const res = vbDocumentViewer.rotatePage(win.currentPage, Number(delta) || 90)
    if (res?.ok === true) {
      win._resetSearchResults()
      win._markPageEdited(win.currentPage)
      win.refreshInfo(true)
      win._refreshAfterMutation(true)
      win.notify("Page rotated")
      return true
    }
    win.notifyError("Could not rotate page", String(res?.error ?? "Unknown error"))
    return false
  }

  function insertBlankPage() {
    if (!win.hasDoc) return false
    const at = Math.min(win.pageCount, win.currentPage + 1)
    const res = vbDocumentViewer.insertBlankPage(at)
    if (res?.ok === true) {
      win.pendingRedactions = ({})
      win._resetSearchResults()
      win._shiftEditedAfterInsert(at)
      win.currentPage = at
      win.refreshInfo(true)
      win._refreshAfterMutation(false)
      win._syncPageField()
      win._markPageEdited(at)
      win.notify("Blank page inserted")
      return true
    }
    win.notifyError("Could not insert page", String(res?.error ?? "Unknown error"))
    return false
  }

  function _askConfirm(title, message, confirmLabel, action, data) {
    win.dialogData = {
      title: String(title ?? "Confirm"),
      message: String(message ?? ""),
      confirmLabel: String(confirmLabel ?? "Confirm"),
      action: String(action ?? ""),
      data: data !== null && data !== undefined ? data : {}
    }
    win.activeDialog = "confirm"
  }

  function requestDeletePage(page) {
    if (!win.hasDoc || win.pageCount <= 1) return false
    const p = Utils.clamp(Number(page) || win.currentPage, 0, win.pageCount - 1)
    win._askConfirm("Delete page",
      "Delete page " + (p + 1) + "? This cannot be undone from the file unless you undo or discard the change.",
      "Delete page", "deletePage", { page: p })
    return true
  }

  function requestDiscardTab(tabId) {
    const id = Number(tabId) || Number(vbDocumentViewer.activeTabId) || 0
    if (id <= 0) return false
    const tabs = win._list(win.tabList)
    let dirty = id === Number(vbDocumentViewer.activeTabId) ? win.dirty === true : false
    for (let i = 0; i < tabs.length; i++) {
      if (tabs[i] && Number(tabs[i].id) === id) dirty = tabs[i].dirty === true
    }
    if (!dirty) return false
    win._askConfirm("Discard all changes",
      "Discard all changes in this tab? This removes every edit made since the document was opened or saved.",
      "Discard all changes", "discardTab", { tabId: id })
    return true
  }

  function confirmAccepted() {
    const data = win.dialogData
    const action = String(data.action ?? "")
    const payload = data.data ?? {}
    win.activeDialog = ""
    win.dialogData = {}
    if (action === "deletePage") {
      win.deletePageAt(Number(payload.page) || 0)
    } else if (action === "discardTab") {
      win.discardTabChanges(Number(payload.tabId) || 0)
    }
  }

  function deleteCurrentPage() {
    if (!win.hasDoc || win.pageCount <= 1) return false
    return win.requestDeletePage(win.currentPage)
  }

  function deletePageAt(page) {
    if (!win.hasDoc || win.pageCount <= 1) return false
    const p = Utils.clamp(Number(page) || 0, 0, win.pageCount - 1)
    const res = vbDocumentViewer.deletePage(p)
    if (res?.ok === true) {
      win.pendingRedactions = ({})
      win._resetSearchResults()
      win._shiftEditedAfterDelete(p)
      win.refreshInfo(false)
      win.currentPage = Math.min(win.currentPage, Math.max(0, win.pageCount - 1))
      win._refreshAfterMutation(false)
      win._syncPageField()
      win.notify("Page deleted")
      return true
    }
    win.notifyError("Could not delete page", String(res?.error ?? "Unknown error"))
    return false
  }

  function movePageBy(delta) {
    if (!win.hasDoc) return false
    const from = win.currentPage
    const to = from + (Number(delta) || 0)
    if (to < 0 || to >= win.pageCount || to === from) return false
    return win.movePageTo(from, to)
  }

  function movePageTo(from, to) {
    if (!win.editableDocument) return false
    const a = Math.round(Number(from))
    const b = Math.round(Number(to))
    if (!isFinite(a) || !isFinite(b) || a < 0 || b < 0 || a >= win.pageCount
        || b >= win.pageCount || a === b) return false
    const res = vbDocumentViewer.movePage(a, b)
    if (res?.ok === true) {
      win.pendingRedactions = ({})
      win._resetSearchResults()
      win._remapEditedAfterMove(a, b)
      win.currentPage = b
      win.refreshInfo(true)
      win._refreshAfterMutation(false)
      win._syncPageField()
      win.notify("Page " + (a + 1) + " moved to " + (b + 1))
      return true
    }
    win.notifyError("Could not move page", String(res?.error ?? "Unknown error"))
    return false
  }

  function applyRedactionsCurrent() { return win.applyRedactionsAll() }

  function applyRedactionsAll() {
    if (!win.hasDoc || !win.hasAnyRedactions) return false
    const pages = []
    const pending = win.pendingRedactions
    for (const key in pending) {
      const list = pending[key]
      if (win._isList(list) && list.length > 0) pages.push(Number(key))
    }
    const overlays = win.pageOverlays
    for (const key in overlays) {
      if (win.pageHasRedactions(Number(key)) && pages.indexOf(Number(key)) < 0)
        pages.push(Number(key))
    }
    const res = vbDocumentViewer.applyRedactionsAll()
    if (res?.ok === true) {
      win.pendingRedactions = ({})
      for (let i = 0; i < pages.length; i++) win._markPageEdited(pages[i])
      win._resetSearchResults()
      win.refreshInfo(false)
      win._refreshAfterMutation(false)
      win.notify("Redactions applied")
      return true
    }
    win.notifyError("Could not apply redactions", String(res?.error ?? "Unknown error"))
    return false
  }

  function undo() {
    if (!win.hasDoc) return false
    const res = vbDocumentViewer.undo()
    if (res?.ok !== true) {
      if (String(res?.error ?? "") !== "Nothing to undo")
        win.notifyError("Could not undo", String(res?.error ?? "Unknown error"))
      return false
    }
    win.pendingRedactions = ({})
    win.selection = null
    win._clearEditedPages()
    win._resetSearchResults()
    win.refreshInfo(false)
    win._refreshAfterMutation(false)
    return true
  }

  function redo() {
    if (!win.hasDoc) return false
    const res = vbDocumentViewer.redo()
    if (res?.ok !== true) {
      if (String(res?.error ?? "") !== "Nothing to redo")
        win.notifyError("Could not redo", String(res?.error ?? "Unknown error"))
      return false
    }
    win.pendingRedactions = ({})
    win.selection = null
    win._clearEditedPages()
    win._resetSearchResults()
    win.refreshInfo(false)
    win._refreshAfterMutation(false)
    return true
  }

  // --- search -----------------------------------------------------------------

  function _rebuildSearchIndex() {
    const idx = {}
    const list = win._list(win.searchMatches)
    for (let i = 0; i < list.length; i++) {
      const m = list[i]
      if (m === null || m === undefined) continue
      const page = Number(m.page) || 0
      const entries = idx[page] !== undefined ? idx[page] : []
      entries.push({ match: m, index: i })
      idx[page] = entries
    }
    win.searchByPage = idx
  }

  function _resetSearchResults() {
    win.searchTimer.stop()
    vbDocumentViewer.cancelSearch()
    win.searching = false
    win.activeSearchId = ""
    win.searchMatches = []
    win.searchByPage = ({})
    win.searchCount = 0
    win.searchTruncated = false
    win.activeMatch = -1
    win.searchRev++
  }

  function onSearchEdited(text) {
    win.searchQuery = String(text ?? "")
    if (win.searchQuery.trim() === "") {
      win._resetSearchResults()
      return
    }
    win.activeMatch = -1
    win.searchTimer.restart()
  }

  function onSearchAccepted(text) {
    win.searchQuery = String(text ?? "")
    win.searchTimer.stop()
    if (win.searchQuery.trim() === "") {
      win._resetSearchResults()
      return
    }
    win._runSearchNow()
  }

  function onSearchEscape() {
    win.searchQuery = ""
    win._resetSearchResults()
    if (win.content !== null && win.content !== undefined)
      win.content.forceActiveFocus()
  }

  function _runSearchNow() {
    if (!win.hasDoc) return
    const q = String(win.searchQuery ?? "").trim()
    if (q === "") {
      win._resetSearchResults()
      return
    }
    win.searching = true
    win.activeMatch = -1
    win.searchMatches = []
    win.searchByPage = ({})
    win.searchCount = 0
    win.searchTruncated = false
    win.activeSearchId = String(vbDocumentViewer.startSearch(q))
    if (win.activeSearchId === "") win.searching = false
    win.searchRev++
  }

  function _scrollToCanonicalRect(page, rect) {
    if (!win._isList(rect) || rect.length < 4) return
    const tops = win.pageTops
    if (!win._isList(tops) || page < 0 || page >= tops.length) return
    const size = win._overlaySize(page)
    const n = Geo.rectToDisplayNorm(rect, size.w, size.h, win.viewRotation)
    const dim = win._pageDisplaySize(page)
    const top = Number(tops[page]) || 0
    const centerX = ((n[0] + n[2]) / 2) * dim.w
    const centerY = ((n[1] + n[3]) / 2) * dim.h
    const maxY = Math.max(0, win.viewportFrame.contentHeight - win.viewportFrame.viewHeight)
    const nextTop = page + 1 < tops.length ? Number(tops[page + 1]) : Infinity
    const maxPageY = Math.min(maxY, Math.max(top, nextTop - 12))
    win.viewportFrame.contentY = Utils.clamp(top + centerY - win.viewportFrame.viewHeight / 2,
      Math.min(top, maxY), maxPageY)
    const cw = Math.max(win.viewportFrame.viewWidth, win.maxDispWidth + 48)
    const pageLeft = (cw - dim.w) / 2
    const maxX = Math.max(0, cw - win.viewportFrame.viewWidth)
    win.viewportFrame.contentX = Utils.clamp(pageLeft + centerX - win.viewportFrame.viewWidth / 2, 0, maxX)
  }

  function goToMatch(index) {
    const matches = win.searchMatches
    if (!win._isList(matches) || index < 0 || index >= matches.length) return
    win.activeMatch = index
    win.searchRev++
    const m = matches[index]
    const page = Utils.clamp(Number(m.page) || 0, 0, Math.max(0, win.pageCount - 1))
    win.goToPage(page)
    const rects = win._isList(m.rects) ? m.rects : []
    if (rects.length > 0) win._scrollToCanonicalRect(page, rects[0])
    win._updateVisiblePages()
  }

  function nextMatch() {
    const matches = win.searchMatches
    if (!win._isList(matches) || matches.length === 0) {
      if (String(win.searchQuery ?? "").trim() !== "") win._runSearchNow()
      return
    }
    win.goToMatch((win.activeMatch + 1) % matches.length)
  }

  function prevMatch() {
    const matches = win.searchMatches
    if (!win._isList(matches) || matches.length === 0) return
    const len = matches.length
    const next = win.activeMatch <= 0 ? len - 1 : win.activeMatch - 1
    win.goToMatch(next)
  }

  function openOutlineEntry(entry, index) {
    if (entry === null || entry === undefined) return
    if (index !== null && index !== undefined) {
      const i = Number(index)
      if (isFinite(i) && i >= 0) win.outlineActiveIndex = Math.floor(i)
    }
    const page = Number(entry.page)
    if (isFinite(page) && page >= 0 && page < win.pageCount) {
      win.goToPage(page)
      return
    }
    const uri = String(entry.uri ?? "")
    if (uri !== "") {
      const idx = Math.max(0, uri.lastIndexOf("#page="))
      if (idx >= 0 && uri.indexOf("#page=") >= 0) {
        const n = parseInt(uri.substring(uri.indexOf("#page=") + 6), 10)
        if (!isNaN(n)) win.goToPage(Math.max(0, n - 1))
      }
    }
  }

}
