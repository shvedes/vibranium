pragma ComponentBehavior: Bound

import QtQml
import DocumentViewer 1.0
import "DocumentViewerGeometry.js" as Geo
import "DocumentViewerUtils.js" as Utils

// Document open/close, tab activation, startup restore, document state
// application, edited page bookkeeping and document info refresh for the
// Document Viewer. All authoritative state stays on the window holder (win);
// this component owns only lifecycle and state-transition actions.

QtObject {
  id: documentLifecycle

  required property var win

  function _computeMaxDims() {
    let mw = 0
    let mh = 0
    for (let i = 0; i < win.pageCount; i++) {
      const ps = win.pageSizes[i] || { width: 595, height: 842 }
      const d = Geo.rotatedDims(Number(ps.width) || 595, Number(ps.height) || 842,
        win.viewRotation)
      if (d[0] > mw) mw = d[0]
      if (d[1] > mh) mh = d[1]
    }
    win.maxPageW = mw > 0 ? mw : 612
    win.maxPageH = mh > 0 ? mh : 792
  }

  function acceptPendingRequest() {
    const first = !win._presented
    win._presented = true
    if (!first) return
    const request = win.controller !== null && win.controller !== undefined
      ? win.controller.takeRequest() : null
    if (request !== null && request !== undefined && request.kind === "open")
      win._doOpen(String(request.path ?? ""), "", null)
    else if (request !== null && request !== undefined && request.kind === "new")
      win._doNew()
    else {
      // Preferences arrive asynchronously from ShellState. Startup restore
      // needs restoreLastDocument and pinnedFiles, so wait for them instead of
      // reading the defaults and showing the home page.
      win._startupRestorePending = true
      win._maybeRunStartupRestore()
    }
  }

  function _maybeRunStartupRestore() {
    if (!win._startupRestorePending || !win._prefsLoaded) return
    win._startupRestorePending = false
    if (!win._openStartupPinned())
      win.restoreStartupSession()
  }

  function _openStartupPinned() {
    const pins = win._list(win.pinnedFiles)
    for (let i = 0; i < pins.length; i++) {
      const p = String(pins[i] ?? "")
      if (p === "" || vbDocumentViewer.fileExists(p) !== true) continue
      if (win._doOpen(p, "", null)) return true
      if (win.activeDialog === "password") return true
    }
    return false
  }

  function restoreStartupSession() {
    const res = vbDocumentViewer.restoreSession(vbDocumentViewer.sessionPath)
    if (!res) return false
    const view = res.view !== null && res.view !== undefined && typeof res.view === "object"
      ? res.view : null
    if (String(res.error ?? "") !== "") {
      const original = String(res.path ?? "")
      if (original !== "") {
        const opened = win._doOpen(original, "", view)
        win.notifyError("Could not recover unsaved changes",
          String(res.error) + " The saved file was opened without them.")
        return opened
      }
      win.notifyError("Could not recover session", String(res.error))
      return false
    }
    if (res.exists !== true) return false
    if (win.restoreLastDocument !== true && res.restored !== true
        && res.clean !== false) return false
    if (res.restored === true) {
      const info = vbDocumentViewer.documentInfo()
      if (info && info.ok === true) {
        const tabId = Number(res.tabId) || Number(vbDocumentViewer.activeTabId) || 0
        if (view !== null && tabId > 0) {
          const next = Object.assign({}, win._tabViews)
          next[tabId] = view
          win._tabViews = next
        }
        win._applyOpenedState(info, view)
        win.notify("Recovered unsaved changes")
        return true
      }
      return false
    }
    if (res.clean === false) {
      const original = String(res.path ?? "")
      if (original !== "") {
        const opened = win._doOpen(original, "", view)
        win.notifyError("Could not recover unsaved changes",
          "The recovery snapshot could not be restored. The saved file was opened without unsaved changes.")
        return opened
      }
      win.notifyError("Could not recover session", "The recovery snapshot could not be restored.")
      return false
    }
    if (String(res.path ?? "") !== "")
      return win._doOpen(String(res.path), "", view)
    return false
  }

  function requestOpenPath(path) {
    const target = String(path ?? "")
    if (target === "") return false
    return win._doOpen(target, "", null)
  }

  function _rememberTabView(id) {
    const tabId = Number(id) || 0
    if (tabId <= 0 || !win.hasDoc) return
    const next = Object.assign({}, win._tabViews)
    const view = win._sessionView()
    view.render = {
      zoom: win.zoom,
      rotation: win.viewRotation,
      invert: win.invertMode,
      pageKeys: win.pageKeys,
      readyKeys: win.readyKeys,
      pageOverlays: win.pageOverlays,
      thumbKeys: win.thumbKeys,
      thumbReady: win.thumbReady
    }
    next[tabId] = view
    win._tabViews = next
    const edited = Object.assign({}, win._tabEdited)
    edited[tabId] = Object.assign({}, win.editedPages)
    win._tabEdited = edited
  }

  function _saveCurrentTabView() {
    win._rememberTabView(Number(vbDocumentViewer.activeTabId) || 0)
  }

  function _forgetTabView(id) {
    const tabId = Number(id) || 0
    const next = Object.assign({}, win._tabViews)
    delete next[tabId]
    win._tabViews = next
    const edited = Object.assign({}, win._tabEdited)
    delete edited[tabId]
    win._tabEdited = edited
  }

  function _lastPageFor(path) {
    const key = String(path ?? "")
    if (key === "") return -1
    const map = win.lastPages
    if (map === null || map === undefined || typeof map !== "object") return -1
    if (!(key in map)) return -1
    const page = Number(map[key])
    return isFinite(page) && page >= 0 ? Math.floor(page) : -1
  }

  function _rememberLastPage() {
    if (!win.hasDoc || win.rememberLastPage !== true) return false
    const path = win.currentPath
    if (path === "") return false
    const page = Utils.clamp(win.currentPage, 0, Math.max(0, win.pageCount - 1))
    if (win.lastPages !== null && win.lastPages !== undefined
        && win.lastPages[path] === page) return false
    const next = Object.assign({}, win.lastPages)
    next[path] = page
    win.lastPages = next
    win._persistPrefs()
    return true
  }

  function _displayPath(path) {
    return Utils.abbreviateHome(String(path ?? ""), String(Paths.home ?? ""))
  }

  function _notePinnedUsed(path) {
    const target = String(path ?? "")
    if (target === "") return false
    const pins = win._list(win.pinnedFiles).slice()
    const at = pins.indexOf(target)
    if (at < 0) return false
    if (at === 0) return true
    pins.splice(at, 1)
    pins.unshift(target)
    win.pinnedFiles = pins
    win._persistPrefs()
    return true
  }

  function togglePinnedTab(path) {
    const target = String(path ?? "")
    if (target === "") return false
    const pins = win._list(win.pinnedFiles).slice()
    const at = pins.indexOf(target)
    if (at >= 0) {
      pins.splice(at, 1)
      win.pinnedFiles = pins
      win._persistPrefs()
      win.notify("Tab unpinned")
      return true
    }
    pins.unshift(target)
    if (pins.length > 16) pins.length = 16
    win.pinnedFiles = pins
    win._persistPrefs()
    win.notify("Tab pinned")
    return true
  }

  function _tabPinned(path) {
    const target = String(path ?? "")
    return target !== "" && win._list(win.pinnedFiles).indexOf(target) >= 0
  }

  function _doOpen(path, password, viewState) {
    const target = String(path ?? "")
    if (target === "") return false
    win._startupRestorePending = false
    win._saveCurrentTabView()
    const res = vbDocumentViewer.openTab(target, String(password ?? ""))
    if (res?.ok === true) {
      win.activeDialog = ""
      win.passwordDraft = ""
      win.dialogData = {}
      const tabId = Number(res.tabId) || 0
      const existing = res.existing === true
      let view = viewState !== null && viewState !== undefined ? viewState : null
      if (view !== null && tabId > 0) {
        const next = Object.assign({}, win._tabViews)
        next[tabId] = view
        win._tabViews = next
      } else if (view === null && existing && tabId > 0 && win._tabViews[tabId] !== undefined) {
        view = win._tabViews[tabId]
      } else if (view === null && win.rememberLastPage === true) {
        const savedPage = win._lastPageFor(target)
        if (savedPage >= 0) view = { page: savedPage }
      }
      win._applyOpenedState(res.info || {}, view)
      win._notePinnedUsed(target)
      if (!existing) win._recordRecent(target)
      return true
    }
    if (res?.needsPassword === true) {
      win.dialogData = {
        path: target,
        error: String(password ?? "") !== "" ? "That password did not work. Try again." : ""
      }
      win.passwordDraft = ""
      win.activeDialog = "password"
      return false
    }
    win.notifyError("Could not open document",
      String(res?.error ?? "The file could not be opened."))
    return false
  }

  function submitPassword() {
    if (win.dialogData.path === undefined) {
      win.cancelDialog()
      return
    }
    const path = String(win.dialogData.path)
    const password = win.passwordDraft
    win.passwordDraft = ""
    win._doOpen(path, password, null)
  }

  function newDocument() {
    return win._doNew()
  }

  function _doNew() {
    win._startupRestorePending = false
    win.requestOpenPicker()
    return true
  }

  function _activateTab(id) {
    const tabId = Number(id) || 0
    if (tabId <= 0 || tabId === Number(vbDocumentViewer.activeTabId)) return false
    win._saveCurrentTabView()
    const view = win._tabViews[tabId] !== undefined ? win._tabViews[tabId] : null
    const res = vbDocumentViewer.activateTab(tabId)
    if (res?.ok === true) {
      win.activeDialog = ""
      win.dialogData = {}
      win._applyOpenedState(res.info || {}, view)
      win._notePinnedUsed(win.currentPath)
      return true
    }
    win.notifyError("Could not switch tab", String(res?.error ?? "Unknown error"))
    return false
  }

  function _closeTab(id) {
    const tabId = Number(id) || 0
    if (tabId <= 0) return false
    const wasActive = tabId === Number(vbDocumentViewer.activeTabId)
    if (wasActive) win._saveCurrentTabView()
    const res = vbDocumentViewer.closeTab(tabId)
    if (res?.ok !== true) {
      win.notifyError("Could not close tab", String(res?.error ?? "Unknown error"))
      return false
    }
    win._forgetTabView(tabId)
    if (wasActive) {
      const nextId = Number(res.activeTabId) || 0
      if (nextId > 0 && win.hasDoc) {
        const view = win._tabViews[nextId] !== undefined ? win._tabViews[nextId] : null
        win._applyOpenedState(res.info || {}, view)
        win._notePinnedUsed(win.currentPath)
      } else {
        win._applyClosedState()
        vbDocumentViewer.clearSession(vbDocumentViewer.sessionPath)
      }
    }
    return true
  }

  function _applyClosedState() {
    win._applyingState = true
    win.layoutTimer.stop()
    win.toastTimer.stop()
    win.toastActive = false
    win.pageCount = 0
    win.pageSizes = []
    win.metadata = ({})
    win.outline = []
    win.outlineFlat = []
    win.pageKeys = ({})
    win.readyKeys = ({})
    win.pageOverlays = ({})
    win.thumbKeys = ({})
    win.thumbReady = ({})
    win.keyToPage = ({})
    win.keyIsThumb = ({})
    win.pendingRedactions = ({})
    win.pendingIntent = null
    win.pendingSignatureWidget = null
    win.closeContextMenus()
    win.hoverNote = null
    win.hoverLink = null
    win.hoverLinkTip = null
    win.hoverLinkPage = -1
    win.hoverRev++
    win.editedPages = ({})
    win.outlineActiveIndex = -1
    win._cancelLayoutTransition()
    win.noteEditorOpen = false
    win.settingsOpen = false
    win._panVX = 0
    win._panVY = 0
    win._resizeLive = false
    win._moveLive = false
    win._liveRenderPending = false
    win._tabsHidden = false
    win._pendingSelect = null
    win._zoomAnchor = null
    win.selection = null
    win.selectedAnnot = null
    win.drag = null
    win.draft = null
    win._pendingLink = null
    win._selectionPending = null
    win.selectionTimer.stop()
    win._invalidateSelectionRequests()
    win.recentMarkupTimer.stop()
    win._recentMarkup = null
    win.ocrBusy = false
    win._ocrRequestId = ""
    win.pageOverlayRevs = ({})
    win.searchTimer.stop()
    vbDocumentViewer.cancelSearch()
    win.searching = false
    win.activeSearchId = ""
    win.searchMatches = []
    win.searchByPage = ({})
    win.searchCount = 0
    win.searchTruncated = false
    win.activeMatch = -1
    win.searchQuery = ""
    win.currentPage = 0
    win.pageTops = []
    win.pageLefts = []
    win.visiblePageIndices = []
    win.totalContentHeight = 0
    win.maxDispWidth = 0
    win._applyingState = false
    win._syncPageField()
    win.keysRev++
    win.layoutRev++
    win.overlayRev++
    win.searchRev++
  }

  function _applyOpenedState(info, viewState) {
    win._applyingState = true
    win.layoutTimer.stop()
    win.toastTimer.stop()
    win.toastActive = false
    win.pageCount = Number(info.pageCount) || 0
    win.pageSizes = win._normalizeSizes(info.sizes)
    win.metadata = info.metadata !== null && info.metadata !== undefined
      && typeof info.metadata === "object" ? info.metadata : ({})
    if (win.metadata?.isPdf === false && win.tool === "signature")
      win.tool = "select"
    win.outline = win._list(info.outline)
    win.outlineFlat = Utils.flattenOutline(win.outline, 0)
    win.pendingRedactions = ({})
    win.pendingIntent = null
    win.pendingSignatureWidget = null
    win.closeContextMenus()
    win.hoverNote = null
    win.hoverLink = null
    win.hoverLinkTip = null
    win.hoverLinkPage = -1
    win.hoverRev++
    win.editedPages = ({})
    win.outlineActiveIndex = -1
    win._cancelLayoutTransition()
    win.noteEditorOpen = false
    win.settingsOpen = false
    win._panVX = 0
    win._panVY = 0
    win._resizeLive = false
    win._moveLive = false
    win._liveRenderPending = false
    win._tabsHidden = false
    win._pendingSelect = null
    win._zoomAnchor = null
    win.selection = null
    win.selectedAnnot = null
    win.drag = null
    win.draft = null
    win._pendingLink = null
    win._selectionPending = null
    win.selectionTimer.stop()
    win._invalidateSelectionRequests()
    win.recentMarkupTimer.stop()
    win._recentMarkup = null
    win.ocrBusy = false
    win._ocrRequestId = ""
    win.pageOverlayRevs = ({})
    win.searchTimer.stop()
    vbDocumentViewer.cancelSearch()
    win.searching = false
    win.activeSearchId = ""
    win.searchMatches = []
    win.searchByPage = ({})
    win.searchCount = 0
    win.searchTruncated = false
    win.activeMatch = -1
    win.searchQuery = ""
    if (viewState !== null && viewState !== undefined) {
      win.currentPage = Utils.clamp(Number(viewState.page ?? 0) || 0, 0,
        Math.max(0, win.pageCount - 1))
      win.zoomMode = String(viewState.zoomMode ??
        (win.defaultFit === "page" ? "fitPage" : "fitWidth"))
      win.customZoom = Utils.clamp(Number(viewState.customZoom ?? 1) || 1, 0.15, 8)
      win.viewRotation = Geo.normRot(Number(viewState.viewRotation ?? 0) || 0)
    } else {
      win.currentPage = 0
      win.zoomMode = win.defaultFit === "page" ? "fitPage" : "fitWidth"
      win.customZoom = 1
      win.viewRotation = 0
    }
    const activeTab = Number(vbDocumentViewer.activeTabId) || 0
    const savedRender = activeTab > 0 && viewState !== null && viewState !== undefined
      && viewState.render !== null && viewState.render !== undefined
      && Math.abs(Number(viewState.render.zoom) - win.zoom) < 0.002
      && Number(viewState.render.rotation) === win.viewRotation
      && viewState.render.invert === win.invertMode
      ? viewState.render : null
    if (savedRender !== null) {
      win.pageKeys = Object.assign({}, savedRender.pageKeys || {})
      win.readyKeys = Object.assign({}, savedRender.readyKeys || {})
      win.pageOverlays = Object.assign({}, savedRender.pageOverlays || {})
      win.thumbKeys = Object.assign({}, savedRender.thumbKeys || {})
      win.thumbReady = Object.assign({}, savedRender.thumbReady || {})
    } else {
      win.pageKeys = ({})
      win.readyKeys = ({})
      win.pageOverlays = ({})
      win.thumbKeys = ({})
      win.thumbReady = ({})
    }
    const keyToPage = ({})
    const keyIsThumb = ({})
    for (const page in win.pageKeys) {
      const k = String(win.pageKeys[page] ?? "")
      if (k !== "") { keyToPage[k] = Number(page); keyIsThumb[k] = false }
    }
    for (const page in win.thumbKeys) {
      const k = String(win.thumbKeys[page] ?? "")
      if (k !== "") { keyToPage[k] = Number(page); keyIsThumb[k] = true }
    }
    win.keyToPage = keyToPage
    win.keyIsThumb = keyIsThumb
    const savedEdited = activeTab > 0 && win._tabEdited[activeTab] !== undefined
      ? win._tabEdited[activeTab] : null
    win.editedPages = savedEdited !== null && typeof savedEdited === "object"
      ? Object.assign({}, savedEdited) : ({})
    win._computeMaxDims()
    win._applyingState = false
    win._recomputeLayout(true)
    win._tabsHidden = false
    win.keysRev++
    win.layoutRev++
    win.overlayRev++
    win.searchRev++
    win._syncPageField()
    win._scheduleSessionSave()
  }

  function refreshInfo(preservePage) {
    if (!win.hasDoc) return false
    const info = vbDocumentViewer.documentInfo()
    if (!info || info.ok !== true) return false
    win.pageCount = Number(info.pageCount) || 0
    win.pageSizes = win._normalizeSizes(info.sizes)
    if (info.metadata !== null && info.metadata !== undefined
        && typeof info.metadata === "object")
      win.metadata = info.metadata
    win.outline = win._list(info.outline)
    win.outlineFlat = Utils.flattenOutline(win.outline, 0)
    if (win.currentPage >= win.pageCount)
      win.currentPage = Math.max(0, win.pageCount - 1)
    win._computeMaxDims()
    win._recomputeLayout(preservePage !== false)
    win.layoutRev++
    win.overlayRev++
    win._syncPageField()
    win._scheduleSessionSave()
    return true
  }
}
