pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

import "TextEditorModel.mjs" as Model

// View, settings and zoom actions for the text editor window.
//
// Extracted from TextEditorWindow.qml: every action still writes the window's
// state (`host`) and routes through the same settings panel, Vim prompt and
// find bar. The window aliases/forwards these functions so its public surface
// and keyboard routing are unchanged.
QtObject {
  id: root

  required property var host
  required property var surface
  required property var settingsPanel
  required property var dialogs
  required property var findBar

  function toggleLineNumbers() {
    root.host.showLineNumbers = !root.host.showLineNumbers
    root._persistPreferences()
    root.host._repaintDecorations()
  }

  // The gutter's width animates, but the document must not re-wrap on every
  // frame of that slide. Hold the text layout while the panel moves; the
  // settle edge pays for one reflow instead of one per frame.
  function _beginGutterSlide() {
    if (!MotionPolicy.enabled || !root.host.chromeReady) {
      root.surface.gutterSlideClockItem.stop()
      root._settleGutterSlide()
      return
    }
    // A pending large-document reflow would otherwise land mid-slide; the
    // settle edge pays for it once, after the panel has moved.
    root.surface.editorLayoutClockItem.stop()
    root.host._gutterSliding = true
    root.surface.gutterSlideClockItem.restart()
  }

  function _settleGutterSlide() {
    root.host._gutterSliding = false
    if (root.surface.viewItem.layoutWidth !== root.surface.viewItem.requestedLayoutWidth) {
      root.surface.viewItem.layoutWidth = root.surface.viewItem.requestedLayoutWidth
    }
  }

  function toggleStatusBar() {
    root.host.showStatusBar = !root.host.showStatusBar
    root._persistPreferences()
  }

  function toggleWordWrap() {
    root.host.wordWrap = !root.host.wordWrap
    root._persistPreferences()
    root.host._repaintDecorations()
    Qt.callLater(root.host._revealCursor)
  }

  function toggleTabsAsSpaces() {
    root.host.tabsAsSpaces = !root.host.tabsAsSpaces
    root._persistPreferences()
  }

  function toggleTabIndicators() {
    root.host.tabIndicators = !root.host.tabIndicators
    root._persistPreferences()
    root.host._rebuildTabDots()
  }

  function toggleAutoIndent() {
    root.host.autoIndent = !root.host.autoIndent
    root._persistPreferences()
  }

  function toggleRuledLines() {
    root.host.showRuledLines = !root.host.showRuledLines
    root._persistPreferences()
    root.host._repaintDecorations()
    Qt.callLater(root.host._revealCursor)
  }

  function toggleMargin() {
    root.host.showMargin = !root.host.showMargin
    root._persistPreferences()
    root.host._repaintDecorations()
    Qt.callLater(root.host._revealCursor)
  }

  function setMarginColumns(value) {
    const columns = Math.max(60, Math.min(120, Math.round(Number(value) || 80)))
    if (columns === root.host.marginColumns) return
    root.host.marginColumns = columns
    root._persistPreferences()
    root.host._repaintDecorations()
    Qt.callLater(root.host._revealCursor)
  }

  function setVimScrolloff(value) {
    const next = Math.max(0, Math.min(50, Math.round(Number(value) || 0)))
    if (next === root.host.vimScrolloff) return
    root.host.vimScrolloff = next
    root._persistPreferences()
    Qt.callLater(root.host._revealCursor)
  }

  function setUndoLimit(value) {
    const next = Math.max(1, Math.min(500, Math.round(Number(value) || 50)))
    if (next === root.host.undoLimit) return
    root.host.undoLimit = next
    root._persistPreferences()
    root.host._limitPending++
    TextEditorBackend.setUndoLimit(next, root.host.activeTabId, result => {
      root.host._limitPending--
      root.host._applyMeta(result.doc || root.host.activeTabId, result)
    })
  }

  function _undoHistoryLimit() {
    return Math.max(1, Math.min(500, Number(root.host.undoLimit) || 50))
  }

  function setMinimapWidth(value) {
    const next = Math.max(48, Math.min(160, Math.round(Number(value) || 72)))
    if (next === root.host.minimapWidth) return
    root.host.minimapWidth = next
    root._persistPreferences()
    root.host._repaintDecorations()
  }

  function adjustMargin(delta) {
    root.setMarginColumns(root.host.marginColumns + (Number(delta) || 0))
  }

  function toggleCurrentLine() {
    root.host.highlightCurrentLine = !root.host.highlightCurrentLine
    root._persistPreferences()
  }

  function toggleMinimap() {
    root.host.showMinimap = !root.host.showMinimap
    root._persistPreferences()
    root.host._repaintDecorations()
  }

  function setFontFamily(family) {
    const name = String(family === undefined || family === null ? "" : family)
    const resolved = Model.resolveFontFamily(name, root.host.availableFonts)
    if (resolved !== root.host.fontFamily) root._captureZoomAnchor()
    root.host.fontFamily = resolved
    root._persistPreferences()
    root.host._repaintDecorations()
    // The shared dropdown returns focus to its field while Settings is open.
    if (!root.host.settingsOpen) root.host._focusEditor()
  }

  function _validateFont() {
    // Refresh on every Settings open so a font uninstalled since the window
    // was created is detected, not only a font missing at startup.
    root.host.availableFonts = Qt.fontFamilies()
    root.host.fontFamily = Model.resolveFontFamily(root.host.fontFamily, root.host.availableFonts)
  }

  function openSettings() {
    root.host._closeChrome()
    root._validateFont()
    root.host.settingsOpen = true
    // The popup keeps the editor at its full width but gives up the keyboard
    // and pointer, so input reaches the card controls rather than the document
    // behind it.
    root.settingsPanel.focusCard()
  }

  function closeSettings() {
    root.host.settingsOpen = false
    root.settingsPanel.closeFontDropdown()
    root.host._focusEditor()
  }

  function settingChecked(id) {
    if (id === "lineNumbers") return root.host.showLineNumbers
    if (id === "ruledLines") return root.host.showRuledLines
    if (id === "margin") return root.host.showMargin
    if (id === "currentLine") return root.host.highlightCurrentLine
    if (id === "wordWrap") return root.host.wordWrap
    if (id === "tabsAsSpaces") return root.host.tabsAsSpaces
    if (id === "tabIndicators") return root.host.tabIndicators
    if (id === "autoIndent") return root.host.autoIndent
    if (id === "statusBar") return root.host.showStatusBar
    if (id === "minimap") return root.host.showMinimap
    if (id === "vim") return root.host.vimEnabled
    if (id === "autoSave") return root.host.autoSave
    return false
  }

  // A numeric settings field commits on Return and hands the keyboard back
  // to the panel: the value is done being edited, so the field should not
  // keep the caret.
  function _releaseSettingField() {
    root.settingsPanel.focusCard()
  }

  function toggleSetting(id) {
    if (id === "lineNumbers") root.toggleLineNumbers()
    else if (id === "ruledLines") root.toggleRuledLines()
    else if (id === "margin") root.toggleMargin()
    else if (id === "currentLine") root.toggleCurrentLine()
    else if (id === "wordWrap") root.toggleWordWrap()
    else if (id === "tabsAsSpaces") root.toggleTabsAsSpaces()
    else if (id === "tabIndicators") root.toggleTabIndicators()
    else if (id === "autoIndent") root.toggleAutoIndent()
    else if (id === "statusBar") root.toggleStatusBar()
    else if (id === "minimap") root.toggleMinimap()
    else if (id === "vim") root.toggleVim()
    else if (id === "autoSave") root.toggleAutoSave()
  }

  function toggleAutoSave() {
    root.host.autoSave = !root.host.autoSave
    root._persistPreferences()
    TextEditorBackend.setAutoSave(root.host.autoSave)
    if (root.host.autoSave) root.host.notify("Auto Save on")
  }

  function toggleVim() {
    if (root.host.vimEnabled) {
      root.host._sendVimSetEnabled(false, root.host.editor.cursorPosition)
      root.host.vimEnabled = false
      root._persistPreferences()
      root.host._focusEditor()
      return
    }
    // The quit-command confirmation is a one-time gate. Once answered it is
    // remembered in the state file, so enabling again is immediate.
    if (root.host.vimConfirmed) root._enableVim()
    else root.openVimPrompt()
  }

  function _enableVim() {
    root.host.vimEnabled = true
    // The prompt closes the Settings dock before asking. Confirmation is
    // therefore silent unless the window itself confirms the mode is live.
    root.host.notify("Vim mode enabled")
    root.host._sendVimSetEnabled(true, root.host.editor.cursorPosition)
    root._persistPreferences()
    root.host._focusEditor()
  }

  function openVimPrompt() {
    root.host._vimPromptFromSettings = root.host.settingsOpen
    root.host._closeChrome()
    root.host.vimPromptValue = ""
    root.host.vimPromptError = ""
    root.host.vimPromptOpen = true
    root.dialogs.focusVimPrompt()
  }

  function cancelVimPrompt() {
    const fromSettings = root.host._vimPromptFromSettings
    root.host._vimPromptFromSettings = false
    root.host.vimPromptOpen = false
    root.host.vimPromptValue = ""
    root.host.vimPromptError = ""
    // Cancel returns to the surface that asked the question. Enabling Vim is
    // a Settings action, so the dock comes back instead of disappearing.
    root.host.settingsOpen = fromSettings
    root.host._focusEditor()
  }

  function confirmVimPrompt() {
    const value = root.host.vimPromptValue.trim()
    const valid = [":q!", ":q", ":qa!", ":qa", ":quit", ":quit!", "ZQ"]
    if (valid.indexOf(value) === -1) {
      root.host.vimPromptError = "That is not the quit-without-changes command."
      return false
    }
    root.host._vimPromptFromSettings = false
    root.host.vimPromptOpen = false
    root.host.vimPromptValue = ""
    root.host.vimPromptError = ""
    root.host.vimConfirmed = true
    root._enableVim()
    return true
  }

  function toggleFocusMode() {
    root.host.focusMode = !root.host.focusMode
    if (root.host.focusMode) root.host._closeChrome()
    root.host._focusEditor()
  }

  function _captureZoomAnchor() {
    if (root.host.editor === null || root.host.editor === undefined) return
    const rect = root.host.editor.positionToRectangle(root.host.displayCursorPosition)
    root.host._zoomAnchorY = root.host.editor.y + rect.y - root.surface.viewItem.contentY
    root.host._zoomAnchorX = root.host.editor.x + rect.x - root.surface.viewItem.contentX
    root.host._zoomAnchorPending = true
  }

  function _applyZoomAnchor() {
    if (!root.host._zoomAnchorPending || root.host.editor === null || root.host.editor === undefined) return
    root.host._zoomAnchorPending = false
    const rect = root.host.editor.positionToRectangle(root.host.displayCursorPosition)
    const maxY = Math.max(0, root.surface.viewItem.contentHeight - root.surface.viewItem.height)
    const targetY = Math.max(0, Math.min(maxY, root.host.editor.y + rect.y - root.host._zoomAnchorY))
    root.host._scrollTarget = targetY
    root.surface.viewItem.contentY = targetY
    if (!root.host.wordWrap) {
      const maxX = Math.max(0, root.surface.viewItem.contentWidth - root.surface.viewItem.width)
      root.surface.viewItem.contentX = Math.max(0, Math.min(maxX, root.host.editor.x + rect.x - root.host._zoomAnchorX))
    }
  }

  function zoomBy(direction) {
    const next = Model.stepFontSize(root.host.fontSize, direction)
    if (next === root.host.fontSize) return
    root._captureZoomAnchor()
    root.host.fontSize = next
    root._persistPreferences()
    root.host._repaintDecorations()
  }

  function resetZoom() {
    if (root.host.fontSize === 13) return
    root._captureZoomAnchor()
    root.host.fontSize = 13
    root._persistPreferences()
    root.host._repaintDecorations()
  }

  // The app menu and Settings are both top-level chrome. Opening the menu
  // from the bar closes the dock first, so the two never stack.
  function toggleMenu() {
    const opening = !root.host.menuOpen
    if (opening) root.closeSettings()
    root.host.menuOpen = opening
    if (!opening) root.host._focusEditor()
  }

  function runMenu(id) {
    root.host.menuOpen = false
    if (id === "new") root.host.requestNew()
    else if (id === "open") root.host.requestOpen()
    else if (id === "save") root.host.save()
    else if (id === "saveAs") root.host.saveAs()
    else if (id === "undo") root.host.undo()
    else if (id === "redo") root.host.redo()
    else if (id === "find") root.findBar.openFind("find")
    else if (id === "replace") root.findBar.openFind("replace")
  }

  // ---------------------------------------------------------------- preferences

  function _loadPreferences() {
    let state = null
    try { state = ShellState.section("textEditor") } catch (e) { state = null }
    if (state === null || state === undefined) return
    if (typeof state.lineNumbers === "boolean") root.host.showLineNumbers = state.lineNumbers
    if (typeof state.statusBar === "boolean") root.host.showStatusBar = state.statusBar
    if (typeof state.wordWrap === "boolean") root.host.wordWrap = state.wordWrap
    if (typeof state.tabsAsSpaces === "boolean") root.host.tabsAsSpaces = state.tabsAsSpaces
    if (typeof state.tabIndicators === "boolean") root.host.tabIndicators = state.tabIndicators
    if (typeof state.autoIndent === "boolean") root.host.autoIndent = state.autoIndent
    if (typeof state.ruledLines === "boolean") root.host.showRuledLines = state.ruledLines
    if (typeof state.margin === "boolean") root.host.showMargin = state.margin
    root.host.marginColumns = Math.max(60, Math.min(120,
      Number(state.marginColumns) || 80))
    if (typeof state.currentLine === "boolean") root.host.highlightCurrentLine = state.currentLine
    if (typeof state.minimap === "boolean") root.host.showMinimap = state.minimap
    root.host.minimapWidth = Math.max(48, Math.min(160,
      Number(state.minimapWidth) || 72))
    if (typeof state.vim === "boolean") root.host.vimEnabled = state.vim
    if (typeof state.autoSave === "boolean") root.host.autoSave = state.autoSave
    root.host.vimConfirmed = state.vimConfirmed === true
    root.host.vimScrolloff = Math.max(0, Math.min(50,
      Number(state.vimScrolloff) || 3))
    root.host.undoLimit = Math.max(1, Math.min(500,
      Number(state.undoLimit ?? state.vimUndoLimit) || 50))
    root.host.fontSize = Model.clampFontSize(state.fontSize)
    root.host.fontFamily = Model.resolveFontFamily(state.fontFamily, root.host.availableFonts)
  }

  function _persistPreferences() {
    try {
      ShellState.updateSection("textEditor", {
        lineNumbers: root.host.showLineNumbers,
        statusBar: root.host.showStatusBar,
        wordWrap: root.host.wordWrap,
        tabsAsSpaces: root.host.tabsAsSpaces,
        tabIndicators: root.host.tabIndicators,
        autoIndent: root.host.autoIndent,
        ruledLines: root.host.showRuledLines,
        margin: root.host.showMargin,
        marginColumns: root.host.marginColumns,
        currentLine: root.host.highlightCurrentLine,
        minimap: root.host.showMinimap,
        minimapWidth: root.host.minimapWidth,
        vim: root.host.vimEnabled,
        autoSave: root.host.autoSave,
        vimConfirmed: root.host.vimConfirmed,
        vimScrolloff: root.host.vimScrolloff,
        undoLimit: root.host.undoLimit,
        fontSize: root.host.fontSize,
        fontFamily: root.host.fontFamily
      })
    } catch (e) { }
  }
}
