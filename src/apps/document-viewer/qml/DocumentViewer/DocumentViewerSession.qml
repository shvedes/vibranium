pragma ComponentBehavior: Bound

import QtQml
import DocumentViewer 1.0
import "DocumentViewerUtils.js" as Utils

// Session checkpointing, edited-page remapping, close prompt flow and
// pending-intent execution for the Document Viewer. All authoritative state
// stays on the window holder (win); this component owns only session actions.

QtObject {
  id: session

  required property var win

  function _sessionView() {
    return {
      page: win.currentPage,
      zoomMode: win.zoomMode,
      customZoom: win.customZoom,
      viewRotation: win.viewRotation
    }
  }

  function _markPageEdited(page) {
    if (!win.hasDoc) return
    const p = Number(page)
    if (!isFinite(p) || p < 0 || p >= Math.max(1, win.pageCount)) return
    if (win.editedPages[p] === true) return
    const next = Object.assign({}, win.editedPages)
    next[p] = true
    win.editedPages = next
  }

  function isPageEdited(page) {
    return win.editedPages[Number(page)] === true
  }

  function _clearEditedPages() {
    if (Object.keys(win.editedPages || {}).length > 0)
      win.editedPages = ({})
  }

  function _shiftEditedAfterInsert(at) {
    const next = {}
    const cut = Number(at) || 0
    for (const key in win.editedPages) {
      if (win.editedPages[key] !== true) continue
      const p = Number(key)
      next[p >= cut ? p + 1 : p] = true
    }
    win.editedPages = next
  }

  function _shiftEditedAfterDelete(page) {
    const next = {}
    const cut = Number(page) || 0
    for (const key in win.editedPages) {
      if (win.editedPages[key] !== true) continue
      const p = Number(key)
      if (p === cut) continue
      next[p > cut ? p - 1 : p] = true
    }
    win.editedPages = next
  }

  function _remapEditedAfterMove(from, to) {
    const next = {}
    for (const key in win.editedPages) {
      if (win.editedPages[key] !== true) continue
      let p = Number(key)
      if (p === from) p = to
      else if (from < to && p > from && p <= to) p -= 1
      else if (to < from && p >= to && p < from) p += 1
      next[p] = true
    }
    win.editedPages = next
  }

  function discardTabChanges(id) {
    const tabId = Number(id) || 0
    if (tabId <= 0) return false
    const active = tabId === Number(vbDocumentViewer.activeTabId)
    const res = vbDocumentViewer.discardTabChanges(tabId)
    if (res?.ok !== true) {
      win.notifyError("Could not discard changes", String(res?.error ?? "Unknown error"))
      return false
    }
    if (active) {
      win.pendingRedactions = ({})
      win.selection = null
      win.selectedAnnot = null
      win._resetSearchResults()
      win.refreshInfo(false)
      win._refreshAfterMutation(false)
      win._syncPageField()
      win.editedPages = ({})
    } else {
      const edited = Object.assign({}, win._tabEdited)
      delete edited[tabId]
      win._tabEdited = edited
    }
    win.notify("Changes discarded")
    return true
  }

  function _scheduleSessionSave() {
    if (!win.hasDoc) return
    win.sessionTimer.restart()
  }

  function _writeSession() {
    if (!win.hasDoc) {
      vbDocumentViewer.clearSession(vbDocumentViewer.sessionPath)
      return
    }
    win._rememberLastPage()
    const clean = vbDocumentViewer.dirty !== true
    if (clean && win.restoreLastDocument !== true) {
      vbDocumentViewer.clearSession(vbDocumentViewer.sessionPath)
      return
    }
    const res = vbDocumentViewer.saveSession(vbDocumentViewer.sessionPath, win.currentPath,
      win._sessionView(), clean)
    if (!res || res.ok !== true)
      console.warn("document-viewer: session checkpoint failed: " + String(res?.error ?? "unknown"))
  }

  function _closeNow(skipSession) {
    win.sessionTimer.stop()
    win.toastTimer.stop()
    win._rememberLastPage()
    win._persistPrefs()
    if (typeof ShellState._flush === "function")
      ShellState._flush()
    if (skipSession === true) {
      vbDocumentViewer.clearSession(vbDocumentViewer.sessionPath)
    } else if (win.hasDoc && win.restoreLastDocument === true) {
      vbDocumentViewer.saveSession(vbDocumentViewer.sessionPath, win.currentPath, win._sessionView(), true)
    } else {
      vbDocumentViewer.clearSession(vbDocumentViewer.sessionPath)
    }
    win.activeDialog = ""
    win.dialogData = {}
    win.pendingIntent = null
    if (win.controller !== null && win.controller !== undefined
        && typeof win.controller.requestQuit === "function")
      win.controller.requestQuit()
    else
      vbDocumentViewer.quitNow()
  }

  function requestClose() {
    const tabs = win._list(win.tabList)
    const activeId = Number(vbDocumentViewer.activeTabId) || 0
    const dirtyIds = []
    if (win.hasDoc && win.dirty && activeId > 0)
      dirtyIds.push(activeId)
    for (let i = 0; i < tabs.length; i++) {
      const t = tabs[i]
      if (t === null || t === undefined || t.dirty !== true) continue
      const id = Number(t.id) || 0
      if (id > 0 && dirtyIds.indexOf(id) < 0) dirtyIds.push(id)
    }
    if (dirtyIds.length === 0) {
      win._closeNow(false)
      return true
    }
    win.pendingIntent = { kind: "close", closeQueue: dirtyIds }
    win._showNextClosePrompt()
    return false
  }

  function _showNextClosePrompt() {
    const intent = win.pendingIntent
    if (intent === null || intent === undefined || intent.kind !== "close"
        || !Array.isArray(intent.closeQueue)) return false
    const queue = intent.closeQueue.slice()
    const tabs = win._list(win.tabList)
    while (queue.length > 0) {
      const id = Number(queue[0]) || 0
      let tab = null
      for (let i = 0; i < tabs.length; i++) {
        if (tabs[i] !== null && tabs[i] !== undefined && Number(tabs[i].id) === id) {
          tab = tabs[i]
          break
        }
      }
      if (tab === null || tab.dirty !== true) {
        queue.shift()
        continue
      }
      if (Number(vbDocumentViewer.activeTabId) !== id) {
        if (!win._activateTab(id)) {
          queue.shift()
          continue
        }
      }
      intent.closeQueue = queue
      win.pendingIntent = intent
      win.dialogData = {}
      win.activeDialog = "unsaved"
      return true
    }
    win.pendingIntent = null
    win.activeDialog = ""
    win.dialogData = {}
    win._closeNow(false)
    return false
  }

  function _advanceClosePrompt() {
    const intent = win.pendingIntent
    if (intent === null || intent === undefined || intent.kind !== "close"
        || !Array.isArray(intent.closeQueue)) return false
    const activeId = Number(vbDocumentViewer.activeTabId) || 0
    intent.closeQueue = intent.closeQueue.filter(function(id) {
      return Number(id) !== activeId
    })
    win.pendingIntent = intent
    win.activeDialog = ""
    win.dialogData = {}
    win._showNextClosePrompt()
    return true
  }

  function _finishPromptAction(intent) {
    if (intent !== null && intent !== undefined && intent.kind === "close"
        && Array.isArray(intent.closeQueue)) {
      win.pendingIntent = intent
      win.activeDialog = ""
      win.dialogData = {}
      win._advanceClosePrompt()
      return
    }
    win._executeIntent(intent)
  }

  function _executeIntent(intent) {
    const target = intent
    win.pendingIntent = null
    if (target === null || target === undefined) return
    if (target.kind === "open")
      win._doOpen(String(target.path ?? ""), "", null)
    else if (target.kind === "new")
      win._doNew()
    else if (target.kind === "close")
      win._closeNow(false)
  }

  function discardPending() {
    const target = win.pendingIntent
    win.activeDialog = ""
    win.dialogData = {}
    win.sessionTimer.stop()
    if (target !== null && target !== undefined && target.kind === "close"
        && Array.isArray(target.closeQueue)) {
      if (win.hasDoc && win.dirty) {
        if (!win.discardTabChanges(Number(vbDocumentViewer.activeTabId) || 0)) {
          win.pendingIntent = null
          return
        }
      }
      win.pendingIntent = target
      win._advanceClosePrompt()
      return
    }
    win.pendingIntent = null
    if (target !== null && target !== undefined && target.kind === "close") {
      win._closeNow(true)
      return
    }
    vbDocumentViewer.clearSession(vbDocumentViewer.sessionPath)
    win._executeIntent(target)
  }

  function confirmSaveFromPrompt() {
    const intent = win.pendingIntent
    win.activeDialog = ""
    win.dialogData = {}
    if (!win.hasDoc) {
      win._finishPromptAction(intent)
      return
    }
    if (win.currentPath !== "") {
      if (win._saveTo(win.currentPath))
        win._finishPromptAction(intent)
      else
        win.pendingIntent = null
      return
    }
    win.openSavePicker(function(chosen) {
      if (chosen !== "" && win._saveTo(chosen)) {
        win._finishPromptAction(intent)
      } else {
        if (intent !== null && intent !== undefined && intent.kind === "close")
          win.pendingIntent = null
      }
    })
  }
}
