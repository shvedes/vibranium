pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import qs.common
import "../../../common/text/FileUri.js" as FileUri
import "TextEditorModel.mjs" as Model
import "TextEditorHistory.mjs" as History
import "TextEditorVim.js" as Vim

// A plain-text editor window. Like Paint and Canvas, the root is a holder
// rather than the window itself: a Window declared inside a QQuickItem is a
// rendered surface inside that item instead of a native toplevel, so the
// window is a property of this QtObject and the controller loads it.
QtObject {
  id: root

  property Window window: nativeWindow
  property var controller: null
  property bool _presented: false

  // Document
  property string currentPath: ""
  property string savedText: ""
  onSavedTextChanged: root._refreshDiff()
  property bool dirty: false
  property bool _loading: false
  property bool _closing: false
  property bool _useVirtualEditor: false
  property int _searchRevision: 0
  readonly property var editor: root._useVirtualEditor ? virtualInput : nativeInput
  property string _readingPath: ""
  property var _openQueue: []
  signal fileOpened(string path)

  // Open documents. Each tab keeps its own text, path, viewport and Vim undo
  // state; the window properties above are the active tab projected for the
  // rest of the surface.
  property var tabs: []
  // The active document is identified by its id; its position is a projection
  // of the strip. A removal or reorder therefore cannot leave the two facts
  // disagreeing, which would project edits into the wrong tab record.
  readonly property int activeTabIndex: {
    for (let i = 0; i < root.tabs.length; i++) {
      if (root.tabs[i].id === root.activeTabId) return i
    }
    return -1
  }
  property string activeTabId: ""
  property int _tabSeq: 0
  property string pendingTabId: ""
  onActiveTabIdChanged: Qt.callLater(root._revealActiveTab)
  readonly property bool anyDirty: {
    for (let i = 0; i < root.tabs.length; i++) {
      if (root.tabs[i].dirty === true) return true
    }
    return false
  }

  // View preferences
  property bool showLineNumbers: true
  property bool showStatusBar: true
  property bool wordWrap: true
  // A tab key types the two-space indent step unless the document should keep
  // literal tab characters. Opened files are never rewritten either way.
  property bool tabsAsSpaces: true
  property bool tabIndicators: false
  // Enter carries the current line's leading whitespace onto the new line.
  property bool autoIndent: true
  property bool showRuledLines: false
  property bool showMargin: false
  property int marginColumns: 80
  property bool highlightCurrentLine: false
  property bool showMinimap: false
  property int minimapWidth: 72
  property int fontSize: 13
  property string fontFamily: Model.DEFAULT_FONT_FAMILY
  property bool vimEnabled: false
  // Set once the quit-command prompt has been answered. Later Vim toggles
  // enable directly; the state file carries it across restarts.
  property bool vimConfirmed: false
  property int vimScrolloff: 3
  // Shared undo depth, also available via Vim's undolevels.
  property int undoLimit: 50
  property bool vimPromptOpen: false
  property string vimPromptValue: ""
  property string vimPromptError: ""
  property bool _vimPromptFromSettings: false
  property bool settingsOpen: false
  property bool fontMenuOpen: false
  property string fontFilter: ""
  // Row the arrow keys are sitting on in the open font list. Reset whenever
  // the query changes, so the next Down starts at the top match again.
  property int fontHighlight: 0
  // True while the field carries the user's query instead of the current
  // family name. Closing the list hands the field back to the family name.
  property bool _fontTyping: false
  property bool focusMode: false
  readonly property string editorFont: Model.resolveFontFamily(root.fontFamily, root.availableFonts)
  property var availableFonts: []
  readonly property var fontChoices: Model.monospaceFontChoices(root.availableFonts)
  readonly property bool marginActive: root.showMargin
  readonly property real marginWidth: Math.max(1,
    root.marginColumns * editorMetrics.averageCharacterWidth)
  // TextEdit has no lineHeight override. Measure a real cursor cell instead
  // of trusting FontMetrics.height: the two can differ by a pixel, which is
  // enough for the paper rules to slide off the text further down the page.
  readonly property int editorLineHeight: {
    // positionToRectangle() is not an observable property, so the layout key
    // is read here: a font, zoom or document change re-runs this measurement
    // only through that dependency. The revision re-runs it after the layout
    // pass has applied the change; in the changing turn the document still
    // reports the previous cell.
    const layoutKey = root.layoutKey
    const revision = root._layoutRevision
    const measured = editor !== null && layoutKey !== ""
      ? editor.positionToRectangle(0).height : 0
    return Math.max(1, Math.round(measured > 0 ? measured : editorMetrics.height))
  }

  // Find and replace
  property bool findOpen: false
  property string findMode: "find"
  property string findQuery: ""
  property string replaceQuery: ""
  property string gotoQuery: ""

  // Vim
  property var vimState: Vim.initial("", 0)
  property bool _vimApplying: false
  property var _undoStack: []
  property var _redoStack: []
  readonly property bool vimActive: root.vimEnabled
    && !root.closePromptOpen && !root.externalPickerOpen
    && !root.vimPromptOpen
  readonly property bool vimCursorBlock: root.vimEnabled
    && root.vimState.mode !== "insert"
  readonly property bool vimVisualMode: root.vimEnabled
    && (root.vimState.mode === "visual" || root.vimState.mode === "visualLine")

  // Chrome
  property bool menuOpen: false
  property bool closePromptOpen: false
  property string pendingAction: ""
  property string toast: ""
  property bool toastActive: false
  property string statusMessage: ""
  property var _pickerAccept: null
  property bool chromeReady: false
  readonly property real settingsDockWidth: 318
  readonly property int chromeHoverBand: 30
  readonly property bool hoverNearTop: root.focusMode && chromeHover.hovered
    && chromeHover.point.position.y <= root.chromeHoverBand
  readonly property bool hoverNearBottom: root.focusMode && chromeHover.hovered
    && chromeHover.point.position.y >= content.height - root.chromeHoverBand
  readonly property bool topBarHovered: topBarHover.hovered
  readonly property bool statusBarHovered: statusBarHover.hovered
  readonly property bool topBarShown: !root.focusMode || root.hoverNearTop
    || root.topBarHovered || root.menuOpen || root.findOpen
  readonly property bool statusBarShown: (root.showStatusBar || root.vimCommandMode)
    && (!root.focusMode || root.hoverNearBottom || root.statusBarHovered
      || root.vimCommandMode)
  // Invalidation key for TextEdit's internal layout. Reading it in a binding
  // that measures the document re-runs that measurement when the font, the
  // zoom or the text changes. The family name is part of the key: two faces
  // can have names of equal length and different cell heights.
  readonly property string layoutKey: root.editorFont + "|" + root.fontSize
    + "|" + root._lineStarts.length
  // TextEdit applies a font or width change in a later layout pass. The
  // deferred revision re-measures the cell after that pass; measuring in the
  // change's own turn returns the previous layout.
  property int _layoutRevision: 0
  function _scheduleLayoutMeasure() { layoutMeasureClock.restart() }
  property real _scrollTarget: 0
  // Text rows travelled by one mouse-wheel detent.
  readonly property int wheelRows: 8
  // A mouse that reports no angle detent sends about one text line of pixel
  // delta per notch; this restores a detent's travel. Touchpads are untouched.
  readonly property int mouseWheelPixelScale: 4
  // Last wheel event as the editor saw it. Read through the app's status IPC
  // so a live session can be diagnosed without a debugger.
  property string wheelDebug: ""
  property real _lastWheelAt: 0
  // Caret position in the document, not on screen. The glide lives on these
  // two values; the viewport offset is subtracted afterwards, so scrolling
  // moves the caret with the text instead of dragging it behind. The
  // current-line band reads the same pair and stays welded to the caret.
  // Every input that reflows the document invalidates the cell. The key is
  // read in the binding for its dependency, not for its value.
  readonly property string cursorCellKey: root.layoutKey + "|" + root.wordWrap
    + "|" + view.width + "|" + view.layoutWidth + "|" + root._layoutRevision
  readonly property var cursorCell: {
    const key = root.cursorCellKey
    return editor === null ? null
      : editor.positionToRectangle(root.displayCursorPosition)
  }
  property real _cursorDocX: root.cursorCell === null ? 0 : root.cursorCell.x
  property real _cursorDocY: root.cursorCell === null ? 0 : root.cursorCell.y
  property bool _followingCursorScroll: false
  property bool _writingCursorScroll: false
  property real _cursorScrollScale: 1
  property real _cursorScrollOffset: 0
  property real _cursorScrollEnd: 0
  on_CursorDocYChanged: root._stepCursorScroll()
  // Loading a document moves the caret to a position unrelated to the old
  // one; the glide belongs to cursor motion inside one document only.
  property bool _cursorGlide: true
  // A fast typist outruns a gliding caret: while text is being inserted the
  // caret jumps with the edit, and the glide returns once typing pauses.
  property bool _typing: false
  property real _cursorVisualHeight: 1
  property bool _caretBlinkOn: true
  // A change bar slides in from the window edge, and any bar it replaces
  // slides back out, over this long.
  readonly property int diffSlideMs: 140
  property var _diffSlides: []
  property var _diffLeaving: ({})

  Behavior on _cursorDocX {
    enabled: root._cursorGlide && !root._typing
      && MotionPolicy.enabled && root.chromeReady
    Glide {}
  }
  Behavior on _cursorDocY {
    enabled: root._cursorGlide && !root._typing
      && MotionPolicy.enabled && root.chromeReady
    Glide {}
  }

  readonly property int largeDocumentChars: 200000
  property bool _largeDocument: false
  property bool _statsStale: false
  property int _analysisRevision: 0
  readonly property bool _analysisBusy: analysisProcess.running
  property var _largeDiffRuns: []
  property var _pendingDiffRuns: null
  property var _largeDiffSlides: ({})
  readonly property int historyCharsInMemory: 16000000
  property int _historyCursor: 0
  property int _keyEditCursor: -1
  property double _historyAt: 0
  property bool _insertHistoryOpen: false
  property bool _historyChanged: false
  property var _historyFiles: null
  readonly property string _historyPath: TextEditorApp.historyPath

  property var _lineStarts: [0]
  property string _indexedText: ""
  // Rules the last ruled-line paint produced. Reading it keeps the viewport
  // bound observable: a painter that walked the document would report one row
  // per text line however little of it is on screen.
  property int _ruledRows: 0
  // One diff mark per document line, for the gutter's change bars.
  property var _diffMarks: []

  readonly property int lineCount: root._lineStarts.length
  // Visual mode's native selection cursor sits at the range end, which is
  // not always the active Vim end. Status and the current-line band follow
  // the active end instead.
  readonly property int displayCursorPosition: root.vimVisualMode
    ? root.vimState.cursor : (editor === null ? 0 : editor.cursorPosition)
  readonly property int cursorLine: Model.lineForOffset(root._lineStarts,
    root.displayCursorPosition)
  readonly property int cursorColumn: editor === null ? 1
    : root.displayCursorPosition - Model.lineOffset(root._lineStarts, root.cursorLine - 1) + 1
  readonly property int selectedChars: editor === null ? 0 : editor.selectedText.length
  property int wordCount: 0
  readonly property int lineDigits: String(root.lineCount).length
  // Reserve room for the change bars and their right divider.
  readonly property real gutterWidth: root.showLineNumbers
    ? Math.max(32, Math.ceil(root.lineDigits * editorMetrics.averageCharacterWidth) + 16) : 10
  property real gutterWidthAnimated: root.gutterWidth
  // True while the gutter's width animation runs. The text layout is held for
  // that window: re-wrapping the document on every frame of the slide is what
  // made the panel stutter.
  property bool _gutterSliding: false
  // Tab dots, in content coordinates. A fixed pool of items rides inside the
  // Flickable, so scrolling never repaints a viewport-sized canvas.
  property var _tabDots: []
  property int _tabDotFirst: -1
  readonly property bool canUndo: root._undoStack.length > 0
  readonly property bool canRedo: root._redoStack.length > 0
  // Save writes an existing file. An untitled buffer has nothing to write
  // over, so the toolbar leaves only Save As live for it.
  readonly property bool canSave: root.dirty && root.currentPath !== ""
    && !root.externalPickerOpen
  readonly property bool externalPickerOpen: filePicker.running
  readonly property bool modalOpen: root.closePromptOpen
    || root.externalPickerOpen || root.vimPromptOpen
  readonly property bool shortcutsEnabled: TextEditorApp.visible && !root.modalOpen
  readonly property string title: root.currentPath === ""
    ? "Text Editor - Untitled" : "Text Editor - " + Model.titleForPath(root.currentPath)
  readonly property bool vimSearchCommand: root.vimEnabled
    && root.vimState.mode === "command"
    && (root.vimState.commandPrefix === "/" || root.vimState.commandPrefix === "?")
  readonly property string vimModeLabel: root.vimState.mode === "visualLine" ? "V-LINE"
    : root.vimState.mode === "command" ? (root.vimSearchCommand ? "SEARCH" : "COMMAND")
    : String(root.vimState.mode).toUpperCase()
  // The partial command Vim would echo on its command line: counts, a
  // register, an operator and the pending motion key. Showing it in the
  // status bar makes sequences such as 2d/"ay/df visible while they are
  // still ambiguous.
  readonly property string vimPendingKeys: {
    if (!root.vimEnabled) return ""
    const state = root.vimState
    let out = ""
    if (state.registerName !== "") out += '"' + state.registerName
    if (state.operator !== "") {
      const count = Number(state.opCount) || 1
      if (count > 1) out += String(count)
      out += state.operator
    } else {
      out += String(state.count || "")
    }
    if (state.pending === "textObject") out += state.pendingArg
    else if (state.pending === "find") out += state.pendingArg
    else if (state.pending === "replace") out += "r"
    else if (state.pending === "g") out += "g"
    else if (state.pending === "operatorG") out += "g"
    else if (state.pending === "Z") out += "Z"
    else if (state.pending === "register") out += '"'
    return out
  }
  readonly property color vimModeColor: root.vimState.mode === "insert"
    ? Ui.solid("green")
    : root.vimSearchCommand ? Ui.solid("blue")
    : root.vimState.mode === "visual" || root.vimState.mode === "visualLine"
      ? Ui.solid("purple")
    : root.vimState.mode === "command" ? Ui.solid("yellow")
    : Ui.solid("accent")
  readonly property string displayPath: Model.displayPath(root.currentPath, Paths.home)
  property int documentBytes: 0
  readonly property bool vimCommandMode: root.vimEnabled
    && root.vimState.mode === "command"
  readonly property string vimSearchQuery: root.vimSearchCommand
    ? root.vimState.command : String(root.vimState.highlightSearch || "")
  readonly property var vimSearchMatches: root.vimSearchQuery === "" ? []
    : root._searchMatches(root.vimSearchQuery, /[A-Z]/.test(root.vimSearchQuery))
  // The status bar's match readout is not Vim-only: the find card supplies
  // the query when it is the surface in use. It is a projection of the
  // current search, never an input of its own.
  readonly property bool searchStatusFind: root.findOpen && root.findQuery !== ""
  readonly property bool searchStatusVim: !root.searchStatusFind
    && root.vimSearchQuery !== ""
  readonly property string searchStatusQuery: root.searchStatusFind
    ? root.findQuery : (root.searchStatusVim ? root.vimSearchQuery : "")
  readonly property var searchStatusMatches:
    root.searchStatusVim ? root.vimSearchMatches
    : (root.searchStatusQuery === "" ? []
      : root._searchMatches(root.searchStatusQuery, false))
  // A selection sits on the match it belongs to, but TextEdit parks
  // cursorPosition at its end; the module counts from the start either way.
  readonly property int searchStatusCursor: editor !== null
    && editor.selectedText.length > 0 ? editor.selectionStart
    : root.displayCursorPosition
  // 1-based index of the match under the cursor, or the next one below it
  // (wrapping), so the readout matches what n/N would visit next.
  readonly property int searchStatusIndex: {
    const list = root.searchStatusMatches
    if (list.length === 0) return 0
    const at = root.searchStatusCursor
    for (let i = 0; i < list.length; i++) {
      const match = list[i]
      if (match.start <= at && at < match.start + Math.max(1, match.length)) return i + 1
    }
    for (let i = 0; i < list.length; i++) if (list[i].start > at) return i + 1
    return 1
  }

  readonly property var fontMenuEntries: root.fontChoices.map(function(family) {
    return { id: family, label: family === Model.DEFAULT_FONT_FAMILY
      ? "Monospace (default)" : family }
  })
  readonly property var filteredFontEntries: {
    const needle = root.fontFilter.trim().toLowerCase()
    return needle === "" ? root.fontMenuEntries
      : root.fontMenuEntries.filter(function(entry) {
        return String(entry.label).toLowerCase().indexOf(needle) !== -1
      })
  }

  // What the picker shows while the field is not carrying a query.
  readonly property string fontLabel: root.fontFamily === Model.DEFAULT_FONT_FAMILY
    ? "Monospace (default)" : root.fontFamily
  property point _fontMenuPoint: Qt.point(0, 0)
  property real _fontMenuHeight: 240

  readonly property var menuEntries: [
    { id: "new", label: "New", icon: "text" },
    { id: "open", label: "Open", icon: "file-folder" },
    { id: "save", label: "Save", icon: "save", enabled: root.canSave },
    { id: "saveAs", label: "Save as", icon: "save-all" },
    { separator: true },
    { id: "undo", label: "Undo", icon: "undo-2", enabled: root.canUndo },
    { id: "redo", label: "Redo", icon: "redo-2", enabled: root.canRedo },
    { separator: true },
    { id: "find", label: "Find text", icon: "text-search" },
    { id: "replace", label: "Replace text", icon: "replace" }
  ]

  Component.onCompleted: {
    root.availableFonts = Qt.fontFamilies()
    root._initTabs()
    root._loadPreferences()
    // Legacy snapshots have no saved-content fingerprint to validate.
    const legacy = ShellState.section("textEditorFiles")
    if (legacy && Object.keys(legacy).length > 0) ShellState.setSection("textEditorFiles", {})
    root._refreshDocumentStats()
    if (root.window !== null && root.window !== undefined) root._focusEditor()
  }

  onFontSizeChanged: {
    root._repaintDecorations()
    root._scheduleLayoutMeasure()
  }
  onEditorFontChanged: root._scheduleLayoutMeasure()
  onWordWrapChanged: root._scheduleLayoutMeasure()
  on_LineStartsChanged: root._scheduleLayoutMeasure()
  on_LayoutRevisionChanged: root._repaintScrolling()
  // The width animation has no completion signal of its own, so the target
  // change is the edge that starts a slide and arms its settle timer.
  onGutterWidthChanged: root._beginGutterSlide()
  onFontFilterChanged: root.fontHighlight = 0
  onDirtyChanged: {
    if (root._loading || root.activeTabIndex < 0) return
    const next = root.tabs.slice()
    const tab = next[root.activeTabIndex]
    next[root.activeTabIndex] = Object.assign({}, tab, { dirty: root.dirty })
    root.tabs = next
  }
  onCurrentPathChanged: {
    root._syncActiveTab()
    root._refreshDiff()
  }
  onVimSearchQueryChanged: vimSearchOverlay.requestPaint()
  // Canvas paints are imperative: a palette swap reaches them only through
  // an explicit repaint, unlike every colour binding in the tree.
  readonly property var themePalette: Theme.colors
  onThemePaletteChanged: root._repaintDecorations()

  Behavior on gutterWidthAnimated {
    enabled: MotionPolicy.enabled && root.chromeReady
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }

  Component.onDestruction: {
    toastClock.stop()
    statusClock.stop()
    if (filePicker.running) filePicker.running = false
  }

  onVimEnabledChanged: {
    if (!root.vimEnabled) {
      root._followingCursorScroll = false
      root._exitVimInsert()
    }
  }

  // ---------------------------------------------------------------- lifecycle

  function _focusEditor() {
    if (!root._closing && editor !== null && editor !== undefined) editor.forceActiveFocus()
  }

  function prepareForUnload() {
    root._closing = true
    root._invalidateDocumentAnalysis()
    editorLayoutClock.stop()
    analysisProcess.running = false
  }

  // TextEdit's built-in blink is tied to its own cursor painting, which the
  // custom delegate replaces. Own the beam clock so typing and cursor motion
  // restart a solid caret and the idle caret blinks on a predictable cadence.
  function _kickCaretBlink() {
    root._caretBlinkOn = true
    if (!root.vimEnabled && editor !== null && editor.activeFocus) caretBlink.restart()
  }

  function acceptPendingRequest() {
    const first = !root._presented
    root._presented = true
    if (!first || root._closing) return
    const request = TextEditorApp.takeRequest()
    if (request === null || request === undefined) return
    if (request.kind === "open" && request.path) root.openFile(request.path)
    else if (request.kind === "new") root.newDocument()
  }

  // The window's transient surfaces all borrow the same keyboard, so at most
  // one is open at a time. Every entry point retires the others through this
  // one action instead of closing a hand-picked subset.
  function _closeChrome() {
    root.findOpen = false
    root.menuOpen = false
    root.settingsOpen = false
    root.fontMenuOpen = false
  }

  function requestClose() {
    if (root.externalPickerOpen) return false
    root._closeChrome()
    if (!root.anyDirty) {
      TextEditorApp.hide()
      return true
    }
    root.pendingAction = "close"
    root.pendingTabId = ""
    root.closePromptOpen = true
    return false
  }

  function _makeTab(value, path) {
    const text = Model.normalize(value)
    const target = String(path || "")
    const history = root._readUndoHistory(target, text)
    return {
      id: "tab-" + (++root._tabSeq),
      path: target,
      text: text,
      savedText: text,
      dirty: false,
      cursor: 0,
      scrollX: 0,
      scrollY: 0,
      vimState: Vim.initial(text, 0),
      undo: history.undo,
      redo: history.redo
    }
  }

  function _initTabs() {
    if (root.tabs.length > 0) return
    const tab = root._makeTab(root._documentText(), root.currentPath)
    root.tabs = [tab]
    root.activeTabId = tab.id
  }

  function _activeTab() {
    if (root.activeTabIndex < 0 || root.activeTabIndex >= root.tabs.length) return null
    return root.tabs[root.activeTabIndex]
  }

  // The root document properties are the projection; tab records own the
  // durable copy. A new array reference is what the strip's Repeater watches.
  function _syncActiveTab() {
    if (root._loading || root.tabs.length === 0) return
    const index = root.activeTabIndex
    if (index < 0 || index >= root.tabs.length) return
    const tab = root.tabs[index]
    // Build the new record rather than writing fields into the object the
    // strip already holds. An in-place write leaves delegates reading a
    // half-updated record, and QML cannot notify them of a field write.
    const updated = Object.assign({}, tab, {
      path: root.currentPath,
      text: editor === null ? tab.text : root._documentText(),
      savedText: root.savedText,
      dirty: root.dirty,
      cursor: editor === null ? 0 : editor.cursorPosition,
      scrollX: view.contentX,
      scrollY: view.contentY,
      vimState: root.vimState,
      undo: root._undoStack,
      redo: root._redoStack,
      historyChanged: root._historyChanged
    })
    const next = root.tabs.slice()
    next[index] = updated
    root.tabs = next
  }

  function _stashActiveTab() {
    if (root.tabs.length === 0) return
    if (root.activeTabId === "") return
    root._persistUndoNow()
    root._syncActiveTab()
  }

  function _loadTab(tab) {
    if (tab === null || tab === undefined) return
    root._loading = true
    root._cursorGlide = false
    root._installDocument(tab.text)
    root.currentPath = tab.path
    root.savedText = tab.savedText
    root.dirty = tab.dirty === true
    const limit = root._undoHistoryLimit()
    const undo = tab.undo || []
    const redo = tab.redo || []
    root._undoStack = undo.slice(-limit)
    root._redoStack = redo.slice(-limit)
    root._historyChanged = tab.historyChanged === true || undo.length > limit || redo.length > limit
    root._breakHistoryGroup()
    const cursor = Math.max(0, Math.min(tab.text.length, Number(tab.cursor) || 0))
    const savedVim = tab.vimState || Vim.initial(tab.text, cursor)
    root.vimState = Object.assign({}, savedVim, { text: tab.text, cursor: cursor })
    // Visual and command modes are transient interactions with one document;
    // loading another tab must not leave a selection or command line pointing
    // at text the user is no longer looking at.
    if (root.vimState.mode === "visual" || root.vimState.mode === "visualLine"
        || root.vimState.mode === "command") {
      root.vimState = Object.assign({}, root.vimState, {
        mode: "normal", anchor: cursor, count: "", operator: "",
        pending: "", command: "", commandCursor: 0, message: ""
      })
    }
    editor.cursorPosition = cursor
    root._historyCursor = cursor
    editor.deselect()
    view.contentX = Math.max(0, Number(tab.scrollX) || 0)
    scrollAnimation.stop()
    view.contentY = Math.max(0, Number(tab.scrollY) || 0)
    root._scrollTarget = view.contentY
    // A tab restored from disk already carries its persisted history. An
    // in-session tab keeps its live stacks above.
    root._cursorGlide = true
    root._loading = false
    root._refreshDocumentAnalysis(tab.text)
    root._repaintDecorations()
    Qt.callLater(root._revealCursor)
    Qt.callLater(root._focusEditor)
  }

  function _activateTab(index) {
    const target = Math.max(0, Math.min(root.tabs.length - 1, Math.floor(Number(index) || 0)))
    if (root.tabs.length === 0) return false
    const tab = root.tabs[target]
    if (tab.id === root.activeTabId) {
      root._focusEditor()
      return true
    }
    root._stashActiveTab()
    root.activeTabId = tab.id
    root._loadTab(tab)
    Qt.callLater(root._revealActiveTab)
    return true
  }

  // Alt+1..9: the tab number is the position in the strip, 1-based.
  function _activateTabNumber(number) {
    const index = Math.floor(Number(number) || 0) - 1
    if (index < 0 || index >= root.tabs.length) return
    root._activateTab(index)
  }

  function _addTab(value, path, activate) {
    const tab = root._makeTab(value, path)
    const list = root.tabs.slice()
    list.push(tab)
    root.tabs = list
    if (activate !== false) root._activateTab(list.length - 1)
    return tab
  }

  function newDocument() {
    const active = root._activeTab()
    if (root.tabs.length === 1 && active !== null && active.path === ""
        && active.text === "" && active.dirty !== true) {
      root._focusEditor()
      return true
    }
    root._addTab("", "", true)
    root._closeChrome()
    return true
  }

  function requestNew() {
    root.newDocument()
  }

  function requestOpen() {
    root.openPicker()
  }

  function _removeTab(id) {
    const index = root.tabs.findIndex(function(tab) { return tab.id === id })
    if (index < 0) return false
    const active = id === root.activeTabId
    if (active) root._persistUndoNow()
    const list = root.tabs.slice()
    list.splice(index, 1)
    root.tabs = list
    if (!active) return true
    // The removed tab's editor contents must not be stashed into whichever
    // tab becomes active next. Load the survivor directly and skip the
    // projection write that belongs to switching away from a live tab.
    root.activeTabId = ""
    if (list.length === 0) {
      TextEditorApp.hide()
      return true
    }
    const next = list[Math.min(index, list.length - 1)]
    root.activeTabId = next.id
    root._loadTab(next)
    Qt.callLater(root._revealActiveTab)
    return true
  }

  function closeTabAt(id) {
    const index = root.tabs.findIndex(function(tab) { return tab.id === id })
    if (index < 0) return false
    if (id !== root.activeTabId) root._activateTab(index)
    if (root.dirty) {
      root.pendingAction = "closeTab"
      root.pendingTabId = id
      root.closePromptOpen = true
      return false
    }
    return root._removeTab(id)
  }

  function confirmDiscard() {
    const action = root.pendingAction
    const tabId = root.pendingTabId
    root.closePromptOpen = false
    root.pendingAction = ""
    root.pendingTabId = ""
    if (action === "closeTab") root._removeTab(tabId)
    else if (action === "close") TextEditorApp.hide()
  }

  function confirmSave() {
    // A save with no path opens the picker; saveTo finishes the pending action
    // once the file is actually written.
    return root.save()
  }

  function cancelPrompt() {
    root.pendingAction = ""
    root.pendingTabId = ""
    root.closePromptOpen = false
    root._focusEditor()
  }

  function _fadeInContent() {
    if (!MotionPolicy.enabled) return
    // The virtual editor paints a window of paragraphs, so the overlay has
    // the same render cost regardless of the number of lines on disk.
    contentVeil.opacity = 1
    contentFade.restart()
  }

  function _setText(value, path) {
    root._persistUndoNow()
    const text = Model.normalize(value)
    root._loading = true
    root._cursorGlide = false
    root._installDocument(text)
    root.currentPath = String(path || "")
    root.savedText = text
    root.dirty = false
    root.vimState = Vim.initial(text, 0)
    const history = root._readUndoHistory(root.currentPath, text)
    root._undoStack = history.undo
    root._redoStack = history.redo
    root._historyChanged = false
    root._breakHistoryGroup()
    editor.cursorPosition = 0
    root._historyCursor = 0
    editor.deselect()
    scrollAnimation.stop()
    view.contentX = 0
    view.contentY = 0
    root._scrollTarget = 0
    root._loading = false
    root._cursorGlide = true
    root._syncActiveTab()
    root._refreshDocumentAnalysis(text)
    root._repaintDecorations()
    Qt.callLater(root._revealCursor)
    root._focusEditor()
  }

  // ---------------------------------------------------------------- files

  function openFile(path) {
    const clean = String(path === undefined || path === null ? "" : path).trim()
    if (clean === "" || root.externalPickerOpen || root._closing) return false
    const existing = root.tabs.findIndex(function(tab) { return tab.path === clean })
    if (existing >= 0) return root._activateTab(existing)
    if (clean === root._readingPath || root._openQueue.includes(clean)) return true
    root._openQueue = root._openQueue.concat([clean])
    root._readNextFile()
    return true
  }

  function _readNextFile() {
    if (root._closing || root._readingPath !== "" || root._openQueue.length === 0) return
    root._readingPath = root._openQueue[0]
    root._openQueue = root._openQueue.slice(1)
    readView.path = root._readingPath
  }

  function _finishFileRead(ok) {
    const path = root._readingPath
    if (path === "" || root._closing || !TextEditorApp.visible) return
    const text = ok ? readView.text() : ""
    root._readingPath = ""
    readView.path = ""
    if (ok) root._showLoadedFile(path, text)
    else root.notify("Could not read " + Model.titleForPath(path))
    Qt.callLater(root._readNextFile)
  }

  function _showLoadedFile(path, text) {
    // A document arriving from outside closes the transient surfaces: a find
    // query or an open menu belongs to the document the user just left.
    root._closeChrome()
    const active = root._activeTab()
    if (root.tabs.length === 1 && active !== null && active.path === ""
        && active.text === "" && active.dirty !== true) {
      root._setText(text, path)
    } else {
      root._addTab(text, path, true)
    }
    root._fadeInContent()
    root.notify("Opened " + Model.titleForPath(path))
    root.fileOpened(path)
  }

  function save() {
    if (root.externalPickerOpen) return false
    if (root.currentPath === "") return root.openSavePicker()
    return root.saveTo(root.currentPath)
  }

  function saveAs() {
    if (root.externalPickerOpen) return false
    return root.openSavePicker()
  }

  function saveTo(path) {
    root._persistUndoNow()
    const target = String(path === undefined || path === null ? "" : path)
    if (target === "") return false
    const text = root._documentText()
    if (!root._writeText(target, text)) {
      root.notify("Could not write " + Model.titleForPath(target))
      return false
    }
    root._loading = true
    root.currentPath = target
    root.savedText = text
    root.dirty = false
    root._loading = false
    root._refreshDiff()
    root._breakHistoryGroup()
    root._historyChanged = true
    root._persistUndoNow()
    root._syncActiveTab()
    root.notify("Saved " + Model.titleForPath(target))
    if (root.closePromptOpen) {
      const action = root.pendingAction
      const tabId = root.pendingTabId
      root.closePromptOpen = false
      root.pendingAction = ""
      root.pendingTabId = ""
      if (action === "closeTab") {
        root._removeTab(tabId)
        return true
      }
      if (action === "close") {
        const next = root.tabs.findIndex(function(tab) { return tab.dirty === true })
        if (next < 0) {
          TextEditorApp.hide()
          return true
        }
        // Another tab still holds unsaved work. Move the guard to it rather
        // than asking the user to save the tab that is already clean.
        root._activateTab(next)
        root.pendingAction = "close"
        root.pendingTabId = ""
        root.closePromptOpen = true
        return true
      }
    }
    root._focusEditor()
    return true
  }

  function _defaultSavePath() {
    if (root.currentPath !== "") return root.currentPath
    return Paths.home + "/Untitled.txt"
  }

  function _startPicker(title, filters, filename, save) {
    const args = ["sh", "-c",
      "command -v zenity >/dev/null 2>&1 || exit 127; exec zenity \"$@\"", "zenity",
      "--file-selection"]
    if (save !== false) args.push("--save", "--confirm-overwrite")
    args.push("--title=" + title)
    if (filename !== "") args.push("--filename=" + filename)
    filePicker.command = args.concat(filters)
    filePicker.running = true
  }

  function _textFilters() {
    return [
      "--file-filter=Text and source files | *.txt *.md *.markdown *.xml *.json *.jsonc *.yaml *.yml *.toml *.ini *.conf *.cfg *.sh *.bash *.zsh *.py *.js *.mjs *.ts *.tsx *.jsx *.c *.h *.cpp *.hpp *.cc *.java *.rs *.go *.lua *.rb *.php *.pl *.sql *.css *.scss *.html *.htm *.csv *.log *.diff *.patch *.desktop",
      "--file-filter=All files | *"
    ]
  }

  function openPicker() {
    if (root.externalPickerOpen) return false
    root._pickerAccept = function(chosen) { root.openFile(chosen) }
    root._startPicker("Open Text File", root._textFilters(), Paths.home + "/", false)
    return true
  }

  function openSavePicker() {
    if (root.externalPickerOpen) return false
    root._pickerAccept = function(chosen) { root.saveTo(chosen) }
    root._startPicker("Save Text File", root._textFilters(), root._defaultSavePath())
    return true
  }

  function _writeText(path, text) {
    const target = String(path === undefined || path === null ? "" : path)
    if (target === "") return false
    writeView.path = ""
    writeView.path = target
    writeView.writeOk = true
    writeView.setText(String(text === undefined || text === null ? "" : text))
    return writeView.writeOk
  }

  // ---------------------------------------------------------------- find

  function openFind(mode) {
    root.findMode = mode === "goto" ? "goto" : mode === "replace" ? "replace" : "find"
    root._closeChrome()
    root.findOpen = true
    if (root.findMode === "goto") root.gotoQuery = String(root.cursorLine)
    Qt.callLater(function() {
      findField.input.forceActiveFocus()
      findField.input.selectAll()
    })
  }

  function closeFind() {
    root.findOpen = false
    root._focusEditor()
  }

  function findNext() {
    if (root.findQuery === "") {
      root.openFind("find")
      return false
    }
    const from = editor.selectedText.length > 0 ? editor.selectionEnd : editor.cursorPosition
    const match = Model.findNext(root._documentText(), root.findQuery, from, false)
    if (match === null) {
      root.notify("No matches for \"" + root.findQuery + "\"")
      return false
    }
    editor.select(match.start, match.start + match.length)
    Qt.callLater(root._revealCursor)
    return true
  }

  function findPrevious() {
    if (root.findQuery === "") {
      root.openFind("find")
      return false
    }
    const from = editor.selectedText.length > 0 ? editor.selectionStart : editor.cursorPosition
    const match = Model.findPrevious(root._documentText(), root.findQuery, from, false)
    if (match === null) {
      root.notify("No matches for \"" + root.findQuery + "\"")
      return false
    }
    editor.select(match.start, match.start + match.length)
    Qt.callLater(root._revealCursor)
    return true
  }

  function _selectionMatches() {
    if (editor.selectedText === "" || root.findQuery === "") return false
    const match = Model.findNext(editor.selectedText, root.findQuery, 0, false)
    return match !== null && match.start === 0
      && match.length === editor.selectedText.length
  }

  function replaceOne() {
    if (root.findQuery === "") return false
    if (!root._selectionMatches()) return root.findNext()
    const start = editor.selectionStart
    const length = editor.selectedText.length
    root._replaceRange(start, start + length, root.replaceQuery, start + root.replaceQuery.length, true)
    root.findNext()
    return true
  }

  function replaceAll() {
    if (root.findQuery === "") return 0
    const text = root._documentText()
    const matches = Model.findAll(text, root.findQuery, false)
    if (matches.length === 0) {
      root.notify("No matches for \"" + root.findQuery + "\"")
      return 0
    }
    const before = editor.cursorPosition
    const replacement = root.replaceQuery.replace(/\r\n?/g, "\n")
    const edits = []
    const start = matches[0].start
    const parts = []
    let end = start
    for (const match of matches) {
      parts.push(text.slice(end, match.start), replacement)
      end = match.start + match.length
    }
    const joined = parts.join("")
    if (joined !== text.slice(start, end)) {
      root._loading = true
      try {
        root._spliceEditor(start, end, joined)
      } finally {
        root._loading = false
      }
      const actual = editor.getText(start, start + joined.length)
      if (actual === joined) {
        for (let i = matches.length - 1; i >= 0; i--) {
          const match = matches[i]
          const removed = text.slice(match.start, match.start + match.length)
          if (removed !== replacement) edits.push([match.start, removed, replacement])
        }
      } else {
        const after = root._documentText()
        const range = Model.changedRange(text, after)
        if (range) edits.push([range.start, text.slice(range.start, range.oldEnd),
          after.slice(range.start, range.newEnd)])
      }
      root._recordHistory(edits, before, editor.cursorPosition, true)
    }
    root._commitDocument()
    root._syncActiveTab()
    root._repaintDecorations()
    root.notify(matches.length + (matches.length === 1 ? " replacement" : " replacements"))
    return matches.length
  }

  function goToLine() {
    const line = parseInt(String(root.gotoQuery), 10)
    if (!isFinite(line) || line < 1) {
      root.notify("Enter a line number")
      return false
    }
    const target = Math.min(root.lineCount, line)
    editor.cursorPosition = Model.offsetForLineStarts(root._lineStarts, target)
    editor.deselect()
    root.findOpen = false
    root._focusEditor()
    Qt.callLater(root._revealCursor)
    return true
  }

  // ---------------------------------------------------------------- view

  function toggleLineNumbers() {
    root.showLineNumbers = !root.showLineNumbers
    root._persistPreferences()
    root._repaintDecorations()
  }

  // The gutter's width animates, but the document must not re-wrap on every
  // frame of that slide. Hold the text layout while the panel moves; the
  // settle edge pays for one reflow instead of one per frame.
  function _beginGutterSlide() {
    if (!MotionPolicy.enabled || !root.chromeReady) {
      gutterSlideClock.stop()
      root._settleGutterSlide()
      return
    }
    // A pending large-document reflow would otherwise land mid-slide; the
    // settle edge pays for it once, after the panel has moved.
    editorLayoutClock.stop()
    root._gutterSliding = true
    gutterSlideClock.restart()
  }

  function _settleGutterSlide() {
    root._gutterSliding = false
    if (view.layoutWidth !== view.requestedLayoutWidth) {
      view.layoutWidth = view.requestedLayoutWidth
    }
  }

  function toggleStatusBar() {
    root.showStatusBar = !root.showStatusBar
    root._persistPreferences()
  }

  function toggleWordWrap() {
    root.wordWrap = !root.wordWrap
    root._persistPreferences()
    root._repaintDecorations()
    Qt.callLater(root._revealCursor)
  }

  function toggleTabsAsSpaces() {
    root.tabsAsSpaces = !root.tabsAsSpaces
    root._persistPreferences()
  }

  function toggleTabIndicators() {
    root.tabIndicators = !root.tabIndicators
    root._persistPreferences()
    root._rebuildTabDots()
  }

  function toggleAutoIndent() {
    root.autoIndent = !root.autoIndent
    root._persistPreferences()
  }

  function toggleRuledLines() {
    root.showRuledLines = !root.showRuledLines
    root._persistPreferences()
    root._repaintDecorations()
    Qt.callLater(root._revealCursor)
  }

  function toggleMargin() {
    root.showMargin = !root.showMargin
    root._persistPreferences()
    root._repaintDecorations()
    Qt.callLater(root._revealCursor)
  }

  function setMarginColumns(value) {
    const columns = Math.max(60, Math.min(120, Math.round(Number(value) || 80)))
    if (columns === root.marginColumns) return
    root.marginColumns = columns
    root._persistPreferences()
    root._repaintDecorations()
    Qt.callLater(root._revealCursor)
  }

  function setVimScrolloff(value) {
    const next = Math.max(0, Math.min(50, Math.round(Number(value) || 0)))
    if (next === root.vimScrolloff) return
    root.vimScrolloff = next
    root._persistPreferences()
    Qt.callLater(root._revealCursor)
  }

  function setUndoLimit(value) {
    const next = Math.max(1, Math.min(500, Math.round(Number(value) || 50)))
    if (next === root.undoLimit) return
    root.undoLimit = next
    if (root._undoStack.length > next) root._undoStack = root._undoStack.slice(-next)
    if (root._redoStack.length > next) root._redoStack = root._redoStack.slice(-next)
    root._persistPreferences()
    root._historyChanged = true
    root._breakHistoryGroup()
  }

  function _undoHistoryLimit() {
    return Math.max(1, Math.min(500, Number(root.undoLimit) || 50))
  }

  function _loadHistoryFiles() {
    if (root._historyFiles !== null) return
    root._historyFiles = []
    if (root._historyPath === "") return
    let text = TextEditorApp.pendingHistory
    if (text === "") {
      historyReader.path = root._historyPath
      const ok = historyReader.waitForJob()
      if (ok) text = historyReader.text()
      historyReader.path = ""
      if (!ok || Model.byteLength(text) > History.diskLimit) return
    }
    try {
      const journal = JSON.parse(text)
      if (journal.version === History.version && Array.isArray(journal.files)) {
        root._historyFiles = journal.files.filter(row => Array.isArray(row)
          && row.length === 4 && typeof row[0] === "string" && typeof row[1] === "string"
          && History.validStack(row[2]) && History.validStack(row[3]))
      }
    } catch (e) { }
  }

  function _writeHistoryFiles(entries) {
    if (root._historyPath === "") return false
    const text = History.serialize(entries)
    root._historyFiles = JSON.parse(text).files
    TextEditorApp.queueHistory(text)
    return true
  }

  function _forgetUndoHistory(path) {
    root._loadHistoryFiles()
    const next = root._historyFiles.filter(row => row[0] !== path)
    if (next.length !== root._historyFiles.length) root._writeHistoryFiles(next)
  }

  function _readUndoHistory(path, text) {
    if (path === "") return { undo: [], redo: [] }
    root._loadHistoryFiles()
    const entry = root._historyFiles.find(row => row[0] === path)
    if (entry && entry[1] === Qt.md5(text)) {
      root._historyFiles = [entry].concat(root._historyFiles.filter(row => row[0] !== path))
      const limit = root._undoHistoryLimit()
      return { undo: entry[2].slice(-limit), redo: entry[3].slice(-limit) }
    }
    if (entry) root._forgetUndoHistory(path)
    return { undo: [], redo: [] }
  }

  function _persistUndoNow() {
    if (!root._historyChanged || root.dirty || root.currentPath === ""
        || root._historyPath === "") return
    root._loadHistoryFiles()
    const path = root.currentPath
    const others = root._historyFiles.filter(row => row[0] !== path)
    const fingerprint = Qt.md5(root.savedText)
    const entry = History.checkpoint(path, fingerprint, root._undoStack, root._redoStack)
    if (!entry && others.length === root._historyFiles.length) {
      root._historyChanged = false
    } else if (root._writeHistoryFiles(entry ? [entry].concat(others) : others)) {
      root._historyChanged = false
    }
  }

  function setMinimapWidth(value) {
    const next = Math.max(48, Math.min(160, Math.round(Number(value) || 72)))
    if (next === root.minimapWidth) return
    root.minimapWidth = next
    root._persistPreferences()
    root._repaintDecorations()
  }

  function adjustMargin(delta) {
    root.setMarginColumns(root.marginColumns + (Number(delta) || 0))
  }

  // The dock's wheel surface asks this for every notch: the numeric row under
  // the pointer steps by one notch's worth, and anything else is left to the
  // dock's blocking fallback. Returns true when a row consumed the gesture.
  function adjustNumericAt(surface, x, y, delta) {
    if (surface === null || surface === undefined || delta === 0) return false
    function over(item) {
      if (item === null || item === undefined || !item.visible) return false
      const p = item.mapFromItem(surface, x, y)
      return p.x >= 0 && p.y >= 0 && p.x <= item.width && p.y <= item.height
    }
    if (over(marginSettingRow.fieldRow)) {
      root.adjustMargin(delta > 0 ? 2 : -2)
      return true
    }
    if (over(scrolloffRow)) {
      root.setVimScrolloff(root.vimScrolloff + (delta > 0 ? 1 : -1))
      return true
    }
    if (over(undoRow)) {
      root.setUndoLimit(root.undoLimit + (delta > 0 ? 10 : -10))
      return true
    }
    return false
  }

  function toggleCurrentLine() {
    root.highlightCurrentLine = !root.highlightCurrentLine
    root._persistPreferences()
  }

  function toggleMinimap() {
    root.showMinimap = !root.showMinimap
    root._persistPreferences()
    root._repaintDecorations()
  }

  function setFontFamily(family) {
    const name = String(family === undefined || family === null ? "" : family)
    root.fontFamily = Model.resolveFontFamily(name, root.availableFonts)
    root._persistPreferences()
    root._repaintDecorations()
    root._focusEditor()
  }

  // The list is placed from the field's measured position, which is a latch:
  // the card is a sibling so it can overflow the dock. A window resize is the
  // edge that re-places it, keeping the open list attached to its field.
  function _placeFontMenu() {
    if (fontField === null || fontField === undefined) return
    const base = fontField.mapToItem(content, 0, 0)
    const below = base.y + fontField.height + 4
    const roomBelow = Math.max(0, content.height - below - 12)
    const roomAbove = Math.max(0, base.y - topBar.height - 12)
    const height = Math.min(280, Math.max(120, Math.max(roomBelow, roomAbove)))
    root._fontMenuHeight = height
    root._fontMenuPoint = Qt.point(
      Math.max(8, Math.min(content.width - fontField.width - 8, base.x)),
      roomBelow >= height ? below
        : Math.max(topBar.height + 8, base.y - height - 4))
  }

  // The field in the dock is the whole picker: focusing it drops the list
  // open underneath, clearing it lists every face, and typing filters the
  // list from the same text. There is no separate dialog to open.
  function openFontMenu() {
    if (fontField === null || fontField === undefined) return
    if (!root.fontMenuOpen) {
      root._fontTyping = false
      root.fontFilter = ""
    }
    root.fontHighlight = 0
    root._placeFontMenu()
    root.fontMenuOpen = true
    // The family name stays in the field until typing replaces it, the way
    // a combo's current value is selected rather than erased on focus.
    Qt.callLater(function() { if (fontField.focused) fontField.input.selectAll() })
  }

  function closeFontMenu() {
    root.fontMenuOpen = false
    root._fontTyping = false
    root.fontFilter = ""
    if (root.settingsOpen) settingsCard.forceActiveFocus()
    else root._focusEditor()
  }

  // Move the list highlight without taking the caret out of the field. The
  // list keeps its own scroll position in view through currentIndex.
  function moveFontHighlight(delta) {
    const count = root.filteredFontEntries.length
    if (count === 0) return false
    const next = Math.max(0, Math.min(count - 1,
      root.fontHighlight + (Number(delta) || 0)))
    if (next === root.fontHighlight) return false
    root.fontHighlight = next
    return true
  }

  // Return applies the row the arrows are on. Without any arrow press that is
  // the first (default-first) match, which is what a plain query-then-Enter
  // should choose.
  function commitFontQuery() {
    const entries = root.filteredFontEntries
    if (entries.length > 0) {
      const index = Math.max(0, Math.min(entries.length - 1, root.fontHighlight))
      root.setFontFamily(entries[index].id)
    }
    root.closeFontMenu()
  }

  function _validateFont() {
    // Refresh on every Settings open so a font uninstalled since the window
    // was created is detected, not only a font missing at startup.
    root.availableFonts = Qt.fontFamilies()
    root.fontFamily = Model.resolveFontFamily(root.fontFamily, root.availableFonts)
  }

  function openSettings() {
    root._closeChrome()
    root._validateFont()
    root.settingsOpen = true
    // The dock is an overlay, not a modal window: the editor keeps its width
    // but gives up the keyboard and pointer, so input reaches the panel
    // controls rather than the document behind it.
    settingsCard.forceActiveFocus()
  }

  function closeSettings() {
    root.settingsOpen = false
    root.fontMenuOpen = false
    root._focusEditor()
  }

  function settingChecked(id) {
    if (id === "lineNumbers") return root.showLineNumbers
    if (id === "ruledLines") return root.showRuledLines
    if (id === "margin") return root.showMargin
    if (id === "currentLine") return root.highlightCurrentLine
    if (id === "wordWrap") return root.wordWrap
    if (id === "tabsAsSpaces") return root.tabsAsSpaces
    if (id === "tabIndicators") return root.tabIndicators
    if (id === "autoIndent") return root.autoIndent
    if (id === "statusBar") return root.showStatusBar
    if (id === "minimap") return root.showMinimap
    if (id === "vim") return root.vimEnabled
    return false
  }

  // A numeric settings field commits on Return and hands the keyboard back
  // to the panel: the value is done being edited, so the field should not
  // keep the caret.
  function _releaseSettingField() {
    settingsCard.forceActiveFocus()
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
  }

  function toggleVim() {
    if (root.vimEnabled) {
      root._breakHistoryGroup()
      root.vimEnabled = false
      root._persistPreferences()
      root._focusEditor()
      return
    }
    // The quit-command confirmation is a one-time gate. Once answered it is
    // remembered in the state file, so enabling again is immediate.
    if (root.vimConfirmed) root._enableVim()
    else root.openVimPrompt()
  }

  function _enableVim() {
    root.vimEnabled = true
    // The prompt closes the Settings dock before asking. Confirmation is
    // therefore silent unless the window itself confirms the mode is live.
    root.notify("Vim mode enabled")
    root.vimState = Vim.initial(root._documentText(), editor.cursorPosition)
    root._breakHistoryGroup()
    root._persistPreferences()
    root._focusEditor()
  }

  function openVimPrompt() {
    root._vimPromptFromSettings = root.settingsOpen
    root._closeChrome()
    root.vimPromptValue = ""
    root.vimPromptError = ""
    root.vimPromptOpen = true
    Qt.callLater(function() { vimPromptField.input.forceActiveFocus() })
  }

  function cancelVimPrompt() {
    const fromSettings = root._vimPromptFromSettings
    root._vimPromptFromSettings = false
    root.vimPromptOpen = false
    root.vimPromptValue = ""
    root.vimPromptError = ""
    // Cancel returns to the surface that asked the question. Enabling Vim is
    // a Settings action, so the dock comes back instead of disappearing.
    root.settingsOpen = fromSettings
    root._focusEditor()
  }

  function confirmVimPrompt() {
    const value = root.vimPromptValue.trim()
    const valid = [":q!", ":q", ":qa!", ":qa", ":quit", ":quit!", "ZQ"]
    if (valid.indexOf(value) === -1) {
      root.vimPromptError = "That is not the quit-without-changes command."
      return false
    }
    root._vimPromptFromSettings = false
    root.vimPromptOpen = false
    root.vimPromptValue = ""
    root.vimPromptError = ""
    root.vimConfirmed = true
    root._enableVim()
    return true
  }

  function toggleFocusMode() {
    root.focusMode = !root.focusMode
    if (root.focusMode) root._closeChrome()
    root._focusEditor()
  }

  function zoomBy(direction) {
    const next = Model.stepFontSize(root.fontSize, direction)
    if (next === root.fontSize) return
    root.fontSize = next
    root._persistPreferences()
    root._repaintDecorations()
  }

  function resetZoom() {
    if (root.fontSize === 13) return
    root.fontSize = 13
    root._persistPreferences()
    root._repaintDecorations()
  }

  // The app menu and Settings are both top-level chrome. Opening the menu
  // from the bar closes the dock first, so the two never stack.
  function toggleMenu() {
    const opening = !root.menuOpen
    if (opening) root.closeSettings()
    root.menuOpen = opening
    if (!opening) root._focusEditor()
  }

  function runMenu(id) {
    root.menuOpen = false
    if (id === "new") root.requestNew()
    else if (id === "open") root.requestOpen()
    else if (id === "save") root.save()
    else if (id === "saveAs") root.saveAs()
    else if (id === "undo") root.undo()
    else if (id === "redo") root.redo()
    else if (id === "find") root.openFind("find")
    else if (id === "replace") root.openFind("replace")
  }

  function undo() { return root._historyStep(1, false) }
  function redo() { return root._historyStep(1, true) }

  // ---------------------------------------------------------------- editor

  // The gutter's change bars compare the live text with the saved copy, so
  // they are refreshed with the document statistics and on every save, load
  // and tab switch. An untitled buffer has no saved counterpart to compare
  // against, so it never shows bars; only a real file does.
  function _refreshDiff() {
    // A load or a batched undo assigns text behind one guard; the caller
    // refreshes once when the batch is done instead of diffing each step.
    if (editor === null || root._loading) return
    if (root._largeDocument) {
      root._analysisRevision++
      if (!root.dirty || root.currentPath === "") {
        root._pendingDiffRuns = null
        root._setLargeDiffRuns([])
      }
      root._scheduleDocumentAnalysis()
    } else {
      root._setDiffMarks(root.currentPath === ""
        ? [] : Model.lineDiff(root.savedText, root._documentText()))
    }
  }

  // Replace the bar table and animate the difference: a new bar starts off
  // the left edge and slides in, and a bar that vanished lingers for a moment
  // while it slides back out instead of blinking away in one frame.
  function _setDiffMarks(next) {
    root._pendingDiffRuns = null
    root._largeDiffRuns = []
    root._largeDiffSlides = ({})
    if (root._largeDocument) {
      root._diffMarks = next
      root._diffSlides = []
      root._diffLeaving = ({})
      diffSlideAnimation.stop()
      diffCanvas.requestPaint()
      return
    }
    const old = root._diffMarks
    const prior = root._diffSlides
    const slides = []
    const leaving = {}
    // With motion off a bar is simply present: it starts and leaves at rest,
    // and no timer is started to slide it.
    const animate = MotionPolicy.enabled
    let busy = false
    for (let i = 0; i < next.length; i++) {
      const before = i < old.length ? old[i] : ""
      const now = next[i]
      const was = i < prior.length ? prior[i] : 1
      if (before === now) {
        slides.push(now === "" ? 0 : (animate ? was : 1))
        if (animate && was > 0 && was < 1) busy = true
      } else {
        slides.push(now === "" ? 0 : (animate ? 0 : 1))
        if (animate && before !== "") {
          leaving[i] = { mark: before, slide: was }
          busy = true
        }
        if (animate && now !== "") busy = true
      }
    }
    if (animate) {
      const stillLeaving = root._diffLeaving
      for (const key in stillLeaving) {
        if (leaving[key] === undefined && Number(key) < next.length) {
          leaving[key] = stillLeaving[key]
          busy = true
        }
      }
    }
    root._diffMarks = next
    root._diffSlides = slides
    root._diffLeaving = leaving
    if (busy) diffSlideAnimation.start()
    diffCanvas.requestPaint()
  }

  function _setLargeDiffRuns(next) {
    if (root._diffSlides.length > 0) {
      root._diffMarks = []
      root._diffSlides = []
      root._diffLeaving = ({})
    }
    const previous = root._largeDiffRuns
    const priorSlides = root._largeDiffSlides
    const slides = {}
    let busy = false
    if (MotionPolicy.enabled && (previous.length || next.length)) {
      // Only visible bars need transitional state. Keep the rest compressed
      // as runs so a large diff has the same animation cost as a small one.
      const starts = root._lineStarts
      const first = root._visibleFrom(starts)
      for (let i = first; i < starts.length; i++) {
        const rect = editor.positionToRectangle(Model.lineOffset(starts, i))
        const y = editor.y + rect.y - view.contentY
        if (y > view.height) break
        if (y + rect.height < 0) continue
        const before = Model.diffRunMark(previous, i)
        const now = Model.diffRunMark(next, i)
        const old = priorSlides[i]
        if (before === now) {
          if (old === undefined) continue
          slides[i] = old
        } else {
          let leaving = before || old?.leaving || ""
          let exit = before !== "" ? (old?.enter ?? 1) : (old?.exit ?? 0)
          let enter = now === "" ? 1 : 0
          if (now !== "" && now === old?.leaving) {
            enter = old.exit
            if (leaving === now) {
              leaving = ""
              exit = 0
            }
          }
          slides[i] = { enter: enter, leaving: leaving, exit: exit }
        }
        busy = true
      }
    }
    root._largeDiffRuns = next
    root._largeDiffSlides = slides
    if (busy) diffSlideAnimation.start()
    else diffSlideAnimation.stop()
    diffCanvas.requestPaint()
  }

  function _queueLargeEditMarks(edit, previousLines, lines) {
    if (root.currentPath === ""
        || (!root._largeDocument && editor.length <= root.largeDocumentChars)) return
    const runs = root._pendingDiffRuns ?? root._largeDiffRuns
    const next = Model.projectDiffRuns(runs, previousLines, lines, edit, editor.length)
    if (next === runs) return
    root._pendingDiffRuns = next
    // Let the viewport settle and apply several synchronous splices in one paint.
    Qt.callLater(root._applyLargeEditMarks)
  }

  function _applyLargeEditMarks() {
    const next = root._pendingDiffRuns
    root._pendingDiffRuns = null
    if (root._closing || !root._largeDocument) return
    if (!root.dirty) {
      if (root._largeDiffRuns.length > 0) root._setLargeDiffRuns([])
    } else if (next !== null) {
      root._setLargeDiffRuns(next)
    }
  }

  function _stepDiffSlide(seconds) {
    // The gate can close mid-slide. Snap every bar to its resting place and
    // drop the departing ghosts instead of continuing to animate.
    if (!MotionPolicy.enabled) {
      const resting = root._diffSlides
      for (let i = 0; i < resting.length; i++) resting[i] = 1
      root._diffSlides = resting
      root._diffLeaving = ({})
      root._largeDiffSlides = ({})
      diffSlideAnimation.stop()
      diffCanvas.requestPaint()
      return
    }
    // Advance by elapsed time, so one slide lasts diffSlideMs on any refresh
    // rate. A manual call advances one 60 Hz frame.
    const dt = seconds === undefined ? 1 / 60 : Math.max(0, Number(seconds) || 0)
    const step = Math.min(1, (dt * 1000) / Math.max(1, root.diffSlideMs))
    let busy = false
    const large = root._largeDiffSlides
    for (const key in large) {
      const transition = large[key]
      transition.enter = Math.min(1, transition.enter + step)
      transition.exit = Math.max(0, transition.exit - step)
      if (transition.enter < 1 || transition.exit > 0) busy = true
      else delete large[key]
    }
    const slides = root._diffSlides
    for (let i = 0; i < slides.length; i++) {
      const mark = i < root._diffMarks.length ? root._diffMarks[i] : ""
      if (mark === "" || slides[i] >= 1) continue
      slides[i] = Math.min(1, slides[i] + step)
      if (slides[i] < 1) busy = true
    }
    const leaving = root._diffLeaving
    for (const key in leaving) {
      const ghost = leaving[key]
      ghost.slide -= step
      if (ghost.slide <= 0) delete leaving[key]
      else busy = true
    }
    diffCanvas.requestPaint()
    if (!busy) diffSlideAnimation.stop()
  }

  function _documentText() {
    return root._useVirtualEditor ? virtualInput.documentText() : nativeInput.text
  }

  function _searchMatches(query, matchCase) {
    // The overlay refreshes on a query change or when the edit settles.
    const revision = root._searchRevision
    return Model.findAll(root._documentText(), query, matchCase, 600)
  }

  function _isDocumentDirty() {
    return root._useVirtualEditor ? !virtualInput.matchesText(root.savedText)
      : Model.isModified(nativeInput.text, root.savedText)
  }

  function _updateDocumentIndex(text, reset) {
    if (root._useVirtualEditor) {
      root._lineStarts = virtualInput.lineStarts
      root.documentBytes = virtualInput.byteCount
      return
    }
    if (reset) {
      root._lineStarts = Model.lineStartsOf(text)
      root.documentBytes = Model.byteLength(text)
    } else {
      const before = root._indexedText
      const edit = Model.changedRange(before, text)
      if (edit === null) return
      const inserted = text.slice(edit.start, edit.newEnd)
      root._lineStarts = Model.updateLineStarts(root._lineStarts, edit, inserted)
      root.documentBytes += Model.byteLength(inserted)
        - Model.byteLength(before.slice(edit.start, edit.oldEnd))
    }
    root._indexedText = text
  }

  function _installDocument(text) {
    // Replace the layout geometry while the old document is empty. A width
    // animation or a second layout of the new text is expensive at this size.
    root._followingCursorScroll = false
    contentFade.stop()
    contentVeil.opacity = 0
    const large = text.length > root.largeDocumentChars
    if (root._largeDocument || large) editor.clear()
    root._largeDocument = large
    root._invalidateDocumentAnalysis()
    root.wordCount = 0
    root._setDiffMarks([])
    root._useVirtualEditor = large
    if (root._useVirtualEditor) {
      const scan = Model.scanLines(text)
      root._lineStarts = scan.lineStarts
      root.documentBytes = scan.bytes
      const widthEstimate = scan.columns
        * editorMetrics.averageCharacterWidth
      virtualInput.loadDocument(text, scan.lineStarts, scan.bytes, widthEstimate)
      view.layoutWidth = view.requestedLayoutWidth
      editorLayoutClock.stop()
      root._searchRevision++
      return
    }
    root._updateDocumentIndex(text, true)
    view.layoutWidth = view.requestedLayoutWidth
    editorLayoutClock.stop()
    nativeInput.text = text
    // QTextDocument can canonicalize Unicode paragraph separators and spaces.
    root._updateDocumentIndex(root._documentText(), false)
    root._searchRevision++
  }

  function _invalidateDocumentAnalysis() {
    root._analysisRevision++
    root._statsStale = false
    statsClock.stop()
  }

  function _refreshDocumentAnalysis(text) {
    root._invalidateDocumentAnalysis()
    if (root._largeDocument) {
      root._statsStale = true
      if (!root.dirty && root._largeDiffRuns.length > 0) {
        Qt.callLater(root._applyLargeEditMarks)
      }
      root._scheduleDocumentAnalysis()
      return
    }
    root.wordCount = Model.countWords(text)
    root._refreshDiff()
  }

  function _scheduleDocumentAnalysis() {
    statsClock.restart()
  }

  function _refreshDocumentStats() {
    if (editor === null) return
    const text = root._useVirtualEditor ? "" : nativeInput.text
    root._largeDocument = editor.length > root.largeDocumentChars
    if (!root._largeDocument) root._searchRevision++
    root._updateDocumentIndex(text, !root._largeDocument)
    root._refreshDocumentAnalysis(root._largeDocument ? "" : root._documentText())
  }

  // The projection every batched edit ends on: the line index, the counters
  // and the dirty flag all describe the text the editor now holds.
  function _commitDocument() {
    root.dirty = root._isDocumentDirty()
    root._refreshDocumentStats()
  }

  function _textEdited(edit, before, after, standalone) {
    if (root._loading) return
    root._recordHistory([edit], before, after, standalone)
    root._typing = true
    typingClock.restart()
    root._scheduleTabDots()
    // The tab record is a switch-time snapshot. Dirty changes sync it through
    // onDirtyChanged; copying the whole tab array on every keystroke is not
    // needed and would invalidate every chip delegate.
    root.dirty = root._isDocumentDirty()
    const previousLines = root._lineStarts
    root._refreshDocumentStats()
    if (root._largeDocument) {
      if (!root._useVirtualEditor) root._queueLargeEditMarks(edit, previousLines, root._lineStarts)
      root._repaintScrolling()
      return
    }
    root._repaintDecorations()
  }

  function _flushDocumentStats() {
    if (root._closing || !root._largeDocument || root._analysisBusy) return
    const diff = root.currentPath !== "" && root.dirty
    if (!root._statsStale && !diff) return
    analysisProcess.revision = root._analysisRevision
    analysisProcess.textSnapshot = root._useVirtualEditor ? root._documentText() : root._indexedText
    analysisProcess.savedSnapshot = diff ? root.savedText : ""
    analysisProcess.header = JSON.stringify({
      count: root._statsStale, diff: diff, length: analysisProcess.textSnapshot.length
    })
    analysisProcess.stdinEnabled = true
    analysisProcess.running = true
  }

  function _applyDocumentAnalysis(revision, output) {
    if (root._closing) return
    if (revision !== root._analysisRevision) {
      if (root._largeDocument && !statsClock.running) Qt.callLater(root._flushDocumentStats)
      return
    }
    if (output === "") return
    const result = JSON.parse(output)
    root._statsStale = false
    if (result.words !== null) root.wordCount = result.words
    root._searchRevision++
    root._pendingDiffRuns = null
    root._setLargeDiffRuns(result.marks)
    if (root.showMinimap) minimapCanvas.requestPaint()
    if (root.vimSearchQuery !== "") vimSearchOverlay.requestPaint()
  }

  function _editorKeyPressed(event) {
    if (event.matches(StandardKey.Undo) || event.matches(StandardKey.Redo)) {
      root._historyStep(1, event.matches(StandardKey.Redo))
      event.accepted = true
      return
    }
    root._historyCursor = editor.cursorPosition
    if (event.key >= Qt.Key_Home && event.key <= Qt.Key_PageDown) root._breakHistoryGroup()
    if (root.vimActive && root._vimHandleEvent(event)) {
      event.accepted = true
      return
    }
    const copyModifier = (event.modifiers
      & (Qt.ControlModifier | Qt.MetaModifier)) !== 0
    if (copyModifier && event.key === Qt.Key_C && editor.selectedText !== "") {
      if (root._copyToClipboard(editor.selectedText)) {
        event.accepted = true
        return
      }
    }
    if (event.key === Qt.Key_Escape) {
      if (root.findOpen) {
        root.closeFind()
        event.accepted = true
      } else if (root.settingsOpen) {
        root.closeSettings()
        event.accepted = true
      } else if (root.menuOpen) {
        root.menuOpen = false
        root._focusEditor()
        event.accepted = true
      }
      return
    }
    if (event.key === Qt.Key_Tab || event.key === Qt.Key_Backtab) {
      root._indent(event.key === Qt.Key_Backtab || (event.modifiers & Qt.ShiftModifier) !== 0)
      event.accepted = true
    } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
      if (root._autoIndentReturn()) event.accepted = true
      else if (!root._useVirtualEditor) {
        root._keyEditCursor = root._historyCursor
        Qt.callLater(root._finishKeyEdit)
      }
    } else if (!root._useVirtualEditor) {
      root._keyEditCursor = root._historyCursor
      Qt.callLater(root._finishKeyEdit)
    }
  }

  // ---------------------------------------------------------------- vim

  function vimKey(key) {
    if (!root.vimEnabled) return false
    return root._vimPress(String(key))
  }

  function _vimHandleEvent(event) {
    if (root.findOpen) return false
    const state = root.vimState
    const ctrl = (event.modifiers & (Qt.ControlModifier | Qt.MetaModifier)) !== 0
    const shift = (event.modifiers & Qt.ShiftModifier) !== 0
    const alt = (event.modifiers & Qt.AltModifier) !== 0
    // Vim uses Ctrl+Shift+V for the system clipboard. Plain Ctrl+V is not a
    // paste and must not fall through to TextEdit's native binding.
    if (ctrl && event.key === Qt.Key_V) {
      if (shift) root._pasteClipboard()
      return true
    }
    if (state.mode === "insert") {
      if (event.key === Qt.Key_Escape) {
        root._vimPress("Escape")
        return true
      }
      if (state.replace === true) return root._vimReplaceEvent(event)
      return false
    }
    if (state.mode === "command") {
      let commandKey = ""
      if (event.key === Qt.Key_Escape) commandKey = "Escape"
      else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
        commandKey = shift ? "S-Enter" : "Enter"
      }
      else if (event.key === Qt.Key_Backspace) commandKey = "Backspace"
      else if (event.key === Qt.Key_Delete) commandKey = "Delete"
      else if (event.key === Qt.Key_Left) commandKey = "Left"
      else if (event.key === Qt.Key_Right) commandKey = "Right"
      else if (event.key === Qt.Key_Home) commandKey = "Home"
      else if (event.key === Qt.Key_End) commandKey = "End"
      else if (ctrl) {
        if (event.key === Qt.Key_W) commandKey = "C-w"
        else if (event.key === Qt.Key_D) commandKey = "C-d"
        else if (event.key === Qt.Key_A) commandKey = "C-a"
        else if (event.key === Qt.Key_E) commandKey = "C-e"
        else if (event.key === Qt.Key_B) commandKey = "C-b"
        else if (event.key === Qt.Key_F) commandKey = "C-f"
      } else if (alt) {
        if (event.key === Qt.Key_B) commandKey = "A-b"
        else if (event.key === Qt.Key_A || event.key === Qt.Key_F) commandKey = "A-f"
      } else {
        commandKey = String(event.text || "")
      }
      if (commandKey === "") return true
      root._vimPress(commandKey)
      return true
    }
    let key = ""
    if (ctrl) {
      if (event.key === Qt.Key_R) key = "C-r"
      else if (event.key === Qt.Key_F) key = "C-f"
      else if (event.key === Qt.Key_B) key = "C-b"
      if (key === "") return false
    } else if (event.key === Qt.Key_Escape) key = "Escape"
    else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
      key = (event.modifiers & Qt.ShiftModifier) !== 0 ? "S-Enter" : "Enter"
    }
    else if (event.key === Qt.Key_Backspace) key = "h"
    else if (event.key === Qt.Key_Delete) key = "x"
    else if (event.key === Qt.Key_Left) key = "Left"
    else if (event.key === Qt.Key_Right) key = "Right"
    else if (event.key === Qt.Key_Up) key = "Up"
    else if (event.key === Qt.Key_Down) key = "Down"
    else if (event.key === Qt.Key_Home) key = "Home"
    else if (event.key === Qt.Key_End) key = "End"
    else if (event.key === Qt.Key_PageUp) key = "PageUp"
    else if (event.key === Qt.Key_PageDown) key = "PageDown"
    else if (event.key === Qt.Key_Tab) key = "Tab"
    else key = String(event.text || "")
    if (key === "") return true
    root._vimPress(key)
    return true
  }

  function _copyToClipboard(text) {
    const value = String(text === undefined || text === null ? "" : text)
    if (value === "") return false
    if (textClipboardWriter.running) textClipboardWriter.running = false
    textClipboardWriter.payload = value
    textClipboardWriter.command = ["wl-copy", "-n", "--type", "text/plain"]
    textClipboardWriter.stdinEnabled = true
    textClipboardWriter.running = true
    // One feedback path for every way text reaches the clipboard: native
    // Ctrl+C, visual y, yy/Y and operator yanks. The count is the same word
    // analysis the status bar uses, so the message matches the document.
    if (value.length > root.largeDocumentChars) {
      root.notify("Copied selection")
    } else {
      const words = Model.countWords(value)
      root.notify(words + (words === 1 ? " word copied" : " words copied"))
    }
    return true
  }

  function _pasteClipboard() {
    const text = String(Quickshell.clipboardText || "")
    if (text === "") return false
    if (root.vimState.mode === "command") {
      // A command line is one line. Pasting here must never fall through to
      // the document that sits behind the command prompt.
      const line = text.replace(/\r?\n/g, " ")
      const command = String(root.vimState.command || "")
      const at = Math.max(0, Math.min(command.length,
        Number(root.vimState.commandCursor) || 0))
      root.vimState = Object.assign({}, root.vimState, {
        command: command.slice(0, at) + line + command.slice(at),
        commandCursor: at + line.length
      })
      return true
    }
    if (root.vimVisualMode) {
      const start = Math.max(0, editor.selectionStart)
      const end = Math.max(start, editor.selectionEnd)
      root._vimApplying = true
      root._replaceRange(start, end, text, start + text.length, true)
      editor.deselect()
      root._vimApplying = false
      root.vimState = Object.assign({}, root.vimState, {
        text: root._documentText(), mode: "normal", anchor: start + text.length,
        cursor: start + text.length, count: "", operator: "", pending: "",
        desiredColumn: -1, message: ""
      })
      Qt.callLater(root._revealCursor)
      return true
    }
    if (root.vimState.mode === "insert" && root.vimState.replace === true) {
      const at = editor.cursorPosition
      const replaceEnd = Math.min(lineEndAt(at), at + text.length)
      root._replaceRange(at, replaceEnd, text, at + text.length, false)
      return true
    }
    const at = root.vimState.mode === "insert" ? editor.cursorPosition
      : root.vimState.cursor
    root._replaceRange(at, at, text, at + text.length, root.vimState.mode !== "insert")
    if (root.vimState.mode !== "insert") {
      root.vimState = Object.assign({}, root.vimState, {
        text: root._documentText(), cursor: editor.cursorPosition,
        anchor: editor.cursorPosition, desiredColumn: -1
      })
    }
    return true
  }

  function _vimStateNow() {
    // Publish a replacement rather than mutating the object held by the var
    // property: QML cannot see field writes on an object-valued property, and
    // the visual caret reads the active cursor from this state.
    const state = Object.assign({}, root.vimState, {
      text: root._documentText(), lineIndex: root._lineStarts
    })
    if (state.mode !== "visual" && state.mode !== "visualLine") {
      state.cursor = editor.cursorPosition
    }
    const top = editor.positionAt(editor.x + 2, Math.max(0, view.contentY - editor.y))
    const bottom = editor.positionAt(editor.x + 2,
      Math.max(0, view.contentY - editor.y + view.height - 2))
    state.viewTopLine = Model.lineForOffset(root._lineStarts, top)
    state.viewBottomLine = Model.lineForOffset(root._lineStarts, bottom)
    return state
  }

  function _vimPress(key) {
    const before = root.vimState.mode
    const state = root._vimStateNow()
    const yankSerial = Number(state.yankSerial) || 0
    const result = Vim.press(state, key)
    if (before !== result.mode || before === "normal") root._breakHistoryGroup()
    const previous = root._undoStack
    root._vimApply(result)
    if (before !== "insert" && result.mode === "insert" && previous !== root._undoStack) {
      root._insertHistoryOpen = root._undoStack.length > 0
    }
    // Delete/change also fill the Vim register, so the serial is the only
    // signal that this press was a copy. It covers visual y, yy, Y and
    // operator yanks with one path.
    if ((Number(result.state.yankSerial) || 0) !== yankSerial
        && String(result.state.clipboard || "") !== "") {
      root._copyToClipboard(result.state.clipboard)
    }
    return true
  }

  function _vimApply(result) {
    root._vimApplying = true
    // Motions carry an equal text string. Compare only on edits so an arrow
    // key does not walk the whole document just to discover nothing changed.
    if (result.edited === true) {
      if (result.edit) {
        root._replaceRange(result.edit.start, result.edit.end, result.edit.text, result.cursor, true)
      } else {
        const edit = Model.changedRange(root._documentText(), result.text)
        if (edit) root._replaceRange(edit.start, edit.oldEnd,
          result.text.slice(edit.start, edit.newEnd), result.cursor, true)
      }
    }
    root.vimState = result.state
    if (result.mode === "command" && root.focusMode) root.focusMode = false
    if (result.selectionStart >= 0) {
      // Assigning cursorPosition over a selection collapses it. Keep the
      // native range intact and let the visual caret overlay mark the active
      // Vim end, which can be either side of the anchor.
      editor.select(result.selectionStart, result.selectionEnd)
    } else {
      editor.cursorPosition = result.cursor
      editor.deselect()
    }
    root._vimApplying = false
    Qt.callLater(root._revealCursor)
    if (result.message && /^E\d/.test(result.message)) root.flashStatus(result.message)
    if (result.action) root._vimAction(result.action)
    if (result.mode === "insert") root._focusEditor()
  }

  function _vimReplaceEvent(event) {
    if (event.key === Qt.Key_Escape) {
      root._vimPress("Escape")
      return true
    }
    if (event.key === Qt.Key_Backspace) {
      const start = Math.max(root.lineStartAt(editor.cursorPosition), editor.cursorPosition - 1)
      editor.remove(start, editor.cursorPosition)
      editor.cursorPosition = start
      return true
    }
    if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
      const at = editor.cursorPosition
      editor.insert(at, "\n")
      editor.cursorPosition = at + 1
      return true
    }
    const text = String(event.text || "")
    if (text === "") return false
    const at = editor.cursorPosition
    const end = root.lineEndAt(at)
    root._replaceRange(at, Math.min(end, at + 1), text, at + text.length, false)
    return true
  }

  function lineStartAt(offset) {
    return Model.offsetForLineStarts(root._lineStarts,
      Model.lineForOffset(root._lineStarts, offset))
  }

  function lineEndAt(offset) {
    const line = Model.lineForOffset(root._lineStarts, offset)
    return line < root._lineStarts.length
      ? Math.max(root.lineStartAt(offset), Model.lineOffset(root._lineStarts, line) - 1)
      : editor.length
  }

  function _vimAction(action) {
    if (action.type === "undo") root._historyStep(action.count, false)
    else if (action.type === "redo") root._historyStep(action.count, true)
    else if (action.type === "save") root.save()
    else if (action.type === "saveAs") {
      if (action.path && action.path !== "") root.saveTo(action.path)
      else root.saveAs()
    }
    else if (action.type === "saveQuit") {
      root.save()
      if (!root.dirty) root.requestClose()
    }
    else if (action.type === "quit") {
      if (action.force) {
        root.savedText = root._documentText()
        root.dirty = false
        TextEditorApp.hide()
      } else root.requestClose()
    }
    else if (action.type === "open") {
      if (root.dirty) root.notify("E37: No write since last change")
      else if (action.path && action.path !== "") root.openFile(action.path)
    }
    else if (action.type === "option") root._applyVimOption(action.name, action.value)
  }

  function _applyVimOption(name, value) {
    // A command and a Settings toggle express the same intent. Route the
    // command through the toggle so persistence, repaint and cursor reveal
    // happen in one place.
    if (name === "lineNumbers" && root.showLineNumbers !== value) root.toggleLineNumbers()
    else if (name === "wrap" && root.wordWrap !== value) root.toggleWordWrap()
    else if (name === "ruledLines" && root.showRuledLines !== value) root.toggleRuledLines()
    else if (name === "cursorLine" && root.highlightCurrentLine !== value) {
      root.toggleCurrentLine()
    }
    else if (name === "scrolloff") root.setVimScrolloff(value)
    else if (name === "undolevels") root.setUndoLimit(value)
  }

  function _breakHistoryGroup() {
    root._historyAt = 0
    root._insertHistoryOpen = false
  }

  function _recordHistory(edits, before, after, standalone) {
    if (edits.length === 0) return
    const now = Date.now()
    const stack = root._undoStack.slice()
    const last = stack[stack.length - 1]
    const edit = edits[0]
    const prior = last ? last[2][last[2].length - 1] : null
    const typing = !standalone && prior && edits.length === 1 && last[1] === before
      && now - root._historyAt < 600
      && ((prior[1] === "" && edit[1] === "" && edit[0] === prior[0] + prior[2].length
           && edit[2].length === 1 && prior[2].slice(-1) !== "\n" && edit[2] !== "\n")
        || (prior[2] === "" && edit[2] === "" && edit[1].length === 1
            && (edit[0] === prior[0] || edit[0] + 1 === prior[0])))
    let cancelled = false
    if (!standalone && last && (typing || root._insertHistoryOpen)) {
      const merged = History.append(last, edit, after)
      cancelled = merged[2].length === 0
      if (cancelled) stack.pop()
      else stack[stack.length - 1] = merged
    } else {
      stack.push([before, after, edits])
    }
    root._undoStack = History.trim(stack, root._undoHistoryLimit(), root.historyCharsInMemory)
    root._redoStack = []
    root._historyAt = standalone || cancelled || root._undoStack.length === 0 ? 0 : now
    root._insertHistoryOpen = !standalone && !cancelled && root._undoStack.length > 0
      && root.vimEnabled && root.vimState.mode === "insert"
    root._historyChanged = true
    root._historyCursor = after
  }

  function _nativeTextEdited() {
    if (root._loading) return
    const before = root._indexedText
    const after = nativeInput.text
    const range = Model.changedRange(before, after)
    if (!range) return
    const cursor = root._keyEditCursor < 0 ? root._historyCursor : root._keyEditCursor
    root._finishKeyEdit()
    root._textEdited([range.start, before.slice(range.start, range.oldEnd),
      after.slice(range.start, range.newEnd)], cursor, range.newEnd)
  }

  function _finishKeyEdit() { root._keyEditCursor = -1 }

  function _historyStep(count, towardsRedo) {
    root._breakHistoryGroup()
    const undo = root._undoStack.slice()
    const redo = root._redoStack.slice()
    const from = towardsRedo ? redo : undo
    const to = towardsRedo ? undo : redo
    if (from.length === 0) return false
    const steps = Math.max(1, Number(count) || 1)
    let invalid = false
    root._loading = true
    root._vimApplying = true
    try {
      for (let i = 0; i < steps && from.length > 0; i++) {
        const transaction = from[from.length - 1]
        const plan = History.replay(transaction, towardsRedo, editor.length,
          (start, end) => editor.getText(start, end))
        if (!plan) {
          invalid = true
          break
        }
        root._spliceEditor(plan[0], plan[1], plan[2])
        editor.cursorPosition = Math.min(editor.length, transaction[towardsRedo ? 1 : 0])
        editor.deselect()
        to.push(from.pop())
      }
    } finally {
      root._vimApplying = false
      root._loading = false
    }
    root._undoStack = invalid ? [] : undo
    root._redoStack = invalid ? [] : redo
    root._historyChanged = true
    root._historyCursor = editor.cursorPosition
    root.vimState = Object.assign({}, root.vimState, {
      text: "", lineIndex: null, cursor: editor.cursorPosition, anchor: editor.cursorPosition,
      mode: root.vimState.mode === "insert" ? "insert" : "normal",
      desiredColumn: -1, count: "", operator: "", pending: "", pendingArg: "",
      command: "", commandCursor: 0, message: ""
    })
    root._commitDocument()
    root._repaintDecorations()
    if (invalid) {
      root._forgetUndoHistory(root.currentPath)
      root.notify("Undo history no longer matches this file and was cleared")
    }
    Qt.callLater(root._revealCursor)
    root._focusEditor()
    return !invalid
  }

  function _spliceEditor(start, end, text) {
    if (root._useVirtualEditor) {
      virtualInput.replaceRange(start, end, text)
    } else {
      if (end > start) nativeInput.remove(start, end)
      if (text !== "") nativeInput.insert(start, text)
    }
  }

  function _replaceRange(start, end, text, cursor, standalone) {
    text = text.replace(/\r\n?/g, "\n")
    const removed = editor.getText(start, end)
    if (removed === text) return false
    const before = editor.cursorPosition
    const length = editor.length
    const loading = root._loading
    root._loading = true
    try {
      root._spliceEditor(start, end, text)
      editor.cursorPosition = Math.min(editor.length, cursor)
    } finally {
      root._loading = loading
    }
    const inserted = editor.getText(start, start + editor.length - length + end - start)
    if (inserted === removed) return false
    root._textEdited([start, removed, inserted], before, editor.cursorPosition, standalone)
    return true
  }

  function _exitVimInsert() {
    if (root.vimState.mode !== "insert") return
    root.vimState = Vim.initial(root._documentText(), editor.cursorPosition)
  }

  // ---------------------------------------------------------------- decorations

  function _repaintScrolling() {
    if (root.showLineNumbers) gutterCanvas.requestPaint()
    // Change bars use viewport coordinates even when the numbers are hidden.
    if (root._diffMarks.length || root._largeDiffRuns.length || diffSlideAnimation.running) {
      diffCanvas.requestPaint()
    }
    if (root.showRuledLines || root.marginActive) ruledCanvas.requestPaint()
    if (root.showMinimap) minimapViewport.requestPaint()
    if (root.vimSearchQuery !== "") vimSearchOverlay.requestPaint()
  }

  function _repaintDecorations() {
    // The minimap's glyph map only depends on the document, so it is repainted
    // here rather than on every scroll frame.
    if (root.showMinimap) minimapCanvas.requestPaint()
    root._scheduleTabDots()
    root._repaintScrolling()
  }

  function paintRuledLines(canvas) {
    if (!canvas.available) return
    const ctx = canvas.getContext("2d")
    if (ctx === null) return
    ctx.clearRect(0, 0, canvas.width, canvas.height)
    if (!root.showRuledLines && !root.marginActive) return

    if (root.showRuledLines && root._lineStarts.length > 0) {
      // Every rule is measured from the line it belongs to. A constant row
      // step accumulates Qt's fractional text metrics at some zoom levels, so
      // the paper would drift away from the glyphs further down the viewport.
      // Drawing each line's own bottom edge keeps the rule attached at every
      // font size and when a line wraps.
      //
      // The walk starts at the first line the viewport can show and stops at
      // the first one below it. Measuring the whole document instead cost
      // 58 ms per scroll frame on a 20k-line file (measured), and every rule
      // it produced outside the viewport was discarded by the bounds test.
      const starts = root._lineStarts
      ctx.strokeStyle = Ui.tint("foreground_1", 0.11)
      ctx.lineWidth = 1
      root._ruledRows = 0
      let index = root._visibleFrom(starts)
      let rect = editor.positionToRectangle(Model.lineOffset(starts, index))
      while (index < starts.length) {
        // A wrapped logical line occupies several visual rows. The next logical
        // line's top is the end of that run; step by the measured cell height so
        // every visual row receives its rule without assuming a viewport-wide
        // constant baseline.
        const endRect = index + 1 < starts.length
          ? editor.positionToRectangle(Model.lineOffset(starts, index + 1))
          : editor.positionToRectangle(editor.length)
        if (rect.height > 0) {
          const startY = editor.y + rect.y - view.contentY
          if (startY > canvas.height + 1) break
          const nextY = index + 1 < starts.length
            ? editor.y + endRect.y - view.contentY
            : editor.y + endRect.y + endRect.height - view.contentY
          const rows = Math.max(1, Math.round((nextY - startY) / rect.height))
          const firstRow = Math.max(1, Math.ceil((-1 - startY) / rect.height))
          const lastRow = Math.min(rows, Math.floor((canvas.height + 1 - startY) / rect.height))
          for (let row = firstRow; row <= lastRow; row++) {
            const y = startY + row * rect.height
            ctx.beginPath()
            ctx.moveTo(0, y - 0.5)
            ctx.lineTo(canvas.width, y - 0.5)
            ctx.stroke()
            root._ruledRows++
          }
        }
        rect = endRect
        index++
      }
    }

    if (root.marginActive) {
      const marginX = editor.x + root.marginWidth - view.contentX
      if (marginX >= 0 && marginX <= canvas.width) {
        ctx.strokeStyle = Ui.tint("accent", 0.2)
        ctx.beginPath()
        ctx.moveTo(marginX + 0.5, 0)
        ctx.lineTo(marginX + 0.5, canvas.height)
        ctx.stroke()
      }
    }
  }

  // A tab is invisible whitespace, so the indicator puts a small dot at the
  // start of each tab cell. The dots are plain items in content coordinates:
  // scrolling moves them with the text instead of uploading a viewport-sized
  // canvas per frame. Only visible rows are read, and the scan stops at the
  // first tab below them.
  function _rebuildTabDots() {
    tabDotClock.stop()
    if (!root.tabIndicators || editor === null || root._lineStarts.length === 0) {
      root._tabDots = []
      root._tabDotFirst = -1
      return
    }

    const starts = root._lineStarts
    const radius = Math.max(1, Math.round(root.fontSize / 8))
    const inset = Math.max(2, editorMetrics.averageCharacterWidth / 2)
    const top = view.contentY
    // Build one screen past the viewport so ordinary scrolling does not need
    // a rebuild at every line boundary.
    const bottom = top + 2 * view.height
    const first = root._visibleFrom(starts)
    const dots = []
    for (let index = first; index < starts.length && dots.length < 256; index++) {
      const start = Model.lineOffset(starts, index)
      const end = index + 1 < starts.length
        ? Model.lineOffset(starts, index + 1) - 1 : editor.length
      if (end > start) {
        const line = editor.getText(start, end)
        let at = line.indexOf("\t")
        while (at !== -1 && dots.length < 256) {
          const rect = editor.positionToRectangle(start + at)
          const y = editor.y + rect.y
          if (y > bottom) {
            root._tabDotFirst = first
            root._tabDots = dots
            return
          }
          if (y + rect.height >= top) {
            const x = editor.x + rect.x
            // Unwrapped rows continue to the right, so x alone can stop the
            // scan there. Wrapped rows continue below, where y is the stop.
            if (!root.wordWrap && x > view.width + view.contentX) break
            dots.push({ x: x + inset, y: y + rect.height / 2, size: radius * 2 })
          }
          at = line.indexOf("\t", at + 1)
        }
      }
    }
    root._tabDotFirst = first
    root._tabDots = dots
  }

  // Dots move with the content, so a scroll only needs a rebuild when the
  // first visible line changes (or the viewport resized).
  function _syncTabDots() {
    if (!root.tabIndicators) return
    if (root._visibleFrom(root._lineStarts) !== root._tabDotFirst) {
      root._scheduleTabDots()
    }
  }

  // Typing restarts this: one rebuild at the pause beats one per keystroke.
  function _scheduleTabDots() {
    if (root.tabIndicators) tabDotClock.restart()
  }

  function paintVimSearch(canvas) {
    if (!canvas.available) return
    const ctx = canvas.getContext("2d")
    if (ctx === null) return
    ctx.clearRect(0, 0, canvas.width, canvas.height)
    if (root.vimSearchQuery === "") return
    const matches = root.vimSearchMatches
    ctx.fillStyle = Ui.tint("accent", 0.36)
    // Matches are in document order and their cells are monotonic, so the
    // first one that can be on screen is found by bisecting instead of
    // measuring every hit on every scroll frame.
    let low = 0
    let high = matches.length - 1
    let first = matches.length
    while (low <= high) {
      const mid = (low + high) >> 1
      const rect = editor.positionToRectangle(matches[mid].start)
      if (editor.y + rect.y - view.contentY + rect.height >= 0) {
        first = mid
        high = mid - 1
      } else low = mid + 1
    }
    for (let i = first; i < matches.length; i++) {
      const match = matches[i]
      const rect = editor.positionToRectangle(match.start)
      const y = editor.y + rect.y - view.contentY
      if (y > canvas.height) break
      const end = editor.positionToRectangle(match.start + match.length)
      const x = editor.x + rect.x - view.contentX
      const width = Math.max(1, end.y === rect.y
        ? end.x - rect.x : view.width - rect.x)
      ctx.fillRect(x, y, width, Math.max(1, rect.height))
    }
  }

  function paintMinimap(canvas) {
    if (!canvas.available) return
    const ctx = canvas.getContext("2d")
    if (ctx === null) return
    const w = canvas.width, h = canvas.height
    ctx.clearRect(0, 0, w, h)
    ctx.fillStyle = Ui.solid("background_0")
    ctx.fillRect(0, 0, w, h)

    const starts = root._lineStarts
    const count = starts.length
    const body = Math.max(1, h - 8)
    const innerW = Math.max(1, w - 8)
    // Draw the real glyph distribution, one sampled line at a time. This is
    // deliberately a density map rather than a length bar: indentation, word
    // groups and punctuation all survive at a scale where letters cannot.
    // Contiguous glyphs become one rect per run instead of one per pixel, so
    // a wide map costs a handful of draws per sampled line.
    if (count > 0) {
      const stride = Math.max(1, Math.ceil(count / 900))
      const band = Math.max(1, Math.min(3, Math.round(body / Math.max(1, count / stride))))
      ctx.fillStyle = Ui.tint("foreground_1", 0.34)
      for (let i = 0; i < count; i += stride) {
        const start = Model.lineOffset(starts, i)
        const end = i + 1 < count ? Model.lineOffset(starts, i + 1) - 1 : editor.length
        const len = Math.max(0, end - start)
        if (len === 0) continue
        const y = 4 + (i / Math.max(1, count - 1)) * (body - 1)
        const line = editor.getText(start, end)
        let runStart = -1
        for (let x = 0; x < innerW; x++) {
          const at = Math.min(len - 1, Math.floor(x / innerW * len))
          const ch = line.charAt(at)
          const blank = ch === " " || ch === "\t" || ch === "\n" || ch === "\r"
          if (!blank && runStart < 0) runStart = x
          else if (blank && runStart >= 0) {
            ctx.fillRect(4 + runStart, y, x - runStart, band)
            runStart = -1
          }
        }
        if (runStart >= 0) ctx.fillRect(4 + runStart, y, innerW - runStart, band)
      }
    }
  }

  // The viewport box is the only part that moves while scrolling. Keeping it
  // on its own canvas means a wheel step repaints one small outline instead
  // of rescanning the whole document.
  function paintMinimapViewport(canvas) {
    if (!canvas.available) return
    const ctx = canvas.getContext("2d")
    if (ctx === null) return
    const w = canvas.width, h = canvas.height
    ctx.clearRect(0, 0, w, h)
    const body = Math.max(1, h - 8)
    const maxY = Math.max(1, view.contentHeight)
    const vy = 4 + (view.contentY / maxY) * body
    const vh = Math.min(body, Math.max(6, (view.height / maxY) * body))
    ctx.fillStyle = Ui.tint("accent", 0.2)
    ctx.fillRect(2, vy, w - 4, vh)
    ctx.strokeStyle = Ui.tint("accent", 0.6)
    ctx.lineWidth = 1
    ctx.strokeRect(2.5, vy + 0.5, w - 5, vh - 1)
  }

  // The minimap moves the viewport and nothing else. The caret and any
  // selection belong to the document, not to the view: dragging the map past
  // them leaves them on their line. Revealing the caret here would also pull
  // the viewport straight back to it, undoing the scroll.
  function scrollMinimap(fraction) {
    root._followingCursorScroll = false
    const f = Math.max(0, Math.min(1, Number(fraction) || 0))
    const maxY = Math.max(0, view.contentHeight - view.height)
    scrollAnimation.stop()
    root._scrollTarget = f * maxY
    view.contentY = f * maxY
  }

  // Everything a wheel event carries, in the editor's own travel units. A
  // 120-unit angle detent is authoritative over any pixel axis beside it: a
  // Wayland mouse can report both, and a device typed as a touchpad may still
  // send detents. A real pixel stream follows its device instead — a touchpad
  // keeps its resolution, and a coarse mouse with no angle detent is scaled
  // up to a detent's worth so one notch is not a single line.
  function wheelDelta(event) {
    const angle = event.angleDelta
    const pixel = event.pixelDelta
    const device = event.device
    const touchpad = device !== null && device !== undefined
      && device.type === PointerDevice.TouchPad
    let dy = 0
    let dx = 0
    if (angle.y !== 0) {
      dy = (angle.y / 120) * root.editorLineHeight * root.wheelRows
    } else if (pixel.y !== 0) {
      dy = touchpad ? pixel.y : pixel.y * root.mouseWheelPixelScale
    }
    if (angle.x !== 0) {
      dx = (angle.x / 120) * 128
    } else if (pixel.x !== 0) {
      dx = touchpad ? pixel.x : pixel.x * root.mouseWheelPixelScale
    }
    // A detent is discrete: one coarse mouse event should never travel less
    // than a few rows. Dense streams (high-resolution wheels) keep their own
    // deltas so a split detent is not multiplied; an angle delta is already
    // proportional.
    if (!touchpad && angle.y === 0 && dy !== 0) {
      const now = Date.now()
      const dense = now - root._lastWheelAt < 15
      root._lastWheelAt = now
      const floor = root.editorLineHeight * 4
      if (!dense && Math.abs(dy) < floor) {
        dy = (dy < 0 ? -1 : 1) * floor
      }
    }
    return {
      dy: dy,
      dx: dx,
      angleY: angle.y,
      pixelY: pixel.y,
      deviceType: device === null || device === undefined ? -1 : device.type
    }
  }

  // One wheel step, shared by the surface and the probe. Pixel deltas keep a
  // touchpad's resolution; angle deltas get eight text rows per notch. Both
  // animate through the smoothed target: a raw jump reads as a
  // low-resolution step, and a short fixed-duration tween would stutter
  // under a stream of wheel events.
  function scrollBy(dy, dx, animate) {
    if (editor === null) return
    if (dy !== 0) {
      root._followingCursorScroll = false
      if (animate !== true || !MotionPolicy.enabled) {
        scrollAnimation.stop()
        const target = Model.scrollOffset(
          view.contentY, view.contentHeight, view.height, dy, 1)
        root._scrollTarget = target
        view.contentY = target
      } else {
        // A burst of wheel events accumulates into one target. The frame
        // ticker keeps easing toward it, so every notch is kept instead of
        // being overwritten by the previous animation's end state.
        if (!scrollAnimation.running) root._scrollTarget = view.contentY
        root._scrollTarget = Model.scrollOffset(
          root._scrollTarget, view.contentHeight, view.height, dy, 1)
        if (!scrollAnimation.running) scrollAnimation.start()
      }
    }
    if (dx !== 0) {
      const maxX = Math.max(0, view.contentWidth - view.width)
      const target = Math.max(0, Math.min(maxX, view.contentX - dx))
      if (animate !== true || !MotionPolicy.enabled) {
        horizontalScrollAnimation.stop()
        view.contentX = target
      } else {
        horizontalScrollAnimation.stop()
        horizontalScrollAnimation.from = view.contentX
        horizontalScrollAnimation.to = target
        horizontalScrollAnimation.duration = 70
        horizontalScrollAnimation.start()
      }
    }
  }

  // The ticker passes no argument and reads its own frame clock. Tests may
  // pass a synthetic step: the offscreen harness runs no compositor frame
  // clock, so an observed tween has to advance by hand.
  function _stepScroll(frameTime) {
    const dt = frameTime === undefined ? scrollAnimation.frameTime : frameTime
    const maxY = Math.max(0, view.contentHeight - view.height)
    const target = Math.max(0, Math.min(maxY, root._scrollTarget))
    const next = Model.scrollStep(view.contentY, target, dt, 30, 1200)
    if (Math.abs(target - next) < 0.5) {
      view.contentY = target
      root._scrollTarget = target
      scrollAnimation.stop()
      return
    }
    view.contentY = Math.max(0, Math.min(maxY, next))
  }

  // Enter copies the indentation of the text before the caret, which becomes
  // the previous line once the break lands. A caret inside the indent keeps
  // only the part that stays above. No indent returns false so the editor's
  // own newline handles the line.
  // Read only the whitespace run, never the rest of the line: a caret at the
  // end of a very long line must not copy that line just to find its indent.
  function _indentBefore(start, position) {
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
    if (!root.autoIndent) return false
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
    if (!outdent) {
      editor.insert(editor.cursorPosition, root.tabsAsSpaces ? "  " : "\t")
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

  // A reveal is a scroll like any other. A distant jump — PageDown, a
  // go-to-line, a click far below — rides the wheel's tween; a line or two is
  // ordinary typing and lands immediately so the caret never trails the edit.
  function _stepCursorScroll() {
    if (!root._followingCursorScroll || root._writingCursorScroll) return
    const done = Math.abs(root._cursorDocY - root._cursorScrollEnd) < 0.1
    const position = done ? root._scrollTarget
      : root._cursorDocY * root._cursorScrollScale + root._cursorScrollOffset
    root._writingCursorScroll = true
    view.contentY = Math.max(0, Math.min(view.contentHeight - view.height, position))
    root._writingCursorScroll = false
    if (done) root._followingCursorScroll = false
  }

  function _revealY(y, cursorY) {
    const maxY = Math.max(0, view.contentHeight - view.height)
    const target = Math.max(0, Math.min(maxY, Number(y) || 0))
    const travel = target - view.contentY
    const cursorTravel = cursorY - root._cursorDocY
    // At scrolloff, the caret glide drives the viewport as well. While both
    // travel one row together the highlighted row stays fixed on screen.
    if (root.vimCursorBlock && root.vimScrolloff > 0 && MotionPolicy.enabled
        && root.chromeReady && root._cursorGlide && !root._typing
        && Math.abs(travel) > 0.1 && Math.abs(travel) <= view.height / 2
        && Math.abs(cursorTravel) > 0.1 && travel * cursorTravel > 0) {
      scrollAnimation.stop()
      root._scrollTarget = target
      root._cursorScrollEnd = cursorY
      root._cursorScrollScale = travel / cursorTravel
      root._cursorScrollOffset = view.contentY - root._cursorDocY * root._cursorScrollScale
      root._followingCursorScroll = true
      return
    }
    root._followingCursorScroll = false
    if (!MotionPolicy.enabled
        || (root._useVirtualEditor && Math.abs(travel) > view.height)
        || Math.abs(travel) <= root.editorLineHeight * 2) {
      scrollAnimation.stop()
      root._scrollTarget = target
      view.contentY = target
      return
    }
    root._scrollTarget = target
    if (!scrollAnimation.running) scrollAnimation.start()
  }

  function _revealCursor() {
    if (editor === null || editor === undefined || !editor.visible) return
    const rect = editor.positionToRectangle(root.displayCursorPosition)
    const top = editor.y + rect.y
    const bottom = top + Math.max(1, rect.height)
    // scrolloff is a cursor-motion margin, not a general scroll limit: the
    // viewport reserves that many text rows around the caret whenever a
    // motion reveals it. Zero restores the editor's ordinary 20px inset.
    const margin = root.vimEnabled && root.vimScrolloff > 0
      ? Math.min(root.vimScrolloff * root.editorLineHeight,
        Math.max(0, (view.height - rect.height) / 2)) : 20
    // scrolloff is vertical only. A large value must not turn the horizontal
    // reveal into a page jump when a long unwrapped line is entered.
    const horizontalPad = 20
    if (top < view.contentY + margin) {
      root._revealY(top - margin, rect.y)
    } else if (bottom > view.contentY + view.height - margin) {
      root._revealY(bottom + margin - view.height, rect.y)
    } else if (root._followingCursorScroll && Math.abs(rect.y - root._cursorScrollEnd) > 0.1) {
      root._followingCursorScroll = false
    }
    if (!root.wordWrap) {
      const left = editor.x + rect.x
      const right = left + Math.max(1, rect.width)
      const maxX = Math.max(0, view.contentWidth - view.width)
      if (left < view.contentX + horizontalPad) {
        view.contentX = Math.min(maxX, Math.max(0, left - horizontalPad))
      } else if (right > view.contentX + view.width - horizontalPad) {
        view.contentX = Math.min(maxX,
          Math.max(0, right + horizontalPad - view.width))
      }
    }
  }

  function _revealActiveTab() {
    try {
      if (tabsScroll === null || tabsScroll === undefined) return
      const kids = tabsRow.children
      for (let i = 0; i < kids.length; i++) {
        const chip = kids[i]
        if (chip === null || chip === undefined || chip.current !== true) continue
        const left = chip.x
        const right = left + chip.width
        if (left < tabsScroll.contentX) tabsScroll.contentX = left
        else if (right + 26 > tabsScroll.contentX + tabsScroll.width) {
          tabsScroll.contentX = Math.max(0, Math.min(
            tabsScroll.contentWidth - tabsScroll.width,
            right + 26 - tabsScroll.width))
        }
        return
      }
    } catch (e) { }
  }

  // The first logical line that can intersect the viewport. Every line is
  // found by searching the line starts rather than dividing by the row
  // height: a rounded row height drifts by a row every few thousand lines,
  // and past that point the gutter would start painting below the viewport
  // top instead of at it.
  function _visibleFrom(starts) {
    const visibleTop = view.contentY - editor.y
    let low = 0
    let high = starts.length - 1
    while (low < high) {
      const mid = (low + high + 1) >> 1
      const y = editor.positionToRectangle(Model.lineOffset(starts, mid)).y
      if (y <= visibleTop) low = mid
      else high = mid - 1
    }
    return Math.max(0, low - 1)
  }

  function paintGutter(canvas) {
    if (!canvas.available) return
    const ctx = canvas.getContext("2d")
    if (ctx === null) return
    ctx.clearRect(0, 0, canvas.width, canvas.height)
    if (!root.showLineNumbers || root._lineStarts.length === 0) return

    const starts = root._lineStarts
    const first = root._visibleFrom(starts)
    ctx.fillStyle = Ui.tint("foreground_1", 0.55)
    ctx.font = root.fontSize + "px " + JSON.stringify(root.editorFont)
    ctx.textAlign = "right"
    ctx.textBaseline = "middle"
    const right = canvas.width - 8
    for (let i = first; i < starts.length; i++) {
      const rect = editor.positionToRectangle(Model.lineOffset(starts, i))
      const height = Math.max(1, rect.height)
      const y = editor.y + rect.y - view.contentY
      if (y > view.height) break
      if (y + height >= 0) ctx.fillText(String(i + 1), right, y + height / 2)
    }
  }

  // One change bar at a row's top edge: a solid bar for a line that exists,
  // a triangle for the seam where removed lines used to be. Ease the slide
  // so the bar crosses the clipped edge early and slows into place.
  function _paintDiffBar(ctx, mark, y, height, progress) {
    const remaining = 1 - progress
    const offset = -8 * remaining * remaining * remaining
    if (mark === "added" || mark === "modified") {
      ctx.fillStyle = mark === "added" ? Ui.solid("green") : Ui.solid("yellow")
      ctx.fillRect(1 + offset, y + 1, 3, Math.max(2, height - 2))
      return
    }
    if (mark !== "deleted" && mark !== "deletedEnd") return
    ctx.fillStyle = Ui.solid("red")
    ctx.beginPath()
    if (mark === "deleted") {
      ctx.moveTo(1 + offset, y)
      ctx.lineTo(7 + offset, y)
      ctx.lineTo(1 + offset, y + 6)
    } else {
      ctx.moveTo(1 + offset, y + height)
      ctx.lineTo(7 + offset, y + height)
      ctx.lineTo(1 + offset, y + height - 6)
    }
    ctx.closePath()
    ctx.fill()
  }

  function paintDiffBars(canvas) {
    if (!canvas.available) return
    const ctx = canvas.getContext("2d")
    if (ctx === null) return
    ctx.clearRect(0, 0, canvas.width, canvas.height)
    if (root._lineStarts.length === 0) return

    const starts = root._lineStarts
    const first = root._visibleFrom(starts)
    const marks = root._diffMarks
    const slides = root._diffSlides
    const leaving = root._diffLeaving
    for (let i = first; i < starts.length; i++) {
      const rect = editor.positionToRectangle(Model.lineOffset(starts, i))
      const height = Math.max(1, rect.height)
      const y = editor.y + rect.y - view.contentY
      if (y > view.height) break
      if (y + height < 0) continue
      const transition = root._largeDocument ? root._largeDiffSlides[i] : undefined
      if (transition && transition.exit > 0) {
        root._paintDiffBar(ctx, transition.leaving, y, height, transition.exit)
      }
      const ghost = leaving[i]
      if (ghost !== undefined && ghost.slide > 0) {
        root._paintDiffBar(ctx, ghost.mark, y, height, ghost.slide)
      }
      const mark = root._largeDocument
        ? Model.diffRunMark(root._largeDiffRuns, i)
        : i < marks.length ? marks[i] : ""
      const slide = root._largeDocument ? (transition?.enter ?? 1) : (i < slides.length ? slides[i] : 1)
      if (mark !== "" && slide > 0) {
        root._paintDiffBar(ctx, mark, y, height, slide)
      }
    }
  }

  // ---------------------------------------------------------------- feedback

  function notify(text) {
    root.toast = String(text)
    root.toastActive = true
    toastClock.restart()
  }

  function flashStatus(text) {
    root.statusMessage = String(text)
    statusClock.restart()
  }

  function _loadPreferences() {
    let state = null
    try { state = ShellState.section("textEditor") } catch (e) { state = null }
    if (state === null || state === undefined) return
    if (typeof state.lineNumbers === "boolean") root.showLineNumbers = state.lineNumbers
    if (typeof state.statusBar === "boolean") root.showStatusBar = state.statusBar
    if (typeof state.wordWrap === "boolean") root.wordWrap = state.wordWrap
    if (typeof state.tabsAsSpaces === "boolean") root.tabsAsSpaces = state.tabsAsSpaces
    if (typeof state.tabIndicators === "boolean") root.tabIndicators = state.tabIndicators
    if (typeof state.autoIndent === "boolean") root.autoIndent = state.autoIndent
    if (typeof state.ruledLines === "boolean") root.showRuledLines = state.ruledLines
    if (typeof state.margin === "boolean") root.showMargin = state.margin
    root.marginColumns = Math.max(60, Math.min(120,
      Number(state.marginColumns) || 80))
    if (typeof state.currentLine === "boolean") root.highlightCurrentLine = state.currentLine
    if (typeof state.minimap === "boolean") root.showMinimap = state.minimap
    root.minimapWidth = Math.max(48, Math.min(160,
      Number(state.minimapWidth) || 72))
    if (typeof state.vim === "boolean") root.vimEnabled = state.vim
    root.vimConfirmed = state.vimConfirmed === true
    root.vimScrolloff = Math.max(0, Math.min(50,
      Number(state.vimScrolloff) || 3))
    root.undoLimit = Math.max(1, Math.min(500,
      Number(state.undoLimit ?? state.vimUndoLimit) || 50))
    root.fontSize = Model.clampFontSize(state.fontSize)
    root.fontFamily = Model.resolveFontFamily(state.fontFamily, root.availableFonts)
  }

  function _persistPreferences() {
    try {
      ShellState.updateSection("textEditor", {
        lineNumbers: root.showLineNumbers,
        statusBar: root.showStatusBar,
        wordWrap: root.wordWrap,
        tabsAsSpaces: root.tabsAsSpaces,
        tabIndicators: root.tabIndicators,
        autoIndent: root.autoIndent,
        ruledLines: root.showRuledLines,
        margin: root.showMargin,
        marginColumns: root.marginColumns,
        currentLine: root.highlightCurrentLine,
        minimap: root.showMinimap,
        minimapWidth: root.minimapWidth,
        vim: root.vimEnabled,
        vimConfirmed: root.vimConfirmed,
        vimScrolloff: root.vimScrolloff,
        undoLimit: root.undoLimit,
        fontSize: root.fontSize,
        fontFamily: root.fontFamily
      })
    } catch (e) { }
  }

  // ---------------------------------------------------------------- processes

  property FileView reader: FileView {
    id: readView
    preload: true
    printErrors: false
    onLoaded: Qt.callLater(root._finishFileRead, true)
    onLoadFailed: Qt.callLater(root._finishFileRead, false)
  }

  property FileView writer: FileView {
    id: writeView
    atomicWrites: true
    blockWrites: true
    printErrors: false
    property bool writeOk: true
    onSaveFailed: writeView.writeOk = false
  }

  property FileView undoReader: FileView {
    id: historyReader
    printErrors: false
  }

  property Process analysis: Process {
    id: analysisProcess

    command: ["node", Quickshell.shellDir + "/features/apps/textEditor/TextEditorAnalysis.mjs"]
    property int revision: 0
    property string textSnapshot: ""
    property string savedSnapshot: ""
    property string header: ""
    stdout: StdioCollector { id: analysisOut }
    onStarted: {
      analysisProcess.write(analysisProcess.header + "\n")
      analysisProcess.write(analysisProcess.textSnapshot)
      if (analysisProcess.savedSnapshot !== "") analysisProcess.write(analysisProcess.savedSnapshot)
      analysisProcess.textSnapshot = ""
      analysisProcess.savedSnapshot = ""
      analysisProcess.stdinEnabled = false
    }
    onExited: exitCode => {
      root._applyDocumentAnalysis(analysisProcess.revision, exitCode === 0 ? analysisOut.text : "")
    }
  }

  property Process clipboardWriter: Process {
    id: textClipboardWriter

    stdinEnabled: false
    stdout: StdioCollector {}
    stderr: StdioCollector {}
    property string payload: ""

    onStarted: {
      if (textClipboardWriter.payload === "") {
        textClipboardWriter.stdinEnabled = false
        return
      }
      try { textClipboardWriter.write(textClipboardWriter.payload) } catch (e) {}
      textClipboardWriter.payload = ""
      textClipboardWriter.stdinEnabled = false
    }
  }

  property Process picker: Process {
    id: filePicker

    stdout: StdioCollector { id: pickerOut; waitForEnd: true }
    stderr: StdioCollector {}
    onExited: function(exitCode) {
      const accept = root._pickerAccept
      root._pickerAccept = null
      if (exitCode === 127) {
        root.notify("Zenity is not installed")
        return
      }
      const chosen = String(pickerOut.text === undefined ? "" : pickerOut.text).replace(/\r?\n$/, "")
      if (exitCode !== 0 || chosen === "") return
      // Process.running is still true while onExited runs. openFile rightly
      // treats a live picker as modal, so the chosen path must be accepted on
      // the next turn, after the process has released the window.
      if (typeof accept === "function") {
        // The window may have been dismissed before this turn runs; a pending
        // open must not land in a surface the user has already closed.
        Qt.callLater(function() {
          if (TextEditorApp.visible) accept(chosen)
        })
      }
    }
  }

  property Timer toastTimer: Timer {
    id: toastClock
    interval: 2400
    repeat: false
    onTriggered: root.toastActive = false
  }

  // The change bars advance on the frame clock, so one slide lasts diffSlideMs
  // whatever the display's refresh rate.
  property FrameAnimation diffSlide: FrameAnimation {
    id: diffSlideAnimation

    running: false
    onTriggered: root._stepDiffSlide(diffSlideAnimation.frameTime)
  }

  property Timer statusTimer: Timer {
    id: statusClock
    interval: 3000
    repeat: false
    onTriggered: root.statusMessage = ""
  }

  // ---------------------------------------------------------------- window

  property Window nativeWindow: Window {
    id: editorWindow

    visible: TextEditorApp.visible && !TextEditorApp._unloadPending && (root.controller === null
      || (root.controller.window === root && Ui.primaryScreen !== null))
    screen: WindowScreen.forScreen(Ui.primaryScreen)
    color: Ui.solid("background_0")
    title: root.title
    width: 1000
    height: 700
    minimumWidth: 640
    minimumHeight: 400

    // Let Wayland map the native window and establish its viewport geometry
    // before TextEdit lays out the file at the requested window size.
    onFrameSwapped: {
      if (root.controller !== null && !root._presented) Qt.callLater(root.acceptPendingRequest)
    }

    // The font list is placed once from the field's geometry, so a resize
    // re-places it instead of leaving it at the old point.
    onWidthChanged: if (root.fontMenuOpen) root._placeFontMenu()
    onHeightChanged: if (root.fontMenuOpen) root._placeFontMenu()

    onVisibleChanged: {
      if (!editorWindow.visible) {
        root._followingCursorScroll = false
        root._openQueue = []
        root._readingPath = ""
        readView.path = ""
        root.findOpen = false
        root.menuOpen = false
        root.settingsOpen = false
        root.fontMenuOpen = false
        root.focusMode = false
        root.closePromptOpen = false
        root.vimPromptOpen = false
        root.pendingAction = ""
        root.pendingTabId = ""
        root.statusMessage = ""
        statusClock.stop()
        root.toastActive = false
        toastClock.stop()
        root._pickerAccept = null
        root.chromeReady = false
        root._typing = false
        typingClock.stop()
        gutterSlideClock.stop()
        root._settleGutterSlide()
        diffSlideAnimation.stop()
        root._exitVimInsert()
        root._persistUndoNow()
        if (filePicker.running) filePicker.running = false
        return
      }
      Qt.callLater(function() {
        if (editorWindow.visible) {
          editorWindow.requestActivate()
          root._focusEditor()
        }
      })
    }
    onClosing: close => {
      close.accepted = false
      root.requestClose()
    }

    Item {
      id: content

      anchors.fill: parent
      focus: true

      FontMetrics {
        id: editorMetrics
        font.family: root.editorFont
        font.pixelSize: root.fontSize
      }

      HoverHandler {
        id: chromeHover
        objectName: "textEditorChromeHover"
      }

      // Motion starts only after the window's first settled frame. The bars
      // are laid out on open, so animating from a half-measured geometry reads
      // as a sweep; the short delay is the edge that says the layout is done.
      Timer {
        id: chromeSettle
        interval: 120
        running: editorWindow.visible && !root.chromeReady
        onTriggered: root.chromeReady = true
      }

      Timer {
        id: caretBlink
        interval: 530
        repeat: true
        running: !root.vimEnabled && editor !== null
          && editor.activeFocus
        onTriggered: root._caretBlinkOn = !root._caretBlinkOn
        onRunningChanged: if (running) root._caretBlinkOn = true
      }

      Timer {
        id: typingClock
        interval: 160
        repeat: false
        onTriggered: root._typing = false
      }

      // The typing pause the deferred counters wait for. Restarted by every
      // keystroke, so a burst pays for one pass when it ends.
      Timer {
        id: statsClock
        interval: 180
        repeat: false
        onTriggered: root._flushDocumentStats()
      }

      Timer {
        id: editorLayoutClock
        interval: 70
        onTriggered: view.layoutWidth = view.requestedLayoutWidth
      }

      // One frame after a font, wrap or width change, re-measure the cell.
      // The layout pass lands before the next timer tick.
      Timer {
        id: layoutMeasureClock
        interval: 16
        repeat: false
        onTriggered: root._layoutRevision++
      }

      // A Behavior has no completion signal; this fires just after its own
      // duration, including after a retarget restarts the animation.
      Timer {
        id: gutterSlideClock
        interval: Ui.normalMs + 20
        repeat: false
        onTriggered: root._settleGutterSlide()
      }

      Timer {
        id: tabDotClock
        interval: 120
        repeat: false
        onTriggered: root._rebuildTabDots()
      }

      Shortcut {
        sequence: "Ctrl+N"
        enabled: root.shortcutsEnabled
        onActivated: root.requestNew()
      }
      Shortcut {
        sequence: "Ctrl+O"
        enabled: root.shortcutsEnabled
        onActivated: root.requestOpen()
      }
      Shortcut {
        sequence: "Ctrl+S"
        enabled: root.shortcutsEnabled
        onActivated: root.save()
      }
      Shortcut {
        sequence: "Ctrl+Shift+S"
        enabled: root.shortcutsEnabled
        onActivated: root.saveAs()
      }
      Shortcut {
        sequence: "Ctrl+Z"
        enabled: root.shortcutsEnabled
        onActivated: root.undo()
      }
      Shortcut {
        sequence: "Ctrl+Shift+Z"
        enabled: root.shortcutsEnabled
        onActivated: root.redo()
      }
      Shortcut {
        sequence: "Ctrl+Y"
        enabled: root.shortcutsEnabled
        onActivated: root.redo()
      }
      Shortcut {
        sequence: "Ctrl+F"
        enabled: root.shortcutsEnabled && !root.vimActive
        onActivated: root.openFind("find")
      }
      Shortcut {
        sequence: "Ctrl+H"
        enabled: root.shortcutsEnabled
        onActivated: root.openFind("replace")
      }
      Shortcut {
        sequence: "F3"
        enabled: root.shortcutsEnabled
        onActivated: root.findNext()
      }
      Shortcut {
        sequence: "Shift+F3"
        enabled: root.shortcutsEnabled
        onActivated: root.findPrevious()
      }
      Shortcut {
        sequence: "Ctrl+G"
        enabled: root.shortcutsEnabled
        onActivated: root.openFind("goto")
      }
      // Vim owns Ctrl+W as a window-command prefix. The close-tab binding is
      // for the default editor grammar only.
      Shortcut {
        sequence: "Ctrl+W"
        enabled: root.shortcutsEnabled && !root.vimEnabled
        onActivated: root.closeTabAt(root.activeTabId)
      }
      // Alt+1..9 jumps to the matching position in the tab strip.
      Shortcut { sequence: "Alt+1"; enabled: root.shortcutsEnabled; onActivated: root._activateTabNumber(1) }
      Shortcut { sequence: "Alt+2"; enabled: root.shortcutsEnabled; onActivated: root._activateTabNumber(2) }
      Shortcut { sequence: "Alt+3"; enabled: root.shortcutsEnabled; onActivated: root._activateTabNumber(3) }
      Shortcut { sequence: "Alt+4"; enabled: root.shortcutsEnabled; onActivated: root._activateTabNumber(4) }
      Shortcut { sequence: "Alt+5"; enabled: root.shortcutsEnabled; onActivated: root._activateTabNumber(5) }
      Shortcut { sequence: "Alt+6"; enabled: root.shortcutsEnabled; onActivated: root._activateTabNumber(6) }
      Shortcut { sequence: "Alt+7"; enabled: root.shortcutsEnabled; onActivated: root._activateTabNumber(7) }
      Shortcut { sequence: "Alt+8"; enabled: root.shortcutsEnabled; onActivated: root._activateTabNumber(8) }
      Shortcut { sequence: "Alt+9"; enabled: root.shortcutsEnabled; onActivated: root._activateTabNumber(9) }
      Shortcut {
        sequence: "Ctrl+Shift+L"
        enabled: root.shortcutsEnabled
        onActivated: root.toggleLineNumbers()
      }
      Shortcut {
        sequence: "Alt+Z"
        enabled: root.shortcutsEnabled
        onActivated: root.toggleWordWrap()
      }
      Shortcut {
        sequence: "Ctrl+Shift+B"
        enabled: root.shortcutsEnabled
        onActivated: root.toggleStatusBar()
      }
      Shortcut {
        sequence: "Ctrl+="
        enabled: root.shortcutsEnabled
        onActivated: root.zoomBy(1)
      }
      Shortcut {
        sequence: "Ctrl+-"
        enabled: root.shortcutsEnabled
        onActivated: root.zoomBy(-1)
      }
      Shortcut {
        sequence: "Ctrl+0"
        enabled: root.shortcutsEnabled
        onActivated: root.resetZoom()
      }
      Shortcut {
        sequence: "Ctrl+,"
        enabled: root.shortcutsEnabled
        onActivated: root.settingsOpen ? root.closeSettings() : root.openSettings()
      }
      Shortcut {
        objectName: "textEditorSettingsEscape"
        sequence: "Escape"
        enabled: root.settingsOpen
        onActivated: root.fontMenuOpen ? root.closeFontMenu() : root.closeSettings()
      }
      Shortcut {
        sequence: "F11"
        enabled: root.shortcutsEnabled
        onActivated: root.toggleFocusMode()
      }
      // The close guard is modal and its buttons deliberately do not take
      // focus; keyboard users still get Escape to cancel and Enter to save.
      Shortcut {
        sequence: "Escape"
        enabled: root.closePromptOpen
        onActivated: root.cancelPrompt()
      }
      Shortcut {
        sequence: "Return"
        enabled: root.closePromptOpen
        onActivated: root.confirmSave()
      }
      Shortcut {
        sequence: "Enter"
        enabled: root.closePromptOpen
        onActivated: root.confirmSave()
      }

      // ---- top bar ----
      Rectangle {
        id: topBar
        objectName: "textEditorTopBar"

        anchors.left: parent.left
        anchors.right: parent.right
        y: root.topBarShown ? 0 : -height
        height: 46
        z: 40
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.mix("background_1", "foreground_1", 0.08)

        HoverHandler {
          id: topBarHover
          objectName: "textEditorTopBarHover"
        }

        Behavior on y {
          enabled: MotionPolicy.enabled && root.chromeReady
          NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
        }

        // Open documents own the left edge of the bar. The window title stays
        // in the native titlebar; repeating the app name here only steals room
        // from the documents.
        Item {
          id: tabsBar
          objectName: "textEditorTabs"

          anchors.left: parent.left
          anchors.leftMargin: 12
          anchors.right: controls.left
          anchors.rightMargin: 10
          anchors.verticalCenter: parent.verticalCenter
          height: 34

          Flickable {
            id: tabsScroll
            objectName: "textEditorTabsScroll"

            anchors.fill: parent
            contentWidth: Math.max(width, tabsRow.width)
            contentHeight: height
            clip: true
            flickableDirection: Flickable.HorizontalFlick
            boundsBehavior: Flickable.StopAtBounds
            onWidthChanged: Qt.callLater(root._revealActiveTab)
            onContentWidthChanged: Qt.callLater(root._revealActiveTab)

            Row {
              id: tabsRow
              objectName: "textEditorTabsRow"

              width: implicitWidth
              height: 28
              y: Math.max(0, (tabsScroll.height - height) / 2)
              spacing: 3
              onWidthChanged: Qt.callLater(root._revealActiveTab)

              Repeater {
                // An integer model keeps the delegates alive when the tab
                // records array is replaced; a JS-array model rebuilds every
                // chip on each dirty/name snapshot.
                model: root._closing ? 0 : root.tabs.length

                delegate: Rectangle {
                  id: tabChip
                  objectName: "textEditorTab"

                  required property int index
                  readonly property var tabData: root.tabs[index] || ({
                    id: "", path: "", dirty: false
                  })
                  readonly property bool current: root.activeTabId === tabChip.tabData.id

                  width: Math.min(170, Math.max(96, tabLabel.implicitWidth + 42))
                  height: 28
                  radius: RoundingPolicy.radius
                  color: tabChip.current ? Ui.tint("foreground_1", 0.12)
                    : tabMouse.containsMouse ? Ui.tint("foreground_1", 0.06) : "transparent"
                  border.width: 1
                  border.color: tabChip.current ? Ui.tint("foreground_1", 0.18)
                    : Ui.tint("foreground_1", 0.07)

                  Behavior on color { ColorAnim {} }
                  Behavior on border.color { ColorAnim {} }

                  Text {
                    id: tabLabel
                    objectName: "textEditorTabLabel"

                    anchors.left: parent.left
                    anchors.leftMargin: 9
                    anchors.right: parent.right
                    anchors.rightMargin: 30
                    anchors.verticalCenter: parent.verticalCenter
                    text: Model.titleForPath(tabChip.tabData.path)
                    color: tabChip.tabData.dirty ? Ui.solid("accent")
                      : tabChip.current ? Ui.solid("foreground_0")
                      : Ui.tint("foreground_1", 0.82)
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontM
                    elide: Text.ElideMiddle

                    Behavior on color { ColorAnim {} }
                  }

                  MouseArea {
                    id: tabMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    acceptedButtons: Qt.LeftButton | Qt.MiddleButton
                    cursorShape: Qt.PointingHandCursor
                    onClicked: function(mouse) {
                      if (mouse.button === Qt.MiddleButton) root.closeTabAt(tabChip.tabData.id)
                      else {
                        root._activateTab(root.tabs.findIndex(function(tab) {
                          return tab.id === tabChip.tabData.id
                        }))
                      }
                    }
                  }

                  IconButton {
                    objectName: "textEditorTabClose"

                    anchors.right: parent.right
                    anchors.rightMargin: 3
                    anchors.verticalCenter: parent.verticalCenter
                    name: "xmark"
                    hoverColorKey: "red"
                    animationsEnabled: MotionPolicy.enabled
                    slotSize: 18
                    iconSize: 11
                    flat: true
                    takesFocus: false
                    visible: tabChip.current || tabMouse.containsMouse
                    onClicked: root.closeTabAt(tabChip.tabData.id)
                  }
                }
              }

              IconButton {
                objectName: "textEditorNewTab"
                glyph: "+"
                slotSize: 26
                iconSize: 18
                flat: true
                takesFocus: false
                tipText: "New tab"
                tipSide: "bottom"
                onClicked: root.newDocument()
              }
            }
          }
        }

        Row {
          id: controls

          anchors.right: parent.right
          anchors.rightMargin: 10
          anchors.verticalCenter: parent.verticalCenter
          spacing: 3

          IconButton {
            objectName: "textEditorSaveButton"
            name: "save"
            tipText: "Save"
            tipSide: "bottom"
            slotSize: 30
            iconSize: 16
            flat: true
            takesFocus: false
            enabled: root.canSave
            onClicked: root.save()
          }
          IconButton {
            objectName: "textEditorSaveAsButton"
            name: "save-all"
            tipText: "Save as"
            tipSide: "bottom"
            slotSize: 30
            iconSize: 16
            flat: true
            takesFocus: false
            onClicked: root.saveAs()
          }
          IconButton {
            objectName: "textEditorUndoButton"
            name: "undo-2"
            tipText: "Undo"
            tipSide: "bottom"
            slotSize: 30
            iconSize: 16
            flat: true
            takesFocus: false
            enabled: root.canUndo
            onClicked: root.undo()
          }
          IconButton {
            objectName: "textEditorRedoButton"
            name: "redo-2"
            tipText: "Redo"
            tipSide: "bottom"
            slotSize: 30
            iconSize: 16
            flat: true
            takesFocus: false
            enabled: root.canRedo
            onClicked: root.redo()
          }

          Rectangle {
            width: 1
            height: 18
            anchors.verticalCenter: parent.verticalCenter
            color: Ui.tint("foreground_1", 0.14)
          }

          IconButton {
            objectName: "textEditorFindButton"
            name: "text-search"
            tipText: "Find text"
            tipSide: "bottom"
            slotSize: 30
            iconSize: 16
            flat: true
            takesFocus: false
            bright: root.findOpen && root.findMode === "find"
            onClicked: root.findOpen && root.findMode === "find"
              ? root.closeFind() : root.openFind("find")
          }
          IconButton {
            objectName: "textEditorReplaceActionButton"
            name: "replace"
            tipText: "Replace text"
            tipSide: "bottom"
            slotSize: 30
            iconSize: 16
            flat: true
            takesFocus: false
            bright: root.findOpen && root.findMode === "replace"
            onClicked: root.findOpen && root.findMode === "replace"
              ? root.closeFind() : root.openFind("replace")
          }
          IconButton {
            objectName: "textEditorGoToLineButton"
            name: "arrow-right-to-line"
            tipText: "Go to line"
            tipSide: "bottom"
            slotSize: 30
            iconSize: 16
            flat: true
            takesFocus: false
            bright: root.findOpen && root.findMode === "goto"
            onClicked: root.findOpen && root.findMode === "goto"
              ? root.closeFind() : root.openFind("goto")
          }

          Rectangle {
            width: 1
            height: 18
            anchors.verticalCenter: parent.verticalCenter
            color: Ui.tint("foreground_1", 0.14)
          }

          IconButton {
            objectName: "textEditorFocusButton"
            name: root.focusMode ? "eye-closed" : "eye"
            tipText: root.focusMode ? "Show chrome" : "Focus mode"
            tipSide: "bottom"
            slotSize: 30
            iconSize: 16
            flat: true
            takesFocus: false
            bright: root.focusMode
            onClicked: root.toggleFocusMode()
          }
          IconButton {
            objectName: "textEditorSettingsButton"
            name: "settings-general"
            tipText: "Settings"
            tipSide: "bottom"
            slotSize: 30
            iconSize: 16
            flat: true
            takesFocus: false
            bright: root.settingsOpen
            onClicked: root.settingsOpen ? root.closeSettings() : root.openSettings()
          }

          Rectangle {
            width: 1
            height: 18
            anchors.verticalCenter: parent.verticalCenter
            color: Ui.tint("foreground_1", 0.14)
          }

          IconButton {
            id: menuButton
            objectName: "textEditorMenuButton"
            name: "list"
            tipText: "Menu"
            tipSide: "bottom"
            slotSize: 30
            iconSize: 16
            flat: true
            takesFocus: false
            bright: root.menuOpen
            onClicked: root.toggleMenu()
          }
        }
      }

      // ---- editor ----
      Item {
        id: editorArea
        objectName: "textEditorEditorArea"

        anchors.left: parent.left
        anchors.right: parent.right
        // Focus mode lets the bars slide over the editor. Anchoring to their
        // live edges re-laid out the whole document on every animation frame
        // — the chrome stutter — so reserve the settled height with margins
        // instead and let the bars pass above and below.
        anchors.top: parent.top
        anchors.topMargin: root.focusMode ? 0 : topBar.height
        anchors.bottom: parent.bottom
        anchors.bottomMargin: root.focusMode ? 0
          : (root.statusBarShown ? statusBar.height : 0)
        clip: true
        z: 1

        Rectangle {
          anchors.fill: parent
          color: Ui.solid("background_0")
        }

        Rectangle {
          id: gutter
          objectName: "textEditorGutter"

          anchors.left: parent.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: root.gutterWidthAnimated
          color: Ui.solid("background_1")
          clip: true

          Rectangle {
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: 1
            color: Ui.tint("foreground_1", 0.1)
          }

          Canvas {
            id: gutterCanvas
            objectName: "textEditorLineNumbers"

            anchors.top: parent.top
            anchors.bottom: parent.bottom
            // Painted once at the settled width and pinned to the moving
            // edge: the width animation slides the numbers without a repaint
            // per frame, which large documents could not afford.
            width: root.gutterWidth
            x: parent.width - width
            visible: root.showLineNumbers
            renderStrategy: Canvas.Immediate
            onPaint: root.paintGutter(gutterCanvas)
            onWidthChanged: requestPaint()
            onHeightChanged: requestPaint()
          }

          // The change bars repaint on every edit, while the numbers repaint
          // only when the view scrolls or the gutter resizes. One shared
          // canvas meant every bar change cleared and redrew the whole
          // panel, which read as the line numbers flickering.
          Canvas {
            id: diffCanvas
            objectName: "textEditorDiffBars"

            anchors.top: parent.top
            anchors.bottom: parent.bottom
            // The bars sit at the gutter's left edge. Clipping the settled
            // width keeps them in place without a resize repaint per frame.
            x: 0
            width: root.gutterWidth
            renderStrategy: Canvas.Immediate
            onPaint: root.paintDiffBars(diffCanvas)
            onWidthChanged: requestPaint()
            onHeightChanged: requestPaint()
          }
        }

        Canvas {
          id: ruledCanvas
          objectName: "textEditorRuledLines"

          anchors.left: gutter.right
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          z: 0
          visible: root.showRuledLines || root.marginActive
          renderStrategy: Canvas.Immediate
          onPaint: root.paintRuledLines(ruledCanvas)
          onWidthChanged: requestPaint()
          onHeightChanged: requestPaint()
        }

        Rectangle {
          id: currentLineHighlight
          objectName: "textEditorCurrentLine"

          visible: root.highlightCurrentLine && root.selectedChars === 0
          z: 0
          x: view.x + editor.x - 4
          width: Math.max(0, view.width - editor.x - 8)
          // Both ends live in document coordinates, so the band and the
          // caret share one glide and one viewport offset.
          y: view.y + editor.y + root._cursorDocY - view.contentY
          height: Math.max(1, root._cursorVisualHeight)
          radius: RoundingPolicy.radius
          color: Ui.tint("accent", 0.15)
        }

        Flickable {
          id: view
          objectName: "textEditorView"

          anchors.left: gutter.right
          anchors.right: root.showMinimap ? minimap.left : parent.right
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          // Panning belongs to the wheel and to the scrollbar/minimap drags,
          // never to a plain drag over the text: that gesture is selection
          // (and in Vim normal/visual it must do nothing at all).
          interactive: false
          // contentWidth is already computed by TextEdit. Reading implicitWidth
          // enables an extra full-document layout during every later edit.
          readonly property real unwrappedLayoutWidth: Math.max(width - 16, editor.contentWidth + 4)
          readonly property real requestedLayoutWidth: root.wordWrap
            ? Math.max(1, width - 16)
            // TextEdit reflows when its item width changes, even in NoWrap.
            // Leave room to grow the longest line without relaying the file.
            : root._largeDocument ? Math.max(layoutWidth, Math.ceil(unwrappedLayoutWidth / 1024) * 1024)
              : unwrappedLayoutWidth
          property real layoutWidth: 1
          onLayoutWidthChanged: root._scheduleLayoutMeasure()
          onRequestedLayoutWidthChanged: {
            if (root._gutterSliding) {
              // The gutter animation settles this once it ends.
            } else if (root._largeDocument) {
              // Coalesce compositor resize/configure bursts and changes in
              // gutter or minimap width into one text layout.
              editorLayoutClock.restart()
            } else {
              editorLayoutClock.stop()
              layoutWidth = requestedLayoutWidth
            }
          }
          contentWidth: root.wordWrap ? width
            : Math.max(width, editor.x + (editor.effectiveHorizontalAlignment === TextEdit.AlignRight
              ? Math.max(editor.width, unwrappedLayoutWidth) : unwrappedLayoutWidth) + 12)
          contentHeight: Math.max(height, editor.y + editor.height + 12)

          onContentYChanged: {
            if (!root._writingCursorScroll) root._followingCursorScroll = false
            if (root._useVirtualEditor && !root._loading) virtualInput.syncViewport()
            root._repaintScrolling()
            root._syncTabDots()
          }
          onWidthChanged: {
            root._scheduleTabDots()
            root._scheduleLayoutMeasure()
          }
          onHeightChanged: root._scheduleTabDots()
          onMovementStarted: {
            scrollAnimation.stop()
            root._scrollTarget = view.contentY
            horizontalScrollAnimation.stop()
          }

          // The wheel only moves the target; this frame ticker eases the
          // viewport toward it. A retargeted SmoothedAnimation dropped most
          // of a burst (measured: ten notches moved two), so the tween is
          // driven here instead. Exponential approach is retarget-safe, has
          // no overshoot and stops once the remaining distance is sub-pixel.
          FrameAnimation {
            id: scrollAnimation
            running: false
            onTriggered: root._stepScroll()
          }

          NumberAnimation {
            id: horizontalScrollAnimation
            target: view
            property: "contentX"
            duration: 70
            easing.type: Easing.OutCubic
          }

          WheelHandler {
            // Flickable's native wheel step is a fraction of a line and feels
            // stuck next to a compositor-driven surface. wheelRows per notch
            // makes one detent travel a readable distance; a touchpad's pixel
            // deltas keep their own resolution. Every source glides through
            // the same smoothed target, so a notched wheel no longer steps.
            blocking: true
            acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
            onWheel: function(event) {
              if ((event.modifiers & (Qt.ControlModifier | Qt.MetaModifier)) !== 0) {
                const delta = event.angleDelta.y !== 0
                  ? event.angleDelta.y : event.pixelDelta.y
                if (delta !== 0) root.zoomBy(delta > 0 ? 1 : -1)
                event.accepted = true
                return
              }
              const travel = root.wheelDelta(event)
              root.wheelDebug = "a=" + travel.angleY + " p=" + travel.pixelY
                + " d=" + travel.deviceType
                + " lh=" + root.editorLineHeight + " dy=" + Math.round(travel.dy)
              if ((event.modifiers & Qt.ShiftModifier) !== 0 && travel.dy !== 0) {
                root.scrollBy(0, travel.dy, true)
              } else {
                root.scrollBy(travel.dy, travel.dx, true)
              }
              event.accepted = true
            }
          }

          TextEdit {
            id: nativeInput
            objectName: root._useVirtualEditor ? "" : "textEditorInput"
            visible: !root._useVirtualEditor

            x: 8
            y: 10
            // The margin is painted over the text, never a layout edge: it
            // must not narrow the editor or force its own wrapping.
            width: view.layoutWidth
            // Fill the viewport even when the document is shorter, so a
            // click below the last line still places the caret.
            height: Math.max(1, contentHeight, view.height - nativeInput.y - 12)
            textFormat: TextEdit.PlainText
            wrapMode: root.wordWrap ? TextEdit.Wrap : TextEdit.NoWrap
            selectByMouse: true
            persistentSelection: false
            activeFocusOnPress: true
            // A prompt, Settings or the native picker is modal: the document
            // behind it is inert. Disabling is used instead of readOnly
            // because Qt's readOnly setter moves the cursor to the end of the
            // text, which jumped the caret every time a modal opened.
            enabled: !(root.closePromptOpen || root.externalPickerOpen
              || root.vimPromptOpen || root.settingsOpen)
            // The animated caret above owns the paint; hiding the native one
            // prevents a second, un-tweened cursor from double-drawing. Qt
            // re-enables cursorVisible on focus/edit events, so the empty
            // delegate is what actually removes the native beam.
            cursorVisible: false
            cursorDelegate: Item {}
            color: Ui.solid("foreground_0")
            selectionColor: Ui.tint("accent", 0.32)
            selectedTextColor: Ui.solid("foreground_0")
            font.family: root.editorFont
            font.pixelSize: root.fontSize
            leftPadding: 0
            rightPadding: 0
            topPadding: 0
            bottomPadding: 0

            onTextChanged: if (!root._useVirtualEditor) root._nativeTextEdited()
            Keys.onShortcutOverride: event => {
              if (event.matches(StandardKey.Undo) || event.matches(StandardKey.Redo)) event.accepted = true
            }
            Keys.onPressed: event => root._editorKeyPressed(event)
          }

          VirtualTextEdit {
            id: virtualInput
            objectName: root._useVirtualEditor ? "textEditorInput" : ""
            visible: root._useVirtualEditor
            viewport: view
            x: nativeInput.x
            y: nativeInput.y
            width: view.layoutWidth
            height: Math.max(1, contentHeight, view.height - y - 12)
            enabled: nativeInput.enabled
            font: nativeInput.font
            wrapMode: nativeInput.wrapMode
            color: nativeInput.color
            selectionColor: nativeInput.selectionColor
            selectedTextColor: nativeInput.selectedTextColor
            onDocumentEdited: (edit, before, after, previousLines) => {
              root._queueLargeEditMarks(edit, previousLines, virtualInput.lineStarts)
              root._textEdited(edit, before, after)
            }
            onKeyPressed: event => root._editorKeyPressed(event)
            onViewportShift: delta => {
              const maxY = Math.max(0, view.contentHeight - view.height)
              root._scrollTarget = Math.min(maxY, Math.max(0, root._scrollTarget + delta))
              view.contentY = Math.min(maxY, Math.max(0, view.contentY + delta))
            }
          }

          Connections {
            target: root.editor
            function onActiveFocusChanged() {
              if (root.editor.activeFocus) root._kickCaretBlink()
            }
            function onCursorPositionChanged() {
              if (root._loading) return
              root._historyCursor = root.editor.cursorPosition
              root._kickCaretBlink()
              if (!root._vimApplying && (root.vimVisualMode || root.vimState.mode === "normal")
                  && root.vimState.cursor !== root.editor.cursorPosition) {
                root.vimState = Object.assign({}, root.vimState, {
                  cursor: root.editor.cursorPosition
                })
              }
              Qt.callLater(root._revealCursor)
            }
            function onContentHeightChanged() { root._repaintScrolling() }
            function onWidthChanged() { root._repaintDecorations() }
          }

          // Tab dots ride in content coordinates: scrolling is a transform of
          // the content item, not a viewport-sized canvas repaint. A fixed
          // pool means a rebuild only moves existing items.
          Item {
            id: tabIndicatorLayer
            objectName: "textEditorTabIndicators"
            visible: root.tabIndicators
            z: 1
            width: view.contentWidth
            height: view.contentHeight

            Repeater {
              model: 256

              delegate: Rectangle {
                required property int index
                readonly property var dot: root._tabDots[index] || null

                visible: dot !== null
                x: dot === null ? 0 : dot.x - dot.size / 2
                y: dot === null ? 0 : dot.y - dot.size / 2
                width: dot === null ? 0 : dot.size
                height: width
                radius: width / 2
                color: Ui.tint("foreground_1", 0.45)
                antialiasing: true
              }
            }
          }
        }

        // The carets are overlays over the viewport, not over the whole
        // editor surface: clip them horizontally to the flickable so a
        // horizontally scrolled caret cannot paint over the gutter or the
        // minimap. The wrapper spans the parent's height, which keeps the
        // y coordinates anchored where they were.
        Item {
          id: caretClip

          x: view.x
          y: 0
          width: view.width
          height: parent.height
          clip: true
          z: 2

          // The one caret for the surface. TextEdit's built-in cursor paints
          // through a delegate it positions outside the property system, so its
          // native cursor jumps between cells even with a Behavior attached.
          // A normal item bound to positionToRectangle() glides in every mode:
          // beam for insert/default, accent block for Vim normal. Visual keeps
          // its own overlay below because it has to follow the active end of a
          // native selection.
          Rectangle {
            id: animatedCaret
            objectName: "textEditorCaret"

            visible: editor !== null && editor.visible && editor.activeFocus
              && !root.vimVisualMode
            // The document-space position glides; the viewport offset does not,
            // so a wheel scroll carries the caret with the text.
            x: editor.x + root._cursorDocX - view.contentX
            y: view.y + editor.y + root._cursorDocY - view.contentY
            width: root.vimCursorBlock
              ? Math.max(2, Math.round(editorMetrics.averageCharacterWidth)) : 1
            height: root.cursorCell === null ? 1
              : Math.max(1, root.cursorCell.height)
            radius: root.vimCursorBlock ? 1 : 0
            color: root.vimCursorBlock ? Ui.solid("accent")
              : Ui.solid("foreground_0")
            // Vim normal is a block at half opacity; the visual overlay is the
            // same. Insert and the default editor keep a solid beam, and only
            // the default editor uses the blink clock.
            opacity: root.vimCursorBlock ? 0.5
              : (root.vimEnabled ? 1 : (root._caretBlinkOn ? 1 : 0))

            // The blink is a fade, not a hard on/off. Mode changes are exempt:
            // the block appears at its own opacity immediately.
            Behavior on opacity {
              enabled: MotionPolicy.enabled && root.chromeReady
                && !root.vimCursorBlock
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.InOutQuad }
            }

            onHeightChanged: root._cursorVisualHeight = height
            Component.onCompleted: root._cursorVisualHeight = height

            Behavior on width {
              enabled: MotionPolicy.enabled && root.chromeReady
              Glide {}
            }
          }

          // Visual mode paints its own caret because TextEdit owns only one
          // selection cursor and collapses the range when it is moved. The
          // overlay follows the active Vim end, not the anchor.
          Rectangle {
            id: visualCaret
            objectName: "textEditorVisualCaret"

            readonly property var cell: editor === null ? null
              : editor.positionToRectangle(root.vimState.cursor)

            visible: root.vimVisualMode && editor.activeFocus
            // Visual mode's active end is the same document position the main
            // caret glides on, so it shares that document-space pair and keeps
            // moving with the text while the viewport scrolls.
            x: editor.x + root._cursorDocX - view.contentX
            y: view.y + editor.y + root._cursorDocY - view.contentY
            width: Math.max(2, Math.round(editorMetrics.averageCharacterWidth))
            height: visualCaret.cell === null ? 1
              : Math.max(1, visualCaret.cell.height)
            color: root.vimModeColor
            opacity: 0.5
          }
        }

        Item {
          id: horizontalBar
          objectName: "textEditorHorizontalScrollBar"

          anchors.left: view.left
          anchors.right: view.right
          anchors.bottom: view.bottom
          height: visible ? 7 : 0
          // The flickable reserves a trailing inset, so contentWidth is a few
          // pixels wider than the viewport even for an empty document. Gate
          // on the text's own unwrapped width instead; with wrap on the
          // editor is pinned to the viewport and this stays false.
          visible: !root.wordWrap && view.unwrappedLayoutWidth > view.width - 16
          z: 3

          Rectangle {
            anchors.fill: parent
            anchors.topMargin: 2
            radius: 2
            color: Ui.tint("foreground_1", 0.08)
          }

          Rectangle {
            id: horizontalThumb

            width: Math.max(24, horizontalBar.width * view.width
              / Math.max(1, view.contentWidth))
            height: 5
            y: 1
            x: (horizontalBar.width - width) * view.contentX
              / Math.max(1, view.contentWidth - view.width)
            radius: 2
            color: Ui.tint("foreground_1", 0.5)

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.SizeHorCursor
              property real pressX: 0
              property real pressContent: 0
              onPressed: function(mouse) {
                pressX = mouse.x
                pressContent = view.contentX
              }
              onPositionChanged: function(mouse) {
                if (!pressed) return
                const span = Math.max(1, view.contentWidth - view.width)
                const travel = Math.max(1, horizontalBar.width - horizontalThumb.width)
                view.contentX = Math.max(0, Math.min(span,
                  pressContent + (mouse.x - pressX) * span / travel))
              }
            }
          }
        }

        Canvas {
          id: vimSearchOverlay
          objectName: "textEditorVimSearch"

          anchors.fill: view
          z: 1
          clip: true
          visible: root.vimEnabled && root.vimSearchQuery !== ""
          renderStrategy: Canvas.Immediate
          onPaint: root.paintVimSearch(vimSearchOverlay)
        }

        Item {
          id: minimap
          objectName: "textEditorMinimap"

          anchors.right: parent.right
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: root.showMinimap ? root.minimapWidth : 0
          visible: width > 0
          z: 2
          clip: true

          Rectangle {
            anchors.fill: parent
            color: Ui.solid("background_0")
            border.width: 1
            border.color: Ui.tint("foreground_1", 0.12)
          }

          Canvas {
            id: minimapCanvas
            objectName: "textEditorMinimapCanvas"

            anchors.fill: parent
            anchors.margins: 1
            renderStrategy: Canvas.Immediate
            onPaint: root.paintMinimap(minimapCanvas)
            onWidthChanged: requestPaint()
            onHeightChanged: requestPaint()
          }

          Canvas {
            id: minimapViewport
            objectName: "textEditorMinimapViewport"

            anchors.fill: parent
            anchors.margins: 1
            renderStrategy: Canvas.Immediate
            onPaint: root.paintMinimapViewport(minimapViewport)
            onWidthChanged: requestPaint()
            onHeightChanged: requestPaint()
          }

          MouseArea {
            objectName: "textEditorMinimapInput"

            anchors.fill: parent
            acceptedButtons: Qt.LeftButton
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            property bool dragging: false
            function apply(y) {
              const body = Math.max(1, height - 8)
              root.scrollMinimap((y - 4) / body)
            }
            onPressed: function(mouse) {
              dragging = true
              apply(mouse.y)
            }
            onPositionChanged: function(mouse) {
              if (dragging) apply(mouse.y)
            }
            onReleased: dragging = false
            onWheel: function(wheel) {
              // The map is the same scroll surface as the document: one
              // conversion keeps a touchpad's pixels and a mouse's detents
              // travelling the same distance in both places.
              root.scrollBy(root.wheelDelta(wheel).dy, 0, true)
              wheel.accepted = true
            }
          }

          // Drag the left border to resize the map. The handle is a sibling
          // above the scroll input, so pressing it never jumps the document;
          // the width limits keep the map useful without eating the editor.
          Rectangle {
            objectName: "textEditorMinimapResize"
            anchors.left: parent.left
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: 7
            z: 3
            color: minimapResize.hovered ? Ui.tint("accent", 0.22)
              : "transparent"

            HoverHandler { id: minimapResize }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.SizeHorCursor
              property real startSceneX: 0
              property int startWidth: root.minimapWidth
              onPressed: function(mouse) {
                startSceneX = mapToItem(null, mouse.x, 0).x
                startWidth = root.minimapWidth
              }
              onPositionChanged: function(mouse) {
                if (!pressed) return
                const moved = mapToItem(null, mouse.x, 0).x - startSceneX
                root.setMinimapWidth(startWidth - moved)
              }
            }
          }
        }

        ScrollBar {
          flickable: view
          anchors.right: minimap.left
          anchors.rightMargin: 6
          anchors.top: parent.top
          anchors.topMargin: 8
          anchors.bottom: parent.bottom
          anchors.bottomMargin: horizontalBar.visible ? 14 : 8
          thickness: 4
          objectName: "textEditorScrollBar"
        }

        // Crossfade from the page colour when a file replaces the empty
        // Untitled buffer, so the first document does not pop in one frame.
        // Above the text, gutter and bars; the find and settings overlays
        // are siblings with higher stacking.
        Rectangle {
          id: contentVeil
          objectName: "textEditorContentVeil"

          anchors.fill: parent
          z: 30
          enabled: false
          color: Ui.solid("background_0")
          opacity: 0
          visible: opacity > 0.001

          NumberAnimation {
            id: contentFade

            target: contentVeil
            property: "opacity"
            from: 1
            to: 0
            duration: Ui.normalMs
            easing.type: Easing.OutCubic
          }
        }
      }

      // ---- status bar ----
      Rectangle {
        id: statusBar
        objectName: "textEditorStatusBar"

        anchors.left: parent.left
        anchors.right: parent.right
        visible: root.showStatusBar || root.vimCommandMode
        z: 40
        height: 26
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.mix("background_1", "foreground_1", 0.08)

        // The bar slides over the editor; the editor area reserves this
        // height with a margin rather than following the live edge, so the
        // slide never re-lays out the document. A resize re-evaluates the
        // same binding, keeping the bar pinned to the window edge.
        y: root.statusBarShown ? parent.height - height : parent.height
        Behavior on y {
          enabled: MotionPolicy.enabled && root.chromeReady
          NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
        }

        HoverHandler {
          id: statusBarHover
          objectName: "textEditorStatusBarHover"
        }

        Row {
          objectName: "textEditorVimCommandRow"
          visible: root.vimCommandMode
          anchors.left: parent.left
          anchors.leftMargin: 12
          anchors.verticalCenter: parent.verticalCenter
          spacing: 10
          z: 2

          Text {
            text: root.vimModeLabel
            color: root.vimModeColor
            font.family: root.editorFont
            font.pixelSize: Ui.fontS
            font.bold: true

            Behavior on color { ColorAnim {} }
          }

          Row {
            spacing: 0
            anchors.verticalCenter: parent.verticalCenter

            Text {
              text: root.vimState.commandPrefix
              color: Ui.tint("accent", 0.85)
              font.family: root.editorFont
              font.pixelSize: Ui.fontS
            }

            Item {
              id: vimCommandBox

              width: vimCommandText.implicitWidth
              height: 16
              anchors.verticalCenter: parent.verticalCenter

              TextMetrics {
                id: vimBeforeMetrics
                font.family: root.editorFont
                font.pixelSize: Ui.fontS
                text: root.vimState.command.slice(0, root.vimState.commandCursor)
              }

              Text {
                id: vimCommandText
                text: root.vimState.command
                color: Ui.solid("foreground_0")
                font.family: root.editorFont
                font.pixelSize: Ui.fontS
              }

              // A text caret, not the normal-mode block: the query starts
              // literally after the `/` or `:` and the beam marks the edit
              // position inside it.
              Rectangle {
                width: 1
                height: 15
                y: 0
                x: Math.max(0, Math.min(vimCommandBox.width, vimBeforeMetrics.width))
                color: Ui.solid("foreground_0")
              }
            }
          }
        }

        Row {
          id: statusLeft
          visible: !root.vimCommandMode
          anchors.left: parent.left
          anchors.leftMargin: 12
          anchors.verticalCenter: parent.verticalCenter
          spacing: 7

          Text {
            visible: root.vimEnabled
            text: root.vimModeLabel
            color: root.vimModeColor
            font.family: root.editorFont
            font.pixelSize: Ui.fontS
            font.bold: true

            Behavior on color { ColorAnim {} }
          }

          Text {
            objectName: "textEditorVimPending"
            visible: root.vimEnabled && root.vimPendingKeys !== ""
            text: root.vimPendingKeys
            color: Ui.solid("yellow")
            font.family: root.editorFont
            font.pixelSize: Ui.fontS
            font.bold: true
          }
        }

        // The document path gets every pixel the two groups leave, so the
        // full relative (or absolute outside home) path stays readable and
        // only elides when the window itself is too narrow.
        Item {
          id: statusPath
          anchors.left: statusLeft.right
          anchors.leftMargin: 10
          anchors.right: statusRight.left
          anchors.rightMargin: 10
          anchors.verticalCenter: parent.verticalCenter
          height: 16
          visible: !root.vimCommandMode

          Text {
            objectName: "textEditorPath"
            anchors.fill: parent
            text: root.currentPath === "" ? "Untitled" : root.displayPath
            elide: Text.ElideMiddle
            verticalAlignment: Text.AlignVCenter
            color: Ui.tint("foreground_1", 0.8)
            opacity: root.statusMessage === "" ? 1 : 0
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS

            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
          }

          // Command errors replace the filename for three seconds. The
          // crossfade follows MotionPolicy, so both lines settle instantly
          // when animations are off.
          Text {
            anchors.fill: parent
            text: root.statusMessage
            elide: Text.ElideRight
            verticalAlignment: Text.AlignVCenter
            color: Ui.solid("yellow")
            opacity: root.statusMessage !== "" ? 1 : 0
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS

            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
          }
        }

        Row {
          id: statusRight
          visible: !root.vimCommandMode
          anchors.right: parent.right
          anchors.rightMargin: 12
          anchors.verticalCenter: parent.verticalCenter
          spacing: 10

          // A match module, not a query adornment: it appears only while the
          // active search has at least one hit and reads the same match list
          // the highlight canvas paints. Only the current index is accented.
          Row {
            objectName: "textEditorSearchMatches"
            visible: root.searchStatusMatches.length > 0
            spacing: 0

            Text {
              objectName: "textEditorSearchMatchCurrent"
              text: root.searchStatusIndex
              color: Ui.tint("accent", 0.9)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
            }
            Text {
              objectName: "textEditorSearchMatchLabel"
              text: "/" + root.searchStatusMatches.length
                + (root.searchStatusMatches.length >= 600 ? "+" : "")
              color: Ui.tint("foreground_1", 0.75)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
            }
          }

          Text {
            text: "Ln " + root.cursorLine + ", Col " + root.cursorColumn
            color: Ui.tint("foreground_1", 0.75)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          Text {
            visible: root.selectedChars > 0
            text: root.selectedChars + " selected"
            color: Ui.tint("accent", 0.9)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          Text {
            text: root.lineCount + (root.lineCount === 1 ? " line" : " lines")
            color: Ui.tint("foreground_1", 0.75)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          Text {
            text: root.wordCount + (root.wordCount === 1 ? " word" : " words")
            color: Ui.tint("foreground_1", 0.75)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          Text {
            objectName: "textEditorFileSize"
            text: Model.formatBytes(root.documentBytes)
            color: Ui.tint("foreground_1", 0.75)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          Text {
            text: "UTF-8"
            color: Ui.tint("foreground_1", 0.55)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          Text {
            text: "LF"
            color: Ui.tint("foreground_1", 0.55)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
          Text {
            text: root.wordWrap ? "Wrap" : "No wrap"
            color: Ui.tint("foreground_1", 0.55)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }
        }
      }

      // Find, Replace and Go-to are in-place tools: they must not dim the
      // document they operate on, and they stay open while the editor is
      // used. Escape or the card's close button dismisses them.
      // ---- find / replace and go-to-line card ----
      Card {
        id: findCard
        objectName: "textEditorFindBar"

        visible: root.findOpen
        z: 300
        width: root.findMode === "goto" ? 250
          : root.findMode === "replace" ? 390 : 330
        height: findColumn.implicitHeight + 2 * Ui.outerPad
        x: Math.max(8, content.width - width - 12)
        y: topBar.height + 10

        WheelHandler {
          blocking: true
          onWheel: function(wheel) { wheel.accepted = true }
        }

        Column {
          id: findColumn

          anchors.fill: parent.contentArea
          spacing: 8

          Item {
            width: parent.width
            height: findField.height

            InputField {
              id: findField
              objectName: "textEditorFindField"

              anchors.left: parent.left
              anchors.right: findTools.left
              anchors.rightMargin: 6
              height: Ui.inputHeight
              fontSize: Ui.fontS
              inputRole: root.findMode === "goto" ? "none" : "search"
              placeholder: root.findMode === "goto" ? "Line number" : "Find text"
              value: root.findMode === "goto" ? root.gotoQuery : root.findQuery
              onEdited: function(value) {
                if (root.findMode === "goto") root.gotoQuery = value
                else root.findQuery = value
              }
              onAccepted: function(value) {
                if (root.findMode === "goto") {
                  root.gotoQuery = value
                  root.goToLine()
                } else {
                  root.findQuery = value
                  root.findNext()
                }
              }
              onEscaped: root.closeFind()
            }

            Row {
              id: findTools

              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              spacing: 2

              // Vertical match order: up is previous, down is next. Each slot
              // takes the field's full height, like the replace buttons.
              Item {
                objectName: "textEditorFindPrevious"
                visible: root.findMode !== "goto"
                width: findField.height
                height: findField.height

                Chevron {
                  anchors.centerIn: parent
                  width: 18
                  height: 18
                  thickness: 2
                  direction: "up"
                  color: previousMouse.containsMouse
                    ? Ui.solid("foreground_0") : Ui.tint("foreground_1", 0.65)
                }

                MouseArea {
                  id: previousMouse
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.findPrevious()
                }
              }

              Item {
                objectName: "textEditorFindNext"
                visible: root.findMode !== "goto"
                width: findField.height
                height: findField.height

                Chevron {
                  anchors.centerIn: parent
                  width: 18
                  height: 18
                  thickness: 2
                  direction: "down"
                  color: nextMouse.containsMouse
                    ? Ui.solid("foreground_0") : Ui.tint("foreground_1", 0.65)
                }

                MouseArea {
                  id: nextMouse
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.findNext()
                }
              }

              IconButton {
                name: "xmark"
                tipText: "Close"
                tipSide: "bottom"
                slotSize: findField.height
                iconSize: 13
                flat: true
                takesFocus: false
                onClicked: root.closeFind()
              }
            }
          }

          Row {
            width: parent.width
            visible: root.findMode === "replace"
            spacing: 6

            InputField {
              id: replaceField
              objectName: "textEditorReplaceField"

              anchors.verticalCenter: parent.verticalCenter
              height: Ui.inputHeight
              width: parent.width - replaceButton.width - replaceAllButton.width
                - 2 * parent.spacing
              fontSize: Ui.fontS
              placeholder: "Replace with"
              value: root.replaceQuery
              onEdited: function(value) { root.replaceQuery = value }
              onAccepted: root.replaceOne()
              onEscaped: root.closeFind()
            }

            Button {
              id: replaceButton
              objectName: "textEditorReplaceButton"
              label: "Replace"
              height: replaceField.height
              tabStop: false
              onClicked: root.replaceOne()
            }

            Button {
              id: replaceAllButton
              label: "All"
              height: replaceField.height
              variant: "primary"
              tabStop: false
              onClicked: root.replaceAll()
            }
          }
        }
      }

      DropArea {
        objectName: "textEditorDropArea"

        anchors.fill: parent
        onDropped: function(drop) {
          if (!drop.hasUrls || drop.urls.length === 0) return
          let opened = 0
          for (let i = 0; i < drop.urls.length; i++) {
            const path = FileUri.localAbsolutePath(String(drop.urls[i]))
            if (path !== "" && root.openFile(path)) opened++
          }
          if (opened === 0) root.notify("No files were opened")
        }
      }

      // A settings row is declared once and instantiated explicitly below.
      // A Repeater delegate tree that fails to materialise leaves the card
      // painting and looking completely empty, so the panel's contents stay
      // independent of delegate construction.
      component SettingsRow: Column {
        id: settingBlock

        property string settingId: ""
        property string settingLabel: ""
        property bool withMarginField: false
        property alias fieldRow: marginRowItem

        width: parent ? parent.width : 0
        spacing: 0

        Rectangle {
          id: settingRow
          objectName: "textEditorSetting_" + settingBlock.settingId

          width: settingBlock.width
          height: 30
          radius: RoundingPolicy.radius
          color: settingHover.hovered
            ? Ui.tint("foreground_1", 0.06) : "transparent"

          HoverHandler { id: settingHover }

          Text {
            anchors.left: parent.left
            anchors.leftMargin: 8
            anchors.right: settingToggle.left
            anchors.rightMargin: 8
            anchors.verticalCenter: parent.verticalCenter
            text: settingBlock.settingLabel
            elide: Text.ElideRight
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
          }

          Toggle {
            id: settingToggle
            objectName: "textEditorToggle_" + settingBlock.settingId

            anchors.right: parent.right
            anchors.rightMargin: 8
            anchors.verticalCenter: parent.verticalCenter
            checked: root.settingChecked(settingBlock.settingId)
            animationsEnabled: MotionPolicy.enabled && root.chromeReady
            onToggled: root.toggleSetting(settingBlock.settingId)
          }

          MouseArea {
            anchors.left: parent.left
            anchors.right: settingToggle.left
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.toggleSetting(settingBlock.settingId)
          }
        }

        // The character count belongs to Show margin, not to a detached row
        // at the bottom of the panel. It stays adjustable whether or not the
        // guide is on, so the width can be chosen before enabling it.
        Item {
          id: marginRowItem
          objectName: settingBlock.withMarginField ? "textEditorMarginRow" : ""
          visible: settingBlock.withMarginField
          width: settingBlock.width
          height: settingBlock.withMarginField ? 30 : 0

          // The row reads like every other setting: same left inset, same
          // type size, same height. Its value is a field rather than a
          // toggle, so the right edge keeps room for the field instead.
          Rectangle {
            anchors.fill: parent
            radius: RoundingPolicy.radius
            color: marginHover.hovered
              ? Ui.tint("foreground_1", 0.06) : "transparent"
          }

          HoverHandler { id: marginHover }

          Text {
            anchors.left: parent.left
            anchors.leftMargin: 8
            anchors.right: marginField.left
            anchors.rightMargin: 8
            anchors.verticalCenter: parent.verticalCenter
            text: "Margin column"
            elide: Text.ElideRight
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
          }

          // The value is a plain field sized like a row's toggle and capped at
          // three digits; chevrons and a clear button are chrome the rest of
          // the panel does not carry.
          InputField {
            id: marginField
            objectName: "textEditorMarginInput"

            anchors.right: parent.right
            anchors.rightMargin: 8
            anchors.verticalCenter: parent.verticalCenter
            width: Ui.toggleW
            height: 26
            fontSize: Ui.fontS
            basePadding: 3
            clearable: false
            value: String(root.marginColumns)
            input.maximumLength: 3
            input.horizontalAlignment: Qt.AlignHCenter
            onEdited: function(value) {
              const n = parseInt(value, 10)
              if (isFinite(n) && String(value).length === 3
                  && n >= 60 && n <= 120) root.setMarginColumns(n)
            }
            onAccepted: function(value) {
              root.setMarginColumns(parseInt(value, 10))
              root._releaseSettingField()
            }
            onEscaped: root.closeSettings()
            input.onEditingFinished: {
              root.setMarginColumns(parseInt(marginField.input.text, 10))
            }

          }
        }
      }

      // Settings is a modal overlay: the document keeps its full width and
      // never reflows around the panel. The veil dims the editor below the
      // top bar and captures every pointer event there; the bar itself stays
      // bright and is made inert by its own shield.
      Rectangle {
        id: settingsScrim
        objectName: "textEditorSettingsScrim"

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: topBar.bottom
        anchors.bottom: parent.bottom
        visible: root.settingsOpen || settingsScrim.opacity > 0.001
        z: 480
        // A black veil is intentional: the editor already uses background_0,
        // so a tint of that color would be nearly invisible.
        color: "#000000"
        opacity: root.settingsOpen ? 0.34 : 0

        Behavior on opacity {
          enabled: MotionPolicy.enabled && root.chromeReady
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }

        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.AllButtons
          onClicked: root.closeSettings()
          // The editor is inert while Settings is open. Its Flickable would
          // otherwise keep taking the wheel through this veil, so the scrim
          // claims the gesture for the panel.
          onWheel: function(wheel) { wheel.accepted = true }
        }
      }

      // The veil starts below the bar, so the bar needs its own transparent
      // layer to stay inert while Settings is open.
      MouseArea {
        objectName: "textEditorSettingsBarShield"
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        height: Math.max(0, topBar.y + topBar.height)
        visible: root.settingsOpen
        z: 481
        acceptedButtons: Qt.AllButtons
        onClicked: root.closeSettings()
        onWheel: function(wheel) { wheel.accepted = true }
      }

            // ---- settings dock ----
      Card {
        id: settingsCard
        objectName: "textEditorSettings"

        z: 490
        width: root.settingsDockWidth
        // `statusBar.top` is an anchor line, not a number. Arithmetic on it
        // collapses to zero in the live scene graph; the card then keeps its
        // full width but clips every row away. Use the concrete y position.
        // The card is anchored to topBar.bottom, so its height has to be
        // measured from the bar's live top too: in focus mode the bar parks
        // one bar-height above the window, and subtracting the constant
        // height left exactly that much uncovered at the bottom.
        height: Math.max(0, (root.statusBarShown ? statusBar.y : parent.height)
          - (topBar.y + topBar.height))
        anchors.top: topBar.bottom
        // The card is laid out at the window's right edge in both states; the
        // hidden position is a translate, not a margin. A slide therefore
        // cannot reserve a strip in the layout, and the card's real x stays
        // stable at every point of the animation.
        anchors.right: parent.right
        anchors.rightMargin: 0
        visible: root.settingsOpen || settingsSlide.x < width - 0.5
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.16)

        transform: Translate {
          id: settingsSlide

          x: root.settingsOpen ? 0 : settingsCard.width

          Behavior on x {
            enabled: MotionPolicy.enabled && root.chromeReady
            NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
          }
        }

        // A wheel over the dock belongs to the dock, never to the editor
        // behind it. The numeric rows are stepped by the wheel surface at the
        // end of this card.
        WheelHandler {
          blocking: true
          onWheel: function(wheel) { wheel.accepted = true }
        }

        Item {
          id: settingsBody
          objectName: "textEditorSettingsBody"

          // The settings contents are a plain, always-painted column. A
          // Flickable viewport can paint blank before its contents are
          // measured, which for this dock reads as an empty panel; the column
          // fits the default window size and a short window clips the bottom
          // instead.
          anchors.fill: parent
          anchors.margins: Ui.outerPad
          clip: true

          Column {
            id: settingsColumn
            objectName: "textEditorSettingsColumn"

            width: settingsBody.width
            height: implicitHeight
            spacing: 6

            Item {
              width: parent.width
              height: 30

              Text {
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                text: "Settings"
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontCardTitle
                font.bold: true
              }

              IconButton {
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                name: "xmark"
                tipText: "Close"
                tipSide: "bottom"
                slotSize: 26
                iconSize: 13
                flat: true
                takesFocus: false
                onClicked: root.closeSettings()
              }
            }

            SettingsRow {
              settingId: "lineNumbers"
              settingLabel: "Line numbers"
            }

            SettingsRow {
              settingId: "ruledLines"
              settingLabel: "Ruled lines"
            }

            SettingsRow {
              id: marginSettingRow
              settingId: "margin"
              settingLabel: "Show margin"
              withMarginField: true
            }

            SettingsRow {
              settingId: "currentLine"
              settingLabel: "Highlight current line"
            }

            SettingsRow {
              settingId: "wordWrap"
              settingLabel: "Word wrap"
            }

            SettingsRow {
              settingId: "autoIndent"
              settingLabel: "Auto indent"
            }

            SettingsRow {
              settingId: "tabsAsSpaces"
              settingLabel: "Replace tabs with spaces"
            }

            SettingsRow {
              settingId: "tabIndicators"
              settingLabel: "Indicate tabs"
            }

            SettingsRow {
              settingId: "statusBar"
              settingLabel: "Status bar"
            }

            SettingsRow {
              settingId: "minimap"
              settingLabel: "Minimap"
            }

            SettingsRow {
              settingId: "vim"
              settingLabel: "Vim mode"
            }

            // Scrolloff belongs to Vim, so it sits directly under it. The
            // value stays adjustable while the mode is off, so it can be
            // chosen before enabling Vim. The field is the same width and
            // height as a toggle row's value control.
            Item {
              id: scrolloffRow
              objectName: "textEditorScrolloffRow"
              width: parent.width
              height: 30

              Rectangle {
                anchors.fill: parent
                radius: RoundingPolicy.radius
                color: scrolloffHover.hovered
                  ? Ui.tint("foreground_1", 0.06) : "transparent"
              }

              HoverHandler { id: scrolloffHover }

              Text {
                anchors.left: parent.left
                anchors.leftMargin: 8
                anchors.right: scrolloffField.left
                anchors.rightMargin: 8
                anchors.verticalCenter: parent.verticalCenter
                text: "Scrolloff"
                elide: Text.ElideRight
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontM
              }

              InputField {
                id: scrolloffField
                objectName: "textEditorScrolloffInput"

                anchors.right: parent.right
                anchors.rightMargin: 8
                anchors.verticalCenter: parent.verticalCenter
                width: Ui.toggleW
                height: 26
                fontSize: Ui.fontS
                basePadding: 3
                clearable: false
                value: String(root.vimScrolloff)
                input.maximumLength: 2
                input.horizontalAlignment: Qt.AlignHCenter
                onAccepted: function(value) {
                  root.setVimScrolloff(parseInt(value, 10))
                  root._releaseSettingField()
                }
                onEscaped: root.closeSettings()
                input.onEditingFinished: {
                  root.setVimScrolloff(parseInt(scrolloffField.input.text, 10))
                }
              }

            }

            // Undo depth applies to every document in both modes.
            Item {
              id: undoRow
              objectName: "textEditorUndoRow"
              width: parent.width
              height: 30

              Rectangle {
                anchors.fill: parent
                radius: RoundingPolicy.radius
                color: undoHover.hovered
                  ? Ui.tint("foreground_1", 0.06) : "transparent"
              }

              HoverHandler { id: undoHover }

              Text {
                anchors.left: parent.left
                anchors.leftMargin: 8
                anchors.right: undoField.left
                anchors.rightMargin: 8
                anchors.verticalCenter: parent.verticalCenter
                text: "Undo steps"
                elide: Text.ElideRight
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontM
              }

              InputField {
                id: undoField
                objectName: "textEditorUndoInput"

                anchors.right: parent.right
                anchors.rightMargin: 8
                anchors.verticalCenter: parent.verticalCenter
                width: Ui.toggleW
                height: 26
                fontSize: Ui.fontS
                basePadding: 3
                clearable: false
                value: String(root.undoLimit)
                input.maximumLength: 3
                input.horizontalAlignment: Qt.AlignHCenter
                onAccepted: function(value) {
                  root.setUndoLimit(parseInt(value, 10))
                  root._releaseSettingField()
                }
                onEscaped: root.closeSettings()
                input.onEditingFinished: {
                  root.setUndoLimit(parseInt(undoField.input.text, 10))
                }
              }

            }

            Rectangle {
              width: parent.width
              height: 1
              color: Ui.tint("foreground_1", 0.12)
            }

            Text {
              text: "Editor font"
              color: Ui.tint("foreground_1", 0.7)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
            }

            // One field is the whole picker: it names the current family,
            // clears to the full list, and filters the list once a query is
            // typed. The list itself is fontDropdown, hung beneath this
            // field by openFontMenu().
            InputField {
              id: fontField
              objectName: "textEditorFontField"

              width: parent.width
              height: 30
              fontSize: Ui.fontS
              placeholder: "Monospace (default)"
              // While the list is open Up/Down belong to the list, not to the
              // text caret; the field hands them over instead of eating them.
              forwardNavigation: root.fontMenuOpen
              value: root.fontMenuOpen && root._fontTyping
                ? root.fontFilter : root.fontLabel
              onFocusedChanged: {
                if (fontField.focused) root.openFontMenu()
                else if (root.fontMenuOpen) root.closeFontMenu()
              }
              onEdited: function(value) {
                root._fontTyping = true
                root.fontFilter = value
                root.fontMenuOpen = true
              }
              onCleared: {
                root._fontTyping = true
                root.fontFilter = ""
                root.fontMenuOpen = true
              }
              onNavigationRequested: function(key, modifiers) {
                if (key === Qt.Key_Tab || key === Qt.Key_Backtab) {
                  const next = fontField.input.nextItemInFocusChain(
                    key !== Qt.Key_Backtab)
                  root.closeFontMenu()
                  if (next !== null && next !== undefined) next.forceActiveFocus()
                  return
                }
                root.moveFontHighlight(key === Qt.Key_Up ? -1 : 1)
              }
              onAccepted: root.commitFontQuery()
              onEscaped: root.closeFontMenu()
            }
          }
        }

        // While the picker is open, a press anywhere else in the dock ends
        // the edit and throws the query away. The press is handed on to the
        // control underneath, so the same click still does its normal job; a
        // press inside the field itself belongs to the text and keeps the
        // edit alive. Disabled whenever there is nothing to dismiss.
        MouseArea {
          id: fontDismiss
          objectName: "textEditorFontDismiss"

          anchors.fill: parent
          enabled: root.fontMenuOpen
          acceptedButtons: Qt.AllButtons
          onPressed: function(mouse) {
            const p = fontDismiss.mapToItem(fontField, mouse.x, mouse.y)
            if (p.x < 0 || p.y < 0
                || p.x > fontField.width || p.y > fontField.height) {
              root.closeFontMenu()
            }
            mouse.accepted = false
          }
        }

        // Wheel over a numeric option steps it. The rows sit in a clipped
        // body and their own handlers never see the event in the live panel,
        // so the gesture is claimed here: this surface is the topmost item
        // over the dock, and with no accepted buttons it lets every press,
        // focus and keystroke fall straight through to the rows beneath it.
        MouseArea {
          id: settingsWheelSurface
          objectName: "textEditorSettingsWheel"

          anchors.fill: parent
          acceptedButtons: Qt.NoButton
          onWheel: function(wheel) {
            const delta = wheel.angleDelta.y !== 0
              ? wheel.angleDelta.y : -wheel.pixelDelta.y
            if (delta !== 0) {
              root.adjustNumericAt(settingsWheelSurface, wheel.x, wheel.y, delta)
            }
            // The dock owns the gesture even away from the numeric rows: the
            // editor behind it must not scroll.
            wheel.accepted = true
          }
        }
      }

      Rectangle {
        anchors.fill: parent
        visible: root.fontMenuOpen
        // Above the Settings veil but below the dock: the field that owns
        // this list has to stay clickable and typeable while it is open.
        z: 485
        color: "transparent"

        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.AllButtons
          onClicked: root.closeFontMenu()
          onWheel: function(wheel) { wheel.accepted = true }
        }
      }

      Card {
        id: fontDropdown
        objectName: "textEditorFontMenu"

        visible: root.fontMenuOpen
        z: 540
        // Hung directly under the field, or above it when the dock leaves no
        // room below; openFontMenu() picks the height and the side.
        width: fontField.width
        height: root._fontMenuHeight
        x: root._fontMenuPoint.x
        y: root._fontMenuPoint.y

        WheelHandler {
          blocking: true
          onWheel: function(wheel) { wheel.accepted = true }
        }

        // The field in the dock is this picker's filter; the card is only
        // the list it drops open.
        ListView {
          id: fontList
          objectName: "textEditorFontList"

          anchors.fill: parent.contentArea
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          model: root.fontMenuOpen && !root._closing ? root.filteredFontEntries : []
          spacing: 2
          // The keyboard highlight and the list's current item are one
          // value, so arrowing scrolls the row into view as it moves.
          currentIndex: root.fontHighlight
          onCurrentIndexChanged: {
            if (currentIndex >= 0 && count > 0) {
              positionViewAtIndex(currentIndex, ListView.Contain)
            }
          }

          delegate: Rectangle {
            id: fontRow
            required property var modelData
            required property int index

            readonly property bool current: root.fontFamily === fontRow.modelData.id
            readonly property bool highlighted: fontList.currentIndex === fontRow.index

            width: fontList.width
            height: 28
            radius: RoundingPolicy.radius
            color: fontRow.highlighted ? Ui.tint("accent", 0.18)
              : fontHover.hovered ? Ui.tint("foreground_1", 0.08) : "transparent"

            HoverHandler { id: fontHover }

            Text {
              anchors.left: parent.left
              anchors.leftMargin: 8
              anchors.right: parent.right
              anchors.rightMargin: 8
              anchors.verticalCenter: parent.verticalCenter
              text: fontRow.modelData.label
              elide: Text.ElideRight
              // The selected face is named in accent ink; no checkmark.
              color: fontRow.current ? Ui.solid("accent")
                : Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: {
                root.setFontFamily(fontRow.modelData.id)
                root.closeFontMenu()
              }
            }
          }
        }
      }

      // ---- app menu ----
      Rectangle {
        id: menuScrim

        anchors.fill: parent
        visible: root.menuOpen || opacity > 0.001
        z: 250
        color: Ui.solid("background_0")
        opacity: root.menuOpen ? 0.32 : 0

        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
      }

      MouseArea {
        anchors.fill: parent
        visible: root.menuOpen
        z: 251
        acceptedButtons: Qt.AllButtons
        onClicked: {
          root.menuOpen = false
          root._focusEditor()
        }
        onWheel: function(wheel) { wheel.accepted = true }
      }

      ContextMenu {
        id: appMenu
        objectName: "textEditorMenu"

        autoClose: false
        open: root.menuOpen
        entries: root.menuEntries
        placement: "point"
        point: Qt.point(content.width - 8, topBar.height + 4)
        boundWidth: content.width
        boundHeight: content.height
        edge: 8
        z: 270
        onActivated: entry => root.runMenu(entry.id)

        WheelHandler {
          blocking: true
          onWheel: function(wheel) { wheel.accepted = true }
        }
      }

      // ---- Vim onboarding prompt ----
      Rectangle {
        id: vimPromptScrim
        objectName: "textEditorVimScrim"

        anchors.fill: parent
        visible: root.vimPromptOpen
        z: 555
        color: Ui.tint("background_0", 0.62)

        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.AllButtons
          onClicked: root.cancelVimPrompt()
          onWheel: function(wheel) { wheel.accepted = true }
        }
      }

      Card {
        id: vimPromptCard
        objectName: "textEditorVimPrompt"

        visible: root.vimPromptOpen
        z: 556
        width: Math.min(400, content.width - 32)
        anchors.centerIn: parent
        height: vimPromptColumn.implicitHeight + 2 * Ui.outerPad

        WheelHandler {
          blocking: true
          onWheel: function(wheel) { wheel.accepted = true }
        }

        Column {
          id: vimPromptColumn

          anchors.fill: parent.contentArea
          spacing: 10

          Text {
            width: parent.width
            text: "Enable Vim mode"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontCardTitle
            font.bold: true
          }
          Text {
            width: parent.width
            text: "Vim commands are now active. Type the command that quits without changes to confirm."
            color: Ui.tint("foreground_1", 0.8)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            wrapMode: Text.WordWrap
          }
          InputField {
            id: vimPromptField
            objectName: "textEditorVimPromptField"

            width: parent.width
            fontSize: Ui.fontS
            placeholder: "Type it here"
            value: root.vimPromptValue
            onEdited: function(value) {
              root.vimPromptValue = value
              root.vimPromptError = ""
            }
            onAccepted: root.confirmVimPrompt()
            onEscaped: root.cancelVimPrompt()
          }
          Text {
            width: parent.width
            visible: root.vimPromptError !== ""
            text: root.vimPromptError
            color: Ui.solid("yellow")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            wrapMode: Text.WordWrap
          }
          Row {
            width: parent.width
            height: 30
            layoutDirection: Qt.RightToLeft
            spacing: 8

            Button {
              label: "Cancel"
              height: 28
              tabStop: false
              onClicked: root.cancelVimPrompt()
            }
            Button {
              label: "Enable Vim"
              height: 28
              variant: "primary"
              tabStop: false
              onClicked: root.confirmVimPrompt()
            }
          }
        }
      }

      // ---- unsaved-changes prompt ----
      Rectangle {
        id: closeScrim

        anchors.fill: parent
        visible: root.closePromptOpen || closeScrim.opacity > 0.001
        opacity: root.closePromptOpen ? 1 : 0
        z: 220
        color: Ui.tint("background_0", 0.62)

        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }

        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.AllButtons
          onWheel: function(wheel) { wheel.accepted = true }
        }
      }

      Card {
        id: closeCard

        visible: root.closePromptOpen || closeCard.opacity > 0.001
        opacity: root.closePromptOpen ? 1 : 0
        z: 501
        width: 380
        anchors.centerIn: parent
        height: closeColumn.implicitHeight + 2 * Ui.outerPad

        WheelHandler {
          blocking: true
          onWheel: function(wheel) { wheel.accepted = true }
        }

        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }

        Column {
          id: closeColumn

          anchors.fill: parent.contentArea
          spacing: 12

          Text {
            text: root.pendingAction === "close" ? "Save this file?"
              : "Save your changes first?"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontCardTitle
            font.bold: true
          }

          Text {
            width: parent.width
            text: "Your changes will be lost otherwise"
            color: Ui.tint("foreground_1", 0.75)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            wrapMode: Text.WordWrap
          }

          Row {
            width: parent.width
            spacing: 8

            Button {
              width: (parent.width - 2 * parent.spacing) / 3
              label: "Cancel"
              tabStop: false
              onClicked: root.cancelPrompt()
            }
            Button {
              width: (parent.width - 2 * parent.spacing) / 3
              label: "Discard"
              danger: true
              tabStop: false
              onClicked: root.confirmDiscard()
            }
            Button {
              width: (parent.width - 2 * parent.spacing) / 3
              label: "Save"
              variant: "primary"
              tabStop: false
              onClicked: root.confirmSave()
            }
          }
        }
      }

      // ---- external picker shield ----
      Rectangle {
        objectName: "textEditorPickerShield"

        anchors.fill: parent
        visible: root.externalPickerOpen
        z: 700
        color: Ui.tint("background_0", 0.45)

        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.AllButtons
        }
      }

      // ---- toast ----
      SoftShadow { host: toastCard; z: 239; opacity: toastCard.opacity }

      Card {
        id: toastCard
        objectName: "textEditorToast"

        visible: toastCard.progress > 0.001
        opacity: toastCard.progress
        z: 240
        transform: Translate { y: 12 * (1 - toastCard.progress) }
        x: content.width - width - 16
        y: content.height - (root.statusBarShown ? statusBar.height : 0) - height - 12
        width: Math.min(content.width - 32, toastLabel.implicitWidth + 2 * Ui.outerPad)
        height: toastLabel.implicitHeight + 2 * Ui.outerPad
        captureInput: false
        property real progress: root.toastActive ? 1 : 0

        Behavior on progress {
          enabled: MotionPolicy.enabled
          Glide {}
        }

        Text {
          id: toastLabel
          anchors.centerIn: toastCard.contentArea
          text: root.toast
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          elide: Text.ElideRight
          width: Math.min(implicitWidth, content.width - 56)
        }
      }
    }
  }
}
