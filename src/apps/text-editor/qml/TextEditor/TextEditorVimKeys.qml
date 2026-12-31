pragma ComponentBehavior: Bound

import QtQuick

import "TextEditorKeys.js" as Keys
import "TextEditorModel.mjs" as Model

// Vim key routing and key-driven local editing for the text editor window.
//
// Extracted from TextEditorWindow.qml: all state stays owned by `host`. The
// window forwards every public function so its surface contract and keyboard
// routing are unchanged. Pure key translation lives in TextEditorKeys.js.
QtObject {
  id: root

  required property var host
  required property var surface
  required property var findBar

  function undo() {
    if (root.host._closing || root.host.activeTabId === "") return false
    root.host._enqueueMutation({ kind: "undo", doc: root.host.activeTabId, count: 1 })
    return true
  }

  function redo() {
    if (root.host._closing || root.host.activeTabId === "") return false
    root.host._enqueueMutation({ kind: "redo", doc: root.host.activeTabId, count: 1 })
    return true
  }

  function _editorKeyPressed(event) {
    if (event.matches(StandardKey.Undo) || event.matches(StandardKey.Redo)) {
      if (event.matches(StandardKey.Redo)) root.redo()
      else root.undo()
      event.accepted = true
      return
    }
    root.host._historyCursor = root.host.editor.cursorPosition
    if (root.host.vimActive && root._vimHandleEvent(event)) {
      event.accepted = true
      return
    }
    const copyModifier = (event.modifiers
      & (Qt.ControlModifier | Qt.MetaModifier)) !== 0
    if (copyModifier && event.key === Qt.Key_C && root.host.editor.selectedText !== "") {
      if (root._copyToClipboard(root.host.editor.selectedText)) {
        event.accepted = true
        return
      }
    }
    if (event.key === Qt.Key_Escape) {
      if (root.host.conflictOpen) {
        root.host._conflictAction("keep")
        event.accepted = true
      } else if (root.findBar.findOpen) {
        root.findBar.closeFind()
        event.accepted = true
      } else if (root.host.settingsOpen) {
        root.host.closeSettings()
        event.accepted = true
      } else if (root.host.menuOpen) {
        root.host.menuOpen = false
        root.host._focusEditor()
        event.accepted = true
      }
      return
    }
    if (event.key === Qt.Key_Tab || event.key === Qt.Key_Backtab) {
      root._indent(event.key === Qt.Key_Backtab || (event.modifiers & Qt.ShiftModifier) !== 0)
      event.accepted = true
    } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
      if (root._autoIndentReturn()) event.accepted = true
      else if (!root.host._useVirtualEditor) {
        root.host._keyEditCursor = root.host._historyCursor
        Qt.callLater(root.host._finishKeyEdit)
      }
    } else if (!root.host._useVirtualEditor) {
      root.host._keyEditCursor = root.host._historyCursor
      Qt.callLater(root.host._finishKeyEdit)
    }
  }

  function vimKey(key) {
    if (!root.host.vimEnabled) return false
    return root._vimPress(String(key))
  }

  function _vimHandleEvent(event) {
    if (root.findBar.findOpen) return false
    const decision = Keys.vimKeyForEvent(event, root.host.vimState, Qt)
    if (decision.paste) root._pasteClipboard()
    if (!decision.handled) return false
    if (decision.key !== "") root._vimPress(decision.key)
    return true
  }

  function _copyToClipboard(text) {
    const value = String(text === undefined || text === null ? "" : text)
    if (value === "") return false
    root.host._setClipboardText(value)
    // One feedback path for every way text reaches the clipboard: native
    // Ctrl+C, visual y, yy/Y and operator yanks. The count is the same word
    // analysis the status bar uses, so the message matches the document.
    if (value.length > root.host.largeDocumentChars) {
      root.host.notify("Copied selection")
    } else {
      const words = Model.countWords(value)
      root.host.notify(words + (words === 1 ? " word copied" : " words copied"))
    }
    return true
  }

  function _pasteClipboard() {
    const text = String(root.host._readClipboardText() || "")
    if (text === "") return false
    const hasCursor = root.host._vimCursorDirty
      && root.host.vimState.mode !== "visual" && root.host.vimState.mode !== "visualLine"
      && root.host.vimState.mode !== "command"
    root.host._enqueueMutation({
      kind: "paste", doc: root.host.activeTabId, text: text,
      cursor: root.host.editor.cursorPosition, hasCursor: hasCursor
    })
    root.host._vimCursorDirty = false
    return true
  }

  function _vimPress(key) {
    const mode = root.host.vimState.mode
    const inVisual = mode === "visual" || mode === "visualLine"
    const hasCursor = root.host._vimCursorDirty && !inVisual && mode !== "command"
    // Viewport line bounds are presentation facts the engine's H/M/L and
    // page motions are defined against; capture them with the key.
    const view = root.surface.viewItem
    const editor = root.host.editor
    const top = editor.positionAt(editor.x + 2, Math.max(0, view.contentY - editor.y))
    const bottom = editor.positionAt(editor.x + 2,
      Math.max(0, view.contentY - editor.y + view.height - 2))
    root.host._enqueueMutation({
      kind: "vim", doc: root.host.activeTabId, key: String(key),
      cursor: editor.cursorPosition, hasCursor: hasCursor,
      viewTopLine: Model.lineForOffset(root.host._lineStarts, top),
      viewBottomLine: Model.lineForOffset(root.host._lineStarts, bottom)
    })
    root.host._vimCursorDirty = false
    return true
  }

  function _vimReplaceEvent(event) {
    const key = Keys.replaceKeyForEvent(event, Qt)
    if (key === "") return false
    root._vimPress(key)
    return true
  }

  function lineStartAt(offset) {
    return Model.offsetForLineStarts(root.host._lineStarts,
      Model.lineForOffset(root.host._lineStarts, offset))
  }

  function lineEndAt(offset) {
    const line = Model.lineForOffset(root.host._lineStarts, offset)
    return line < root.host._lineStarts.length
      ? Math.max(root.lineStartAt(offset), Model.lineOffset(root.host._lineStarts, line) - 1)
      : root.host.editor.length
  }

  function _vimAction(action) {
    // Undo/redo actions are executed by the service before the reply is
    // sent; only desktop-integration actions reach the window.
    if (action.type === "save") root.host.save()
    else if (action.type === "saveAs") {
      if (action.path && action.path !== "") root.host.saveTo(action.path)
      else root.host.saveAs()
    }
    else if (action.type === "saveQuit") {
      if (!root.host.save()) return
      // The write is a service round trip now. Close once the save settles,
      // not on the stale clean flag the next tick has not received yet.
      if (root.host.dirty || TextEditorBackend.savePending) root.host._closeAfterSave = true
      else root.host.requestClose()
    }
    else if (action.type === "quit") {
      if (action.force) {
        root.host.savedText = root.host._documentText()
        root.host.dirty = false
        root.host._closeNow()
      } else root.host.requestClose()
    }
    else if (action.type === "open") {
      if (root.host.dirty) root.host.notify("E37: No write since last change")
      else if (action.path && action.path !== "") root.host.openFile(action.path)
    }
    else if (action.type === "option") root._applyVimOption(action.name, action.value)
  }

  function _applyVimOption(name, value) {
    // A command and a Settings toggle express the same intent. Route the
    // command through the toggle so persistence, repaint and cursor reveal
    // happen in one place.
    if (name === "lineNumbers" && root.host.showLineNumbers !== value) root.host.toggleLineNumbers()
    else if (name === "wrap" && root.host.wordWrap !== value) root.host.toggleWordWrap()
    else if (name === "ruledLines" && root.host.showRuledLines !== value) root.host.toggleRuledLines()
    else if (name === "cursorLine" && root.host.highlightCurrentLine !== value) {
      root.host.toggleCurrentLine()
    }
    else if (name === "scrolloff") root.host.setVimScrolloff(value)
    else if (name === "undolevels") root.host.setUndoLimit(value)
  }

  function _initialVimProjection() {
    return {
      mode: "normal", cursor: 0, anchor: 0, count: "", operator: "",
      opCount: 1, pending: "", pendingArg: "", desiredColumn: -1,
      registerName: "", register: "", registerLinewise: false,
      command: "", commandCursor: 0, commandPrefix: ":", lastSearch: "",
      lastSearchDirection: 1, highlightSearch: "", replace: false,
      yankSerial: 0, message: ""
    }
  }

  function _sendVimSetEnabled(enabled, cursor) {
    root.host._enqueueMutation({
      kind: "vimSetEnabled", doc: root.host.activeTabId,
      enabled: enabled === true, cursor: cursor
    })
  }

  function _onBackendConflict(payload) {
    const tab = root.host._tabById(payload.doc)
    if (tab !== null && tab.conflict !== true) {
      const index = root.host.tabs.findIndex(function(t) { return t.id === payload.doc })
      if (index >= 0) {
        const next = root.host.tabs.slice()
        next[index] = Object.assign({}, next[index], { conflict: true })
        root.host.tabs = next
      }
    }
    if (payload.doc === root.host.activeTabId) {
      root.host._activeConflict = true
      root._showConflictPopup(payload.doc)
    }
  }

  function _showConflictPopup(docId) {
    root.host._conflictDocId = docId
    root.host._conflictPath = root.host.currentPath
    root.host._conflictDirty = root.host.dirty
    root.host.conflictOpen = true
  }

  function _conflictAction(action, path) {
    root.host.conflictOpen = false
    root.host._enqueueMutation({
      kind: "resolve", doc: root.host._conflictDocId,
      action: action, path: path || ""
    })
  }

  function _nativeTextEdited() {
    if (root.host._loading) return
    const before = root.host._indexedText
    const after = root.surface.nativeInputItem.text
    const range = Model.changedRange(before, after)
    if (!range) return
    const cursor = root.host._keyEditCursor < 0 ? root.host._historyCursor : root.host._keyEditCursor
    root.host._finishKeyEdit()
    root.host._textEdited([range.start, before.slice(range.start, range.oldEnd),
      after.slice(range.start, range.newEnd)], cursor, range.newEnd)
  }

  function _finishKeyEdit() { root.host._keyEditCursor = -1 }

  function _spliceEditor(start, end, text) {
    if (root.host._useVirtualEditor) {
      root.surface.virtualInputItem.replaceRange(start, end, text)
    } else {
      if (end > start) root.surface.nativeInputItem.remove(start, end)
      if (text !== "") root.surface.nativeInputItem.insert(start, text)
    }
  }

  function _replaceRange(start, end, text, cursor, standalone) {
    const editor = root.host.editor
    text = text.replace(/\r\n?/g, "\n")
    const removed = editor.getText(start, end)
    if (removed === text) return false
    const before = editor.cursorPosition
    const length = editor.length
    const loading = root.host._loading
    root.host._loading = true
    try {
      root._spliceEditor(start, end, text)
      editor.cursorPosition = Math.min(editor.length, cursor)
    } finally {
      root.host._loading = loading
    }
    const inserted = editor.getText(start, start + editor.length - length + end - start)
    if (inserted === removed) return false
    root.host._textEdited([start, removed, inserted], before, editor.cursorPosition, standalone)
    return true
  }

  // The end of a very long line must not copy that line just to find its indent.
  function _indentBefore(start, position) {
    const editor = root.host.editor
    let at = start
    let indent = ""
    while (at < position) {
      const chunk = editor.getText(at, Math.min(position, at + 64))
      const run = /^[ \t]*/.exec(chunk)[0]
      indent += run
      at += run.length
      if (run.length < chunk.length || run.length === 0) break
    }
    return indent
  }

  function _autoIndentReturn() {
    if (!root.host.autoIndent) return false
    const editor = root.host.editor
    const selected = editor.selectedText !== ""
    const from = selected ? Math.min(editor.selectionStart, editor.selectionEnd)
      : editor.cursorPosition
    const end = selected ? Math.max(editor.selectionStart, editor.selectionEnd) : from
    const start = root.lineStartAt(from)
    const indent = root._indentBefore(start, from)
    if (indent.length === 0) return false
    root._replaceRange(from, end, "\n" + indent, from + 1 + indent.length)
    return true
  }

  function _indent(outdent) {
    const editor = root.host.editor
    if (!outdent) {
      editor.insert(editor.cursorPosition, root.host.tabsAsSpaces ? "  " : "\t")
      return
    }
    const position = editor.cursorPosition
    const start = root.lineStartAt(position)
    // Outdent accepts either indentation style: a leading tab is one step, a
    // space-indented line loses its two-space step.
    if (position > start && editor.getText(start, start + 1) === "\t") {
      editor.remove(start, start + 1)
      editor.cursorPosition = Math.max(start, position - 1)
      return
    }
    let remove = 0
    while (remove < 2 && start + remove < position
           && editor.getText(start + remove, start + remove + 1) === " ") remove++
    if (remove === 0) return
    editor.remove(start, start + remove)
    editor.cursorPosition = Math.max(start, position - remove)
  }
}
