pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Io 1.0
import Vibranium.Host 1.0
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri
import "TextEditorModel.mjs" as Model

// A plain-text editor window. Like Paint and Canvas, the root is a holder
// rather than the window itself: a Window declared inside a QQuickItem is a
// rendered surface inside that item instead of a native toplevel, so the
// window is a property of this QtObject and the controller's surface hosts it.
QtObject {
  id: root

  readonly property Window window: root.controller?.surface ?? root._standaloneWindow
  property Window _standaloneWindow: null
  property bool _standalonePresented: true
  property var controller: null
  property bool _presented: false

  // Document
  property string currentPath: ""
  property string savedText: ""
  // Saved snapshot as fetched parts for large documents installed without
  // a joined string; null whenever savedText carries the snapshot.
  property var _savedParts: null
  onSavedTextChanged: root._refreshDiff()
  property bool dirty: false
  property bool _loading: false
  property bool _closing: false
  property bool _closeAfterSave: false
  property bool _replacePending: false
  property int _replaceCount: 0
  property bool _useVirtualEditor: false
  readonly property var editor: root._useVirtualEditor ? virtualInput : nativeInput
  property string _readingPath: ""
  property string _readingDocId: ""
  property var _openQueue: []
  signal fileOpened(string path)
  signal fileOpenFailed(string path)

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
    // positionToRectangle is not an observable property, so the layout key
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

  // Vim state is a projection of the service's per-document engine state,
  // replaced wholesale on every reply. The service owns the grammar; this
  // object only carries what the chrome renders.
  property var vimState: root._initialVimProjection()
  property bool _vimApplying: false
  property int _undoDepth: 0
  property int _redoDepth: 0
  // The frontend cursor moved outside Vim (mouse, find, tab load): the next
  // Vim command carries it so the engine starts from the visible caret.
  property bool _vimCursorDirty: false
  readonly property bool vimActive: root.vimEnabled
    && !root.closePromptOpen && !root.externalPickerOpen
    && !root.vimPromptOpen && !root.conflictOpen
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
  // True while the native engine is computing words and change marks. The
  // service answers in request order, so one in-flight analysis is enough.
  property bool _nativeAnalysisBusy: false
  readonly property bool _analysisBusy: root._nativeAnalysisBusy
  property var _largeDiffRuns: []
  // The large-document search cache. A query change refreshes it in one
  // native round trip; the readouts below stay synchronous by reading it.
  property string _largeSearchKey: ""
  property string _largeSearchPendingKey: ""
  property var _largeSearchMatches: []
  // Tab ids whose document the native service has fully received. A document
  // is seeded once, then kept current by splices.
  property var _pendingDiffRuns: null
  property var _largeDiffSlides: ({})
  property int _historyCursor: 0
  property int _keyEditCursor: -1
  readonly property string _historyPath: Paths.vibraniumState === "" ? ""
    : Paths.vibraniumState + "/text-editor-history.json"
  // The ordered mutation pipeline. Exactly one backend mutation is in
  // flight at a time; later intentions wait here in capture order, so
  // every reply's seq is the last acknowledged revision and the next
  // edit's baseSeq is unambiguous. Rendering never waits: plain typing
  // is applied to the projection locally and only its send queues.
  readonly property bool _mutationPending: root._pipeline.pending
  property int _docSeq: 0
  readonly property int _backendGen: root._pipeline.generation
  property int _analysisGen: -1

  // Dispatch and generation fencing live in the pipeline; applying
  // results stays here where the editor and tabs are.
  property TextEditorPipeline _pipeline: TextEditorPipeline {
    docId: root.activeTabId
    seq: root._docSeq
    ready: TextEditorBackend.ready
  }

  property Connections pipelineLink: Connections {
    target: root._pipeline
    function onSettled(entry, result) { root._mutationDone(entry, result) }
    function onFailed(entry) { root._mutationFailed(entry) }
    function onDropped(entry) {
      if (entry.kind === "replaceAll") root._replacePending = false
    }
  }
  property bool _loadPending: false
  property int _limitPending: 0
  readonly property bool _journalPending: TextEditorBackend.journalPending
  property bool autoSave: false
  // External-modification conflict popup state (backend-owned decision).
  property bool conflictOpen: false
  property string _conflictDocId: ""
  property string _conflictPath: ""
  property bool _conflictDirty: false
  property bool _activeConflict: false
  property bool _conflictSaveAsPending: false
  // Zoom anchoring: viewport-relative cursor offsets captured before a
  // font change, reapplied on the layout-revision edge that follows it.
  property real _zoomAnchorY: -1
  property real _zoomAnchorX: -1
  property bool _zoomAnchorPending: false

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
  readonly property bool canUndo: root._undoDepth > 0
  readonly property bool canRedo: root._redoDepth > 0
  // Save writes an existing file. An untitled buffer has nothing to write
  // over, so the toolbar leaves only Save As live for it.
  readonly property bool canSave: root.dirty && root.currentPath !== ""
    && !root.externalPickerOpen
  property int _pickerId: 0
  readonly property bool externalPickerOpen: root._pickerId !== 0
  readonly property bool modalOpen: root.closePromptOpen
    || root.externalPickerOpen || root.vimPromptOpen || root.conflictOpen
  readonly property bool shortcutsEnabled: root.window?.visible === true && !root.modalOpen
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
    if (root.controller === null) root._standaloneWindow = standalone.createObject(root)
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
  on_LayoutRevisionChanged: {
    root._applyZoomAnchor()
    root._repaintScrolling()
  }
  // The width animation has no completion signal of its own, so the target
  // change is the edge that starts a slide and arms its settle timer.
  onGutterWidthChanged: root._beginGutterSlide()
  onFontFilterChanged: root.fontHighlight = 0
  onDirtyChanged: {
    if (!root._loading && root.activeTabIndex >= 0) {
      const next = root.tabs.slice()
      const tab = next[root.activeTabIndex]
      next[root.activeTabIndex] = Object.assign({}, tab, { dirty: root.dirty })
      root.tabs = next
    }
  }
  onCurrentPathChanged: {
    root._syncActiveTab()
    root._refreshDiff()
  }
  onVimSearchQueryChanged: {
    vimSearchOverlay.requestPaint()
    root._refreshLargeSearch()
  }
  onFindQueryChanged: root._refreshLargeSearch()
  // Canvas paints are imperative: a palette swap reaches them only through
  // an explicit repaint, unlike every colour binding in the tree.
  readonly property var themePalette: VbContext.theme.colors
  onThemePaletteChanged: root._repaintDecorations()

  Behavior on gutterWidthAnimated {
    enabled: MotionPolicy.enabled && root.chromeReady
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }

  Component.onDestruction: {
    toastClock.stop()
    statusClock.stop()
    root._cancelPicker()
  }

  // The portal chooser adapter: one live request,
  // finished(result) with response 0/1/2, and the
  // local FileDialog fallback inside Chooser without a portal.
  property Chooser picker: Chooser {
    parentWindow: root.window
  }

  property Connections pickerLink: Connections {
    target: root.picker
    function onFinished(id, result) {
      if (id !== root._pickerId) return
      const accept = root._pickerAccept
      root._pickerId = 0
      root._pickerAccept = null
      if (result?.response === 0) {
        if (typeof accept === "function" && root.window?.visible === true)
          accept(result.paths?.[0] ?? "")
      } else if (root.window?.visible === true) {
        root._focusEditor()
      }
    }
  }

  // A service that finishes (or restarts) its handshake receives every
  // tab's projection again plus the session settings that live with it.
  // The backend lost its documents when it stopped; the projections are
  // the recovery source, and the journal on disk restores histories.
  property Connections backendLink: Connections {
    target: TextEditorBackend
    function onReadyChanged() {
      if (!TextEditorBackend.ready || root._closing) return
      // Queued intentions were captured into the projections the reseed
      // below uploads, so the pipeline restarts empty against them. The
      // in-flight entry (if any) already failed through the transport.
      root._pipeline.resetGeneration()
      TextEditorBackend.setHistoryPath(root._historyPath)
      TextEditorBackend.setAutoSave(root.autoSave)
      TextEditorBackend.setUndoLimit(root.undoLimit, null, null)
      for (let i = 0; i < root.tabs.length; i++) {
        const tab = root.tabs[i]
        const activeParts = tab.id === root.activeTabId && root._savedParts !== null
          && root._useVirtualEditor
        const live = tab.id === root.activeTabId
          ? (activeParts ? virtualInput.documentParts() : root._documentText())
          : (tab.textParts ?? tab.text)
        const saved = tab.id === root.activeTabId
          ? (activeParts ? root._savedParts : root.savedText)
          : (tab.savedParts ?? tab.savedText)
        root._loadPending = true
        TextEditorBackend.loadDoc(tab.id, live, saved, tab.path,
          result => {
            root._applyMeta(tab.id, result)
            root._loadPending = false
            if (tab.id === root.activeTabId) root._refreshDocumentStats()
          }, () => { root._loadPending = false })
        if (tab.id === root.activeTabId && root.vimEnabled)
          root._sendVimSetEnabled(true, editor.cursorPosition)
      }
      root._readNextFile()
    }
    function onConflict(payload) {
      root._onBackendConflict(payload)
    }
    function onSaveError(payload) {
      if (root._closing || payload.doc !== root.activeTabId) return
      root.notify("Auto Save failed: " + String(payload.message || "could not write the file"))
    }
  }

  function _cancelPicker() {
    if (root._pickerId !== 0) root.picker.cancel(root._pickerId)
    root._pickerId = 0
    root._pickerAccept = null
  }

  onVimEnabledChanged: {
    if (!root.vimEnabled) root._followingCursorScroll = false
  }

  // ---------------------------------------------------------------- lifecycle

  function _focusEditor() {
    if (!root._closing && editor !== null && editor !== undefined) editor.forceActiveFocus()
  }

  function prepareForUnload() {
    root._closing = true
    root._reportPosition()
    root._pipeline.clearQueue()
    root._invalidateDocumentAnalysis()
    editorLayoutClock.stop()
    root._nativeAnalysisBusy = false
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
    const request = root.controller?.takeRequest() ?? null
    if (request === null || request === undefined) return
    if (request.kind === "open" && request.path) root.openFile(request.path)
    else if (request.kind === "new") root.newDocument()
    else if (request.kind === "restore") root.restoreSession(request.session)
  }

  // ---------------------------------------------------------------- session

  // The checkpoint the application runtime persists so a replacement runtime
  // can rebuild this window. The service owns the documents; what it cannot
  // give back after its process is gone is the tab strip, each tab's path,
  // its cursor and viewport, and the text of every document with unsaved
  // changes (an untitled document has no other copy anywhere). Clean
  // documents are reopened from disk instead of being copied.
  readonly property int sessionTextLimit: 2 * 1024 * 1024
  readonly property var sessionKey: [root.tabs, root.activeTabId, root.dirty,
                                     root._docSeq, root.cursorLine]

  function sessionSnapshot() {
    if (root._closing) return null
    const tabs = []
    let budget = root.sessionTextLimit
    for (let i = 0; i < root.tabs.length; i++) {
      const tab = root.tabs[i]
      const active = tab.id === root.activeTabId
      const dirty = active ? root.dirty : tab.dirty === true
      const record = {
        path: active ? root.currentPath : String(tab.path ?? ""),
        dirty: dirty,
        cursor: active && editor !== null ? editor.cursorPosition : Number(tab.cursor) || 0,
        scrollY: active ? view.contentY : Number(tab.scrollY) || 0
      }
      if (dirty) {
        const length = active ? editor.length
          : Array.isArray(tab.textParts) ? Number(tab.textLength) || 0 : tab.text.length
        if (length <= budget) {
          record.text = active ? root._documentText()
            : Array.isArray(tab.textParts) ? tab.textParts.join("") : tab.text
          budget -= length
        } else {
          // Over budget the unsaved text is not checkpointed; restoring
          // reopens the file and says so instead of claiming the edits.
          record.truncated = true
        }
      }
      tabs.push(record)
    }
    return { version: 1, active: Math.max(0, root.activeTabIndex), tabs: tabs }
  }

  property var _restoreQueue: []
  property int _restoreActive: -1
  property var _restoreTabIds: []
  property string _restoreWaitPath: ""

  function restoreSession(snapshot) {
    const tabs = Array.isArray(snapshot?.tabs) ? snapshot.tabs : []
    root._restoreQueue = tabs.filter(tab => tab !== null && typeof tab === "object")
    root._restoreActive = Math.max(0, Number(snapshot?.active) || 0)
    root._restoreTabIds = []
    root._restoreNext()
  }

  // Tabs are rebuilt in strip order, one at a time: a path tab waits for its
  // file to open through the service, then its unsaved text is applied as an
  // ordinary edit, so the document is dirty against the file and undo returns
  // to what is on disk.
  function _restoreNext() {
    if (root._closing) {
      root._restoreQueue = []
      return
    }
    if (root._restoreQueue.length === 0) {
      const id = root._restoreTabIds[Math.min(root._restoreActive, root._restoreTabIds.length - 1)]
      const index = root.tabs.findIndex(tab => tab.id === id)
      if (index >= 0) root._activateTab(index)
      root._restoreTabIds = []
      return
    }
    const record = root._restoreQueue[0]
    const path = String(record.path ?? "")
    if (path !== "") {
      root._restoreWaitPath = path
      // An already open path activates without a new read and so without
      // a fileOpened edge; settle it here instead of waiting for one.
      const open = root.tabs.findIndex(tab => tab.path === path)
      if (open >= 0) {
        root._activateTab(open)
        root._restoreOpened(path, true)
      } else if (!root.openFile(path)) {
        root._restoreOpened(path, false)
      }
      return
    }
    root._restoreUntitled(record)
  }

  function _restoreUntitled(record) {
    root._restoreQueue = root._restoreQueue.slice(1)
    root.newDocument()
    root._restoreApply(record, true)
    Qt.callLater(root._restoreNext)
  }

  function _restoreOpened(path, ok) {
    if (root._restoreWaitPath === "" || path !== root._restoreWaitPath) return
    root._restoreWaitPath = ""
    const record = root._restoreQueue[0]
    if (!ok) {
      // The file is gone or unreadable. Unsaved text still comes back, as an
      // untitled document, rather than being dropped with the path.
      if (record.dirty === true && typeof record.text === "string")
        root._restoreUntitled(Object.assign({}, record, { path: "" }))
      else {
        root._restoreQueue = root._restoreQueue.slice(1)
        Qt.callLater(root._restoreNext)
      }
      return
    }
    root._restoreQueue = root._restoreQueue.slice(1)
    root._restoreApply(record, false)
    Qt.callLater(root._restoreNext)
  }

  function _restoreApply(record, untitled) {
    if (record.dirty === true && typeof record.text === "string") {
      const text = Model.normalize(record.text)
      root._replaceRange(0, editor.length, text, Number(record.cursor) || 0, true)
    } else if (record.truncated === true) {
      root.notify("Unsaved changes to " + Model.titleForPath(record.path) + " were too large to restore")
    }
    editor.cursorPosition = Math.max(0, Math.min(editor.length, Number(record.cursor) || 0))
    root._historyCursor = editor.cursorPosition
    view.contentY = Math.max(0, Number(record.scrollY) || 0)
    root._scrollTarget = view.contentY
    root._restoreTabIds = root._restoreTabIds.concat([root.activeTabId])
  }

  property Connections _restoreLink: Connections {
    target: root
    function onFileOpened(path) { root._restoreOpened(path, true) }
    function onFileOpenFailed(path) { root._restoreOpened(path, false) }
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

  // The accepted close path: the controller owns the process in the
  // standalone app, so an accepted close quits it; a holder nested
  // without a controller (probes) simply unmaps its window.
  function _closeNow() {
    if (root.controller !== null && root.controller !== undefined
        && typeof root.controller.requestQuit === "function")
      root.controller.requestQuit()
    else
      root._standalonePresented = false
  }

  function requestClose() {
    if (root.externalPickerOpen) return false
    root._closeChrome()
    if (!root.anyDirty) {
      root._closeNow()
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
    return {
      id: "tab-" + (++root._tabSeq),
      path: target,
      text: text,
      savedText: text,
      dirty: false,
      cursor: 0,
      scrollX: 0,
      scrollY: 0,
      seq: 0,
      undoDepth: 0,
      redoDepth: 0,
      conflict: false,
      needsResync: false
    }
  }

  function _initTabs() {
    if (root.tabs.length > 0) return
    const tab = root._makeTab(root._documentText(), root.currentPath)
    root.tabs = [tab]
    root.activeTabId = tab.id
    if (TextEditorBackend.ready)
      TextEditorBackend.createDoc(tab.id, tab.path,
        result => root._applyMeta(tab.id, result))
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
    const partsMode = root._savedParts !== null && root._useVirtualEditor
      && editor !== null && editor === virtualInput
    const updated = Object.assign({}, tab, {
      path: root.currentPath,
      text: partsMode ? "" : (editor === null ? tab.text : root._documentText()),
      textParts: partsMode ? virtualInput.documentParts() : null,
      textLength: partsMode ? virtualInput.length : 0,
      savedText: partsMode ? "" : root.savedText,
      savedParts: partsMode ? root._savedParts : null,
      dirty: root.dirty,
      cursor: editor === null ? 0 : editor.cursorPosition,
      scrollX: view.contentX,
      scrollY: view.contentY,
      seq: root._docSeq,
      undoDepth: root._undoDepth,
      redoDepth: root._redoDepth,
      conflict: root._activeConflict,
      needsResync: tab.needsResync === true
    })
    const next = root.tabs.slice()
    next[index] = updated
    root.tabs = next
  }

  function _stashActiveTab() {
    if (root.tabs.length === 0) return
    if (root.activeTabId === "") return
    // A mutation still in flight (or queued) belongs to the tab being
    // left: its reply will land against a projection that is no longer
    // installed here, so the tab resyncs from the backend on return.
    if (root._mutationPending) {
      const index = root.activeTabIndex
      if (index >= 0) {
        const next = root.tabs.slice()
        next[index] = Object.assign({}, next[index], { needsResync: true })
        root.tabs = next
      }
      root._pipeline.clearQueue()
    }
    if (!root.dirty) TextEditorBackend.flushHistory(root.activeTabId)
    root._reportPosition()
    root._syncActiveTab()
  }

  function _loadTab(tab) {
    if (tab === null || tab === undefined) return
    root._loading = true
    root._cursorGlide = false
    const hasParts = Array.isArray(tab.textParts)
    const tabLength = hasParts ? (Number(tab.textLength) || 0) : tab.text.length
    if (hasParts) root._installDocumentParts(tab.textParts, tabLength)
    else root._installDocument(tab.text)
    root.currentPath = tab.path
    root.savedText = hasParts ? "" : tab.savedText
    root._savedParts = hasParts ? (tab.savedParts ?? null) : null
    root.dirty = tab.dirty === true
    root._docSeq = Number(tab.seq) || 0
    root._undoDepth = Number(tab.undoDepth) || 0
    root._redoDepth = Number(tab.redoDepth) || 0
    root._activeConflict = tab.conflict === true
    root.vimState = root._initialVimProjection()
    root._vimCursorDirty = true
    const limit = root._undoHistoryLimit()
    if (root._undoDepth > limit) root._undoDepth = limit
    if (root._redoDepth > limit) root._redoDepth = limit
    const cursor = Math.max(0, Math.min(tabLength, Number(tab.cursor) || 0))
    root._loading = false
    editor.cursorPosition = cursor
    root._historyCursor = cursor
    editor.deselect()
    view.contentX = Math.max(0, Number(tab.scrollX) || 0)
    scrollAnimation.stop()
    view.contentY = Math.max(0, Number(tab.scrollY) || 0)
    root._scrollTarget = view.contentY
    root._cursorGlide = true
    root._refreshDocumentAnalysis(hasParts ? "" : tab.text)
    root._repaintDecorations()
    if (tab.needsResync === true) {
      root._resyncDoc(tab.id, "adopt")
    } else if (TextEditorBackend.ready) {
      TextEditorBackend.vimGet(tab.id, cursor, true, result => {
        if (tab.id === root.activeTabId && result.vim) root.vimState = result.vim
      })
    }
    if (tab.conflict === true) root._showConflictPopup(tab.id)
    Qt.callLater(root._revealCursor)
    Qt.callLater(root._focusEditor)
    root._traceDocumentPainted(tab.id)
  }

  function _traceDocumentPainted(docId) {
    const tracedTabId = docId
    Qt.callLater(function() {
      if (root.activeTabId === tracedTabId)
        VbHost.trace("document-painted")
    })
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
    if (TextEditorBackend.ready)
      TextEditorBackend.createDoc(tab.id, tab.path,
        result => root._applyMeta(tab.id, result))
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
    if (active) root._reportPosition()
    TextEditorBackend.dropDoc(id)
    const list = root.tabs.slice()
    list.splice(index, 1)
    root.tabs = list
    if (!active) return true
    // The removed tab's editor contents must not be stashed into whichever
    // tab becomes active next. Load the survivor directly and skip the
    // projection write that belongs to switching away from a live tab.
    root.activeTabId = ""
    if (list.length === 0) {
      root._closeNow()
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
    else if (action === "close") root._closeNow()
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
    if (root.activeTabId !== "" && !root.dirty)
      TextEditorBackend.flushHistory(root.activeTabId)
    const text = Model.normalize(value)
    root._loading = true
    root._cursorGlide = false
    root._installDocument(text)
    root.currentPath = String(path || "")
    root.savedText = text
    root._savedParts = null
    root.dirty = false
    root.vimState = root._initialVimProjection()
    root._undoDepth = 0
    root._redoDepth = 0
    root._docSeq = 0
    root._activeConflict = false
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
    if (TextEditorBackend.ready && root.activeTabId !== "") {
      root._loadPending = true
      const doc = root.activeTabId
      TextEditorBackend.loadDoc(doc, text, text, root.currentPath,
        result => {
          root._loadPending = false
          root._applyMeta(doc, result)
        }, () => { root._loadPending = false })
      // Enqueued behind the blob requests just sent, so the service
      // applies it after the load has landed -- never after later keys.
      if (root.vimEnabled) root._sendVimSetEnabled(true, 0)
    }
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
    if (!TextEditorBackend.ready) return
    const path = root._openQueue[0]
    const active = root._activeTab()
    const reuse = root.tabs.length === 1 && active !== null && active.path === ""
      && active.text === "" && active.dirty !== true
    const docId = reuse ? root.activeTabId : "tab-" + (++root._tabSeq)
    root._readingPath = path
    root._readingDocId = docId
    root._openQueue = root._openQueue.slice(1)
    root._loadPending = true
    TextEditorBackend.openDoc(docId, path, meta => {
      root._fetchDocParts(docId, (parts, fetched) => {
        root._loadPending = false
        if (root._closing || root._readingPath !== path) return
        root._readingPath = ""
        const total = Number(fetched.length) || 0
        if (total > root.largeDocumentChars)
          root._finishBackendOpenParts(docId, path, parts, total, meta, reuse)
        else {
          const text = parts.join("")
          parts.length = 0
          root._finishBackendOpen(docId, path, text, meta, reuse)
        }
        Qt.callLater(root._readNextFile)
      })
    }, () => {
      root._loadPending = false
      root._readingPath = ""
      if (!root._closing) root.notify("Could not read " + Model.titleForPath(path))
      Qt.callLater(root._readNextFile)
    })
  }

  // The backend read the file; `text` is its fetched projection and `meta`
  // its authoritative state (including any restored cursor position).
  function _finishBackendOpen(docId, path, text, meta, reuse) {
    root._closeChrome()
    if (reuse) {
      root._installBackendText(docId, text, path, meta, true)
    } else {
      const tab = root._makeTab(text, path)
      tab.id = docId
      tab.seq = meta.seq
      tab.undoDepth = meta.undoDepth
      tab.redoDepth = meta.redoDepth
      const list = root.tabs.slice()
      list.push(tab)
      root.tabs = list
      root._activateTab(list.length - 1)
      // A remembered cursor position arrives with the open meta; the tab
      // record starts at 0, so apply it over the fresh activation.
      if (typeof meta.cursor === "number" && meta.cursor > 0) {
        editor.cursorPosition = Math.min(text.length, meta.cursor)
        root._historyCursor = editor.cursorPosition
        root._vimCursorDirty = true
        root._syncActiveTab()
        Qt.callLater(root._revealCursor)
      }
    }
    root._fadeInContent()
    root.notify("Opened " + Model.titleForPath(path))
    root.fileOpened(path)
  }

  // Parts twin of _finishBackendOpen for a large file: the tab record
  // carries the fetched parts until a save or a string-path install
  // converts it back to the joined representation.
  function _finishBackendOpenParts(docId, path, parts, total, meta, reuse) {
    root._closeChrome()
    if (reuse) {
      root._installBackendParts(docId, parts, total, path, meta, true)
    } else {
      const tab = root._makeTab("", path)
      tab.id = docId
      tab.seq = meta.seq
      tab.undoDepth = meta.undoDepth
      tab.redoDepth = meta.redoDepth
      tab.textParts = parts
      tab.textLength = total
      tab.savedParts = parts.slice()
      const list = root.tabs.slice()
      list.push(tab)
      root.tabs = list
      root._activateTab(list.length - 1)
      if (typeof meta.cursor === "number" && meta.cursor > 0) {
        editor.cursorPosition = Math.min(total, meta.cursor)
        root._historyCursor = editor.cursorPosition
        root._vimCursorDirty = true
        root._syncActiveTab()
        Qt.callLater(root._revealCursor)
      }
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
    if (root.activeTabId !== "" && !root.dirty)
      TextEditorBackend.flushHistory(root.activeTabId)
    const target = String(path === undefined || path === null ? "" : path)
    if (target === "") return false
    const text = root._documentText()
    const doc = root.activeTabId
    const sourcePath = root.currentPath
    if (TextEditorBackend.available && !TextEditorBackend.failed) {
      const started = TextEditorBackend.saveDoc(doc, target, false,
        function(result) { root._finishSave(doc, target, text, false, sourcePath, result) },
        function(error) {
          if (error && error.code === "external-modification") {
            // The conflict popup arrives from the backend event; the
            // document stays dirty and nothing was written.
            return
          }
          if (error && error.code === "unsupported-encoding") {
            root.notify("This file is not valid UTF-8 text; saving it here would change its encoding. Use Save As for a UTF-8 copy.")
            return
          }
          root._saveFallback(doc, target, text, sourcePath)
        })
      if (!started) return root._saveFallback(doc, target, text, sourcePath)
      return true
    }
    return root._saveFallback(doc, target, text, sourcePath)
  }

  function _saveFallback(doc, target, text, sourcePath) {
    if (!root._writeText(target, text)) {
      root.notify("Could not write " + Model.titleForPath(target))
      return false
    }
    root._finishSave(doc, target, text, true, sourcePath, null)
    return true
  }

  function _finishSave(doc, target, text, fallback, sourcePath, result) {
    if (root._closing) return false
    const stillCurrent = doc === root.activeTabId && root.currentPath === sourcePath
    // The fallback wrote through VbFileView behind the service's back; tell
    // the service which text is saved so its snapshot and dirty state
    // stay authoritative once it answers again.
    if (fallback && TextEditorBackend.ready)
      TextEditorBackend.seedSaved(doc, text, r => root._applyMeta(doc, r))
    if (!stillCurrent) {
      const index = root.tabs.findIndex(function(tab) {
        return tab.id === doc && tab.path === sourcePath
      })
      if (index >= 0) {
        const tab = root.tabs[index]
        const updated = Object.assign({}, tab, {
          path: target,
          text: text,
          textParts: null,
          textLength: 0,
          savedText: text,
          savedParts: null,
          dirty: result ? result.dirty === true
            : (Array.isArray(tab.textParts) ? Number(tab.textLength) !== text.length
              : String(tab.text ?? "") !== text)
        })
        const next = root.tabs.slice()
        next[index] = updated
        root.tabs = next
      }
      return true
    }
    root._loading = true
    root.currentPath = target
    root.savedText = text
    root._savedParts = null
    root.dirty = result ? result.dirty === true : root._isDocumentDirty()
    root._loading = false
    if (result) root._applyMeta(doc, result)
    root._refreshDiff()
    if (!root.dirty) TextEditorBackend.flushHistory(doc)
    root._syncActiveTab()
    root.notify("Saved " + Model.titleForPath(target))
    const closeAfter = root._closeAfterSave
    root._closeAfterSave = false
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
          root._closeNow()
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
    if (closeAfter) root.requestClose()
    return true
  }

  function _defaultSavePath() {
    if (root.currentPath !== "") return root.currentPath
    return Paths.home + "/Untitled.txt"
  }

  function _startPicker(title, filters, filename, save, accept) {
    if (root.externalPickerOpen) return false
    const target = String(filename ?? "")
    const cut = target.lastIndexOf("/")
    const dir = cut > 0 ? target.substring(0, cut) : Paths.home
    const name = cut >= 0 ? target.substring(cut + 1) : ""
    root._pickerAccept = accept
    const id = root.picker.open({
      mode: save !== false ? "save" : "open",
      title: title,
      filters: filters,
      currentFolder: dir,
      currentName: name
    })
    if (id === 0) {
      root._pickerAccept = null
      return false
    }
    root._pickerId = id
    return true
  }

  function _textFilters() {
    return [{ name: "Text and source files", globs: ["*.txt", "*.md", "*.markdown",
      "*.xml", "*.json", "*.jsonc", "*.yaml", "*.yml", "*.toml", "*.ini", "*.conf",
      "*.cfg", "*.sh", "*.bash", "*.zsh", "*.py", "*.js", "*.mjs", "*.ts", "*.tsx",
      "*.jsx", "*.c", "*.h", "*.cpp", "*.hpp", "*.cc", "*.java", "*.rs", "*.go",
      "*.lua", "*.rb", "*.php", "*.pl", "*.sql", "*.css", "*.scss", "*.html", "*.htm",
      "*.csv", "*.log", "*.diff", "*.patch", "*.desktop"] }]
  }

  function openPicker() {
    return root._startPicker("Open Text File", root._textFilters(), Paths.home + "/", false,
      function(chosen) { root.openFile(chosen) })
  }

  function openSavePicker() {
    return root._startPicker("Save Text File", root._textFilters(), root._defaultSavePath(), true,
      function(chosen) {
        if (root._conflictSaveAsPending) {
          root._conflictSaveAsPending = false
          root._conflictAction("saveAs", chosen)
        } else {
          root.saveTo(chosen)
        }
      })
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
    const cached = root._largeMatch(from, false)
    if (cached === undefined) {
      root._refreshLargeSearch()
      return false
    }
    return root._selectMatch(cached)
  }

  function findPrevious() {
    if (root.findQuery === "") {
      root.openFind("find")
      return false
    }
    const from = editor.selectedText.length > 0 ? editor.selectionStart : editor.cursorPosition
    const cached = root._largeMatch(from, true)
    if (cached === undefined) {
      root._refreshLargeSearch()
      return false
    }
    return root._selectMatch(cached)
  }

  function _selectMatch(match) {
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
    // Read the service's match list instead of rescanning the selection on the
    // UI thread. A miss falls through to findNext, which refreshes the cache.
    const start = editor.selectionStart
    const length = editor.selectedText.length
    const list = root._searchMatches(root.findQuery, false)
    for (let i = 0; i < list.length; i++) {
      if (list[i].start === start && list[i].length === length) return true
    }
    return false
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

  // Replace-all is one backend transaction. The scan and the apply share
  // the service's revision discipline: if the document changed since the
  // snapshot, the reply comes back stale and nothing is replaced.
  function replaceAll() {
    if (root.findQuery === "" || root._replacePending) return false
    const replacement = root.replaceQuery.replace(/\r\n?/g, "\n")
    root._replacePending = true
    root._replaceCount = 0
    root._enqueueMutation({
      kind: "replaceAll", doc: root.activeTabId,
      query: root.findQuery, replacement: replacement,
      cursor: editor.cursorPosition
    })
    return true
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
    root._persistPreferences()
    root._limitPending++
    TextEditorBackend.setUndoLimit(next, root.activeTabId, result => {
      root._limitPending--
      root._applyMeta(result.doc || root.activeTabId, result)
    })
  }

  function _undoHistoryLimit() {
    return Math.max(1, Math.min(500, Number(root.undoLimit) || 50))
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
    const resolved = Model.resolveFontFamily(name, root.availableFonts)
    if (resolved !== root.fontFamily) root._captureZoomAnchor()
    root.fontFamily = resolved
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
    if (id === "autoSave") return root.autoSave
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
    else if (id === "autoSave") root.toggleAutoSave()
  }

  function toggleAutoSave() {
    root.autoSave = !root.autoSave
    root._persistPreferences()
    TextEditorBackend.setAutoSave(root.autoSave)
    if (root.autoSave) root.notify("Auto Save on")
  }

  function toggleVim() {
    if (root.vimEnabled) {
      root._sendVimSetEnabled(false, editor.cursorPosition)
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
    root._sendVimSetEnabled(true, editor.cursorPosition)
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

  function _captureZoomAnchor() {
    if (editor === null || editor === undefined) return
    const rect = editor.positionToRectangle(root.displayCursorPosition)
    root._zoomAnchorY = editor.y + rect.y - view.contentY
    root._zoomAnchorX = editor.x + rect.x - view.contentX
    root._zoomAnchorPending = true
  }

  function _applyZoomAnchor() {
    if (!root._zoomAnchorPending || editor === null || editor === undefined) return
    root._zoomAnchorPending = false
    const rect = editor.positionToRectangle(root.displayCursorPosition)
    const maxY = Math.max(0, view.contentHeight - view.height)
    const targetY = Math.max(0, Math.min(maxY, editor.y + rect.y - root._zoomAnchorY))
    root._scrollTarget = targetY
    view.contentY = targetY
    if (!root.wordWrap) {
      const maxX = Math.max(0, view.contentWidth - view.width)
      view.contentX = Math.max(0, Math.min(maxX, editor.x + rect.x - root._zoomAnchorX))
    }
  }

  function zoomBy(direction) {
    const next = Model.stepFontSize(root.fontSize, direction)
    if (next === root.fontSize) return
    root._captureZoomAnchor()
    root.fontSize = next
    root._persistPreferences()
    root._repaintDecorations()
  }

  function resetZoom() {
    if (root.fontSize === 13) return
    root._captureZoomAnchor()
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

  function undo() {
    if (root._closing || root.activeTabId === "") return false
    root._enqueueMutation({ kind: "undo", doc: root.activeTabId, count: 1 })
    return true
  }
  function redo() {
    if (root._closing || root.activeTabId === "") return false
    root._enqueueMutation({ kind: "redo", doc: root.activeTabId, count: 1 })
    return true
  }

  // ---------------------------------------------------------------- editor

  // The gutter's change bars compare the live text with the saved copy, so
  // they are refreshed with the document statistics and on every save, load
  // and tab switch. An untitled buffer has no saved counterpart to compare
  // against, so it never shows bars; only a real file does.
  function _refreshDiff() {
    // A load or a batched undo assigns text behind one guard; the caller
    // refreshes once when the batch is done instead of diffing each step.
    if (editor === null || root._loading) return
    root._analysisRevision++
    root._statsStale = true
    if (!root.dirty || root.currentPath === "") {
      root._pendingDiffRuns = null
      if (root._largeDocument) {
        if (root._largeDiffRuns.length > 0) root._setLargeDiffRuns([])
      } else if (root._diffMarks.length > 0) {
        root._setDiffMarks([])
      }
    }
    root._scheduleDocumentAnalysis()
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
    // Every document searches on the native engine. The cache is refreshed on
    // a query change and when an edit settles, and this read stays synchronous.
    const key = (matchCase ? "1|" : "0|") + query
    return key === root._largeSearchKey ? root._largeSearchMatches : []
  }

  // Large documents search on the native engine. The scan runs once per
  // query instead of once per readout, and the result keeps the same shape
  // Model.findAll returns so the overlays need no special case.
  function _refreshLargeSearch() {
    if (!TextEditorBackend.ready) return
    const query = root.searchStatusQuery
    if (query === "") {
      root._largeSearchKey = ""
      root._largeSearchPendingKey = ""
      root._largeSearchMatches = []
      return
    }
    const matchCase = root.searchStatusVim ? /[A-Z]/.test(query) : false
    const key = (matchCase ? "1|" : "0|") + query
    if (key === root._largeSearchKey) return
    const doc = root.activeTabId
    const revision = root._analysisRevision
    root._largeSearchPendingKey = key
    TextEditorBackend.findAll(doc, query, matchCase, 600, revision, result => {
      if (result && result.stale === true) return
      if (root._closing || key !== root._largeSearchPendingKey) return
      if (doc !== root.activeTabId) return
      if (Number(result.revision) !== revision) return
      root._largeSearchKey = key
      root._largeSearchMatches = (Array.isArray(result.matches) ? result.matches : [])
        .map(row => ({ start: Number(row[0]) || 0, length: Number(row[1]) || 0, wrapped: false }))
      if (root.vimSearchQuery !== "") vimSearchOverlay.requestPaint()
    })
  }

  // A cached large-document match for the find card, or undefined while the
  // cache does not describe the current query yet.
  function _largeMatch(from, backwards) {
    if (root._largeSearchKey !== "0|" + root.findQuery) return undefined
    const list = root._largeSearchMatches
    if (list.length === 0) return null
    if (backwards) {
      for (let i = list.length - 1; i >= 0; i--) {
        if (list[i].start < from) return list[i]
      }
      return list[list.length - 1]
    }
    for (let i = 0; i < list.length; i++) {
      if (list[i].start >= from) return list[i]
    }
    return list[0]
  }

  function _isDocumentDirty() {
    if (!root._useVirtualEditor) return nativeInput.text !== root.savedText
    return root._savedParts !== null ? !virtualInput.matchesParts(root._savedParts)
      : !virtualInput.matchesText(root.savedText)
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
      const starts = Model.lineStartsOf(text)
      root._lineStarts = starts
      root.documentBytes = Model.byteLength(text)
      let longest = 0
      for (let i = 0; i < starts.length; i++) {
        const lineEnd = i + 1 < starts.length ? starts[i + 1] - 1 : text.length
        longest = Math.max(longest, lineEnd - starts[i])
      }
      const widthEstimate = longest * editorMetrics.averageCharacterWidth
      virtualInput.loadDocument(text, starts, root.documentBytes, widthEstimate)
      view.layoutWidth = view.requestedLayoutWidth
      editorLayoutClock.stop()
      return
    }
    root._updateDocumentIndex(text, true)
    view.layoutWidth = view.requestedLayoutWidth
    editorLayoutClock.stop()
    nativeInput.text = text
    // QTextDocument can canonicalize Unicode paragraph separators and spaces.
    root._updateDocumentIndex(root._documentText(), false)
  }

  // Large-document twin of _installDocument over fetched parts: the buffer
  // adopts the part strings directly, so no joined copy is materialized.
  function _installDocumentParts(parts, totalLength) {
    root._followingCursorScroll = false
    contentFade.stop()
    contentVeil.opacity = 0
    editor.clear()
    root._largeDocument = true
    root._invalidateDocumentAnalysis()
    root.wordCount = 0
    root._setDiffMarks([])
    root._useVirtualEditor = true
    const starts = Model.lineStartsOfParts(parts)
    root._lineStarts = starts
    root.documentBytes = Model.byteLengthParts(parts)
    let longest = 0
    for (let i = 0; i < starts.length; i++) {
      const lineEnd = i + 1 < starts.length ? starts[i + 1] - 1 : totalLength
      longest = Math.max(longest, lineEnd - starts[i])
    }
    const widthEstimate = longest * editorMetrics.averageCharacterWidth
    virtualInput.loadDocumentParts(parts, totalLength, starts, root.documentBytes, widthEstimate)
    view.layoutWidth = view.requestedLayoutWidth
    editorLayoutClock.stop()
  }

  function _invalidateDocumentAnalysis() {
    root._analysisRevision++
    root._statsStale = false
    // Match offsets describe the text the backend holds now, not the text
    // after this edit. Drop the cache so the next paint cannot draw a match
    // over characters that moved; the analysis refresh repopulates it.
    root._largeSearchKey = ""
    root._largeSearchPendingKey = ""
    statsClock.stop()
  }

  function _refreshDocumentAnalysis(text) {
    // Every document is analysed by the service, small ones included. The
    // request is debounced, so a burst of typing costs one analysis, and the
    // gutter and counters update when its ordered reply lands.
    root._invalidateDocumentAnalysis()
    root._statsStale = true
    if (!root.dirty || root.currentPath === "") {
      root._pendingDiffRuns = null
      if (root._largeDocument) {
        if (root._largeDiffRuns.length > 0) root._setLargeDiffRuns([])
      } else if (root._diffMarks.length > 0) {
        root._setDiffMarks([])
      }
    }
    root._scheduleDocumentAnalysis()
  }

  function _scheduleDocumentAnalysis() {
    statsClock.restart()
  }

  function _refreshDocumentStats() {
    if (editor === null) return
    const text = root._useVirtualEditor ? "" : nativeInput.text
    root._largeDocument = editor.length > root.largeDocumentChars
    root._updateDocumentIndex(text, !root._largeDocument)
    root._refreshDocumentAnalysis("")
  }

  // The projection every batched edit ends on: the line index, the counters
  // and the dirty flag all describe the text the editor now holds.
  function _commitDocument() {
    root._refreshDocumentStats()
  }

  function _textEdited(edit, before, after, standalone) {
    if (root._loading) return
    root._enqueueMutation({
      kind: "edit", doc: root.activeTabId,
      start: edit[0], end: edit[0] + edit[1].length,
      removed: edit[1], text: edit[2],
      cursorBefore: before, cursorAfter: after,
      standalone: standalone === true
    })
    root._typing = true
    typingClock.restart()
    root._scheduleTabDots()
    // Optimistic dirty projection; the reply's authoritative flag (ms
    // later) corrects it, including undo-back-to-saved transitions.
    root.dirty = true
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
    if (root._closing || root._analysisBusy) return
    const diff = root.currentPath !== "" && root.dirty
    if (!root._statsStale && !diff) return
    if (!TextEditorBackend.ready) return
    const doc = root.activeTabId
    const revision = root._analysisRevision
    root._analysisGen = root._backendGen
    root._nativeAnalysisBusy = true
    TextEditorBackend.analyse(doc, revision, root._statsStale, diff,
      root._largeDocument ? "runs" : "lines",
      result => root._applyDocumentAnalysis(doc, result),
      () => { root._nativeAnalysisBusy = false })
  }

  function _applyDocumentAnalysis(doc, result) {
    root._nativeAnalysisBusy = false
    if (root._analysisGen !== root._backendGen) {
      // The backend that produced this reply is gone; the reseed that
      // followed carries newer text, so re-analyse against it.
      root._statsStale = true
      if (!root._closing) Qt.callLater(root._flushDocumentStats)
      return
    }
    if (root._closing || doc !== root.activeTabId) return
    if (result.stale === true) {
      root._statsStale = true
      if (!statsClock.running) Qt.callLater(root._flushDocumentStats)
      return
    }
    if (Number(result.revision) !== root._analysisRevision) {
      // The reply describes text an edit has already replaced. Ask again for
      // the current revision; otherwise a small document could keep a stale
      // word count until the next keystroke.
      if (!statsClock.running) Qt.callLater(root._flushDocumentStats)
      return
    }
    root._statsStale = false
    if (result.words !== undefined) root.wordCount = Number(result.words)
    root._pendingDiffRuns = null
    if (root._largeDocument) {
      root._setLargeDiffRuns(Array.isArray(result.runs) ? result.runs : [])
    } else if (Array.isArray(result.marks)) {
      root._setDiffMarks(result.marks)
    }
    if (root.showMinimap) minimapCanvas.requestPaint()
    if (root.vimSearchQuery !== "") vimSearchOverlay.requestPaint()
    root._refreshLargeSearch()
  }

  function _editorKeyPressed(event) {
    if (event.matches(StandardKey.Undo) || event.matches(StandardKey.Redo)) {
      if (event.matches(StandardKey.Redo)) root.redo()
      else root.undo()
      event.accepted = true
      return
    }
    root._historyCursor = editor.cursorPosition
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
      if (root.conflictOpen) {
        root._conflictAction("keep")
        event.accepted = true
      } else if (root.findOpen) {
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
      // Insert-mode Ctrl+W deletes the word before the caret.
      if (ctrl && event.key === Qt.Key_W) {
        root._vimPress("C-w")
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
    VbHost.setClipboardText(value)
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
    const text = String(vbTextEditor.clipboardText || "")
    if (text === "") return false
    const hasCursor = root._vimCursorDirty
      && root.vimState.mode !== "visual" && root.vimState.mode !== "visualLine"
      && root.vimState.mode !== "command"
    root._enqueueMutation({
      kind: "paste", doc: root.activeTabId, text: text,
      cursor: editor.cursorPosition, hasCursor: hasCursor
    })
    root._vimCursorDirty = false
    return true
  }

  function _vimPress(key) {
    const mode = root.vimState.mode
    const inVisual = mode === "visual" || mode === "visualLine"
    const hasCursor = root._vimCursorDirty && !inVisual && mode !== "command"
    // Viewport line bounds are presentation facts the engine's H/M/L and
    // page motions are defined against; capture them with the key.
    const top = editor.positionAt(editor.x + 2, Math.max(0, view.contentY - editor.y))
    const bottom = editor.positionAt(editor.x + 2,
      Math.max(0, view.contentY - editor.y + view.height - 2))
    root._enqueueMutation({
      kind: "vim", doc: root.activeTabId, key: String(key),
      cursor: editor.cursorPosition, hasCursor: hasCursor,
      viewTopLine: Model.lineForOffset(root._lineStarts, top),
      viewBottomLine: Model.lineForOffset(root._lineStarts, bottom)
    })
    root._vimCursorDirty = false
    return true
  }

  function _vimReplaceEvent(event) {
    if (event.key === Qt.Key_Escape) {
      root._vimPress("Escape")
      return true
    }
    if (event.key === Qt.Key_Backspace) {
      root._vimPress("Backspace")
      return true
    }
    if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
      root._vimPress("Enter")
      return true
    }
    const text = String(event.text || "")
    if (text === "") return false
    root._vimPress(text)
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
    // Undo/redo actions are executed by the service before the reply is
    // sent; only desktop-integration actions reach the window.
    if (action.type === "save") root.save()
    else if (action.type === "saveAs") {
      if (action.path && action.path !== "") root.saveTo(action.path)
      else root.saveAs()
    }
    else if (action.type === "saveQuit") {
      if (!root.save()) return
      // The write is a service round trip now. Close once the save settles,
      // not on the stale clean flag the next tick has not received yet.
      if (root.dirty || TextEditorBackend.savePending) root._closeAfterSave = true
      else root.requestClose()
    }
    else if (action.type === "quit") {
      if (action.force) {
        root.savedText = root._documentText()
        root.dirty = false
        root._closeNow()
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

  function _tabById(id) {
    for (let i = 0; i < root.tabs.length; i++) {
      if (root.tabs[i].id === id) return root.tabs[i]
    }
    return null
  }

  // Apply one authoritative metadata reply to its tab record and, for the
  // active tab, to the window mirrors the chrome binds to.
  function _applyMeta(docId, result) {
    if (result === null || result === undefined) return
    if (docId === root.activeTabId) {
      if (typeof result.seq === "number") root._docSeq = result.seq
      if (typeof result.dirty === "boolean" && !root._loading) root.dirty = result.dirty
      if (typeof result.undoDepth === "number") root._undoDepth = result.undoDepth
      if (typeof result.redoDepth === "number") root._redoDepth = result.redoDepth
      if (typeof result.conflict === "boolean") root._activeConflict = result.conflict
      return
    }
    const index = root.tabs.findIndex(function(tab) { return tab.id === docId })
    if (index < 0) return
    const tab = root.tabs[index]
    const updated = Object.assign({}, tab, {
      seq: typeof result.seq === "number" ? result.seq : tab.seq,
      dirty: typeof result.dirty === "boolean" ? result.dirty : tab.dirty,
      undoDepth: typeof result.undoDepth === "number" ? result.undoDepth : tab.undoDepth || 0,
      redoDepth: typeof result.redoDepth === "number" ? result.redoDepth : tab.redoDepth || 0,
      conflict: typeof result.conflict === "boolean" ? result.conflict : tab.conflict === true
    })
    const next = root.tabs.slice()
    next[index] = updated
    root.tabs = next
  }

  function _enqueueMutation(entry) {
    root._pipeline.enqueue(entry)
  }

  function _mutationFailed(entry) {
    // The ready handler reseeds from the projections when the service
    // returns; queued intentions behind this one were dropped with it.
    if (entry.kind === "replaceAll") root._replacePending = false
  }

  // One authoritative reply landed. Plain edits are already in the local
  // projection (optimistic), so only their metadata applies; every other
  // mutation's changes splice into the projection here, in order.
  function _mutationDone(entry, result) {
    if (entry.kind === "replaceAll") root._replacePending = false
    if (root._closing) return
    const docId = entry.doc
    if (result && result.stale === true) {
      if (entry.kind === "edit") root._resyncDoc(docId, "local")
      root._pipeline.pump()
      return
    }
    root._applyMeta(docId, result)
    if (docId !== root.activeTabId) {
      root._pipeline.pump()
      return
    }
    if (entry.kind === "vimSetEnabled") {
      if (result && result.vim) root.vimState = result.vim
      root._pipeline.pump()
      return
    }
    if (result && result.needsFetch === true) {
      root._fetchDocText(docId, (text, fetched) => {
        if (docId !== root.activeTabId || root._closing) return
        root._installBackendText(docId, text, root.currentPath, result, entry.kind === "resolve")
        root._pipeline.pump()
      })
      return
    }
    const changes = result && Array.isArray(result.changes) ? result.changes : []
    if (changes.length > 0) root._applyChanges(changes)
    if (entry.kind !== "edit") {
      root._vimApplying = true
      if (result && result.selectionStart >= 0) {
        editor.select(result.selectionStart, result.selectionEnd)
      } else if (result && typeof result.cursor === "number") {
        editor.cursorPosition = Math.max(0, Math.min(editor.length, result.cursor))
        editor.deselect()
      }
      root._vimApplying = false
      root._vimCursorDirty = false
    }
    if (result && result.vim) root.vimState = result.vim
    if (result && result.clipboard !== undefined) root._copyToClipboard(result.clipboard)
    if (result && result.invalid === true)
      root.notify(result.message || "Undo history no longer matches this file and was cleared")
    if (result && result.action) root._vimAction(result.action)
    if (result && result.vim && /^E\d/.test(result.vim.message || ""))
      root.flashStatus(result.vim.message)
    if (entry.kind === "replaceAll") {
      root._replaceCount = result.count
      if (result.count > 0) {
        root.notify(result.count + (result.count === 1 ? " replacement" : " replacements"))
      } else {
        root.notify("No matches for \"" + entry.query + "\"")
      }
    }
    root._commitDocument()
    // Cursor-only replies (Vim motions) move the caret without touching
    // text; the reveal follows the caret either way.
    if (changes.length > 0 || entry.kind !== "edit") Qt.callLater(root._revealCursor)
    if (root.vimState.mode === "command" && root.focusMode) root.focusMode = false
    if (root.vimState.mode === "insert") root._focusEditor()
    root._pipeline.pump()
  }

  function _applyChanges(changes) {
    root._loading = true
    root._vimApplying = true
    try {
      for (const change of changes)
        root._spliceEditor(change[0], change[0] + change[1], change[2])
    } finally {
      root._loading = false
      root._vimApplying = false
    }
  }

  function _collectDocParts(docId, onDone) {
    root._loadPending = true
    let gen = root._backendGen
    let parts = []
    let at = 0
    const step = () => {
      TextEditorBackend.getRange(docId, at, at + 262144, result => {
        if (gen !== root._backendGen) {
          gen = root._backendGen
          parts = []
          at = 0
          step()
          return
        }
        parts.push(result.text)
        at = result.end
        if (at < result.length) step()
        else {
          root._loadPending = false
          const collected = parts
          parts = []
          onDone(collected, result)
        }
      }, () => { root._loadPending = false })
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
    root._loading = true
    root._cursorGlide = false
    root._installDocument(text)
    root.currentPath = String(path || "")
    if (cleanLoad) {
      root.savedText = text
      root._savedParts = null
    }
    root._loading = false
    editor.cursorPosition = 0
    root._historyCursor = 0
    editor.deselect()
    scrollAnimation.stop()
    root._cursorGlide = true
    if (meta) root._applyMeta(docId, meta)
    if (meta && typeof meta.cursor === "number" && meta.cursor > 0) {
      editor.cursorPosition = Math.min(text.length, meta.cursor)
      root._historyCursor = editor.cursorPosition
      root._vimCursorDirty = true
      Qt.callLater(root._revealCursor)
    } else {
      view.contentX = 0
      view.contentY = 0
      root._scrollTarget = 0
    }
    root.vimState = root._initialVimProjection()
    root._vimCursorDirty = true
    root._syncActiveTab()
    root._refreshDocumentAnalysis(text)
    root._repaintDecorations()
    Qt.callLater(root._focusEditor)
    root._traceDocumentPainted(docId)
  }

  // Parts twin of _installBackendText for a fresh large open: the fetched
  // parts become both the buffer storage and (on a clean load) the saved
  // snapshot, so no joined string exists for this document.
  function _installBackendParts(docId, parts, totalLength, path, meta, cleanLoad) {
    root._loading = true
    root._cursorGlide = false
    root._installDocumentParts(parts, totalLength)
    root.currentPath = String(path || "")
    if (cleanLoad) {
      root.savedText = ""
      root._savedParts = parts.slice()
    }
    root._loading = false
    editor.cursorPosition = 0
    root._historyCursor = 0
    editor.deselect()
    scrollAnimation.stop()
    root._cursorGlide = true
    if (meta) root._applyMeta(docId, meta)
    if (meta && typeof meta.cursor === "number" && meta.cursor > 0) {
      editor.cursorPosition = Math.min(totalLength, meta.cursor)
      root._historyCursor = editor.cursorPosition
      root._vimCursorDirty = true
      Qt.callLater(root._revealCursor)
    } else {
      view.contentX = 0
      view.contentY = 0
      root._scrollTarget = 0
    }
    root.vimState = root._initialVimProjection()
    root._vimCursorDirty = true
    root._syncActiveTab()
    root._refreshDocumentAnalysis("")
    root._repaintDecorations()
    Qt.callLater(root._focusEditor)
    root._traceDocumentPainted(docId)
  }

  // Recovery from a stale rejection or a tab switch mid-flight. "local"
  // keeps whatever the user typed locally and re-sends it as one edit;
  // "adopt" trusts the backend text wholesale.
  function _resyncDoc(docId, mode) {
    if (docId !== root.activeTabId) return
    const localText = mode === "local" ? root._documentText() : null
    const localCursor = editor.cursorPosition
    root._fetchDocText(docId, (text, fetched) => {
      if (docId !== root.activeTabId || root._closing) return
      root._installBackendText(docId, text, root.currentPath,
        { seq: fetched.seq, dirty: root._isDocumentDirty() }, false)
      if (mode === "local" && localText !== null && localText !== text) {
        const range = Model.changedRange(text, localText)
        if (range !== null) {
          root._loading = true
          try { root._spliceEditor(0, editor.length, localText) } finally { root._loading = false }
          editor.cursorPosition = Math.min(editor.length, localCursor)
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
      editor.cursorPosition = Math.min(editor.length, localCursor)
      root._historyCursor = editor.cursorPosition
      const index = root.tabs.findIndex(function(tab) { return tab.id === docId })
      if (index >= 0) {
        const next = root.tabs.slice()
        next[index] = Object.assign({}, next[index], { needsResync: false })
        root.tabs = next
      }
      Qt.callLater(root._revealCursor)
    })
  }

  function _reportPosition() {
    if (root.activeTabId === "" || root._closing || !TextEditorBackend.ready) return
    TextEditorBackend.reportPosition(root.activeTabId, root.cursorLine)
  }

  function flushHistoryNow() {
    if (root.activeTabId !== "") TextEditorBackend.flushHistory(root.activeTabId)
  }

  function _sendVimSetEnabled(enabled, cursor) {
    root._enqueueMutation({
      kind: "vimSetEnabled", doc: root.activeTabId,
      enabled: enabled === true, cursor: cursor
    })
  }

  function _onBackendConflict(payload) {
    const tab = root._tabById(payload.doc)
    if (tab !== null && tab.conflict !== true) {
      const index = root.tabs.findIndex(function(t) { return t.id === payload.doc })
      if (index >= 0) {
        const next = root.tabs.slice()
        next[index] = Object.assign({}, next[index], { conflict: true })
        root.tabs = next
      }
    }
    if (payload.doc === root.activeTabId) {
      root._activeConflict = true
      root._showConflictPopup(payload.doc)
    }
  }

  function _showConflictPopup(docId) {
    root._conflictDocId = docId
    root._conflictPath = root.currentPath
    root._conflictDirty = root.dirty
    root.conflictOpen = true
  }

  function _conflictAction(action, path) {
    root.conflictOpen = false
    root._enqueueMutation({
      kind: "resolve", doc: root._conflictDocId,
      action: action, path: path || ""
    })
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
    if (typeof state.autoSave === "boolean") root.autoSave = state.autoSave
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
        autoSave: root.autoSave,
        vimConfirmed: root.vimConfirmed,
        vimScrolloff: root.vimScrolloff,
        undoLimit: root.undoLimit,
        fontSize: root.fontSize,
        fontFamily: root.fontFamily
      })
    } catch (e) { }
  }

  // ---------------------------------------------------------------- processes

  property VbFileView writer: VbFileView {
    id: writeView
    atomicWrites: true
    blockWrites: true
    printErrors: false
    property bool writeOk: true
    onSaveFailed: writeView.writeOk = false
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

  property Component _standalone: Component {
    id: standalone

    TextEditorSurface {
      presented: root._standalonePresented
      // Standalone holders (probes) have no controller surface to gate on.
      visible: presented
      title: root.title
      onCloseRequested: root.requestClose()
    }
  }

  property Connections _windowLink: Connections {
    target: root.window

    // Let Wayland map the native window and establish its viewport geometry
    // before TextEdit lays out the file at the requested window size.
    function onFrameSwapped() {
      if (root.controller !== null && !root._presented) Qt.callLater(root.acceptPendingRequest)
    }

    // The font list is placed once from the field's geometry, so a resize
    // re-places it instead of leaving it at the old point.
    function onWidthChanged() { if (root.fontMenuOpen) root._placeFontMenu() }
    function onHeightChanged() { if (root.fontMenuOpen) root._placeFontMenu() }

    function onVisibleChanged() {
      if (!root.window?.visible) {
        root._followingCursorScroll = false
        root._openQueue = []
        root._readingPath = ""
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
        root._cancelPicker()
        root.chromeReady = false
        root._typing = false
        typingClock.stop()
        gutterSlideClock.stop()
        root._settleGutterSlide()
        diffSlideAnimation.stop()
        root._reportPosition()
        if (!root.dirty) TextEditorBackend.flushHistory(root.activeTabId)
        return
      }
      Qt.callLater(function() {
        if (root.window?.visible) {
          root.window.requestActivate()
          root._focusEditor()
        }
      })
    }
  }

  property Item surfaceContent:
    Item {
      id: content

      parent: root.window?.contentItem ?? null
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
        running: root.window?.visible === true && !root.chromeReady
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
            tipSuppressed: root.menuOpen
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
              || root.vimPromptOpen || root.settingsOpen || root.conflictOpen)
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
              if (!root._vimApplying && !root.vimVisualMode
                  && root.vimState.mode !== "command"
                  && root.vimState.cursor !== root.editor.cursorPosition)
                root._vimCursorDirty = true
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
          // A normal item bound to positionToRectangle glides in every mode:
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
        anchors.bottom: parent.bottom
        visible: root.showStatusBar || root.vimCommandMode
        z: 40
        height: 26
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.mix("background_1", "foreground_1", 0.08)

        // The bar slides over the editor; the editor area reserves this
        // height with a margin rather than following the live edge, so the
        // slide never re-lays out the document. The bottom edge itself is
        // anchored to the parent, so a resize keeps the bar pinned on
        // every intermediate frame; only the show/hide margin animates.
        property real _bottomMargin: root.statusBarShown ? 0 : -height
        anchors.bottomMargin: _bottomMargin
        Behavior on _bottomMargin {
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

            SettingsRow {
              settingId: "autoSave"
              settingLabel: "Auto Save"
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
            // field by openFontMenu.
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
        // room below; openFontMenu picks the height and the side.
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

      Card {
        id: conflictCard
        objectName: "textEditorConflict"

        visible: root.conflictOpen || conflictCard.opacity > 0.001
        opacity: root.conflictOpen ? 1 : 0
        z: 501
        width: 420
        anchors.centerIn: parent
        height: conflictColumn.implicitHeight + 2 * Ui.outerPad

        WheelHandler {
          blocking: true
          onWheel: function(wheel) { wheel.accepted = true }
        }

        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }

        Column {
          id: conflictColumn

          anchors.fill: parent.contentArea
          spacing: 12

          Text {
            text: "File changed on disk"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontCardTitle
            font.bold: true
          }

          Text {
            width: parent.width
            text: root._conflictPath === "" ? ""
              : root.displayPath
            color: Ui.tint("foreground_1", 0.75)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            elide: Text.ElideRight
          }

          Text {
            width: parent.width
            text: root._conflictDirty
              ? "This file was changed by another program while you were editing. Reloading discards your changes; overwriting replaces the disk version with yours. Keeping yours leaves the disk version untouched and pauses Auto Save for this file until you save or overwrite."
              : "This file was changed by another program. Reload to see its version, or keep editing — a later save will overwrite it."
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
              label: "Keep mine"
              variant: "primary"
              tabStop: false
              onClicked: root._conflictAction("keep")
            }
            Button {
              width: (parent.width - 2 * parent.spacing) / 3
              label: "Reload"
              danger: root._conflictDirty
              tabStop: false
              onClicked: root._conflictAction("reload")
            }
            Button {
              width: (parent.width - 2 * parent.spacing) / 3
              label: "Save As..."
              tabStop: false
              onClicked: {
                root.conflictOpen = false
                root._conflictSaveAsPending = true
                root.openSavePicker()
              }
            }
          }

          Button {
            width: parent.width
            label: "Overwrite disk version"
            danger: true
            tabStop: false
            onClicked: root._conflictAction("overwrite")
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
