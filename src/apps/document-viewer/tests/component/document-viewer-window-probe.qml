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

    // Signature state and actions delegate to the extracted signatures
    // component while the holder keeps authoritative properties and verbs.
    if (holder.signatures === null || holder.signatures === undefined
        || holder.signatures.win !== holder)
      failures.push("signatures component not wired to holder")
    if (holder._hasStroke([[[0.1, 0.1], [0.2, 0.2]]]) !== true)
      failures.push("_hasStroke did not accept a drawn stroke")
    if (holder._hasStroke([[[0.1, 0.1]]]) !== false)
      failures.push("_hasStroke accepted a single-point stroke")
    if (typeof holder._signatureFingerprint({ kind: "typed", text: "A" }) !== "string")
      failures.push("_signatureFingerprint did not return a string")
    if (holder._validateStoredSigningKey() !== false || holder.signatureKeyValid !== false)
      failures.push("_validateStoredSigningKey did not gate unsupported signing")

    holder.signatureLibrary = [
      { kind: "typed", text: "Ada", style: "script", color: "#1d1d1d", strokes: [], aspect: 3 }
    ]
    if (holder.useSavedSignature(0) !== true || holder.signatureText !== "Ada")
      failures.push("useSavedSignature did not adopt the saved signature")
    if (!holder.signatureMatchesCurrent(holder.signatureLibrary[0]))
      failures.push("signatureMatchesCurrent diverged after useSavedSignature")

    holder.openSignatureDialog(false, false)
    if (holder.activeDialog !== "signature" || holder.dlgSigKind !== "typed")
      failures.push("openSignatureDialog did not initialize the draft")
    holder.sigPickKind("drawn")
    holder.sigStrokeStart(0.1, 0.2)
    holder.sigStrokeMove(0.5, 0.6)
    if (!holder.signatureDraftReady)
      failures.push("drawn signature draft was not ready")
    holder.sigUndoStroke()
    if (holder.signatureDraftReady)
      failures.push("sigUndoStroke did not clear draft readiness")
    holder.sigStrokeStart(0.1, 0.2)
    holder.sigStrokeMove(0.5, 0.6)
    holder.clearSignatureDraft()
    if (holder.dlgStrokes.length !== 0 || holder.signatureDraftReady)
      failures.push("clearSignatureDraft did not reset strokes")
    holder.cancelDialog()
    holder.removeSavedSignature(0)
    if (holder.signatureLibrary.length !== 0)
      failures.push("removeSavedSignature did not remove the entry")

    // No document: chrome sections that depend on a document stay hidden.
    if (_count(holder.content, "documentViewerDropOverlay") !== 1)
      failures.push("drop overlay missing")
    if (holder.hasDoc !== false)
      failures.push("unexpected hasDoc")

    // Extracted interaction, selection, document-action and preference
    // components receive the holder as owner and keep public verbs reachable
    // through thin delegating wrappers.
    const extracted = [
      "hitTesting", "pointerActions", "selectionActions",
      "documentActions", "preferences", "documentLifecycle",
      "session", "fileActions"
    ]
    for (const name of extracted) {
      const part = holder[name]
      if (part === null || part === undefined || part.win !== holder)
        failures.push(name + " component not wired to holder")
    }
    if (holder._widgetHit(0, 10, 10) !== null
        || holder._annotHit(0, 10, 10) !== null
        || holder._linkHit(0, 10, 10) !== null)
      failures.push("hit testing did not gate on empty overlays")
    const handles = holder._resizeHandlePoints([0, 0, 10, 10])
    if (String(handles.se) !== "10,10")
      failures.push("resize handle points diverged")
    if (holder._sameLink({ uri: "https://example.org", rect: [0, 0, 1, 1] },
                         { uri: "https://example.org", rect: [0, 0, 1, 1] }) !== true)
      failures.push("_sameLink did not match identical links")
    if (holder._hasPendingRedactions() !== false)
      failures.push("_hasPendingRedactions reported marks on a clean document")
    holder.hoverNote = { text: "note", x: 1, y: 2 }
    holder.pageHoverExited()
    if (holder.hoverNote !== null || holder.hoverLinkPage !== -1)
      failures.push("pageHoverExited did not clear hover state")
    holder.selection = { page: 0, text: "abc", quads: [], rects: [] }
    holder.clearSelection()
    if (holder.selection !== null)
      failures.push("clearSelection did not clear selection")
    holder.setTool("ink")
    if (holder.tool !== "ink")
      failures.push("setTool did not activate the ink tool")
    holder.setTool("select")
    holder.draft = { kind: "ink", page: 0, points: [[0, 0]] }
    holder.pageCanceled()
    if (holder.draft !== null)
      failures.push("pageCanceled did not clear draft")
    holder.searchMatches = [{ page: 0, rects: [] }]
    holder._resetSearchResults()
    if (holder.searchMatches.length !== 0 || holder.searchCount !== 0)
      failures.push("_resetSearchResults did not clear search state")
    holder._loadPrefs()
    if (holder._prefsLoaded !== true || typeof holder._osUsername() !== "string")
      failures.push("_loadPrefs did not initialize preferences")
    holder.setCopyOnSelect(true)
    if (holder.copyOnSelect !== true)
      failures.push("setCopyOnSelect did not update preference")
    // Document lifecycle, session and file action verbs stay reachable through
    // thin holder wrappers while authoritative properties remain on the holder.
    holder.pageSizes = [{ width: 200, height: 100 }, { width: 100, height: 300 }]
    holder.pageCount = 2
    holder.viewRotation = 90
    holder._computeMaxDims()
    if (Math.round(holder.maxPageW) !== 300 || Math.round(holder.maxPageH) !== 200)
      failures.push("_computeMaxDims did not apply view rotation")
    holder.pageCount = 0
    holder.currentPage = 2
    holder.zoomMode = "custom"
    holder.customZoom = 1.25
    const view = holder._sessionView()
    if (view.page !== 2 || view.zoomMode !== "custom" || view.customZoom !== 1.25)
      failures.push("_sessionView diverged from holder state")
    holder.editedPages = { 1: true, 3: true }
    if (!holder.isPageEdited(1) || !holder.isPageEdited(3))
      failures.push("isPageEdited did not read edited pages")
    holder._shiftEditedAfterInsert(2)
    if (!holder.isPageEdited(1) || holder.isPageEdited(2) || !holder.isPageEdited(4))
      failures.push("_shiftEditedAfterInsert did not remap edited pages")
    holder._shiftEditedAfterDelete(2)
    if (holder.isPageEdited(2) || !holder.isPageEdited(3))
      failures.push("_shiftEditedAfterDelete did not remap edited pages")
    holder._remapEditedAfterMove(3, 1)
    if (!holder.isPageEdited(1) || holder.isPageEdited(3))
      failures.push("_remapEditedAfterMove did not remap edited pages")
    holder._clearEditedPages()
    if (Object.keys(holder.editedPages).length !== 0)
      failures.push("_clearEditedPages did not reset edited pages")
    if (holder._lastPageFor("") !== -1 || holder._tabPinned("") !== false)
      failures.push("empty path lookup did not gate")
    holder.lastPages = { "/tmp/a.pdf": 4 }
    if (holder._lastPageFor("/tmp/a.pdf") !== 4)
      failures.push("_lastPageFor did not return the remembered page")
    if (holder.togglePinnedTab("/tmp/a.pdf") !== true || !holder._tabPinned("/tmp/a.pdf"))
      failures.push("togglePinnedTab did not pin the path")
    if (holder.togglePinnedTab("/tmp/a.pdf") !== true || holder._tabPinned("/tmp/a.pdf"))
      failures.push("togglePinnedTab did not unpin the path")
    holder._pickerId = 1
    if (holder._startPicker("t", [], "/tmp/x.pdf", true, function() {}) !== false)
      failures.push("_startPicker ignored an already-open picker")
    holder._pickerId = 0
    holder._pickerAccept = function() {}
    holder._cancelPicker()
    if (holder._pickerId !== 0 || holder._pickerAccept !== null)
      failures.push("_cancelPicker did not clear picker state")
    holder._scheduleSessionSave()
    holder._askConfirm("Delete page", "message", "Delete", "deletePage", { page: 0 })
    if (holder.activeDialog !== "confirm" || holder.dialogData.action !== "deletePage")
      failures.push("_askConfirm did not initialize the confirmation dialog")
    holder.cancelDialog()
    if (holder.activeDialog !== "")
      failures.push("cancelDialog did not close the confirmation dialog")

    holder.destroy()
    return failures.length === 0 ? "OK" : "FAIL " + failures.join("; ")
  }
}
