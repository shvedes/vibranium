pragma ComponentBehavior: Bound

import QtQuick

import "TextEditorModel.mjs" as Model

// Document mutation/reply pipeline for the text editor window.
//
// Extracted from TextEditorWindow.qml: replies carry the service's
// authoritative changes back into the window's projection and tab records.
// All state stays owned by `host`; the window forwards every public function.
QtObject {
  id: root

  required property var host
  required property var surface

  function _tabById(id) {
    for (let i = 0; i < root.host.tabs.length; i++) {
      if (root.host.tabs[i].id === id) return root.host.tabs[i]
    }
    return null
  }

  // Apply one authoritative metadata reply to its tab record and, for the
  // active tab, to the window mirrors the chrome binds to.
  function _applyMeta(docId, result) {
    if (result === null || result === undefined) return
    if (docId === root.host.activeTabId) {
      if (typeof result.seq === "number") root.host._docSeq = result.seq
      if (typeof result.dirty === "boolean" && !root.host._loading) root.host.dirty = result.dirty
      if (typeof result.undoDepth === "number") root.host._undoDepth = result.undoDepth
      if (typeof result.redoDepth === "number") root.host._redoDepth = result.redoDepth
      if (typeof result.conflict === "boolean") root.host._activeConflict = result.conflict
      return
    }
    const index = root.host.tabs.findIndex(function(tab) { return tab.id === docId })
    if (index < 0) return
    const tab = root.host.tabs[index]
    const updated = Object.assign({}, tab, {
      seq: typeof result.seq === "number" ? result.seq : tab.seq,
      dirty: typeof result.dirty === "boolean" ? result.dirty : tab.dirty,
      undoDepth: typeof result.undoDepth === "number" ? result.undoDepth : tab.undoDepth || 0,
      redoDepth: typeof result.redoDepth === "number" ? result.redoDepth : tab.redoDepth || 0,
      conflict: typeof result.conflict === "boolean" ? result.conflict : tab.conflict === true
    })
    const next = root.host.tabs.slice()
    next[index] = updated
    root.host.tabs = next
  }

  function _enqueueMutation(entry) {
    root.host._pipeline.enqueue(entry)
  }

  function _mutationFailed(entry) {
    // The ready handler reseeds from the projections when the service
    // returns; queued intentions behind this one were dropped with it.
    if (entry.kind === "replaceAll") root.host._replacePending = false
  }

  // One authoritative reply landed. Plain edits are already in the local
  // projection (optimistic), so only their metadata applies; every other
  // mutation's changes splice into the projection here, in order.
  function _mutationDone(entry, result) {
    if (entry.kind === "replaceAll") root.host._replacePending = false
    if (root.host._closing) return
    const docId = entry.doc
    if (result && result.stale === true) {
      if (entry.kind === "edit") root.host._resyncDoc(docId, "local")
      root.host._pipeline.pump()
      return
    }
    root._applyMeta(docId, result)
    if (docId !== root.host.activeTabId) {
      root.host._pipeline.pump()
      return
    }
    if (entry.kind === "vimSetEnabled") {
      if (result && result.vim) root.host.vimState = result.vim
      root.host._pipeline.pump()
      return
    }
    if (result && result.needsFetch === true) {
      root.host._fetchDocText(docId, (text, fetched) => {
        if (docId !== root.host.activeTabId || root.host._closing) return
        root.host._installBackendText(docId, text, root.host.currentPath, result,
          entry.kind === "resolve")
        root.host._pipeline.pump()
      })
      return
    }
    const changes = result && Array.isArray(result.changes) ? result.changes : []
    if (changes.length > 0) root._applyChanges(changes)
    if (entry.kind !== "edit") {
      const editor = root.host.editor
      root.host._vimApplying = true
      if (result && result.selectionStart >= 0) {
        editor.select(result.selectionStart, result.selectionEnd)
      } else if (result && typeof result.cursor === "number") {
        editor.cursorPosition = Math.max(0, Math.min(editor.length, result.cursor))
        editor.deselect()
      }
      root.host._vimApplying = false
      root.host._vimCursorDirty = false
    }
    if (result && result.vim) root.host.vimState = result.vim
    if (result && result.clipboard !== undefined) root.host._copyToClipboard(result.clipboard)
    if (result && result.invalid === true)
      root.host.notify(result.message || "Undo history no longer matches this file and was cleared")
    if (result && result.action) root.host._vimAction(result.action)
    if (result && result.vim && /^E\d/.test(result.vim.message || ""))
      root.host.flashStatus(result.vim.message)
    if (entry.kind === "replaceAll") {
      root.host._replaceCount = result.count
      if (result.count > 0) {
        root.host.notify(result.count + (result.count === 1 ? " replacement" : " replacements"))
      } else {
        root.host.notify("No matches for \"" + entry.query + "\"")
      }
    }
    root.host._commitDocument()
    // Cursor-only replies (Vim motions) move the caret without touching
    // text; the reveal follows the caret either way.
    if (changes.length > 0 || entry.kind !== "edit") Qt.callLater(root.host._revealCursor)
    if (root.host.vimState.mode === "command" && root.host.focusMode) root.host.focusMode = false
    if (root.host.vimState.mode === "insert") root.host._focusEditor()
    root.host._pipeline.pump()
  }

  function _applyChanges(changes) {
    root.host._loading = true
    root.host._vimApplying = true
    try {
      for (const change of changes)
        root.host._spliceEditor(change[0], change[0] + change[1], change[2])
    } finally {
      root.host._loading = false
      root.host._vimApplying = false
    }
  }

  function _collectDocParts(docId, onDone) {
    root.host._loadPending = true
    let gen = root.host._backendGen
    let parts = []
    let at = 0
    const step = () => {
      TextEditorBackend.getRange(docId, at, at + 262144, result => {
        if (gen !== root.host._backendGen) {
          gen = root.host._backendGen
          parts = []
          at = 0
          step()
          return
        }
        parts.push(result.text)
        at = result.end
        if (at < result.length) step()
        else {
          root.host._loadPending = false
          const collected = parts
          parts = []
          onDone(collected, result)
        }
      }, () => { root.host._loadPending = false })
    }
    step()
  }

  function _fetchDocParts(docId, onDone) {
    root._collectDocParts(docId, onDone)
  }

  function _fetchDocText(docId, onDone) {
    // Collect chunks and join once: repeated string concatenation over
    // a whole document copies the growing prefix per chunk and balloons
    // the JS heap transiently (measured: ~10x the document size). The
    // parts are released before the callback installs the joined text,
    // so install allocations can reuse their heap instead of stacking
    // a second whole-document copy on top of them.
    root._collectDocParts(docId, (parts, result) => {
      const joined = parts.join("")
      parts.length = 0
      onDone(joined, result)
    })
  }

  // Install backend-fetched text as the active projection. `cleanLoad`
  // marks the cases where the fetched text is also the saved snapshot
  // (fresh open, conflict reload); resyncs keep the tab's savedText.
  function _installBackendText(docId, text, path, meta, cleanLoad) {
    root.host._loading = true
    root.host._cursorGlide = false
    root.host._installDocument(text)
    root.host.currentPath = String(path || "")
    if (cleanLoad) {
      root.host.savedText = text
      root.host._savedParts = null
    }
    root.host._loading = false
    const editor = root.host.editor
    editor.cursorPosition = 0
    root.host._historyCursor = 0
    editor.deselect()
    root.surface.scrollAnimationItem.stop()
    root.host._cursorGlide = true
    if (meta) root._applyMeta(docId, meta)
    if (meta && typeof meta.cursor === "number" && meta.cursor > 0) {
      editor.cursorPosition = Math.min(text.length, meta.cursor)
      root.host._historyCursor = editor.cursorPosition
      root.host._vimCursorDirty = true
      Qt.callLater(root.host._revealCursor)
    } else {
      root.surface.viewItem.contentX = 0
      root.surface.viewItem.contentY = 0
      root.host._scrollTarget = 0
    }
    root.host.vimState = root.host._initialVimProjection()
    root.host._vimCursorDirty = true
    root.host._syncActiveTab()
    root.host._refreshDocumentAnalysis(text)
    root.host._repaintDecorations()
    Qt.callLater(root.host._focusEditor)
    root.host._traceDocumentPainted(docId)
  }

  // Parts twin of _installBackendText for a fresh large open: the fetched
  // parts become both the buffer storage and (on a clean load) the saved
  // snapshot, so no joined string exists for this document.
  function _installBackendParts(docId, parts, totalLength, path, meta, cleanLoad) {
    root.host._loading = true
    root.host._cursorGlide = false
    root.host._installDocumentParts(parts, totalLength)
    root.host.currentPath = String(path || "")
    if (cleanLoad) {
      root.host.savedText = ""
      root.host._savedParts = parts.slice()
    }
    root.host._loading = false
    const editor = root.host.editor
    editor.cursorPosition = 0
    root.host._historyCursor = 0
    editor.deselect()
    root.surface.scrollAnimationItem.stop()
    root.host._cursorGlide = true
    if (meta) root._applyMeta(docId, meta)
    if (meta && typeof meta.cursor === "number" && meta.cursor > 0) {
      editor.cursorPosition = Math.min(totalLength, meta.cursor)
      root.host._historyCursor = editor.cursorPosition
      root.host._vimCursorDirty = true
      Qt.callLater(root.host._revealCursor)
    } else {
      root.surface.viewItem.contentX = 0
      root.surface.viewItem.contentY = 0
      root.host._scrollTarget = 0
    }
    root.host.vimState = root.host._initialVimProjection()
    root.host._vimCursorDirty = true
    root.host._syncActiveTab()
    root.host._refreshDocumentAnalysis("")
    root.host._repaintDecorations()
    Qt.callLater(root.host._focusEditor)
    root.host._traceDocumentPainted(docId)
  }

  // Recovery from a stale rejection or a tab switch mid-flight. "local"
  // keeps whatever the user typed locally and re-sends it as one edit;
  // "adopt" trusts the backend text wholesale.
  function _resyncDoc(docId, mode) {
    if (docId !== root.host.activeTabId) return
    const localText = mode === "local" ? root.host._documentText() : null
    const localCursor = root.host.editor.cursorPosition
    root._fetchDocText(docId, (text, fetched) => {
      if (docId !== root.host.activeTabId || root.host._closing) return
      root._installBackendText(docId, text, root.host.currentPath,
        { seq: fetched.seq, dirty: root.host._isDocumentDirty() }, false)
      if (mode === "local" && localText !== null && localText !== text) {
        const range = Model.changedRange(text, localText)
        if (range !== null) {
          root.host._loading = true
          try { root.host._spliceEditor(0, root.host.editor.length, localText) }
          finally { root.host._loading = false }
          root.host.editor.cursorPosition = Math.min(root.host.editor.length, localCursor)
          root._enqueueMutation({
            kind: "edit", doc: docId,
            start: range.start, end: range.oldEnd,
            removed: text.slice(range.start, range.oldEnd),
            text: localText.slice(range.start, range.newEnd),
            cursorBefore: range.start, cursorAfter: range.newEnd,
            standalone: false
          })
          return
        }
      }
      root.host.editor.cursorPosition = Math.min(root.host.editor.length, localCursor)
      root.host._historyCursor = root.host.editor.cursorPosition
      const index = root.host.tabs.findIndex(function(tab) { return tab.id === docId })
      if (index >= 0) {
        const next = root.host.tabs.slice()
        next[index] = Object.assign({}, next[index], { needsResync: false })
        root.host.tabs = next
      }
      Qt.callLater(root.host._revealCursor)
    })
  }

  function _reportPosition() {
    if (root.host.activeTabId === "" || root.host._closing || !TextEditorBackend.ready) return
    TextEditorBackend.reportPosition(root.host.activeTabId, root.host.cursorLine)
  }

  function flushHistoryNow() {
    if (root.host.activeTabId !== "") TextEditorBackend.flushHistory(root.host.activeTabId)
  }
}
