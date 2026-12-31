pragma ComponentBehavior: Bound

import QtQml
import QtQuick
import DocumentViewer 1.0

// Offscreen behavioral probe for the extracted window chrome and shortcut
// layers. Instantiates the real DocumentViewerWindow holder (with a minimal
// fake vbDocumentViewer context bridge) and checks that the chrome, focus
// alias, key routing and shortcut bindings survive the split. Reads product
// QML only through QQmlEngine, never by inspecting source text.
QtObject {
  id: probe

  function _find(obj, name, out) {
    if (obj.objectName === name) out.push(obj)
    for (const child of obj.children)
      _find(child, name, out)
    return out
  }

  function _count(root, name) {
    return _find(root, name, []).length
  }

  function _shortcuts(obj, out) {
    if (obj.enabled !== undefined && (obj.sequence !== undefined
        || obj.sequences !== undefined)) out.push(obj)
    if (obj.data) {
      for (const child of obj.data)
        _shortcuts(child, out)
    }
    return out
  }

  function _hasSequence(list, seq) {
    for (const s of list) {
      if (String(s.sequence) === seq) return true
      if (s.sequences !== undefined && s.sequences.includes(seq)) return true
    }
    return false
  }

  function run() {
    const holder = Qt.createQmlObject('
      import QtQuick
      import DocumentViewer 1.0
      DocumentViewerWindow {}
    ', probe, "windowProbe")
    const failures = []

    if (holder.window === null || holder.window === undefined)
      failures.push("native window missing")
    if (holder.content === null || holder.content === undefined)
      failures.push("content alias missing")
    else if (!_count(holder.content, "documentViewerViewport"))
      failures.push("viewport not wired into content")
    else if (holder.content.focus !== true)
      failures.push("content is not the focus item")

    const expectedNames = [
      "documentViewerViewport", "documentViewerTabBar", "documentViewerSidebarHost",
      "documentViewerSidebarResizeHandle", "documentViewerDropOverlay",
      "documentViewerMenu", "documentViewerPageContextMenu",
      "documentViewerTabContextMenu", "documentViewerSidebarPageContextMenu",
      "documentViewerNoteTooltip", "documentViewerLinkTooltip", "documentViewerToast"
    ]
    for (const name of expectedNames) {
      if (_count(holder.content, name) !== 1)
        failures.push(name + " expected 1, got " + _count(holder.content, name))
    }

    const seqs = _shortcuts(holder.content, [])
    const expectedSeqs = [
      "Ctrl+O", "Ctrl+S", "Ctrl+Shift+S", "Ctrl+Z", "Ctrl+Shift+Z", "Ctrl+Y",
      "Ctrl+F", "Ctrl+C", "F3", "Ctrl+G", "Ctrl+=", "Ctrl+-", "Ctrl+0", "F9",
      "Alt+1", "Alt+5", "Alt+9", "Alt+0", "Ctrl+,", "Ctrl+W", "Ctrl+D", "Ctrl+I"
    ]
    for (const seq of expectedSeqs) {
      if (!_hasSequence(seqs, seq)) failures.push("shortcut missing: " + seq)
    }
    const docGated = ["Ctrl+C", "Ctrl+W", "Ctrl+D", "Ctrl+I"]
    for (const s of seqs) {
      const seq = String(s.sequence)
      const expected = docGated.includes(seq) ? false : holder.shortcutsEnabled
      if (s.enabled !== expected)
        failures.push("shortcut gating diverged for " + seq + ": " + s.enabled)
    }

    // Key routing stays on the holder; the chrome forwards both press and release.
    const space = { key: Qt.Key_Space, isAutoRepeat: false, accepted: false }
    holder.handleKey(space)
    if (space.accepted !== true || holder.spaceHeld !== true)
      failures.push("space press did not route through holder")
    holder.spaceHeld = false

    // Focus action uses the content alias published by the window holder.
    holder.content.forceActiveFocus()

    // Menu and OCR helpers delegate through the holder to the extracted
    // QtObject: public names stay probe-visible with the same signatures.
    if (!Array.isArray(holder._ocrLanguages()))
      failures.push("_ocrLanguages did not return a list")
    if (typeof holder._ocrStatusSummary() !== "string")
      failures.push("_ocrStatusSummary did not return a string")
    if (!Array.isArray(holder._pageMenuEntries(0)))
      failures.push("_pageMenuEntries did not return a list")
    holder.contextMenuOpen = true
    holder.tabMenuOpen = true
    holder.sidebarMenuOpen = true
    holder.closeContextMenus()
    if (holder.contextMenuOpen || holder.tabMenuOpen || holder.sidebarMenuOpen)
      failures.push("closeContextMenus did not clear menu flags")

    // No document: chrome sections that depend on a document stay hidden.
    if (_count(holder.content, "documentViewerDropOverlay") !== 1)
      failures.push("drop overlay missing")
    if (holder.hasDoc !== false)
      failures.push("unexpected hasDoc")

    holder.destroy()
    return failures.length === 0 ? "OK" : "FAIL " + failures.join("; ")
  }
}
