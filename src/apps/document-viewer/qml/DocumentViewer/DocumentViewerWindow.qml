pragma ComponentBehavior: Bound

import QtQml
import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Io 1.0
import Vibranium.Host 1.0
import "DocumentViewerGeometry.js" as Geo
import "DocumentViewerUtils.js" as Utils
import "DocumentViewerShapes.js" as Shapes
import "DocumentViewerOverlayPainter.js" as OverlayPainter
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri

// The Document Viewer window holder. Like Paint, the holder is a plain QtObject owning
// the Window as a property; the controller loads it. All document state,
// rendering orchestration, pointer tools, dialogs and session checkpointing
// live here and the chrome components bind/call into this object.
QtObject {
  id: root

  property Window window: nativeWindow
  property var controller: null

  Component.onCompleted: {
    if (ShellState.rev > 0) root._loadPrefs()
    root._refreshOcrInfo()
    root._maybeRunStartupRestore()
  }

  readonly property bool _appVisible: root.controller === null
    || (root.controller.appVisible === true && root.controller.window === root)
  property bool _presented: false

  // --- document mirror -------------------------------------------------------
  readonly property var tabList: vbDocumentViewer.tabs !== null && vbDocumentViewer.tabs !== undefined
    ? vbDocumentViewer.tabs : []
  readonly property bool hasDoc: vbDocumentViewer.hasDocument === true
  readonly property bool editableDocument: root.hasDoc && root.metadata?.isPdf !== false
  readonly property bool dirty: vbDocumentViewer.dirty === true
  readonly property bool canUndo: vbDocumentViewer.canUndo === true
  readonly property bool canRedo: vbDocumentViewer.canRedo === true
  readonly property string currentPath: vbDocumentViewer.documentPath !== undefined
    && vbDocumentViewer.documentPath !== null ? String(vbDocumentViewer.documentPath) : ""

  property int pageCount: 0
  readonly property string documentKey: root.currentPath + ":"
    + String(vbDocumentViewer.activeTabId ?? 0) + ":" + String(root.pageCount)
  property var pageSizes: []
  property var metadata: ({})
  property var outline: []
  property var outlineFlat: []
  property int currentPage: 0
  property string pageInputText: "1"
  property bool busy: false

  // --- layout and zoom -------------------------------------------------------
  property string zoomMode: "fitWidth"
  property real customZoom: 1
  property int viewRotation: 0
  property real viewportW: 900
  property real viewportH: 640
  property real maxPageW: 612
  property real maxPageH: 792
  property real zoom: root.zoomMode === "fitWidth" ? root.fitWidthZoom
    : (root.zoomMode === "fitPage" ? root.fitPageZoom : root.customZoom)
  readonly property real fitWidthSpan: {
    if (!root.twoPageView) return root.maxPageW > 0 ? root.maxPageW : 612
    let span = 0
    for (let i = 0; i < root.pageCount; i += 2) {
      const d0 = Geo.rotatedDims(Number(root.pageSizes[i]?.width) || 595,
        Number(root.pageSizes[i]?.height) || 842, root.viewRotation)
      let w = d0[0]
      if (i + 1 < root.pageCount) {
        const d1 = Geo.rotatedDims(Number(root.pageSizes[i + 1]?.width) || 595,
          Number(root.pageSizes[i + 1]?.height) || 842, root.viewRotation)
        w += 24 + d1[0]
      }
      if (w > span) span = w
    }
    return span > 0 ? span : (root.maxPageW > 0 ? root.maxPageW : 612)
  }
  readonly property real fitWidthZoom: {
    const avail = Math.max(120, root.viewportW - 72)
    return root.fitWidthSpan > 0 ? Math.max(0.15, Math.min(5.5, avail / root.fitWidthSpan)) : 1
  }
  readonly property real fitPageZoom: {
    const availW = Math.max(120, root.viewportW - 72)
    const availH = Math.max(120, root.viewportH - 48)
    if (root.fitWidthSpan <= 0 || root.maxPageH <= 0) return 1
    return Math.max(0.15, Math.min(5.5, Math.min(availW / root.fitWidthSpan, availH / root.maxPageH)))
  }
  readonly property string zoomPercentText: Math.round(root.zoom * 100) + "%"
  property var pageTops: []
  property var pageLefts: []
  property real totalContentHeight: 0
  property real maxDispWidth: 0
  property var visiblePageIndices: []
  // Pages the viewport keeps instantiated: normally just the visible pages,
  // plus the pages from the previous layout while a two-page transition runs.
  readonly property var slotPageIndices: {
    const visible = root.visiblePageIndices
    const tr = root._layoutTransition
    if (tr === null || tr === undefined || !root._isList(tr.pages)
        || tr.pages.length === 0)
      return visible
    const out = root._isList(visible) ? visible.slice() : []
    for (let i = 0; i < tr.pages.length; i++) {
      const p = Number(tr.pages[i])
      if (!isFinite(p) || p < 0 || p >= root.pageCount) continue
      if (out.indexOf(p) < 0) out.push(p)
    }
    out.sort(function(a, b) { return a - b })
    return out
  }
  property bool _applyingState: false
  property bool _pendingLayoutPreserve: true

  // --- rendered page maps ----------------------------------------------------
  property var pageKeys: ({})
  property var readyKeys: ({})
  property var pageOverlays: ({})
  property var thumbKeys: ({})
  property var thumbReady: ({})
  property var keyToPage: ({})
  property var keyIsThumb: ({})
  property int keysRev: 0
  property int layoutRev: 0
  property int overlayRev: 0
  property var pageOverlayRevs: ({})
  property int searchRev: 0
  property var searchByPage: ({})
  readonly property string _overlayAccentCss: String(Ui.solid("accent"))
  readonly property string _overlayAccentHalfCss: String(Ui.tint("accent", 0.5))
  readonly property string _overlayAccentFaintCss: String(Ui.tint("accent", 0.12))
  readonly property string _overlayBackground0Css: String(Ui.solid("background_0"))
  // Painter helpers stay in DocumentViewerUtils/DocumentViewerGeometry/DocumentViewerShapes; a JS library
  // cannot import other script resources, so they ride on the window.
  readonly property var _overlayTools: ({
    isList: Utils.isList,
    colorToCss: Utils.colorToCss,
    quadRect: Utils.quadRect,
    annotRect: Utils.annotRect,
    trimRects: Utils.trimRects,
    rectToDisplayNorm: Geo.rectToDisplayNorm,
    canonicalToNorm: Geo.canonicalToNorm,
    rectFromPoints: Geo.rectFromPoints,
    geoPath: Shapes.geoPath
  })

  // --- tools and options -----------------------------------------------------
  property string tool: "select"
  property bool spaceHeld: false
  property string markupColor: "#f1ac4b"
  property string drawingColor: "#e03131"
  property real inkWidth: 2.5
  property string textColor: "#1d1d1d"
  property real fontSize: 16
  property string shapeType: "rectangle"
  property bool shapeFill: false
  property string noteColor: "#f1ac4b"
  property string signatureText: ""
  property string signatureStyle: "script"
  property string signatureColor: "#1d1d1d"
  property string signatureKind: "typed"
  property var signatureStrokes: []
  property real signatureAspect: 3.0
  property var signatureLibrary: []
  property string signatureCertPath: ""
  property string signatureKeyPath: ""
  property string signatureKeyPassword: ""
  property string signatureKeyReason: ""
  property string signatureKeyLocation: ""
  property string signatureKeySubject: ""
  property bool signatureKeyValid: false
  readonly property bool signingSupported: vbDocumentViewer !== null && vbDocumentViewer !== undefined
    && vbDocumentViewer.signingSupported() === true
  property string stampImagePath: ""
  property bool invertMode: false

  // --- behavior preferences --------------------------------------------------
  property bool copyOnSelect: false
  property string ocrLanguage: ""
  property string defaultFit: "width"
  property bool twoPageView: false
  property bool hideTabsOnScroll: false
  property bool _tabsHidden: false
  property bool restoreLastDocument: false
  property bool rememberLastPage: true
  property var lastPages: ({})
  property var pinnedFiles: []
  // Active layout transition (two-page toggle): holds the previous layout
  // snapshot and the target scroll extents. The viewport interpolates every
  // page rectangle from these two layouts with a single shared progress value.
  property var _layoutTransition: null
  property real _layoutTransitionProgress: 1
  property bool _layoutTransitionRunning: false
  property real _layoutTransitionElapsed: 0
  readonly property int _layoutTransitionMs: 260
  // Pages whose re-render at the new fit zoom is postponed until the layout
  // transition settles, so rendering does not compete with the animation.
  property var _deferredPageRenders: ({})
  property bool _dropHover: false
  property string defaultNoteAuthor: ""

  // Pages edited in this session, for the sidebar pencil markers.
  property var editedPages: ({})

  // The same light-canvas palette the Paint and Canvas tools use.
  readonly property var colorPalette: ["#e03131", "#f87777", "#e16919", "#f1ac4b", "#4cb05e", "#099268", "#4ba1f1", "#4465e9", "#ae3ec9", "#e085f4", "#e64980", "#9fa8b2", "#1d1d1d", "#ffffff"]
  readonly property var colorNames: ["Red", "Light red", "Orange", "Amber", "Green", "Teal", "Sky", "Blue", "Purple", "Lilac", "Pink", "Gray", "Black", "White"]

  readonly property var tools: [
    { id: "select", icon: "cursor", glyph: "", label: "Select", tip: "Select text, annotations and links (V)" },
    { id: "hand", icon: "hand", glyph: "", label: "Hand", tip: "Hand tool (H)" },
    { id: "highlight", icon: "highlighter", glyph: "", label: "Highlight", tip: "Highlight text (M)" },
    { id: "underline", icon: "underline", glyph: "", label: "Underline", tip: "Underline text (U)" },
    { id: "strikeout", icon: "strikethrough", glyph: "", label: "Strikeout", tip: "Strike out text (S)" },
    { id: "squiggly", icon: "squiggly", glyph: "", label: "Squiggly", tip: "Squiggly underline (G)" },
    { id: "ink", icon: "pencil", glyph: "", label: "Draw", tip: "Freehand ink (D)" },
    { id: "eraser", icon: "eraser", glyph: "", label: "Erase", tip: "Erase an annotation (E)" },
    { id: "text", icon: "text-input", glyph: "", label: "Text", tip: "Click or drag to set the text box size (T)" },
    { id: "note", icon: "sticky-note", glyph: "", label: "Note", tip: "Add a sticky note (N)" },
    { id: "signature", icon: "user-round-check", glyph: "", label: "Sign", tip: "Place a signature (K)" },
    { id: "image", icon: "image", glyph: "", label: "Image", tip: "Stamp an image (I)" },
    { id: "shape", icon: "squircle", glyph: "", label: "Shape", tip: "Drag to draw a shape (R)" },
    { id: "redact", icon: "shredder", glyph: "", label: "Redact", tip: "Mark content for redaction (X)" }
  ]

  readonly property string toolLabel: {
    for (let i = 0; i < root.tools.length; i++) {
      if (root.tools[i].id === root.tool) return root.tools[i].label
    }
    return root.tool
  }
  readonly property bool hasSignature: root.signatureKind === "drawn"
    ? root._hasStroke(root.signatureStrokes)
    : (root.signatureKind === "key" ? root.signatureKeyValid
      : String(root.signatureText ?? "").trim() !== "")
  readonly property string signatureLabel: root.signatureKind === "drawn"
    ? "Handwritten signature"
    : (root.signatureKind === "key"
      ? (root.signatureKeySubject !== "" ? root.signatureKeySubject : "Digital signature")
      : String(root.signatureText ?? ""))
  readonly property string toolHint: Utils.toolHint(root.tool,
    root.hasSignature ? root.signatureLabel : "", root.stampImagePath, root.shapeType)
  readonly property string docTitle: {
    if (!root.hasDoc) return ""
    const metaTitle = String(root.metadata.title ?? "").trim()
    if (metaTitle !== "") return metaTitle
    if (root.currentPath === "") return "Untitled"
    return root._fileName(root.currentPath)
  }
  readonly property string windowTitle: {
    if (!root.hasDoc) return "Document Viewer"
    return root.docTitle
  }
  readonly property bool hasSelectionText: root.selection !== null
    && String(root.selection.text ?? "").trim() !== ""
  readonly property bool selectedAnnotRecolorable: {
    const sa = root.selectedAnnot
    if (sa === null || sa === undefined) return false
    const a = sa.annot !== null && sa.annot !== undefined ? sa.annot : sa
    const t = String(a.type ?? "")
    return t === "square" || t === "circle" || t === "line" || t === "polygon"
      || t === "polyline" || t === "ink" || t === "freetext" || t === "note"
      || t === "highlight" || t === "underline" || t === "strikeout"
      || t === "squiggly" || t === "stamp" || t === "textbox"
  }
  readonly property string selectedAnnotColor: {
    const sa = root.selectedAnnot
    const a = sa !== null && sa !== undefined
      ? (sa.annot !== null && sa.annot !== undefined ? sa.annot : sa) : null
    return String(a?.color ?? root.markupColor)
  }
  readonly property bool currentPageHasRedactions: root.pageHasRedactions(root.currentPage)
  readonly property bool hasAnyRedactions: {
    const pending = root.pendingRedactions
    if (pending !== null && pending !== undefined) {
      for (const key in pending) {
        const list = pending[key]
        if (root._isList(list) && list.length > 0) return true
      }
    }
    const overlays = root.pageOverlays
    if (overlays !== null && overlays !== undefined) {
      for (const page in overlays) {
        if (root.pageHasRedactions(Number(page))) return true
      }
    }
    return false
  }

  function pageHasRedactions(page) {
    const pr = root.pendingRedactions[page]
    if (root._isList(pr) && pr.length > 0) return true
    const ov = root.pageOverlays[page]
    if (ov !== null && ov !== undefined && root._isList(ov.annots)) {
      for (let i = 0; i < ov.annots.length; i++) {
        if (ov.annots[i] && ov.annots[i].type === "redact") return true
      }
    }
    return false
  }
  readonly property bool editAnnotHasText: {
    const t = String(root.dialogData.type ?? "")
    return t === "note" || t === "freetext" || t === "stamp"
  }
  readonly property bool signatureDraftReady: root.dlgSigKind === "drawn"
    ? root._hasStroke(root.dlgStrokes)
    : (root.dlgSigKind === "key"
      ? (root.signingSupported && String(root.dlgKeyCert ?? "").trim() !== "")
      : String(root.dlgText ?? "").trim() !== "")
  readonly property string formWidgetType: {
    const w = root.dialogData.widget
    return w !== null && w !== undefined ? String(w.type ?? "") : ""
  }
  readonly property var formWidgetOptions: {
    const w = root.dialogData.widget
    return w !== null && w !== undefined ? root._list(w.options) : []
  }

  readonly property var menuEntries: [
    { id: "open", label: "Open", icon: "file" },
    { id: "openRecent", label: "Open recent", icon: "clock", cascade: root._recentMenuEntries() },
    { id: "save", label: "Save", icon: "save", enabled: root.editableDocument && root.dirty },
    { id: "saveAs", label: "Save as", icon: "save-all", enabled: root.editableDocument },
    { id: "exportPng", label: "Export page as PNG", icon: "download", enabled: root.hasDoc },
    { separator: true },
    { id: "undo", label: "Undo", icon: "undo-2", enabled: root.canUndo },
    { id: "redo", label: "Redo", icon: "redo-2", enabled: root.canRedo },
    { separator: true },
    { id: "fitWidth", label: "Fit width", icon: "frame", enabled: root.hasDoc },
    { id: "fitPage", label: "Fit page", icon: "maximize", enabled: root.hasDoc },
    { id: "zoomReset", label: "Actual size (100%)", icon: "zoom-in", enabled: root.hasDoc },
    { id: "zoomIn", label: "Zoom in", icon: "zoom-in", enabled: root.hasDoc },
    { id: "zoomOut", label: "Zoom out", icon: "zoom-out", enabled: root.hasDoc },
    { id: "rotateView", label: "Rotate view clockwise", icon: "rotate-cw", enabled: root.hasDoc },
    { id: "invert", label: root.invertMode ? "Turn off dark pages" : "Invert page colors",
      icon: root.invertMode ? "sun" : "moon", enabled: root.hasDoc },
    { id: "sidebar", label: root.sidebarVisible ? "Hide sidebar" : "Show sidebar", icon: "rows-3" },
    { separator: true },
    { id: "rotatePageCW", label: "Rotate page clockwise", icon: "rotate-cw", enabled: root.hasDoc },
    { id: "rotatePageCCW", label: "Rotate page counter-clockwise", icon: "rotate-ccw", enabled: root.hasDoc },
    { id: "insertPage", label: "Insert blank page after", icon: "plus", enabled: root.hasDoc },
    { id: "movePageUp", label: "Move page up", icon: "arrow-down", iconRotation: 180, enabled: root.currentPage > 0 },
    { id: "movePageDown", label: "Move page down", icon: "arrow-down", enabled: root.hasDoc && root.currentPage < root.pageCount - 1 },
    { id: "deletePage", label: "Delete current page", icon: "trash", iconColor: "red", enabled: root.pageCount > 1 },
    { id: "applyRedactions", label: "Apply all redactions", icon: "shredder",
      enabled: root.hasAnyRedactions },
    { separator: true },
    { id: "properties", label: "Document properties", icon: "info", enabled: root.hasDoc },
    { id: "settings", label: "Settings", icon: "settings" },
    { id: "shortcuts", label: "Keyboard shortcuts", icon: "help" }
  ]

  // --- sidebar, search and selection -----------------------------------------
  property bool sidebarVisible: true
  property real sidebarWidth: 256
  property bool _sidebarResizing: false
  property string sidebarTab: "pages"
  property string searchQuery: ""
  property bool searching: false
  property string activeSearchId: ""
  property var searchMatches: []
  property int searchCount: 0
  property bool searchTruncated: false
  property int activeMatch: -1

  property var selection: null
  property string selectionRequestId: ""
  property bool _selectionInFlight: false
  property var _selectionQueued: null
  property var _selectionMeta: null
  property int _selectionGeneration: 0
  property bool ocrBusy: false
  property string _ocrRequestId: ""
  property int outlineActiveIndex: -1
  readonly property int outlineHighlightIndex: {
    if (!root.hasDoc || root.outlineFlat.length === 0) return -1
    const list = root.outlineFlat
    const page = root.currentPage
    if (root.outlineActiveIndex >= 0 && root.outlineActiveIndex < list.length
        && Number(list[root.outlineActiveIndex].page) === page)
      return root.outlineActiveIndex
    for (let i = 0; i < list.length; i++) {
      if (Number(list[i].page) === page) return i
    }
    return -1
  }
  property var selectedAnnot: null
  property var pendingRedactions: ({})
  property var drag: null
  property var draft: null
  property var _pendingLink: null
  property var _selectionPending: null
  property var _recentMarkup: null
  property var _panStart: null
  property real _panX: 0
  property real _panY: 0
  property real _panVX: 0
  property real _panVY: 0
  property real _panLastT: 0
  property bool _resizeLive: false
  property bool _liveRenderPending: false
  property var _sigPlace: null
  property var pendingIntent: null
  property var pendingSignatureWidget: null
  property point contextMenuPoint: Qt.point(0, 0)
  property var contextMenuEntries: []
  property bool contextMenuOpen: false
  property bool tabMenuOpen: false
  property var tabMenuEntries: []
  property point tabMenuPoint: Qt.point(0, 0)
  property int tabMenuTabId: 0
  property bool sidebarMenuOpen: false
  property var sidebarMenuEntries: []
  property point sidebarMenuPoint: Qt.point(0, 0)
  property var hoverNote: null
  property var hoverLink: null
  property var hoverLinkTip: null
  property int hoverLinkPage: -1
  property int hoverRev: 0
  property var _zoomAnchor: null
  property bool _moveLive: false
  property var _pendingSelect: null
  property bool noteEditorOpen: false
  property int noteEditPage: 0
  property int noteEditIndex: 0
  property string noteEditText: ""
  property string noteEditAuthor: ""

  // --- chrome and dialogs ----------------------------------------------------
  property var recentFiles: []
  property var _tabViews: ({})
  property var _tabEdited: ({})
  property bool menuOpen: false
  property bool settingsOpen: false
  property bool ocrDiagOpen: false
  property var ocrInfo: ({})
  property var ocrDiagnostics: ({})
  property string activeDialog: ""
  property var dialogData: ({})
  property string passwordDraft: ""
  property string dlgText: ""
  property string dlgAuthor: ""
  property string dlgColor: "#f1ac4b"
  property real dlgFontSize: 16
  property string dlgStyle: "plain"
  property string dlgSigKind: "typed"
  property var dlgStrokes: []
  property real dlgSigAspect: 3.0
  property int dlgSavedIndex: -1
  property int sigRev: 0
  property string dlgKeyCert: ""
  property string dlgKeyKey: ""
  property string dlgKeyPassword: ""
  property string dlgKeyReason: ""
  property string dlgKeyLocation: ""
  property string dlgKeySubject: ""
  property string dlgKeyError: ""
  property var signatureList: []
  property var metaDraft: ({})
  property string toastText: ""
  property bool toastActive: false
  property bool _prefsLoaded: false
  property bool _startupRestorePending: false
  property var _pickerAccept: null
  property int _pickerId: 0
  readonly property bool externalPickerOpen: root._pickerId !== 0
  readonly property bool modalOpen: root.activeDialog !== "" || root.menuOpen
    || root.settingsOpen || root.ocrDiagOpen || root.externalPickerOpen
    || root.contextMenuOpen || root.tabMenuOpen || root.sidebarMenuOpen
  readonly property bool shortcutsEnabled: root.window?.visible === true && !root.modalOpen

  // --- connections, picker and timers ----------------------------------------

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
          accept(String(result.paths?.[0] ?? ""))
      } else if (root.pendingIntent !== null && root.pendingIntent !== undefined
                 && root.pendingIntent.kind === "close") {
        root.pendingIntent = null
      }
    }
  }

  property Connections bridgeLink: Connections {
    target: vbDocumentViewer
    function onPageReady(key, overlays, error) {
      root._handlePageReady(key, overlays, error)
    }
    function onPageContentChanged(page) {
      const p = Number(page)
      if (!root.hasDoc || !isFinite(p) || p < 0 || p >= root.pageCount) return
      root.ensurePageRender(p)
      root.ensureThumbRender(p)
    }
    function onSelectionFinished(requestId, result) {
      root._handleSelectionFinished(requestId, result)
    }
    function onOcrFinished(requestId, page, ok, error) {
      root._handleOcrFinished(requestId, page, ok, error)
    }
    function onSearchBatch(requestId, batch, total, truncated) {
      if (!root.searching || requestId !== root.activeSearchId) return
      const fresh = root._normalizeMatches(batch)
      if (fresh.length === 0) return
      const base = root.searchMatches.length
      const nextMatches = root.searchMatches.concat(fresh)
      const nextIndex = Object.assign({}, root.searchByPage)
      for (let i = 0; i < fresh.length; i++) {
        const m = fresh[i]
        const page = Number(m.page) || 0
        const entries = nextIndex[page] !== undefined ? nextIndex[page].slice() : []
        entries.push({ match: m, index: base + i })
        nextIndex[page] = entries
      }
      root.searchMatches = nextMatches
      root.searchByPage = nextIndex
      root.searchCount = Number(total) || nextMatches.length
      root.searchTruncated = truncated === true
      root.searchRev++
    }
    function onSearchFinished(requestId, matches, count, truncated, error) {
      if (!root.searching || requestId !== root.activeSearchId) return
      root.searching = false
      root.activeSearchId = ""
      if (String(error ?? "") !== "") {
        root.notifyError("Search failed", String(error))
        root.searchMatches = []
        root.searchByPage = ({})
        root.searchCount = 0
        root.searchTruncated = false
      } else if (root._isList(matches) && matches.length > 0) {
        root.searchMatches = root._normalizeMatches(matches)
        root._rebuildSearchIndex()
        root.searchCount = Number(count) || root.searchMatches.length
        root.searchTruncated = truncated === true
        root.activeMatch = -1
      } else {
        root.searchCount = Number(count) || root.searchMatches.length
        root.searchTruncated = truncated === true
      }
      root.searchRev++
    }
  }

  property Connections stateLink: Connections {
    target: ShellState
    function onRevChanged() {
      if (!root._prefsLoaded && ShellState.rev > 0)
        root._loadPrefs()
      if (root._prefsLoaded)
        root._maybeRunStartupRestore()
    }
  }

  property Timer layoutTimer: Timer {
    interval: 0
    repeat: false
    onTriggered: root._recomputeLayout(root._pendingLayoutPreserve)
  }

  property Timer selectionTimer: Timer {
    interval: 25
    repeat: false
    onTriggered: root._flushSelectionPreview()
  }

  property Timer recentMarkupTimer: Timer {
    interval: 650
    repeat: false
    onTriggered: root._recentMarkup = null
  }

  property NumberAnimation scrollYAnim: NumberAnimation {
    target: viewportFrame
    property: "contentY"
    duration: 110
    easing.type: Easing.OutCubic
  }

  property NumberAnimation scrollXAnim: NumberAnimation {
    target: viewportFrame
    property: "contentX"
    duration: 110
    easing.type: Easing.OutCubic
  }

  property FrameAnimation layoutTransitionFrame: FrameAnimation {
    id: layoutFrame

    running: root._layoutTransitionRunning
    onTriggered: root._stepLayoutTransition(Number(layoutFrame.frameTime) || 0)
  }

  property Timer searchTimer: Timer {
    interval: 280
    repeat: false
    onTriggered: root._runSearchNow()
  }

  property Timer sessionTimer: Timer {
    interval: 900
    repeat: false
    onTriggered: root._writeSession()
  }

  property Timer toastTimer: Timer {
    interval: 2500
    repeat: false
    onTriggered: root.toastActive = false
  }

  property Timer scrollTimer: Timer {
    interval: 24
    repeat: false
    onTriggered: {
      if (root._layoutTransition !== null) return
      root._updateVisiblePages()
      root._updateCurrentPageFromScroll()
    }
  }

  // --- native window ---------------------------------------------------------

  property Window nativeWindow: Window {
    id: documentViewerWindow

    visible: root._appVisible
    screen: root._screenFor(Ui.primaryScreen)
    color: Ui.solid("background_0")
    title: root.windowTitle
    width: 1200
    height: 840
    minimumWidth: 860
    minimumHeight: 520

    onVisibleChanged: {
      if (!documentViewerWindow.visible) {
        root.spaceHeld = false
        root.drag = null
        root.noteEditorOpen = false
        root._cancelLiveResize()
        root._cancelLiveMove()
        if (root._dropHover) root._dropHover = false
        root.draft = null
        root._panStart = null
        root._panVX = 0
        root._panVY = 0
        root.selectionTimer.stop()
        root._pendingLink = null
        root.menuOpen = false
        root.settingsOpen = false
        root.ocrDiagOpen = false
        root._cancelPicker()
        if (root.activeDialog === "password" || root.activeDialog === "text"
            || root.activeDialog === "note" || root.activeDialog === "editAnnot"
            || root.activeDialog === "signature" || root.activeDialog === "form"
            || root.activeDialog === "properties") {
          root.activeDialog = ""
        }
        return
      }
      Qt.callLater(function() {
        if (documentViewerWindow.visible) {
          documentViewerWindow.requestActivate()
          root._scheduleLayout(false)
        }
      })
    }
    onActiveChanged: {
      if (!documentViewerWindow.active) {
        root.spaceHeld = false
        root._panStart = null
      }
    }
    onClosing: close => {
      close.accepted = false
      root.requestClose()
    }

    Item {
      id: content

      anchors.fill: parent
      focus: true
      clip: true

      Keys.onPressed: event => root.handleKey(event)
      Keys.onReleased: event => {
        if (event.key === Qt.Key_Space) {
          if (!event.isAutoRepeat) root.spaceHeld = false
          event.accepted = true
        }
      }

      Shortcut {
        sequence: "Ctrl+O"
        enabled: root.shortcutsEnabled
        onActivated: root.requestOpenPicker()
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
        enabled: root.shortcutsEnabled
        onActivated: root.openSearch()
      }
      Shortcut {
        sequence: "Ctrl+C"
        enabled: root.shortcutsEnabled && root.hasSelectionText
        onActivated: root.copySelection()
      }
      Shortcut {
        sequence: "F3"
        enabled: root.shortcutsEnabled
        onActivated: root.nextMatch()
      }
      Shortcut {
        sequence: "Ctrl+G"
        enabled: root.shortcutsEnabled
        onActivated: root.nextMatch()
      }
      Shortcut {
        sequence: "Ctrl+="
        enabled: root.shortcutsEnabled
        onActivated: root.zoomIn()
      }
      Shortcut {
        sequence: "Ctrl+-"
        enabled: root.shortcutsEnabled
        onActivated: root.zoomOut()
      }
      Shortcut {
        sequence: "Ctrl+0"
        enabled: root.shortcutsEnabled
        onActivated: root.setFitMode("fitPage")
      }
      Shortcut {
        sequence: "F9"
        enabled: root.shortcutsEnabled
        onActivated: root.toggleSidebar()
      }
      Shortcut { sequence: "Alt+1"; enabled: root.shortcutsEnabled; onActivated: root.focusTabNumber(1) }
      Shortcut { sequence: "Alt+2"; enabled: root.shortcutsEnabled; onActivated: root.focusTabNumber(2) }
      Shortcut { sequence: "Alt+3"; enabled: root.shortcutsEnabled; onActivated: root.focusTabNumber(3) }
      Shortcut { sequence: "Alt+4"; enabled: root.shortcutsEnabled; onActivated: root.focusTabNumber(4) }
      Shortcut { sequence: "Alt+5"; enabled: root.shortcutsEnabled; onActivated: root.focusTabNumber(5) }
      Shortcut { sequence: "Alt+6"; enabled: root.shortcutsEnabled; onActivated: root.focusTabNumber(6) }
      Shortcut { sequence: "Alt+7"; enabled: root.shortcutsEnabled; onActivated: root.focusTabNumber(7) }
      Shortcut { sequence: "Alt+8"; enabled: root.shortcutsEnabled; onActivated: root.focusTabNumber(8) }
      Shortcut { sequence: "Alt+9"; enabled: root.shortcutsEnabled; onActivated: root.focusTabNumber(9) }
      Shortcut { sequence: "Alt+0"; enabled: root.shortcutsEnabled; onActivated: root.focusTabNumber(10) }
      Shortcut {
        sequence: "Ctrl+,"
        enabled: root.window?.visible === true
          && !root.externalPickerOpen && !root.menuOpen && !root.contextMenuOpen
          && !root.tabMenuOpen && !root.sidebarMenuOpen
          && (root.activeDialog === "" || root.settingsOpen)
        onActivated: {
          if (root.settingsOpen) root.closeSettings()
          else if (root.activeDialog === "") root.openSettings()
        }
      }
      Shortcut {
        sequence: "Ctrl+W"
        enabled: root.shortcutsEnabled && root.hasDoc
        onActivated: root._closeTab(Number(vbDocumentViewer.activeTabId) || 0)
      }
      Shortcut {
        sequence: "Ctrl+D"
        enabled: root.shortcutsEnabled && root.hasDoc
        onActivated: root.setTwoPageView(!root.twoPageView)
      }
      Shortcut {
        sequence: "Ctrl+I"
        enabled: root.window?.visible === true && root.hasDoc
          && !root.externalPickerOpen && !root.settingsOpen && !root.menuOpen
          && !root.contextMenuOpen && !root.tabMenuOpen && !root.sidebarMenuOpen
          && (root.activeDialog === "" || root.activeDialog === "properties")
        onActivated: {
          if (root.activeDialog === "properties") root.cancelDialog()
          else if (root.activeDialog === "") root.openPropertiesDialog()
        }
      }
      Shortcut {
        sequences: ["Ctrl+?", "Ctrl+Shift+/", "Ctrl+/"]
        enabled: root.window?.visible === true && !root.externalPickerOpen
          && !root.settingsOpen && !root.menuOpen && !root.contextMenuOpen
          && !root.tabMenuOpen && !root.sidebarMenuOpen
          && (root.activeDialog === "" || root.activeDialog === "shortcuts")
        onActivated: {
          if (root.activeDialog === "shortcuts") root.cancelDialog()
          else if (root.activeDialog === "") root.activeDialog = "shortcuts"
        }
      }

      Rectangle {
        anchors.fill: parent
        color: Ui.solid("background_0")
      }

      DropArea {
        id: fileDrop
        anchors.fill: parent
        z: 900
        onEntered: root._dropHover = true
        onExited: root._dropHover = false
        onDropped: drop => {
          root._dropHover = false
          if (!drop.hasUrls) return
          for (let i = 0; i < drop.urls.length; i++) {
            const path = FileUri.localAbsolutePath(String(drop.urls[i] ?? ""))
            if (path !== "") {
              drop.accept(Qt.CopyAction)
              root.requestOpenPath(path)
              return
            }
          }
        }
      }

      Rectangle {
        objectName: "documentViewerDropOverlay"
        anchors.fill: parent
        z: 899
        visible: root._dropHover
        color: Ui.tint("background_0", 0.72)
        border.width: 2
        border.color: Ui.tint("accent", 0.75)

        Column {
          anchors.centerIn: parent
          spacing: 8

          Icon {
            anchors.horizontalCenter: parent.horizontalCenter
            name: "file"
            size: 34
            colorKey: "accent"
          }
          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            text: "Release to open"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontL
            font.bold: true
          }
        }
      }

      DocumentViewerViewport {
        id: viewportFrame
        objectName: "documentViewerViewport"

        win: root
        anchors.left: root.hasDoc ? sidebarHost.right : content.left
        anchors.right: content.right
        // With auto-hide tabs the tab bar is an overlay: the viewport keeps a
        // constant height so showing/hiding tabs never resizes or reflows the
        // document (or shifts its scroll position).
        anchors.top: root.hasDoc && !root.hideTabsOnScroll
          ? tabBar.bottom : topBar.bottom
        anchors.bottom: root.hasDoc ? bottomBar.top : content.bottom
      }

      Rectangle {
        id: toolRail

        visible: root.hasDoc
        anchors.left: parent.left
        anchors.top: topBar.bottom
        anchors.bottom: bottomBar.top
        width: 46
        z: 30
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.mix("background_1", "foreground_1", 0.08)

        Flickable {
          anchors.fill: parent
          contentWidth: width
          contentHeight: railColumn.implicitHeight + 16
          clip: true
          boundsBehavior: Flickable.StopAtBounds

          Column {
            id: railColumn

            x: Math.round((toolRail.width - width) / 2)
            y: 8
            spacing: 2

            Repeater {
              model: root.tools
              delegate: IconButton {
                required property var modelData

                width: 36
                height: 34
                flat: true
                takesFocus: false
                iconSize: 17
                name: modelData.icon
                glyph: modelData.glyph
                colorKey: root.tool === modelData.id ? "accent" : "foreground_0"
                glyphColorKey: root.tool === modelData.id ? "accent" : "foreground_0"
                selected: root.tool === modelData.id
                tipText: modelData.tip
                tipSide: "right"
                // Signatures are PDF-only; keep the tool disabled for
                // view-only/non-PDF formats.
                enabled: modelData.id !== "signature" || root.editableDocument
                Accessible.name: modelData.label
                onClicked: root.setTool(modelData.id)
              }
            }
          }
        }
      }

      Item {
        id: sidebarHost

        objectName: "documentViewerSidebarHost"
        visible: root.hasDoc
        anchors.left: toolRail.right
        anchors.top: topBar.bottom
        anchors.bottom: bottomBar.top
        z: 25
        clip: true
        width: root.sidebarVisible ? root.sidebarWidth : 0

        Behavior on width {
          enabled: MotionPolicy.enabled && !root._sidebarResizing
          NumberAnimation {
            duration: Ui.normalMs
            easing.type: Easing.OutCubic
          }
        }

        Timer {
          id: sidebarHideTimer

          interval: Ui.normalMs
          repeat: false
        }

        Connections {
          target: root
          function onSidebarVisibleChanged() {
            if (root.sidebarVisible) sidebarHideTimer.stop()
            else if (root.hasDoc) sidebarHideTimer.restart()
          }
        }

        // The sidebar is built on demand and kept alive until the host width
        // close animation finishes; hiding does not keep an object around.
        Loader {
          id: sidebarLoader

          x: sidebarHost.width - root.sidebarWidth
          y: 0
          width: root.sidebarWidth
          height: sidebarHost.height
          active: root.hasDoc && (root.sidebarVisible || sidebarHideTimer.running)
          sourceComponent: sidebarComponent
        }

        Component {
          id: sidebarComponent

          DocumentViewerSidebar {
            win: root
            width: root.sidebarWidth
            height: sidebarHost.height
          }
        }

        Item {
          id: sidebarResizeHandle

          objectName: "documentViewerSidebarResizeHandle"
          visible: root.sidebarVisible
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: 7
          z: 4

          Rectangle {
            anchors.right: parent.right
            width: 1
            height: parent.height
            color: resizeMouse.pressed || resizeMouse.containsMouse
              ? Ui.tint("accent", 0.75) : Ui.tint("foreground_1", 0.12)
          }

          MouseArea {
            id: resizeMouse

            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.SplitHCursor
            preventStealing: true
            property real startGlobalX: 0
            property real startWidth: 0

            onPressed: mouse => {
              const gp = mapToItem(null, mouse.x, mouse.y)
              startGlobalX = gp.x
              startWidth = root.sidebarWidth
              root._sidebarResizing = true
            }
            onPositionChanged: mouse => {
              if (!pressed) return
              const gp = mapToItem(null, mouse.x, mouse.y)
              root.sidebarWidth = Utils.clamp(Math.round(startWidth + gp.x - startGlobalX),
                180, 520)
            }
            onReleased: {
              root._sidebarResizing = false
              root._persistPrefs()
            }
            onCanceled: {
              root._sidebarResizing = false
              root._persistPrefs()
            }
          }
        }
      }

      DocumentViewerTopBar {
        id: topBar

        win: root
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        z: 200
      }

      Rectangle {
        id: tabBar

        objectName: "documentViewerTabBar"
        visible: root.hasDoc
        enabled: !(root.hideTabsOnScroll && root._tabsHidden)
        anchors.left: sidebarHost.right
        anchors.right: content.right
        // Auto-hide slides the overlay behind the top bar instead of
        // animating its height, so the document layout stays untouched.
        y: topBar.height
          - (root.hideTabsOnScroll && root._tabsHidden ? height : 0)
        height: visible ? 32 : 0
        // Auto-hide follows scrolling, which stays animated even when
        // animations are disabled, so the slide always animates.
        Behavior on y {
          enabled: true
          NumberAnimation { duration: 120; easing.type: Easing.OutCubic }
        }
        Behavior on height {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: 120; easing.type: Easing.OutCubic }
        }
        z: 180
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.mix("background_1", "foreground_1", 0.08)
        clip: true

        readonly property real plusWidth: 36
        readonly property real tabWidth: {
          const n = root._isList(root.tabList) ? root.tabList.length : 0
          return n > 0 ? Math.max(1, (width - plusWidth) / n) : 0
        }

        Repeater {
          model: root.tabList

          delegate: Rectangle {
            id: tabChip

            required property var modelData
            required property int index
            readonly property bool current: modelData.active === true
            readonly property bool dirty: modelData.dirty === true
            readonly property bool pinned: root._tabPinned(String(modelData.path ?? ""))

            objectName: "documentViewerTabItem"
            x: index * tabBar.tabWidth
            y: 0
            width: tabBar.tabWidth
            height: tabBar.height
            color: tabChip.current ? Ui.tint("accent", 0.13)
              : (tabMouse.containsMouse ? Ui.tint("foreground_1", 0.05) : "transparent")

            Rectangle {
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              width: 1
              height: Math.max(1, parent.height - 12)
              color: Ui.tint("foreground_1", 0.12)
            }

            Rectangle {
              visible: tabChip.current
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.bottom: parent.bottom
              height: 2
              color: Ui.solid("accent")
            }

            Icon {
              objectName: "documentViewerTabBookmark"
              anchors.left: parent.left
              anchors.leftMargin: 7
              anchors.verticalCenter: parent.verticalCenter
              name: "book"
              size: 12
              colorKey: tabChip.current ? "accent" : "foreground_1"
              opacity: tabChip.current ? 1 : 0.62
            }

            Rectangle {
              objectName: "documentViewerTabDirty"
              visible: tabChip.dirty
              anchors.left: parent.left
              anchors.leftMargin: 23
              anchors.verticalCenter: parent.verticalCenter
              width: 7
              height: 7
              radius: 3.5
              color: Ui.solid("accent")
            }

            Text {
              objectName: "documentViewerTabLabel"
              anchors.left: parent.left
              anchors.leftMargin: tabChip.dirty ? 37 : 25
              anchors.right: parent.right
              anchors.rightMargin: tabChip.pinned ? 42 : 28
              anchors.verticalCenter: parent.verticalCenter
              text: String(tabChip.modelData.title ?? "Untitled")
              color: tabChip.current ? Ui.solid("foreground_0")
                : Ui.tint("foreground_1", 0.66)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              font.bold: tabChip.current
              elide: Text.ElideMiddle
            }

            Icon {
              objectName: "documentViewerTabPin"
              visible: tabChip.pinned
              anchors.right: parent.right
              anchors.rightMargin: 27
              anchors.verticalCenter: parent.verticalCenter
              name: "pin"
              size: 10
              colorKey: "#f1ac4b"
            }

            MouseArea {
              id: tabMouse
              anchors.fill: parent
              hoverEnabled: true
              acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton
              onClicked: function(mouse) {
                if (mouse.button === Qt.RightButton) {
                  const gp = mapToItem(content, mouse.x, mouse.y)
                  root._openTabContextMenu(Number(tabChip.modelData.id) || 0, gp.x, gp.y)
                } else if (mouse.button === Qt.MiddleButton) {
                  root._closeTab(Number(tabChip.modelData.id) || 0)
                } else {
                  root._activateTab(Number(tabChip.modelData.id) || 0)
                }
              }
            }

            IconButton {
              objectName: "documentViewerTabClose"
              anchors.right: parent.right
              anchors.rightMargin: 4
              anchors.verticalCenter: parent.verticalCenter
              name: "xmark"
              hoverColorKey: "red"
              animationsEnabled: MotionPolicy.enabled
              slotSize: 20
              iconSize: 11
              flat: true
              takesFocus: false
              onClicked: root._closeTab(Number(tabChip.modelData.id) || 0)
            }
          }
        }

        IconButton {
          objectName: "documentViewerNewTab"
          anchors.right: parent.right
          anchors.rightMargin: 4
          anchors.verticalCenter: parent.verticalCenter
          name: "plus"
          tipText: "Open document"
          tipSide: "bottom"
          slotSize: 26
          iconSize: 14
          flat: true
          takesFocus: false
          onClicked: root.requestOpenPicker()
        }
      }

      DocumentViewerBottomBar {
        id: bottomBar

        win: root
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        z: 200
        visible: root.hasDoc
      }

      // Faint chrome shadows cast over the document view.
      Rectangle {
        objectName: "documentViewerSidebarShadow"
        visible: root.hasDoc && root.sidebarVisible
        anchors.left: sidebarHost.right
        anchors.top: sidebarHost.top
        anchors.bottom: sidebarHost.bottom
        width: 14
        z: 26
        gradient: Gradient {
          orientation: Gradient.Horizontal
          GradientStop { position: 0.0; color: Qt.rgba(0, 0, 0, 0.14) }
          GradientStop { position: 1.0; color: Qt.rgba(0, 0, 0, 0.0) }
        }
      }
      Rectangle {
        objectName: "documentViewerTabBarShadow"
        visible: root.hasDoc && tabBar.height > 0
        opacity: root.hideTabsOnScroll && root._tabsHidden ? 0 : 1
        Behavior on opacity {
          enabled: true
          NumberAnimation { duration: 120; easing.type: Easing.OutCubic }
        }
        anchors.left: tabBar.left
        anchors.right: tabBar.right
        anchors.top: tabBar.bottom
        height: 10
        z: 179
        gradient: Gradient {
          GradientStop { position: 0.0; color: Qt.rgba(0, 0, 0, 0.12) }
          GradientStop { position: 1.0; color: Qt.rgba(0, 0, 0, 0.0) }
        }
      }
      Rectangle {
        objectName: "documentViewerStatusBarShadow"
        visible: root.hasDoc
        anchors.left: sidebarHost.right
        anchors.right: content.right
        anchors.bottom: bottomBar.top
        height: 10
        z: 199
        gradient: Gradient {
          GradientStop { position: 0.0; color: Qt.rgba(0, 0, 0, 0.0) }
          GradientStop { position: 1.0; color: Qt.rgba(0, 0, 0, 0.14) }
        }
      }

      // ---- application menu ------------------------------------------------
      Rectangle {
        anchors.fill: parent
        visible: root.menuOpen
        z: 250
        color: "transparent"

        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.AllButtons
          onWheel: wheel => wheel.accepted = true
          onClicked: root.menuOpen = false
        }
      }

      ContextMenu {
        id: appMenu

        objectName: "documentViewerMenu"
        autoClose: false
        open: root.menuOpen
        entries: root.menuEntries
        placement: "point"
        point: Qt.point(content.width - 8, topBar.height + 4)
        boundWidth: content.width
        boundHeight: content.height
        edge: 8
        z: 440
        onActivated: entry => {
          root.menuOpen = false
          if (entry !== null && entry !== undefined && entry.payload !== null
              && entry.payload !== undefined
              && String(entry.payload.act ?? "") === "openRecent") {
            root._runContextAction(entry)
          } else {
            root.runMenu(entry.id)
          }
        }
      }

      // Clicking empty space dismisses a page context menu. Right-click is
      // left free so another annotation can open its own menu in one click.
      Item {
        anchors.fill: parent
        visible: root.contextMenuOpen || root.tabMenuOpen || root.sidebarMenuOpen
        z: 435

        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.LeftButton | Qt.MiddleButton
          onWheel: wheel => wheel.accepted = true
          onClicked: {
            if (root.contextMenuOpen) {
              root.closeContextMenus()
              const sa = root.selectedAnnot
              root.selectedAnnot = null
              if (sa !== null && sa !== undefined)
                root.bumpPageOverlay(Number(sa.page))
            } else {
              root.closeContextMenus()
            }
          }
        }
      }

      ContextMenu {
        id: pageMenu

        objectName: "documentViewerPageContextMenu"
        entries: root.contextMenuEntries
        placement: "point"
        point: root.contextMenuPoint
        boundWidth: content.width
        boundHeight: content.height
        edge: 8
        z: 445
        onActivated: entry => root._runContextAction(entry)
        onClosed: if (root.contextMenuOpen) root.contextMenuOpen = false
      }

      ContextMenu {
        id: tabMenu

        objectName: "documentViewerTabContextMenu"
        entries: root.tabMenuEntries
        placement: "point"
        point: root.tabMenuPoint
        boundWidth: content.width
        boundHeight: content.height
        edge: 8
        z: 446
        onActivated: entry => root._runContextAction(entry)
        onClosed: if (root.tabMenuOpen) root.tabMenuOpen = false
      }

      ContextMenu {
        id: sidebarMenu

        objectName: "documentViewerSidebarPageContextMenu"
        entries: root.sidebarMenuEntries
        placement: "point"
        point: root.sidebarMenuPoint
        boundWidth: content.width
        boundHeight: content.height
        edge: 8
        z: 447
        onActivated: entry => root._runContextAction(entry)
        onClosed: if (root.sidebarMenuOpen) root.sidebarMenuOpen = false
      }

      Card {
        id: noteTip

        objectName: "documentViewerNoteTooltip"
        visible: root.hoverNote !== null && root.hoverNote !== undefined
        captureInput: false
        z: 430
        width: Math.min(280, Math.max(120, content.width - 24))
        height: noteTipLabel.implicitHeight + 2 * Ui.outerPad
        x: Utils.clamp(Number(root.hoverNote?.x ?? 0) - width / 2, 8,
          Math.max(8, content.width - width - 8))
        y: Utils.clamp(Number(root.hoverNote?.y ?? 0) + 14,
          topBar.height + (root.hasDoc ? tabBar.height : 0) + 8,
          Math.max(topBar.height + (root.hasDoc ? tabBar.height : 0) + 8,
            content.height - height - 8))

        Text {
          id: noteTipLabel
          anchors.left: parent.contentArea.left
          anchors.right: parent.contentArea.right
          anchors.top: parent.contentArea.top
          text: String(root.hoverNote?.text ?? "")
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          wrapMode: Text.WordWrap
        }
      }

      Card {
        id: linkTip

        objectName: "documentViewerLinkTooltip"
        visible: root.hoverLinkTip !== null && root.hoverLinkTip !== undefined
        captureInput: false
        z: 430
        width: Math.min(360, Math.max(120, content.width - 24))
        height: linkTipLabel.implicitHeight + 2 * Ui.outerPad
        x: Utils.clamp(Number(root.hoverLinkTip?.x ?? 0) - width / 2, 8,
          Math.max(8, content.width - width - 8))
        y: {
          const minY = topBar.height + (root.hasDoc ? tabBar.height : 0) + 8
          const cy = Number(root.hoverLinkTip?.y ?? 0)
          const above = cy - height - 10
          if (above >= minY) return above
          return Utils.clamp(cy + 16, minY, Math.max(minY, content.height - height - 8))
        }

        Text {
          id: linkTipLabel
          anchors.left: parent.contentArea.left
          anchors.right: parent.contentArea.right
          anchors.top: parent.contentArea.top
          text: String(root.hoverLinkTip?.text ?? "")
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          wrapMode: Text.WrapAnywhere
          textFormat: Text.PlainText
        }
      }

      // ---- modal dialogs ---------------------------------------------------
      DocumentViewerDialogs {
        id: dialogs

        win: root
        anchors.fill: parent
        z: 500
      }

      // ---- external picker shield -----------------------------------------
      Rectangle {
        anchors.fill: parent
        visible: root.externalPickerOpen
        z: 700
        color: Ui.tint("background_0", 0.45)

        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.AllButtons
          onWheel: wheel => wheel.accepted = true
        }
      }

      // ---- toast -----------------------------------------------------------
      Card {
        id: toastCard

        objectName: "documentViewerToast"
        property bool _booted: false
        property real progress: root.toastActive && _booted ? 1 : 0
        Component.onCompleted: Qt.callLater(function() { toastCard._booted = true })
        visible: root.toastActive || progress > 0.001
        opacity: progress
        z: 480
        captureInput: false
        x: Math.round(content.width - width - 14)
        y: content.height - (root.hasDoc ? bottomBar.height : 0) - height - 8
        width: Math.min(content.width - 32, toastLabel.implicitWidth + 2 * Ui.outerPad)
        height: toastLabel.implicitHeight + 2 * Ui.outerPad

        Behavior on progress {
          enabled: MotionPolicy.enabled
          Glide {}
        }
        transform: Translate { y: 12 * (1 - toastCard.progress) }

        Text {
          id: toastLabel

          anchors.centerIn: parent.contentArea
          text: root.toastText
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          elide: Text.ElideRight
          width: Math.min(implicitWidth, content.width - 64)
        }
      }
    }
  }

  // --- small helpers ---------------------------------------------------------

  function _isList(v) {
    return Utils.isList(v)
  }

  function _list(v) {
    return Utils.list(v)
  }

  function _deepList(v) {
    return Utils.deepList(v)
  }

  function _normalizeSizes(v) {
    const src = root._list(v)
    const out = []
    for (let i = 0; i < src.length; i++) {
      const s = src[i]
      out.push({ width: Number(s?.width) || 595, height: Number(s?.height) || 842 })
    }
    return out
  }

  function _normalizeMatches(v) {
    const src = root._list(v)
    const out = []
    for (let i = 0; i < src.length; i++) {
      const m = src[i]
      if (m === null || m === undefined) continue
      out.push({
        page: Number(m.page) || 0,
        quads: Utils.list(m.quads),
        rects: Utils.list(m.rects)
      })
    }
    return out
  }

  function _screenFor(info) {
    if (info === null || info === undefined) return null
    const list = Qt.application.screens
    if (list === null || list === undefined) return null
    for (let i = 0; i < list.length; i++) {
      if (String(list[i].name) === String(info.name)) return list[i]
    }
    return null
  }

  function _fileName(path) {
    return Utils.fileName(path)
  }

  function _pageSizeLabel(page) {
    return Utils.formatPageSize(root.pageSizes[page])
  }

  function _annotTypeLabel(type, shape) {
    const shapeName = String(shape ?? "")
    if (shapeName !== "") return Shapes.labelFor(shapeName).toLowerCase()
    const t = String(type ?? "annotation")
    if (t === "note") return "note"
    if (t === "freetext") return "text box"
    if (t === "highlight") return "highlight"
    if (t === "underline") return "underline"
    if (t === "strikeout") return "strikeout"
    if (t === "squiggly") return "squiggly underline"
    if (t === "ink") return "ink drawing"
    if (t === "line") return "line"
    if (t === "square") return "rectangle"
    if (t === "circle") return "ellipse"
    if (t === "stamp") return "stamp"
    if (t === "redact") return "redaction mark"
    return t
  }

  function _widgetTypeLabel(type) {
    const t = String(type ?? "")
    if (t === "text") return "Text field"
    if (t === "checkbox") return "Check box"
    if (t === "radio") return "Radio button"
    if (t === "combo") return "Drop-down list"
    if (t === "list") return "List box"
    if (t === "signature") return "Signature field"
    if (t === "button") return "Push button"
    return t !== "" ? t : "Field"
  }

  function notify(message) {
    if (String(message ?? "") === "") return
    root.toastText = String(message)
    root.toastActive = true
    root.toastTimer.restart()
  }

  function notifyError(title, message) {
    root.dialogData = { title: String(title ?? "Something went wrong"),
      message: String(message ?? "") }
    root.activeDialog = "error"
  }

  function cancelDialog() {
    if (root.activeDialog === "unsaved") root.pendingIntent = null
    root.activeDialog = ""
    root.dialogData = {}
    root.passwordDraft = ""
    root.dlgText = ""
    root.metaDraft = {}
    root.pendingSignatureWidget = null
    root._sigPlace = null
    root.dlgSigKind = "typed"
    root.dlgStrokes = []
    root.dlgSavedIndex = -1
    root.sigRev++
    root.hoverNote = null
    Qt.callLater(function() {
      if (content !== null && content !== undefined)
        content.forceActiveFocus()
    })
  }

  // --- preferences -----------------------------------------------------------

  function _osUsername() {
    const keys = ["USER", "LOGNAME", "USERNAME"]
    for (let i = 0; i < keys.length; i++) {
      const v = VbHost.env(keys[i])
      if (v !== null && v !== undefined && String(v).trim() !== "")
        return String(v).trim()
    }
    const home = String(Paths.home ?? "")
    const cut = home.lastIndexOf("/")
    return cut >= 0 && cut + 1 < home.length ? home.substring(cut + 1) : ""
  }

  function _loadPrefs() {
    if (root._prefsLoaded) return
    root._prefsLoaded = true
    const s = ShellState.section("documentViewer")
    if (s === null || typeof s !== "object") {
      root.defaultNoteAuthor = root._osUsername()
      root._persistPrefs()
      return
    }
    if (typeof s.invert === "boolean") root.invertMode = s.invert
    if (typeof s.copyOnSelect === "boolean") root.copyOnSelect = s.copyOnSelect
    if (typeof s.ocrLanguage === "string") root.ocrLanguage = s.ocrLanguage
    if (s.defaultFit === "page" || s.defaultFit === "width") root.defaultFit = s.defaultFit
    if (typeof s.twoPageView === "boolean") root.twoPageView = s.twoPageView
    if (typeof s.hideTabsOnScroll === "boolean") root.hideTabsOnScroll = s.hideTabsOnScroll
    if (typeof s.restoreLastDocument === "boolean") root.restoreLastDocument = s.restoreLastDocument
    if (typeof s.rememberLastPage === "boolean") root.rememberLastPage = s.rememberLastPage
    const savedPages = s.lastPages
    if (savedPages !== null && savedPages !== undefined && typeof savedPages === "object") {
      const pages = {}
      for (const key in savedPages) {
        const p = Number(savedPages[key])
        if (String(key) !== "" && isFinite(p) && p >= 0)
          pages[String(key)] = Math.floor(p)
      }
      root.lastPages = pages
    }
    let authorPrefilled = false
    if (typeof s.defaultNoteAuthor === "string") {
      root.defaultNoteAuthor = s.defaultNoteAuthor
    } else {
      root.defaultNoteAuthor = root._osUsername()
      authorPrefilled = true
    }
    if (typeof s.sidebarVisible === "boolean") root.sidebarVisible = s.sidebarVisible
    if (typeof s.sidebarWidth === "number" && s.sidebarWidth > 0)
      root.sidebarWidth = Utils.clamp(Math.round(s.sidebarWidth), 180, 520)
    if (typeof s.markupColor === "string" && s.markupColor !== "") root.markupColor = s.markupColor
    if (typeof s.drawingColor === "string" && s.drawingColor !== "") root.drawingColor = s.drawingColor
    if (typeof s.shapeType === "string" && s.shapeType !== "") root.shapeType = s.shapeType
    if (typeof s.inkWidth === "number" && s.inkWidth > 0) root.inkWidth = s.inkWidth
    if (typeof s.signatureText === "string") root.signatureText = s.signatureText
    if (typeof s.signatureStyle === "string" && s.signatureStyle !== "") root.signatureStyle = s.signatureStyle
    if (typeof s.signatureColor === "string" && s.signatureColor !== "") root.signatureColor = s.signatureColor
    if (typeof s.signatureKind === "string")
      root.signatureKind = s.signatureKind === "drawn" ? "drawn"
        : (s.signatureKind === "key" ? "key" : "typed")
    if (typeof s.signatureCertPath === "string") root.signatureCertPath = s.signatureCertPath
    if (typeof s.signatureKeyPath === "string") root.signatureKeyPath = s.signatureKeyPath
    if (typeof s.signatureKeyReason === "string") root.signatureKeyReason = s.signatureKeyReason
    if (typeof s.signatureKeyLocation === "string") root.signatureKeyLocation = s.signatureKeyLocation
    if (root.signatureKind === "key" && root.signatureCertPath !== "")
      Qt.callLater(root._validateStoredSigningKey)
    if (typeof s.signatureAspect === "number" && s.signatureAspect > 0.2)
      root.signatureAspect = s.signatureAspect
    const savedStrokes = root._deepList(s.signatureStrokes)
    if (root._hasStroke(savedStrokes)) root.signatureStrokes = savedStrokes
    const libSrc = root._list(s.signatureLibrary)
    const lib = []
    for (let i = 0; i < libSrc.length; i++) {
      const it = libSrc[i]
      if (it === null || it === undefined || typeof it !== "object") continue
      const kind = String(it.kind ?? "typed") === "drawn" ? "drawn" : "typed"
      const item = {
        kind: kind,
        text: String(it.text ?? ""),
        style: String(it.style ?? "script"),
        color: String(it.color ?? "#1d1d1d"),
        strokes: kind === "drawn" ? root._deepList(it.strokes) : [],
        aspect: Number(it.aspect) > 0 ? Number(it.aspect) : 3.0
      }
      if (kind === "drawn" ? root._hasStroke(item.strokes) : item.text.trim() !== "")
        lib.push(item)
    }
    if (lib.length > 0) root.signatureLibrary = lib
    const recentSrc = root._list(s.recentFiles)
    const recent = []
    for (let i = 0; i < recentSrc.length && recent.length < 8; i++) {
      const p = String(recentSrc[i] ?? "")
      if (p !== "" && recent.indexOf(p) < 0) recent.push(p)
    }
    if (recent.length > 0) root.recentFiles = recent
    const pinsSrc = root._list(s.pinnedFiles)
    const pins = []
    for (let i = 0; i < pinsSrc.length; i++) {
      const p = String(pinsSrc[i] ?? "")
      if (p !== "" && pins.indexOf(p) < 0) pins.push(p)
    }
    if (pins.length > 0) root.pinnedFiles = pins
    if (authorPrefilled) root._persistPrefs()
  }

  function _recordRecent(path) {
    const target = String(path ?? "")
    if (target === "") return
    const next = [target]
    const cur = root._list(root.recentFiles)
    for (let i = 0; i < cur.length; i++) {
      const p = String(cur[i] ?? "")
      if (p !== "" && p !== target && next.indexOf(p) < 0) next.push(p)
      if (next.length >= 8) break
    }
    root.recentFiles = next
    root._persistPrefs()
  }

  function _persistPrefs() {
    ShellState.updateSection("documentViewer", {
      invert: root.invertMode,
      sidebarVisible: root.sidebarVisible,
      copyOnSelect: root.copyOnSelect,
      ocrLanguage: root.ocrLanguage,
      defaultFit: root.defaultFit,
      twoPageView: root.twoPageView,
      hideTabsOnScroll: root.hideTabsOnScroll,
      restoreLastDocument: root.restoreLastDocument,
      rememberLastPage: root.rememberLastPage,
      lastPages: root.lastPages,
      pinnedFiles: root.pinnedFiles,
      defaultNoteAuthor: root.defaultNoteAuthor,
      sidebarWidth: root.sidebarWidth,
      markupColor: root.markupColor,
      drawingColor: root.drawingColor,
      shapeType: root.shapeType,
      inkWidth: root.inkWidth,
      signatureText: root.signatureText,
      signatureStyle: root.signatureStyle,
      signatureColor: root.signatureColor,
      signatureKind: root.signatureKind,
      signatureStrokes: root.signatureStrokes,
      signatureAspect: root.signatureAspect,
      signatureLibrary: root.signatureLibrary,
      signatureCertPath: root.signatureCertPath,
      signatureKeyPath: root.signatureKeyPath,
      signatureKeyReason: root.signatureKeyReason,
      signatureKeyLocation: root.signatureKeyLocation,
      recentFiles: root.recentFiles
    })
  }

  function _validateStoredSigningKey() {
    if (!root.signingSupported || String(root.signatureCertPath).trim() === "") {
      root.signatureKeyValid = false
      root.signatureKeySubject = ""
      return false
    }
    const res = vbDocumentViewer.validateSigningKey(String(root.signatureCertPath),
      String(root.signatureKeyPath), String(root.signatureKeyPassword))
    if (res?.ok === true) {
      root.signatureKeySubject = String(res.subject ?? "")
      root.signatureKeyValid = true
      return true
    }
    root.signatureKeySubject = ""
    root.signatureKeyValid = false
    return false
  }

  function _hasStroke(value) {
    const strokes = root._deepList(value)
    for (let i = 0; i < strokes.length; i++) {
      const pts = root._list(strokes[i])
      if (pts.length >= 2) return true
    }
    return false
  }

  function _signatureFingerprint(item) {
    return JSON.stringify({
      kind: String(item.kind ?? ""),
      text: String(item.text ?? ""),
      style: String(item.style ?? ""),
      color: String(item.color ?? ""),
      aspect: Number(item.aspect) || 0,
      strokes: root._deepList(item.strokes)
    })
  }

  function setMarkupColor(color) {
    root.markupColor = String(color)
    root._persistPrefs()
  }

  function setDrawingColor(color) {
    root.drawingColor = String(color)
    root._persistPrefs()
  }

  function setShapeType(shape) {
    root.shapeType = String(shape ?? "rectangle")
    root._persistPrefs()
  }

  function setTextColor(color) {
    root.textColor = String(color)
    root._persistPrefs()
  }

  function setNoteColor(color) {
    root.noteColor = String(color)
    root._persistPrefs()
  }

  function setInkWidth(width) {
    root.inkWidth = Number(width) || 2.5
    root._persistPrefs()
  }

  function toggleInvert() {
    root.invertMode = !root.invertMode
  }

  function setCopyOnSelect(on) {
    root.copyOnSelect = on === true
    root._persistPrefs()
  }

  function setOcrLanguage(code) {
    root.ocrLanguage = String(code ?? "")
    root._persistPrefs()
  }

  function setDefaultFit(fit) {
    root.defaultFit = String(fit) === "page" ? "page" : "width"
    if (root.hasDoc)
      root.setFitMode(root.defaultFit === "page" ? "fitPage" : "fitWidth")
    root._persistPrefs()
  }

  function setTwoPageView(on) {
    const next = on === true
    if (root.twoPageView === next) return
    if (root._layoutTransition !== null)
      root._finishLayoutTransition(false)

    const hasDoc = root.hasDoc && root.pageCount > 0
    const oldZoom = root.zoom
    const oldTops = root.pageTops
    const oldLefts = root.pageLefts
    const oldVisible = root._list(root.visiblePageIndices).slice()
    const oldContentX = viewportFrame.contentX
    const oldContentY = viewportFrame.contentY
    const oldContentWidth = viewportFrame.contentWidth
    const oldContentHeight = viewportFrame.contentHeight

    let anchor = null
    if (hasDoc) {
      const tops = root._list(oldTops)
      const dims = root._pageDisplaySize(root.currentPage)
      const top = Number(tops[root.currentPage] ?? 0)
      const frac = (oldContentY + viewportFrame.viewHeight / 2 - top - 12)
        / Math.max(1, dims.h)
      anchor = { page: root.currentPage, frac: frac }
    }

    const animate = MotionPolicy.enabled && hasDoc
    const transition = animate ? {
      fromZoom: oldZoom,
      fromTops: oldTops,
      fromLefts: oldLefts,
      fromContentX: oldContentX,
      fromContentY: oldContentY,
      toContentX: oldContentX,
      toContentY: oldContentY,
      toContentWidth: oldContentWidth,
      toContentHeight: oldContentHeight,
      pages: oldVisible
    } : null
    if (transition !== null) {
      root._layoutTransition = transition
      root._layoutTransitionProgress = 0
      root._layoutTransitionElapsed = 0
    } else {
      root._layoutTransition = null
      root._layoutTransitionProgress = 1
      root._layoutTransitionRunning = false
    }

    root.twoPageView = next
    root.layoutTimer.stop()
    root._persistPrefs()
    if (!hasDoc) {
      root._cancelLayoutTransition()
      return
    }

    root._computeMaxDims()
    root._recomputeLayout(false)

    const newContentWidth = viewportFrame.contentWidth
    const newContentHeight = viewportFrame.contentHeight
    const maxY = Math.max(0, newContentHeight - viewportFrame.viewHeight)
    const maxX = Math.max(0, newContentWidth - viewportFrame.viewWidth)
    let targetY = Utils.clamp(oldContentY, 0, maxY)
    let targetX = Utils.clamp(oldContentX, 0, maxX)
    if (anchor !== null) {
      const tops = root._list(root.pageTops)
      const dims = root._pageDisplaySize(anchor.page)
      const top = Number(tops[anchor.page] ?? 0)
      targetY = Utils.clamp(
        top + 12 + anchor.frac * dims.h - viewportFrame.viewHeight / 2, 0, maxY)
    }

    if (transition !== null) {
      transition.toContentX = targetX
      transition.toContentY = targetY
      transition.toContentWidth = newContentWidth
      transition.toContentHeight = newContentHeight
      const targetVisible = root._visiblePagesAt(targetY)
      if (targetVisible !== null) {
        const pages = oldVisible.slice()
        for (let i = 0; i < targetVisible.length; i++) {
          const p = Number(targetVisible[i])
          if (pages.indexOf(p) < 0) pages.push(p)
        }
        pages.sort(function(a, b) { return a - b })
        transition.pages = pages
      }
      // Keep the old scroll position valid while the viewport pans to the
      // target; the final extents are restored when the animation settles.
      viewportFrame.contentWidth = Math.max(oldContentWidth, newContentWidth)
      viewportFrame.contentHeight = Math.max(oldContentHeight, newContentHeight)
      viewportFrame.contentX = oldContentX
      viewportFrame.contentY = oldContentY
      root._layoutTransitionRunning = true
    } else {
      viewportFrame.contentX = targetX
      viewportFrame.contentY = targetY
      root._layoutTransitionRunning = false
    }

    root.layoutRev++
    root.overlayRev++
    root._updateVisiblePages()
    root._scheduleSessionSave()
  }

  function setHideTabsOnScroll(on) {
    root.hideTabsOnScroll = on === true
    if (!root.hideTabsOnScroll) root._tabsHidden = false
    root._persistPrefs()
  }

  function setRestoreLastDocument(on) {
    root.restoreLastDocument = on === true
    root._persistPrefs()
  }

  function setRememberLastPage(on) {
    root.rememberLastPage = on === true
    if (root.rememberLastPage) root._rememberLastPage()
    root._persistPrefs()
  }

  function setDefaultNoteAuthor(name) {
    root.defaultNoteAuthor = String(name ?? "")
    root._persistPrefs()
  }

  function setSidebarVisible(on) {
    const next = on === true
    if (root.sidebarVisible === next) return
    root.toggleSidebar()
  }

  function focusTabNumber(n) {
    const tabs = root._list(root.tabList)
    const i = Number(n) - 1
    if (i < 0 || i >= tabs.length) return
    const id = Number(tabs[i].id) || 0
    if (id > 0) root._activateTab(id)
  }

  onInvertModeChanged: {
    if (root._applyingState) return
    if (root.hasDoc) {
      root.layoutRev++
      root.overlayRev++
    }
    root._persistPrefs()
  }

  onZoomChanged: {
    if (root._applyingState) return
    root._scheduleLayout(true)
  }

  onViewRotationChanged: {
    if (!root.hasDoc || root._applyingState) return
    root._computeMaxDims()
    root.selection = null
    root.selectedAnnot = null
    root.overlayRev++
    root._scheduleLayout(true)
    root.layoutRev++
    root._scheduleSessionSave()
  }

  onCurrentPageChanged: {
    if (!root.hasDoc || root._applyingState) return
    root._rememberLastPage()
  }

  // --- document lifecycle ----------------------------------------------------

  function _computeMaxDims() {
    let mw = 0
    let mh = 0
    for (let i = 0; i < root.pageCount; i++) {
      const ps = root.pageSizes[i] || { width: 595, height: 842 }
      const d = Geo.rotatedDims(Number(ps.width) || 595, Number(ps.height) || 842,
        root.viewRotation)
      if (d[0] > mw) mw = d[0]
      if (d[1] > mh) mh = d[1]
    }
    root.maxPageW = mw > 0 ? mw : 612
    root.maxPageH = mh > 0 ? mh : 792
  }

  function acceptPendingRequest() {
    const first = !root._presented
    root._presented = true
    if (!first) return
    const request = root.controller !== null && root.controller !== undefined
      ? root.controller.takeRequest() : null
    if (request !== null && request !== undefined && request.kind === "open")
      root._doOpen(String(request.path ?? ""), "", null)
    else if (request !== null && request !== undefined && request.kind === "new")
      root._doNew()
    else {
      // Preferences arrive asynchronously from ShellState. Startup restore
      // needs restoreLastDocument and pinnedFiles, so wait for them instead of
      // reading the defaults and showing the home page.
      root._startupRestorePending = true
      root._maybeRunStartupRestore()
    }
  }

  function _maybeRunStartupRestore() {
    if (!root._startupRestorePending || !root._prefsLoaded) return
    root._startupRestorePending = false
    if (!root._openStartupPinned())
      root.restoreStartupSession()
  }

  function _openStartupPinned() {
    const pins = root._list(root.pinnedFiles)
    for (let i = 0; i < pins.length; i++) {
      const p = String(pins[i] ?? "")
      if (p === "" || vbDocumentViewer.fileExists(p) !== true) continue
      if (root._doOpen(p, "", null)) return true
      if (root.activeDialog === "password") return true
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
        const opened = root._doOpen(original, "", view)
        root.notifyError("Could not recover unsaved changes",
          String(res.error) + " The saved file was opened without them.")
        return opened
      }
      root.notifyError("Could not recover session", String(res.error))
      return false
    }
    if (res.exists !== true) return false
    if (root.restoreLastDocument !== true && res.restored !== true
        && res.clean !== false) return false
    if (res.restored === true) {
      const info = vbDocumentViewer.documentInfo()
      if (info && info.ok === true) {
        const tabId = Number(res.tabId) || Number(vbDocumentViewer.activeTabId) || 0
        if (view !== null && tabId > 0) {
          const next = Object.assign({}, root._tabViews)
          next[tabId] = view
          root._tabViews = next
        }
        root._applyOpenedState(info, view)
        root.notify("Recovered unsaved changes")
        return true
      }
      return false
    }
    if (res.clean === false) {
      const original = String(res.path ?? "")
      if (original !== "") {
        const opened = root._doOpen(original, "", view)
        root.notifyError("Could not recover unsaved changes",
          "The recovery snapshot could not be restored. The saved file was opened without unsaved changes.")
        return opened
      }
      root.notifyError("Could not recover session", "The recovery snapshot could not be restored.")
      return false
    }
    if (String(res.path ?? "") !== "")
      return root._doOpen(String(res.path), "", view)
    return false
  }

  function requestOpenPath(path) {
    const target = String(path ?? "")
    if (target === "") return false
    return root._doOpen(target, "", null)
  }

  function _rememberTabView(id) {
    const tabId = Number(id) || 0
    if (tabId <= 0 || !root.hasDoc) return
    const next = Object.assign({}, root._tabViews)
    const view = root._sessionView()
    view.render = {
      zoom: root.zoom,
      rotation: root.viewRotation,
      invert: root.invertMode,
      pageKeys: root.pageKeys,
      readyKeys: root.readyKeys,
      pageOverlays: root.pageOverlays,
      thumbKeys: root.thumbKeys,
      thumbReady: root.thumbReady
    }
    next[tabId] = view
    root._tabViews = next
    const edited = Object.assign({}, root._tabEdited)
    edited[tabId] = Object.assign({}, root.editedPages)
    root._tabEdited = edited
  }

  function _saveCurrentTabView() {
    root._rememberTabView(Number(vbDocumentViewer.activeTabId) || 0)
  }

  function _forgetTabView(id) {
    const tabId = Number(id) || 0
    const next = Object.assign({}, root._tabViews)
    delete next[tabId]
    root._tabViews = next
    const edited = Object.assign({}, root._tabEdited)
    delete edited[tabId]
    root._tabEdited = edited
  }

  function _lastPageFor(path) {
    const key = String(path ?? "")
    if (key === "") return -1
    const map = root.lastPages
    if (map === null || map === undefined || typeof map !== "object") return -1
    if (!(key in map)) return -1
    const page = Number(map[key])
    return isFinite(page) && page >= 0 ? Math.floor(page) : -1
  }

  function _rememberLastPage() {
    if (!root.hasDoc || root.rememberLastPage !== true) return false
    const path = root.currentPath
    if (path === "") return false
    const page = Utils.clamp(root.currentPage, 0, Math.max(0, root.pageCount - 1))
    if (root.lastPages !== null && root.lastPages !== undefined
        && root.lastPages[path] === page) return false
    const next = Object.assign({}, root.lastPages)
    next[path] = page
    root.lastPages = next
    root._persistPrefs()
    return true
  }

  function _displayPath(path) {
    return Utils.abbreviateHome(String(path ?? ""), String(Paths.home ?? ""))
  }

  function _notePinnedUsed(path) {
    const target = String(path ?? "")
    if (target === "") return false
    const pins = root._list(root.pinnedFiles).slice()
    const at = pins.indexOf(target)
    if (at < 0) return false
    if (at === 0) return true
    pins.splice(at, 1)
    pins.unshift(target)
    root.pinnedFiles = pins
    root._persistPrefs()
    return true
  }

  function togglePinnedTab(path) {
    const target = String(path ?? "")
    if (target === "") return false
    const pins = root._list(root.pinnedFiles).slice()
    const at = pins.indexOf(target)
    if (at >= 0) {
      pins.splice(at, 1)
      root.pinnedFiles = pins
      root._persistPrefs()
      root.notify("Tab unpinned")
      return true
    }
    pins.unshift(target)
    if (pins.length > 16) pins.length = 16
    root.pinnedFiles = pins
    root._persistPrefs()
    root.notify("Tab pinned")
    return true
  }

  function _tabPinned(path) {
    const target = String(path ?? "")
    return target !== "" && root._list(root.pinnedFiles).indexOf(target) >= 0
  }

  function _doOpen(path, password, viewState) {
    const target = String(path ?? "")
    if (target === "") return false
    root._startupRestorePending = false
    root._saveCurrentTabView()
    const res = vbDocumentViewer.openTab(target, String(password ?? ""))
    if (res?.ok === true) {
      root.activeDialog = ""
      root.passwordDraft = ""
      root.dialogData = {}
      const tabId = Number(res.tabId) || 0
      const existing = res.existing === true
      let view = viewState !== null && viewState !== undefined ? viewState : null
      if (view !== null && tabId > 0) {
        const next = Object.assign({}, root._tabViews)
        next[tabId] = view
        root._tabViews = next
      } else if (view === null && existing && tabId > 0 && root._tabViews[tabId] !== undefined) {
        view = root._tabViews[tabId]
      } else if (view === null && root.rememberLastPage === true) {
        const savedPage = root._lastPageFor(target)
        if (savedPage >= 0) view = { page: savedPage }
      }
      root._applyOpenedState(res.info || {}, view)
      root._notePinnedUsed(target)
      if (!existing) root._recordRecent(target)
      return true
    }
    if (res?.needsPassword === true) {
      root.dialogData = {
        path: target,
        error: String(password ?? "") !== "" ? "That password did not work. Try again." : ""
      }
      root.passwordDraft = ""
      root.activeDialog = "password"
      return false
    }
    root.notifyError("Could not open document",
      String(res?.error ?? "The file could not be opened."))
    return false
  }

  function submitPassword() {
    if (root.dialogData.path === undefined) {
      root.cancelDialog()
      return
    }
    const path = String(root.dialogData.path)
    const password = root.passwordDraft
    root.passwordDraft = ""
    root._doOpen(path, password, null)
  }

  function newDocument() {
    return root._doNew()
  }

  function _doNew() {
    root._startupRestorePending = false
    root.requestOpenPicker()
    return true
  }

  function _activateTab(id) {
    const tabId = Number(id) || 0
    if (tabId <= 0 || tabId === Number(vbDocumentViewer.activeTabId)) return false
    root._saveCurrentTabView()
    const view = root._tabViews[tabId] !== undefined ? root._tabViews[tabId] : null
    const res = vbDocumentViewer.activateTab(tabId)
    if (res?.ok === true) {
      root.activeDialog = ""
      root.dialogData = {}
      root._applyOpenedState(res.info || {}, view)
      root._notePinnedUsed(root.currentPath)
      return true
    }
    root.notifyError("Could not switch tab", String(res?.error ?? "Unknown error"))
    return false
  }

  function _closeTab(id) {
    const tabId = Number(id) || 0
    if (tabId <= 0) return false
    const wasActive = tabId === Number(vbDocumentViewer.activeTabId)
    if (wasActive) root._saveCurrentTabView()
    const res = vbDocumentViewer.closeTab(tabId)
    if (res?.ok !== true) {
      root.notifyError("Could not close tab", String(res?.error ?? "Unknown error"))
      return false
    }
    root._forgetTabView(tabId)
    if (wasActive) {
      const nextId = Number(res.activeTabId) || 0
      if (nextId > 0 && root.hasDoc) {
        const view = root._tabViews[nextId] !== undefined ? root._tabViews[nextId] : null
        root._applyOpenedState(res.info || {}, view)
        root._notePinnedUsed(root.currentPath)
      } else {
        root._applyClosedState()
        vbDocumentViewer.clearSession(vbDocumentViewer.sessionPath)
      }
    }
    return true
  }

  function _applyClosedState() {
    root._applyingState = true
    root.layoutTimer.stop()
    root.toastTimer.stop()
    root.toastActive = false
    root.pageCount = 0
    root.pageSizes = []
    root.metadata = ({})
    root.outline = []
    root.outlineFlat = []
    root.pageKeys = ({})
    root.readyKeys = ({})
    root.pageOverlays = ({})
    root.thumbKeys = ({})
    root.thumbReady = ({})
    root.keyToPage = ({})
    root.keyIsThumb = ({})
    root.pendingRedactions = ({})
    root.pendingIntent = null
    root.pendingSignatureWidget = null
    root.closeContextMenus()
    root.hoverNote = null
    root.hoverLink = null
    root.hoverLinkTip = null
    root.hoverLinkPage = -1
    root.hoverRev++
    root.editedPages = ({})
    root.outlineActiveIndex = -1
    root._cancelLayoutTransition()
    root.noteEditorOpen = false
    root.settingsOpen = false
    root._panVX = 0
    root._panVY = 0
    root._resizeLive = false
    root._moveLive = false
    root._liveRenderPending = false
    root._tabsHidden = false
    root._pendingSelect = null
    root._zoomAnchor = null
    root.selection = null
    root.selectedAnnot = null
    root.drag = null
    root.draft = null
    root._pendingLink = null
    root._selectionPending = null
    root.selectionTimer.stop()
    root._invalidateSelectionRequests()
    root.recentMarkupTimer.stop()
    root._recentMarkup = null
    root.ocrBusy = false
    root._ocrRequestId = ""
    root.pageOverlayRevs = ({})
    root.searchTimer.stop()
    vbDocumentViewer.cancelSearch()
    root.searching = false
    root.activeSearchId = ""
    root.searchMatches = []
    root.searchByPage = ({})
    root.searchCount = 0
    root.searchTruncated = false
    root.activeMatch = -1
    root.searchQuery = ""
    root.currentPage = 0
    root.pageTops = []
    root.pageLefts = []
    root.visiblePageIndices = []
    root.totalContentHeight = 0
    root.maxDispWidth = 0
    root._applyingState = false
    root._syncPageField()
    root.keysRev++
    root.layoutRev++
    root.overlayRev++
    root.searchRev++
  }

  function _applyOpenedState(info, viewState) {
    root._applyingState = true
    root.layoutTimer.stop()
    root.toastTimer.stop()
    root.toastActive = false
    root.pageCount = Number(info.pageCount) || 0
    root.pageSizes = root._normalizeSizes(info.sizes)
    root.metadata = info.metadata !== null && info.metadata !== undefined
      && typeof info.metadata === "object" ? info.metadata : ({})
    if (root.metadata?.isPdf === false && root.tool === "signature")
      root.tool = "select"
    root.outline = root._list(info.outline)
    root.outlineFlat = Utils.flattenOutline(root.outline, 0)
    root.pendingRedactions = ({})
    root.pendingIntent = null
    root.pendingSignatureWidget = null
    root.closeContextMenus()
    root.hoverNote = null
    root.hoverLink = null
    root.hoverLinkTip = null
    root.hoverLinkPage = -1
    root.hoverRev++
    root.editedPages = ({})
    root.outlineActiveIndex = -1
    root._cancelLayoutTransition()
    root.noteEditorOpen = false
    root.settingsOpen = false
    root._panVX = 0
    root._panVY = 0
    root._resizeLive = false
    root._moveLive = false
    root._liveRenderPending = false
    root._tabsHidden = false
    root._pendingSelect = null
    root._zoomAnchor = null
    root.selection = null
    root.selectedAnnot = null
    root.drag = null
    root.draft = null
    root._pendingLink = null
    root._selectionPending = null
    root.selectionTimer.stop()
    root._invalidateSelectionRequests()
    root.recentMarkupTimer.stop()
    root._recentMarkup = null
    root.ocrBusy = false
    root._ocrRequestId = ""
    root.pageOverlayRevs = ({})
    root.searchTimer.stop()
    vbDocumentViewer.cancelSearch()
    root.searching = false
    root.activeSearchId = ""
    root.searchMatches = []
    root.searchByPage = ({})
    root.searchCount = 0
    root.searchTruncated = false
    root.activeMatch = -1
    root.searchQuery = ""
    if (viewState !== null && viewState !== undefined) {
      root.currentPage = Utils.clamp(Number(viewState.page ?? 0) || 0, 0,
        Math.max(0, root.pageCount - 1))
      root.zoomMode = String(viewState.zoomMode ??
        (root.defaultFit === "page" ? "fitPage" : "fitWidth"))
      root.customZoom = Utils.clamp(Number(viewState.customZoom ?? 1) || 1, 0.15, 8)
      root.viewRotation = Geo.normRot(Number(viewState.viewRotation ?? 0) || 0)
    } else {
      root.currentPage = 0
      root.zoomMode = root.defaultFit === "page" ? "fitPage" : "fitWidth"
      root.customZoom = 1
      root.viewRotation = 0
    }
    const activeTab = Number(vbDocumentViewer.activeTabId) || 0
    const savedRender = activeTab > 0 && viewState !== null && viewState !== undefined
      && viewState.render !== null && viewState.render !== undefined
      && Math.abs(Number(viewState.render.zoom) - root.zoom) < 0.002
      && Number(viewState.render.rotation) === root.viewRotation
      && viewState.render.invert === root.invertMode
      ? viewState.render : null
    if (savedRender !== null) {
      root.pageKeys = Object.assign({}, savedRender.pageKeys || {})
      root.readyKeys = Object.assign({}, savedRender.readyKeys || {})
      root.pageOverlays = Object.assign({}, savedRender.pageOverlays || {})
      root.thumbKeys = Object.assign({}, savedRender.thumbKeys || {})
      root.thumbReady = Object.assign({}, savedRender.thumbReady || {})
    } else {
      root.pageKeys = ({})
      root.readyKeys = ({})
      root.pageOverlays = ({})
      root.thumbKeys = ({})
      root.thumbReady = ({})
    }
    const keyToPage = ({})
    const keyIsThumb = ({})
    for (const page in root.pageKeys) {
      const k = String(root.pageKeys[page] ?? "")
      if (k !== "") { keyToPage[k] = Number(page); keyIsThumb[k] = false }
    }
    for (const page in root.thumbKeys) {
      const k = String(root.thumbKeys[page] ?? "")
      if (k !== "") { keyToPage[k] = Number(page); keyIsThumb[k] = true }
    }
    root.keyToPage = keyToPage
    root.keyIsThumb = keyIsThumb
    const savedEdited = activeTab > 0 && root._tabEdited[activeTab] !== undefined
      ? root._tabEdited[activeTab] : null
    root.editedPages = savedEdited !== null && typeof savedEdited === "object"
      ? Object.assign({}, savedEdited) : ({})
    root._computeMaxDims()
    root._applyingState = false
    root._recomputeLayout(true)
    root._tabsHidden = false
    root.keysRev++
    root.layoutRev++
    root.overlayRev++
    root.searchRev++
    root._syncPageField()
    root._scheduleSessionSave()
  }

  function refreshInfo(preservePage) {
    if (!root.hasDoc) return false
    const info = vbDocumentViewer.documentInfo()
    if (!info || info.ok !== true) return false
    root.pageCount = Number(info.pageCount) || 0
    root.pageSizes = root._normalizeSizes(info.sizes)
    if (info.metadata !== null && info.metadata !== undefined
        && typeof info.metadata === "object")
      root.metadata = info.metadata
    root.outline = root._list(info.outline)
    root.outlineFlat = Utils.flattenOutline(root.outline, 0)
    if (root.currentPage >= root.pageCount)
      root.currentPage = Math.max(0, root.pageCount - 1)
    root._computeMaxDims()
    root._recomputeLayout(preservePage !== false)
    root.layoutRev++
    root.overlayRev++
    root._syncPageField()
    root._scheduleSessionSave()
    return true
  }

  // --- session ---------------------------------------------------------------

  function _sessionView() {
    return {
      page: root.currentPage,
      zoomMode: root.zoomMode,
      customZoom: root.customZoom,
      viewRotation: root.viewRotation
    }
  }

  function _markPageEdited(page) {
    if (!root.hasDoc) return
    const p = Number(page)
    if (!isFinite(p) || p < 0 || p >= Math.max(1, root.pageCount)) return
    if (root.editedPages[p] === true) return
    const next = Object.assign({}, root.editedPages)
    next[p] = true
    root.editedPages = next
  }

  function isPageEdited(page) {
    return root.editedPages[Number(page)] === true
  }

  function _clearEditedPages() {
    if (Object.keys(root.editedPages || {}).length > 0)
      root.editedPages = ({})
  }

  function _shiftEditedAfterInsert(at) {
    const next = {}
    const cut = Number(at) || 0
    for (const key in root.editedPages) {
      if (root.editedPages[key] !== true) continue
      const p = Number(key)
      next[p >= cut ? p + 1 : p] = true
    }
    root.editedPages = next
  }

  function _shiftEditedAfterDelete(page) {
    const next = {}
    const cut = Number(page) || 0
    for (const key in root.editedPages) {
      if (root.editedPages[key] !== true) continue
      const p = Number(key)
      if (p === cut) continue
      next[p > cut ? p - 1 : p] = true
    }
    root.editedPages = next
  }

  function _remapEditedAfterMove(from, to) {
    const next = {}
    for (const key in root.editedPages) {
      if (root.editedPages[key] !== true) continue
      let p = Number(key)
      if (p === from) p = to
      else if (from < to && p > from && p <= to) p -= 1
      else if (to < from && p >= to && p < from) p += 1
      next[p] = true
    }
    root.editedPages = next
  }

  function discardTabChanges(id) {
    const tabId = Number(id) || 0
    if (tabId <= 0) return false
    const active = tabId === Number(vbDocumentViewer.activeTabId)
    const res = vbDocumentViewer.discardTabChanges(tabId)
    if (res?.ok !== true) {
      root.notifyError("Could not discard changes", String(res?.error ?? "Unknown error"))
      return false
    }
    if (active) {
      root.pendingRedactions = ({})
      root.selection = null
      root.selectedAnnot = null
      root._resetSearchResults()
      root.refreshInfo(false)
      root._refreshAfterMutation(false)
      root._syncPageField()
      root.editedPages = ({})
    } else {
      const edited = Object.assign({}, root._tabEdited)
      delete edited[tabId]
      root._tabEdited = edited
    }
    root.notify("Changes discarded")
    return true
  }

  function _scheduleSessionSave() {
    if (!root.hasDoc) return
    root.sessionTimer.restart()
  }

  function _writeSession() {
    if (!root.hasDoc) {
      vbDocumentViewer.clearSession(vbDocumentViewer.sessionPath)
      return
    }
    root._rememberLastPage()
    const clean = vbDocumentViewer.dirty !== true
    if (clean && root.restoreLastDocument !== true) {
      vbDocumentViewer.clearSession(vbDocumentViewer.sessionPath)
      return
    }
    const res = vbDocumentViewer.saveSession(vbDocumentViewer.sessionPath, root.currentPath,
      root._sessionView(), clean)
    if (!res || res.ok !== true)
      console.warn("document-viewer: session checkpoint failed: " + String(res?.error ?? "unknown"))
  }

  function _closeNow(skipSession) {
    root.sessionTimer.stop()
    root.toastTimer.stop()
    root._rememberLastPage()
    root._persistPrefs()
    if (typeof ShellState._flush === "function")
      ShellState._flush()
    if (skipSession === true) {
      vbDocumentViewer.clearSession(vbDocumentViewer.sessionPath)
    } else if (root.hasDoc && root.restoreLastDocument === true) {
      vbDocumentViewer.saveSession(vbDocumentViewer.sessionPath, root.currentPath, root._sessionView(), true)
    } else {
      vbDocumentViewer.clearSession(vbDocumentViewer.sessionPath)
    }
    root.activeDialog = ""
    root.dialogData = {}
    root.pendingIntent = null
    if (root.controller !== null && root.controller !== undefined
        && typeof root.controller.requestQuit === "function")
      root.controller.requestQuit()
    else
      vbDocumentViewer.quitNow()
  }

  function requestClose() {
    const tabs = root._list(root.tabList)
    const activeId = Number(vbDocumentViewer.activeTabId) || 0
    const dirtyIds = []
    if (root.hasDoc && root.dirty && activeId > 0)
      dirtyIds.push(activeId)
    for (let i = 0; i < tabs.length; i++) {
      const t = tabs[i]
      if (t === null || t === undefined || t.dirty !== true) continue
      const id = Number(t.id) || 0
      if (id > 0 && dirtyIds.indexOf(id) < 0) dirtyIds.push(id)
    }
    if (dirtyIds.length === 0) {
      root._closeNow(false)
      return true
    }
    root.pendingIntent = { kind: "close", closeQueue: dirtyIds }
    root._showNextClosePrompt()
    return false
  }

  function _showNextClosePrompt() {
    const intent = root.pendingIntent
    if (intent === null || intent === undefined || intent.kind !== "close"
        || !Array.isArray(intent.closeQueue)) return false
    const queue = intent.closeQueue.slice()
    const tabs = root._list(root.tabList)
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
        if (!root._activateTab(id)) {
          queue.shift()
          continue
        }
      }
      intent.closeQueue = queue
      root.pendingIntent = intent
      root.dialogData = {}
      root.activeDialog = "unsaved"
      return true
    }
    root.pendingIntent = null
    root.activeDialog = ""
    root.dialogData = {}
    root._closeNow(false)
    return false
  }

  function _advanceClosePrompt() {
    const intent = root.pendingIntent
    if (intent === null || intent === undefined || intent.kind !== "close"
        || !Array.isArray(intent.closeQueue)) return false
    const activeId = Number(vbDocumentViewer.activeTabId) || 0
    intent.closeQueue = intent.closeQueue.filter(function(id) {
      return Number(id) !== activeId
    })
    root.pendingIntent = intent
    root.activeDialog = ""
    root.dialogData = {}
    root._showNextClosePrompt()
    return true
  }

  function _finishPromptAction(intent) {
    if (intent !== null && intent !== undefined && intent.kind === "close"
        && Array.isArray(intent.closeQueue)) {
      root.pendingIntent = intent
      root.activeDialog = ""
      root.dialogData = {}
      root._advanceClosePrompt()
      return
    }
    root._executeIntent(intent)
  }

  function _executeIntent(intent) {
    const target = intent
    root.pendingIntent = null
    if (target === null || target === undefined) return
    if (target.kind === "open")
      root._doOpen(String(target.path ?? ""), "", null)
    else if (target.kind === "new")
      root._doNew()
    else if (target.kind === "close")
      root._closeNow(false)
  }

  function discardPending() {
    const target = root.pendingIntent
    root.activeDialog = ""
    root.dialogData = {}
    root.sessionTimer.stop()
    if (target !== null && target !== undefined && target.kind === "close"
        && Array.isArray(target.closeQueue)) {
      if (root.hasDoc && root.dirty) {
        if (!root.discardTabChanges(Number(vbDocumentViewer.activeTabId) || 0)) {
          root.pendingIntent = null
          return
        }
      }
      root.pendingIntent = target
      root._advanceClosePrompt()
      return
    }
    root.pendingIntent = null
    if (target !== null && target !== undefined && target.kind === "close") {
      root._closeNow(true)
      return
    }
    vbDocumentViewer.clearSession(vbDocumentViewer.sessionPath)
    root._executeIntent(target)
  }

  function confirmSaveFromPrompt() {
    const intent = root.pendingIntent
    root.activeDialog = ""
    root.dialogData = {}
    if (!root.hasDoc) {
      root._finishPromptAction(intent)
      return
    }
    if (root.currentPath !== "") {
      if (root._saveTo(root.currentPath))
        root._finishPromptAction(intent)
      else
        root.pendingIntent = null
      return
    }
    root.openSavePicker(function(chosen) {
      if (chosen !== "" && root._saveTo(chosen)) {
        root._finishPromptAction(intent)
      } else {
        if (intent !== null && intent !== undefined && intent.kind === "close")
          root.pendingIntent = null
      }
    })
  }

  // --- pickers, save and export ----------------------------------------------

  function _startPicker(title, filters, filename, save, accept) {
    if (root.externalPickerOpen) return false
    const target = String(filename ?? "")
    const cut = target.lastIndexOf("/")
    const dir = cut > 0 ? target.substring(0, cut) : Paths.home
    const name = cut >= 0 ? target.substring(cut + 1) : target
    root._pickerAccept = accept
    const id = root.picker.open({
      mode: save === true ? "save" : "open",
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

  function _cancelPicker() {
    if (root._pickerId !== 0) root.picker.cancel(root._pickerId)
    root._pickerId = 0
    root._pickerAccept = null
  }

  function requestOpenPicker() {
    if (root.modalOpen) return
    root._startupRestorePending = false
    root._startPicker("Open document", [
      { name: "All supported documents", globs: ["*.pdf", "*.xps", "*.oxps", "*.epub", "*.fb2",
        "*.cbz", "*.svg", "*.png", "*.jpg", "*.jpeg", "*.tif", "*.tiff", "*.bmp",
        "*.gif", "*.webp", "*.mobi", "*.azw", "*.azw3"] },
      { name: "PDF documents", globs: ["*.pdf"] },
      { name: "E-books", globs: ["*.epub", "*.fb2", "*.mobi", "*.azw", "*.azw3"] },
      { name: "Comics", globs: ["*.cbz"] },
      { name: "Images and SVG", globs: ["*.png", "*.jpg", "*.jpeg", "*.tif", "*.tiff",
        "*.bmp", "*.gif", "*.webp", "*.svg"] },
      { name: "XPS documents", globs: ["*.xps", "*.oxps"] }
    ], Paths.home + "/", false, function(chosen) {
      if (chosen !== "") root.requestOpenPath(chosen)
    })
  }

  function _defaultSavePath() {
    if (root.currentPath !== "") return root.currentPath
    return Paths.home + "/Untitled.pdf"
  }

  function openSavePicker(afterSave) {
    root._startPicker("Save document", [
      { name: "PDF documents", globs: ["*.pdf"] }
    ], root._defaultSavePath(), true, function(chosen) {
      let target = String(chosen ?? "")
      if (target === "") return
      if (!/\.pdf$/i.test(target)) target += ".pdf"
      if (!root._saveTo(target)) return
      if (typeof afterSave === "function") {
        afterSave(target)
      } else if (root.pendingIntent !== null && root.pendingIntent !== undefined) {
        root._executeIntent(root.pendingIntent)
      }
    })
  }

  function save() {
    if (!root.hasDoc) return false
    if (!root.editableDocument) {
      root.notify("This document format is view-only")
      return false
    }
    if (root.currentPath === "") return root.openSavePicker(null)
    return root._saveTo(root.currentPath)
  }

  function saveAs() {
    if (!root.hasDoc) return false
    if (!root.editableDocument) {
      root.notify("This document format is view-only")
      return false
    }
    return root.openSavePicker(null)
  }

  function _saveTo(path) {
    const target = String(path ?? "")
    if (!root.hasDoc || target === "") return false
    const res = vbDocumentViewer.saveDocument(target)
    if (res?.ok !== true) {
      root.notifyError("Could not save document", String(res?.error ?? "Unknown error"))
      return false
    }
    root.sessionTimer.stop()
    root._clearEditedPages()
    root._writeSession()
    root._recordRecent(target)
    root.notify("Saved " + root._fileName(target))
    return true
  }

  function openExportPicker() {
    if (!root.hasDoc) return
    let base = root.currentPath !== "" ? root._fileName(root.currentPath) : "Untitled"
    base = base.replace(/\.[^.]+$/, "")
    const target = Paths.home + "/" + base + ".png"
    root._startPicker("Export page as PNG", [
      { name: "PNG image", globs: ["*.png"] }
    ], target, true, function(chosen) {
      let out = String(chosen ?? "")
      if (out === "") return
      if (!/\.png$/i.test(out)) out += ".png"
      const scale = Math.max(2, Math.min(4, root.zoom))
      const res = vbDocumentViewer.exportPageImage(root.currentPage, out, scale,
        root.viewRotation, root.invertMode, "png")
      if (res?.ok === true)
        root.notify("Exported page " + (root.currentPage + 1))
      else
        root.notifyError("Export failed", String(res?.error ?? ""))
    })
  }

  function _pasteImageAt(page, cx, cy, imagePath) {
    if (!root.hasDoc) return false
    const size = root._overlaySize(page)
    const w = Math.min(260, Math.max(96, size.w * 0.38))
    const h = Math.min(260, Math.max(72, size.h * 0.32))
    const px = Utils.clamp(cx - w / 2, 0, Math.max(0, size.w - w))
    const py = Utils.clamp(cy - h / 2, 0, Math.max(0, size.h - h))
    const res = vbDocumentViewer.addImageStamp(page, px, py, w, h, String(imagePath))
    if (res?.ok === true) {
      if (root.tool !== "select") root._applyTool("select", true)
      root._pendingSelect = { page: page, index: Number(res.index) || 0 }
      root._markPageEdited(page)
      root._refreshAfterPageMutation(page)
      root.notify("Image placed")
      return true
    }
    root.notifyError("Could not place image", String(res?.error ?? "Unknown error"))
    return false
  }

  function openImagePicker() {
    root._startPicker("Choose image", [
      { name: "Images", globs: ["*.png", "*.jpg", "*.jpeg", "*.webp", "*.bmp"] }
    ], Paths.home + "/", false, function(chosen) {
      if (chosen === "") return
      root.stampImagePath = chosen
      const page = root.currentPage
      const size = root._overlaySize(page)
      const placed = root._pasteImageAt(page, size.w / 2, size.h / 2, chosen)
      if (placed && root.tool === "image") root.setTool("select")
    })
  }

  // --- layout, zoom and scrolling --------------------------------------------

  function _scheduleLayout(preserve) {
    root._pendingLayoutPreserve = preserve !== false
    root.layoutTimer.restart()
  }

  function _pageDisplaySizeAt(page, zoomValue) {
    const sizes = root.pageSizes
    const ps = (page >= 0 && page < sizes.length && sizes[page])
      ? sizes[page] : { width: 612, height: 792 }
    const dims = Geo.rotatedDims(Number(ps.width) || 612, Number(ps.height) || 792,
      root.viewRotation)
    const z = Number(zoomValue) || 1
    return {
      w: Math.max(1, dims[0] * z),
      h: Math.max(1, dims[1] * z)
    }
  }

  function _pageDisplaySize(page) {
    return root._pageDisplaySizeAt(page, root.zoom)
  }

  function _stepLayoutTransition(frameSeconds) {
    const tr = root._layoutTransition
    if (tr === null || tr === undefined) {
      root._layoutTransitionRunning = false
      return
    }
    const dt = Math.min(0.1, Math.max(0, Number(frameSeconds) || 0))
    root._layoutTransitionElapsed += dt
    const raw = Utils.clamp(
      root._layoutTransitionElapsed / (root._layoutTransitionMs / 1000), 0, 1)
    const inv = 1 - raw
    const eased = 1 - inv * inv * inv
    root._layoutTransitionProgress = eased
    viewportFrame.contentX = tr.fromContentX + (tr.toContentX - tr.fromContentX) * eased
    viewportFrame.contentY = tr.fromContentY + (tr.toContentY - tr.fromContentY) * eased
    if (raw >= 1) {
      root._layoutTransitionRunning = false
      root._finishLayoutTransition()
    }
  }

  function _cancelLayoutTransition() {
    const tr = root._layoutTransition
    root._layoutTransitionRunning = false
    if (tr !== null && tr !== undefined && root.hasDoc) {
      viewportFrame.contentWidth = tr.toContentWidth
      viewportFrame.contentHeight = tr.toContentHeight
    }
    root._layoutTransition = null
    root._layoutTransitionProgress = 1
    root._deferredPageRenders = ({})
  }

  function _flushDeferredPageRenders() {
    const pending = root._deferredPageRenders
    root._deferredPageRenders = ({})
    if (!root.hasDoc) return
    const active = root._list(root.slotPageIndices)
    const keys = Object.keys(pending)
    for (let i = 0; i < keys.length; i++) {
      const page = Number(keys[i])
      if (!isFinite(page) || active.indexOf(page) < 0) continue
      root.ensurePageRender(page)
    }
  }

  function _finishLayoutTransition(flushRenders) {
    const tr = root._layoutTransition
    if (tr === null || tr === undefined) return
    root._layoutTransitionRunning = false
    root._layoutTransitionProgress = 1
    root._layoutTransition = null
    if (!root.hasDoc) {
      root._deferredPageRenders = ({})
      return
    }
    viewportFrame.contentWidth = tr.toContentWidth
    viewportFrame.contentHeight = tr.toContentHeight
    viewportFrame.contentX = tr.toContentX
    viewportFrame.contentY = tr.toContentY
    root._updateVisiblePages()
    root._updateCurrentPageFromScroll()
    if (flushRenders !== false)
      root._flushDeferredPageRenders()
  }

  function _layoutRectForPage(page, tops, lefts, zoomValue) {
    if (!root._isList(tops) || !root._isList(lefts)) return null
    const p = Number(page)
    if (!isFinite(p) || p < 0 || p >= tops.length || p >= lefts.length)
      return null
    const top = Number(tops[p])
    const left = Number(lefts[p])
    if (!isFinite(top) || !isFinite(left)) return null
    const dim = root._pageDisplaySizeAt(p, zoomValue)
    return { x: left, y: top, w: dim.w, h: dim.h + 24 }
  }

  function pageLayoutRect(page) {
    return root._layoutRectForPage(page, root.pageTops, root.pageLefts, root.zoom)
  }

  // Visual transform for a page during a two-page transition. The slot keeps
  // its target size (so text, overlays and canvases are not resized/repainted
  // every frame); only its position and a top-left scale are interpolated.
  function pageVisualTransform(page) {
    const to = root.pageLayoutRect(page)
    if (to === null) return null
    const tr = root._layoutTransition
    if (tr === null || tr === undefined)
      return { x: to.x, y: to.y, sx: 1, sy: 1 }
    const from = root._layoutRectForPage(page, tr.fromTops, tr.fromLefts, tr.fromZoom)
    if (from === null)
      return { x: to.x, y: to.y, sx: 1, sy: 1 }
    const t = Utils.clamp(Number(root._layoutTransitionProgress) || 0, 0, 1)
    const pageToH = Math.max(1, to.h - 24)
    const pageFromH = Math.max(1, from.h - 24)
    const sy = (pageFromH + (pageToH - pageFromH) * t) / pageToH
    const sx = (from.w + (to.w - from.w) * t) / Math.max(1, to.w)
    return {
      x: from.x + (to.x - from.x) * t,
      // The slot has a 12 px margin above and below the page surface; keep
      // that margin visually constant while the page scales around its top.
      y: from.y + (to.y - from.y) * t + 12 * (1 - sy),
      sx: sx,
      sy: sy
    }
  }

  function _recomputeLayout(preserve) {
    if (!root.hasDoc || root.pageCount <= 0) {
      root.pageTops = []
      root.pageLefts = []
      root.visiblePageIndices = []
      root.totalContentHeight = 0
      root.maxDispWidth = 0
      return
    }
    const rows = []
    let y = 12
    let maxW = 0
    if (root.twoPageView) {
      for (let i = 0; i < root.pageCount; i += 2) {
        const d0 = root._pageDisplaySize(i)
        const hasSecond = i + 1 < root.pageCount
        const d1 = hasSecond ? root._pageDisplaySize(i + 1) : null
        const rowW = d0.w + (hasSecond ? 24 + d1.w : 0)
        const rowH = hasSecond ? Math.max(d0.h, d1.h) : d0.h
        rows.push({ first: i, second: hasSecond ? i + 1 : -1,
          y: y, w: rowW, h: rowH, w0: d0.w, w1: hasSecond ? d1.w : 0 })
        if (rowW > maxW) maxW = rowW
        y += rowH + 24
      }
    } else {
      for (let i = 0; i < root.pageCount; i++) {
        const dim = root._pageDisplaySize(i)
        rows.push({ first: i, second: -1, y: y, w: dim.w, h: dim.h, w0: dim.w, w1: 0 })
        if (dim.w > maxW) maxW = dim.w
        y += dim.h + 24
      }
    }
    root.maxDispWidth = maxW
    root.totalContentHeight = Math.max(0, y + 8)
    root._stopScrollAnim()
    const cw = Math.max(viewportFrame.viewWidth, maxW + 48)
    viewportFrame.contentWidth = cw
    viewportFrame.contentHeight = Math.max(viewportFrame.viewHeight, root.totalContentHeight)
    const tops = []
    const lefts = []
    for (let r = 0; r < rows.length; r++) {
      const row = rows[r]
      const left = (cw - row.w) / 2
      tops[row.first] = row.y
      lefts[row.first] = left
      if (row.second >= 0) {
        tops[row.second] = row.y
        lefts[row.second] = left + row.w0 + 24
      }
    }
    root.pageTops = tops
    root.pageLefts = lefts
    root.layoutRev++

    const maxY = Math.max(0, viewportFrame.contentHeight - viewportFrame.viewHeight)
    const anchor = root._zoomAnchor
    if (anchor !== null && anchor !== undefined
        && anchor.page >= 0 && anchor.page < tops.length) {
      root._zoomAnchor = null
      const dim = root._pageDisplaySize(anchor.page)
      const top = Number(tops[anchor.page]) || 0
      const left = Number(lefts[anchor.page]) || 0
      const vy = Utils.clamp(Number(anchor.anchorY) || viewportFrame.viewHeight / 2,
        0, viewportFrame.viewHeight)
      viewportFrame.contentY = Utils.clamp(
        top + 12 + Number(anchor.localY) * dim.h - vy, 0, maxY)
      const maxXa = Math.max(0, cw - viewportFrame.viewWidth)
      viewportFrame.contentX = Utils.clamp(
        left + Number(anchor.localX) * dim.w - viewportFrame.viewWidth / 2,
        0, maxXa)
    } else if (preserve === true && root.currentPage >= 0 && root.currentPage < tops.length) {
      viewportFrame.contentY = Utils.clamp(Number(tops[root.currentPage]), 0, maxY)
      const left = Number(lefts[root.currentPage]) || 0
      const dim = root._pageDisplaySize(root.currentPage)
      const maxXp = Math.max(0, cw - viewportFrame.viewWidth)
      const wantX = root.twoPageView
        ? Utils.clamp(left + dim.w / 2 - viewportFrame.viewWidth / 2, 0, maxXp)
        : viewportFrame.contentX
      viewportFrame.contentX = Utils.clamp(wantX, 0, maxXp)
    } else {
      viewportFrame.contentY = Utils.clamp(viewportFrame.contentY, 0, maxY)
    }
    const maxX = Math.max(0, cw - viewportFrame.viewWidth)
    viewportFrame.contentX = Utils.clamp(viewportFrame.contentX, 0, maxX)
    root._updateVisiblePages()
  }

  function _updateTabsForPointerScroll(delta) {
    const d = Number(delta) || 0
    if (!root.hideTabsOnScroll || root._layoutTransition !== null
        || root.draft !== null || root.activeDialog !== "") return
    if (Math.abs(d) <= 0.5) return
    if (d > 0 && !root._tabsHidden) root._tabsHidden = true
    else if (d < 0 && root._tabsHidden) root._tabsHidden = false
  }

  function onViewportScrolled() {
    if (!root.hasDoc) return
    if (root._layoutTransition !== null) return
    if (root.hoverNote !== null) root.hoverNote = null
    if (root.hoverLink !== null || root.hoverLinkPage !== -1)
      root._setHoverLink(-1, null)
    root.scrollTimer.restart()
  }

  function _stopScrollAnim() {
    if (root.scrollYAnim.running) root.scrollYAnim.stop()
    if (root.scrollXAnim.running) root.scrollXAnim.stop()
  }

  function _scrollDocBy(dx, dy) {
    if (!root.hasDoc) return
    if (root.hoverNote !== null) root.hoverNote = null
    const maxY = Math.max(0, viewportFrame.contentHeight - viewportFrame.viewHeight)
    const maxX = Math.max(0, viewportFrame.contentWidth - viewportFrame.viewWidth)
    const wantY = root.scrollYAnim.running ? Number(root.scrollYAnim.to) : viewportFrame.contentY
    const wantX = root.scrollXAnim.running ? Number(root.scrollXAnim.to) : viewportFrame.contentX
    const nextY = Utils.clamp(wantY + Number(dy || 0), 0, maxY)
    const nextX = Utils.clamp(wantX + Number(dx || 0), 0, maxX)
    if (Math.abs(nextY - wantY) > 0.01) {
      root.scrollYAnim.stop()
      root.scrollYAnim.duration = 110
      root.scrollYAnim.from = viewportFrame.contentY
      root.scrollYAnim.to = nextY
      root.scrollYAnim.restart()
    }
    if (Math.abs(nextX - wantX) > 0.01) {
      root.scrollXAnim.stop()
      root.scrollXAnim.duration = 110
      root.scrollXAnim.from = viewportFrame.contentX
      root.scrollXAnim.to = nextX
      root.scrollXAnim.restart()
    }
  }

  function onViewportResized(w, h) {
    root.viewportW = Math.max(1, Number(w) || 1)
    root.viewportH = Math.max(1, Number(h) || 1)
    if (root.hasDoc) {
      root._recomputeLayout(false)
      root._scheduleLayout(false)
    }
  }

  function _updateCurrentPageFromScroll() {
    if (!root.hasDoc || root.pageCount <= 0) return
    const tops = root.pageTops
    if (!root._isList(tops) || tops.length !== root.pageCount) return
    // Use the viewport center as the reading position: it stays on the page
    // the user is looking at even when a portion of the previous row is
    // visible at the top (two-page view and layout transitions).
    const probeY = viewportFrame.contentY + viewportFrame.viewHeight / 2
    let lo = 0
    let hi = tops.length - 1
    let idx = 0
    while (lo <= hi) {
      const mid = (lo + hi) >> 1
      const top = Number(tops[mid] ?? 0)
      if (top <= probeY) {
        idx = mid
        lo = mid + 1
      } else {
        hi = mid - 1
      }
    }
    idx = Utils.clamp(idx, 0, root.pageCount - 1)
    const lefts = root.pageLefts
    if (root.twoPageView && root._isList(lefts) && lefts.length === root.pageCount) {
      const top0 = Number(tops[idx] ?? 0)
      let first = idx
      while (first > 0 && Math.abs(Number(tops[first - 1] ?? 0) - top0) < 0.5) first--
      let last = idx
      while (last + 1 < root.pageCount
             && Math.abs(Number(tops[last + 1] ?? 0) - top0) < 0.5) last++
      const viewCx = viewportFrame.contentX + viewportFrame.viewWidth / 2
      let best = first
      let bestDist = Infinity
      for (let i = first; i <= last; i++) {
        const dim = root._pageDisplaySize(i)
        const cx = Number(lefts[i]) + dim.w / 2
        const d = Math.abs(cx - viewCx)
        if (d < bestDist - 0.5) {
          bestDist = d
          best = i
        } else if (Math.abs(d - bestDist) <= 0.5 && i === root.currentPage) {
          best = i
        }
      }
      idx = best
    }
    if (idx !== root.currentPage) {
      root.currentPage = idx
      root._syncPageField()
      if (root.selectedAnnot !== null) {
        const selPage = Number(root.selectedAnnot.page)
        root.selectedAnnot = null
        root.bumpPageOverlay(selPage)
      }
      root._scheduleSessionSave()
    }
  }

  function _visiblePagesAt(contentY) {
    if (!root.hasDoc || root.pageCount <= 0) return []
    const tops = root.pageTops
    if (!root._isList(tops) || tops.length !== root.pageCount) return null
    const viewTop = Math.max(0, contentY - 520)
    const viewBottom = contentY + viewportFrame.viewHeight + 520
    const z = Math.max(0.05, root.zoom)
    const rot = Geo.normRot(root.viewRotation)
    const sizes = root.pageSizes
    function pageHeight(i) {
      const ps = (i >= 0 && i < sizes.length && sizes[i])
        ? sizes[i] : { width: 612, height: 792 }
      const h = (rot === 90 || rot === 270) ? Number(ps.width) || 612 : Number(ps.height) || 792
      return Math.max(1, h * z)
    }
    let lo = 0
    let hi = tops.length - 1
    let base = 0
    while (lo <= hi) {
      const mid = (lo + hi) >> 1
      if (Number(tops[mid] ?? 0) <= viewTop) {
        base = mid
        lo = mid + 1
      } else {
        hi = mid - 1
      }
    }
    let first = Math.max(0, base - 1)
    while (first < root.pageCount
           && Number(tops[first] ?? 0) + pageHeight(first) + 24 < viewTop) {
      first++
    }
    let last = first
    while (last < root.pageCount && Number(tops[last] ?? 0) <= viewBottom)
      last++
    const next = []
    for (let i = first; i < last && i < root.pageCount; i++)
      next.push(i)
    return next
  }

  function _updateVisiblePages() {
    const next = root._visiblePagesAt(viewportFrame.contentY)
    if (next === null) return
    if (root.pageCount <= 0) {
      if (root.visiblePageIndices.length !== 0)
        root.visiblePageIndices = []
      return
    }
    const prev = root.visiblePageIndices
    let same = root._isList(prev) && prev.length === next.length
    if (same) {
      for (let i = 0; i < next.length; i++) {
        if (prev[i] !== next[i]) { same = false; break }
      }
    }
    if (!same)
      root.visiblePageIndices = next
  }

  function _syncPageField() {
    root.pageInputText = root.pageCount > 0 ? String(root.currentPage + 1) : ""
  }

  function onPageInputEdited(text) {
    root.pageInputText = String(text ?? "")
  }

  function submitPageInput() {
    if (!root.hasDoc) return
    const n = parseInt(String(root.pageInputText).trim(), 10)
    if (isNaN(n)) {
      root._syncPageField()
      return
    }
    root.goToPage(Utils.clamp(n - 1, 0, root.pageCount - 1))
  }

  function cancelPageInput() {
    root._syncPageField()
  }

  function goToPage(page) {
    if (!root.hasDoc || root.pageCount <= 0) return
    const p = Utils.clamp(Math.round(Number(page) || 0), 0, root.pageCount - 1)
    root.currentPage = p
    root._syncPageField()
    const tops = root.pageTops
    const top = root._isList(tops) && p < tops.length ? Number(tops[p]) || 0 : 0
    root._stopScrollAnim()
    const maxY = Math.max(0, viewportFrame.contentHeight - viewportFrame.viewHeight)
    viewportFrame.contentY = Utils.clamp(top, 0, maxY)
    const dim = root._pageDisplaySize(p)
    const cw = Math.max(viewportFrame.viewWidth, root.maxDispWidth + 48)
    const maxX = Math.max(0, cw - viewportFrame.viewWidth)
    const lefts = root.pageLefts
    let pageLeft = root._isList(lefts) && p < lefts.length
      ? Number(lefts[p]) || 0 : (cw - dim.w) / 2
    let pageRight = pageLeft + dim.w
    if (root.twoPageView && root._isList(lefts) && root._isList(tops)) {
      let first = p
      while (first > 0 && Math.abs((Number(tops[first - 1]) || 0) - top) < 0.5) first--
      let last = p
      while (last + 1 < root.pageCount
             && Math.abs((Number(tops[last + 1]) || 0) - top) < 0.5) last++
      const dr = root._pageDisplaySize(last)
      pageLeft = Number(lefts[first]) || pageLeft
      pageRight = (Number(lefts[last]) || pageLeft) + dr.w
    }
    viewportFrame.contentX = Utils.clamp((pageLeft + pageRight) / 2 - viewportFrame.viewWidth / 2, 0, maxX)
    root._updateVisiblePages()
    root._scheduleSessionSave()
  }

  function goToAdjacentPage(delta) {
    if (!root.hasDoc) return
    const d = Number(delta || 0)
    // In two-page view a spread is one vertical step, so preserve the page's
    // column and move by a whole row rather than one page.
    const step = root.twoPageView ? 2 : 1
    root.goToPage(Utils.clamp(root.currentPage + d * step, 0, root.pageCount - 1))
  }

  function _viewportAnchor(anchorY) {
    if (!root.hasDoc || root.pageCount <= 0) return null
    const tops = root._list(root.pageTops)
    if (tops.length === 0) return null
    const vy = Number(anchorY)
    const localViewY = (isFinite(vy) && vy >= 0 && vy <= viewportFrame.viewHeight)
      ? vy : viewportFrame.viewHeight / 2
    const y = viewportFrame.contentY + localViewY
    let p = Utils.clamp(root.currentPage, 0, root.pageCount - 1)
    const lefts = root._list(root.pageLefts)
    const viewCx = viewportFrame.contentX + viewportFrame.viewWidth / 2
    if (root.twoPageView) {
      let bestDist = Infinity
      for (let i = 0; i < tops.length && i < root.pageCount; i++) {
        const dim = root._pageDisplaySize(i)
        const top = Number(tops[i]) || 0
        const left = Number(lefts[i] ?? ((Math.max(viewportFrame.viewWidth, root.maxDispWidth + 48) - dim.w) / 2))
        const dy = y < top ? top - y : (y > top + dim.h + 24 ? y - top - dim.h - 24 : 0)
        const dx = viewCx < left ? left - viewCx
          : (viewCx > left + dim.w ? viewCx - left - dim.w : 0)
        const dist = dx + dy
        if (dist < bestDist) { bestDist = dist; p = i }
      }
    } else {
      for (let i = 0; i < tops.length; i++) {
        const dim = root._pageDisplaySize(i)
        const top = Number(tops[i]) || 0
        if (y >= top && y <= top + dim.h + 24) { p = i; break }
      }
    }
    const dim = root._pageDisplaySize(p)
    const top = Number(tops[p]) || 0
    const localY = Utils.clamp((y - top - 12) / Math.max(1, dim.h), 0, 1)
    const cw = Math.max(viewportFrame.viewWidth, root.maxDispWidth + 48)
    const left = Number(lefts[p] ?? ((cw - dim.w) / 2))
    const localX = (viewCx - left) / Math.max(1, dim.w)
    return { page: p, localY: localY, localX: localX, anchorY: localViewY }
  }

  function _applyZoom(targetZoom, anchorY) {
    if (!root.hasDoc) return
    const z = Utils.clamp(Number(targetZoom), 0.15, 8)
    if (!isFinite(z)) return
    if (Math.abs(z - root.zoom) < 0.0001) return
    root._zoomAnchor = root._viewportAnchor(anchorY)
    root.zoomMode = "custom"
    root.customZoom = z
    root._scheduleSessionSave()
  }

  function zoomIn() {
    if (!root.hasDoc) return
    root._applyZoom(root.zoom * 1.2)
  }

  function zoomOut() {
    if (!root.hasDoc) return
    root._applyZoom(root.zoom / 1.2)
  }

  function zoomBy(factor, anchorY) {
    if (!root.hasDoc) return
    const f = Number(factor)
    if (!isFinite(f) || f <= 0) return
    root._applyZoom(root.zoom * f, anchorY)
  }

  function setFitMode(mode) {
    if (!root.hasDoc) return
    const next = mode === "fitPage" ? "fitPage" : "fitWidth"
    if (root.zoomMode !== next) {
      root._zoomAnchor = root._viewportAnchor()
      root.zoomMode = next
    }
    root._scheduleSessionSave()
  }

  function setZoomPercent(percent) {
    if (!root.hasDoc) return
    const p = Number(percent)
    if (!isFinite(p) || p <= 0) return
    root._applyZoom(p / 100)
  }

  function cycleZoom() {
    if (!root.hasDoc) return
    if (root.zoomMode === "fitWidth") {
      root._zoomAnchor = root._viewportAnchor()
      root.zoomMode = "fitPage"
    } else if (root.zoomMode === "fitPage") {
      root._applyZoom(1)
    } else {
      root._zoomAnchor = root._viewportAnchor()
      root.zoomMode = "fitWidth"
    }
    root._scheduleSessionSave()
  }

  function toggleFitMode() {
    if (!root.hasDoc) return
    root.setFitMode(root.zoomMode === "fitWidth" ? "fitPage" : "fitWidth")
  }

  function rotateView(delta) {
    if (!root.hasDoc) return
    const d = Number(delta)
    const step = isFinite(d) && d !== 0 ? d : 90
    root.viewRotation = Geo.normRot(root.viewRotation + step)
    root._scheduleSessionSave()
  }

  // --- sidebar, menu and wheel ------------------------------------------------

  function toggleSidebar() {
    root.sidebarVisible = !root.sidebarVisible
    root._persistPrefs()
    Qt.callLater(function() { root._scheduleLayout(false) })
  }

  function openSidebarTab(tab) {
    root.sidebarVisible = true
    root.sidebarTab = String(tab ?? "pages")
    if (root.sidebarTab === "search")
      root.focusSearchField()
    else
      content.forceActiveFocus()
  }

  function focusSearchField() {
    Qt.callLater(function() {
      const sb = sidebarLoader.item
      if (sb !== null && sb !== undefined && sb.searchInput !== null
          && sb.searchInput !== undefined) {
        sb.searchInput.grabFocus()
        if (sb.searchInput.input !== null && sb.searchInput.input !== undefined)
          sb.searchInput.input.selectAll()
      }
    })
  }

  function openSearch() {
    if (!root.hasDoc) return
    root.openSidebarTab("search")
  }

  function toggleMenu() {
    root.menuOpen = !root.menuOpen
  }

  function openSettings() {
    root.menuOpen = false
    root.hoverNote = null
    root.ocrDiagOpen = false
    root._refreshOcrInfo()
    root.settingsOpen = true
  }

  function closeSettings() {
    root.ocrDiagOpen = false
    root.settingsOpen = false
    if (content !== null && content !== undefined)
      content.forceActiveFocus()
  }

  function openOcrDiagnostics() {
    root._refreshOcrDiagnostics()
    root.ocrDiagOpen = true
  }

  function closeOcrDiagnostics() {
    root.ocrDiagOpen = false
  }

  function handleWheel(event) {
    if (!root.hasDoc || root.modalOpen) return
    const ctrl = (event.modifiers & Qt.ControlModifier) !== 0
    if (ctrl) {
      const dy = Number(event.angleDelta.y) || Number(event.pixelDelta.y) || 0
      if (dy !== 0) {
        const anchorY = Number(event.y)
        root.zoomBy(dy > 0 ? 1.15 : 1 / 1.15, isFinite(anchorY) ? anchorY : undefined)
      }
      event.accepted = true
      return
    }
    const pixelX = Number(event.pixelDelta.x) || 0
    const pixelY = Number(event.pixelDelta.y) || 0
    const hasPixel = pixelX !== 0 || pixelY !== 0
    const k = hasPixel ? 9.6 : 5.7
    let dx = (hasPixel ? pixelX : (Number(event.angleDelta.x) || 0)) * k
    let dy = (hasPixel ? pixelY : (Number(event.angleDelta.y) || 0)) * k
    if ((event.modifiers & Qt.ShiftModifier) !== 0 && dx === 0 && dy !== 0) {
      dx = dy
      dy = 0
    }
    const maxY = Math.max(0, viewportFrame.contentHeight - viewportFrame.viewHeight)
    const beforeY = root.scrollYAnim.running
      ? Number(root.scrollYAnim.to) : viewportFrame.contentY
    const afterY = Utils.clamp(beforeY - dy, 0, maxY)
    root._scrollDocBy(-dx, -dy)
    root._updateTabsForPointerScroll(afterY - beforeY)
    event.accepted = true
  }

  function panPressed(x, y) {
    if (!root.hasDoc) return
    root._stopScrollAnim()
    root._panStart = { x: viewportFrame.contentX, y: viewportFrame.contentY }
    root._panX = Number(x) || 0
    root._panY = Number(y) || 0
    root._panVX = 0
    root._panVY = 0
    root._panLastT = Date.now()
  }

  function panMoved(x, y) {
    if (root._panStart === null || root._panStart === undefined) return
    const maxY = Math.max(0, viewportFrame.contentHeight - viewportFrame.viewHeight)
    const maxX = Math.max(0, viewportFrame.contentWidth - viewportFrame.viewWidth)
    const px = Number(x) || 0
    const py = Number(y) || 0
    const dx = px - root._panX
    const dy = py - root._panY
    const prevX = viewportFrame.contentX
    const prevY = viewportFrame.contentY
    viewportFrame.contentX = Utils.clamp(root._panStart.x - dx, 0, maxX)
    viewportFrame.contentY = Utils.clamp(root._panStart.y - dy, 0, maxY)
    const now = Date.now()
    const dt = now - root._panLastT
    const appliedX = viewportFrame.contentX - prevX
    const appliedY = viewportFrame.contentY - prevY
    root._updateTabsForPointerScroll(appliedY)
    if (dt > 0 && dt < 120) {
      const instX = appliedX / dt
      const instY = appliedY / dt
      root._panVX = root._panVX * 0.35 + instX * 0.65
      root._panVY = root._panVY * 0.35 + instY * 0.65
    } else {
      root._panVX = 0
      root._panVY = 0
    }
    root._panLastT = now
  }

  function panReleased() {
    const hadPan = root._panStart !== null && root._panStart !== undefined
    const stale = Date.now() - Number(root._panLastT || 0) > 120
    const vx = stale ? 0 : root._panVX
    const vy = stale ? 0 : root._panVY
    root._panStart = null
    root._panVX = 0
    root._panVY = 0
    if (!hadPan || !root.hasDoc) return
    const speed = Math.hypot(vx, vy)
    if (speed < 0.12) return
    const maxY = Math.max(0, viewportFrame.contentHeight - viewportFrame.viewHeight)
    const maxX = Math.max(0, viewportFrame.contentWidth - viewportFrame.viewWidth)
    const duration = Math.min(650, Math.max(200, 220 + speed * 90))
    const targetY = Utils.clamp(viewportFrame.contentY + vy * duration / 3, 0, maxY)
    const targetX = Utils.clamp(viewportFrame.contentX + vx * duration / 3, 0, maxX)
    if (Math.abs(targetY - viewportFrame.contentY) > 0.5) {
      root.scrollYAnim.stop()
      root.scrollYAnim.duration = duration
      root.scrollYAnim.from = viewportFrame.contentY
      root.scrollYAnim.to = targetY
      root.scrollYAnim.restart()
    }
    if (Math.abs(targetX - viewportFrame.contentX) > 0.5) {
      root.scrollXAnim.stop()
      root.scrollXAnim.duration = duration
      root.scrollXAnim.from = viewportFrame.contentX
      root.scrollXAnim.to = targetX
      root.scrollXAnim.restart()
    }
  }

  function cursorForTool(toolId) {
    if (root._panStart !== null && root._panStart !== undefined) return Qt.ClosedHandCursor
    return Utils.cursorForTool(toolId, root.spaceHeld)
  }

  function cursorForPage(page) {
    if (root._panStart !== null && root._panStart !== undefined) return Qt.ClosedHandCursor
    const h = root.hoverRev
    if (h >= 0 && root.tool === "select" && root.hoverLink !== null
        && root.hoverLink !== undefined && Number(root.hoverLinkPage) === Number(page)) {
      if (String(root.hoverLink.uri ?? "") !== "" || Number(root.hoverLink.page) >= 0)
        return Qt.PointingHandCursor
    }
    return Utils.cursorForTool(root.tool, root.spaceHeld)
  }

  // --- rendering and overlays ------------------------------------------------

  function _mapSet(prop, key, value) {
    const cur = root[prop]
    const next = Object.assign({}, cur !== null && typeof cur === "object" ? cur : {})
    next[key] = value
    root[prop] = next
  }

  function bumpPageOverlay(page) {
    const p = Number(page)
    if (!isFinite(p) || p < 0) return
    root._mapSet("pageOverlayRevs", p, (Number(root.pageOverlayRevs[p]) || 0) + 1)
  }

  function bumpPageOverlays(pages) {
    const list = root._list(pages)
    for (let i = 0; i < list.length; i++) root.bumpPageOverlay(list[i])
  }

  function _overlaySize(page) {
    const ps = root.pageSizes[page]
    if (ps !== null && ps !== undefined) {
      const w = Number(ps.width)
      const h = Number(ps.height)
      if (w > 0 && h > 0) return { w: w, h: h }
    }
    const ov = root.pageOverlays[page]
    if (ov && root._isList(ov.size) && ov.size.length >= 2) {
      const w = Number(ov.size[0])
      const h = Number(ov.size[1])
      if (w > 0 && h > 0) return { w: w, h: h }
    }
    return { w: 595, h: 842 }
  }

  function _toCanonical(page, x, y) {
    const dim = root._pageDisplaySize(page)
    const size = root._overlaySize(page)
    const u = Utils.clamp(x / Math.max(1, dim.w), 0, 1)
    const v = Utils.clamp(y / Math.max(1, dim.h), 0, 1)
    return Geo.normToCanonical(u, v, size.w, size.h, root.viewRotation)
  }

  function ensurePageRender(page) {
    if (!root.hasDoc || page < 0 || page >= root.pageCount) return
    if (root._layoutTransition !== null) {
      if (root._deferredPageRenders[page] !== true) {
        const next = Object.assign({}, root._deferredPageRenders)
        next[page] = true
        root._deferredPageRenders = next
      }
      return
    }
    const dim = root._pageDisplaySize(page)
    const dpr = Math.max(1, Number(documentViewerWindow.devicePixelRatio) || 1)
    const quality = Math.max(1.75, dpr * 1.25)
    const targetWidth = Math.round(Math.min(3600, Math.max(280, dim.w * quality)))
    const key = vbDocumentViewer.requestPage(page, targetWidth, root.viewRotation, root.invertMode)
    if (key === "" || key === null || key === undefined) return
    const cached = vbDocumentViewer.hasCachedImage(key) === true
    if (root.pageKeys[page] === key && cached) return
    if (!cached && root.readyKeys[page] === key)
      root._mapSet("readyKeys", page, "")
    root._mapSet("pageKeys", page, key)
    root._mapSet("keyToPage", key, page)
    root._mapSet("keyIsThumb", key, false)
  }

  function ensurePageRenderLive(page) {
    if (!root.hasDoc || page < 0 || page >= root.pageCount) return
    const dim = root._pageDisplaySize(page)
    const dpr = Math.max(1, Number(documentViewerWindow.devicePixelRatio) || 1)
    const quality = Math.max(1, Math.min(1.2, dpr))
    const targetWidth = Math.round(Math.min(1400, Math.max(280, dim.w * quality)))
    const key = vbDocumentViewer.requestPageLive(page, targetWidth, root.viewRotation, root.invertMode)
    if (key === "" || key === null || key === undefined) return
    root._liveRenderPending = true
    root._mapSet("pageKeys", page, key)
    root._mapSet("keyToPage", key, page)
    root._mapSet("keyIsThumb", key, false)
  }

  function _applyLiveMoveStep(page) {
    const d = root.draft
    if (d === null || d === undefined || d.kind !== "moveAnnot"
        || d.liveMove !== true || Number(d.toPage) !== Number(d.page))
      return false
    const tx = Number(d.dx) || 0
    const ty = Number(d.dy) || 0
    const incX = tx - (Number(d.liveDx) || 0)
    const incY = ty - (Number(d.liveDy) || 0)
    if (Math.abs(incX) <= 0.001 && Math.abs(incY) <= 0.001) return false
    const res = vbDocumentViewer.moveAnnotationLive(Number(d.page), Number(d.index) || 0, incX, incY)
    if (res?.ok !== true) return false
    root.draft = Object.assign({}, d, { liveDx: tx, liveDy: ty })
    root.ensurePageRenderLive(Number(d.page))
    return true
  }

  function _applyLiveResizeStep(page) {
    const d = root.draft
    if (d === null || d === undefined || d.kind !== "resizeAnnot"
        || d.live !== true || !root._isList(d.rect) || d.rect.length < 4)
      return false
    const applied = d.liveRect
    if (root._isList(applied) && applied.length >= 4) {
      let same = true
      for (let i = 0; i < 4; i++) {
        if (Math.abs(Number(d.rect[i]) - Number(applied[i])) > 0.001) {
          same = false
          break
        }
      }
      if (same) return false
    }
    const rect = d.rect
    const proportional = root._annotAspectLocked(d.annot) || d.proportional === true
    const res = vbDocumentViewer.resizeAnnotationLive(Number(d.page), Number(d.index) || 0,
      rect[0], rect[1], rect[2], rect[3], proportional)
    if (res?.ok !== true) return false
    root.draft = Object.assign({}, d, { liveRect: rect.slice() })
    root.ensurePageRenderLive(Number(d.page))
    return true
  }

  function _flushPendingLiveDraft() {
    const d = root.draft
    if (d === null || d === undefined) return
    if (d.kind === "moveAnnot" && d.liveMove === true)
      root._applyLiveMoveStep(Number(d.page))
    else if (d.kind === "resizeAnnot" && d.live === true)
      root._applyLiveResizeStep(Number(d.page))
  }

  function ensureThumbRender(page) {
    if (!root.hasDoc || page < 0 || page >= root.pageCount) return
    const dpr = Math.max(1, Number(documentViewerWindow.devicePixelRatio) || 1)
    const key = vbDocumentViewer.requestThumbnail(page, Math.round(144 * Math.min(2.5, dpr)), root.invertMode)
    if (key === "" || key === null || key === undefined) return
    if (root.thumbKeys[page] === key) return
    root._mapSet("thumbKeys", page, key)
    root._mapSet("keyToPage", key, page)
    root._mapSet("keyIsThumb", key, true)
    if (vbDocumentViewer.hasCachedImage(key) === true && root.thumbReady[page] !== key)
      root._mapSet("thumbReady", page, key)
  }

  function _handlePageReady(key, overlays, error) {
    const k = String(key ?? "")
    if (k === "") return
    const thumb = root.keyIsThumb[k] === true
    const page = Number(root.keyToPage[k] ?? -1)
    if (page < 0 || page >= root.pageCount) return
    if (String(error ?? "") !== "") {
      console.warn("document-viewer: render failed for page " + (page + 1) + ": " + String(error))
      if (k.indexOf("-live") >= 0) root._liveRenderPending = false
      return
    }
    if (thumb) {
      if (root.thumbKeys[page] !== k) return
      root._mapSet("thumbReady", page, k)
      return
    }
    const isLive = k.indexOf("-live") >= 0
    if (isLive) {
      const d = root.draft
      const active = d !== null && d !== undefined
        && (Number(d.page) === page || Number(d.toPage) === page)
      if (!active) return
    } else if (root.pageKeys[page] !== k) {
      return
    }
    root._mapSet("pageOverlays", page,
      overlays !== null && overlays !== undefined && typeof overlays === "object"
        ? overlays : ({}))
    root._mapSet("readyKeys", page, k)
    const psel = root._pendingSelect
    if (psel !== null && psel !== undefined && Number(psel.page) === page) {
      const ov = root.pageOverlays[page]
      const idx = Number(psel.index)
      if (ov && root._isList(ov.annots) && idx >= 0 && idx < ov.annots.length) {
        root.selectedAnnot = { page: page, index: idx, annot: ov.annots[idx] }
        root._pendingSelect = null
      }
    } else if (root.selectedAnnot !== null && root.selectedAnnot !== undefined
               && Number(root.selectedAnnot.page) === page) {
      const ov = root.pageOverlays[page]
      const idx = Number(root.selectedAnnot.index)
      if (ov && root._isList(ov.annots) && idx >= 0 && idx < ov.annots.length)
        root.selectedAnnot = { page: page, index: idx, annot: ov.annots[idx] }
    }
    root.bumpPageOverlay(page)
    if (isLive) {
      root._liveRenderPending = false
      root._flushPendingLiveDraft()
    }
  }

  // Page-local refresh after an annotation edit: only the affected page(s)
  // repaint; image maps and layout state stay untouched.
  function _refreshAfterPageMutation(pages, keepSelection) {
    const list = Array.isArray(pages) ? pages : [pages]
    root._invalidateSelectionRequests()
    const keepSel = keepSelection === true ? root.selectedAnnot : null
    root.selectedAnnot = keepSel
    root.draft = null
    root.drag = null
    root._selectionPending = null
    root.selectionTimer.stop()
    root.hoverNote = null
    root._setHoverLink(-1, null)
    root.closeContextMenus()
    root.bumpPageOverlays(list)
    root._scheduleSessionSave()
  }

  // Refresh overlays after an edit. Annotation edits keep the old ready
  // images and overlays on screen until the new render arrives; only
  // structural page operations drop the image maps (and show placeholders).
  function _refreshAfterMutation(keepImages, keepSelection) {
    const keep = keepImages !== false
    const keepSel = keepSelection === true ? root.selectedAnnot : null
    if (!keep) {
      root.pageKeys = ({})
      root.readyKeys = ({})
      root.pageOverlays = ({})
      root.thumbKeys = ({})
      root.thumbReady = ({})
      root.keyToPage = ({})
      root.keyIsThumb = ({})
    }
    root._invalidateSelectionRequests()
    root.selectedAnnot = keepSel
    root.draft = null
    root.drag = null
    root._selectionPending = null
    root.selectionTimer.stop()
    root.hoverNote = null
    root._setHoverLink(-1, null)
    root.contextMenuOpen = false
    root.overlayRev++
    root.layoutRev++
    root._scheduleSessionSave()
  }

    function _quadRect(q) {
    return Utils.quadRect(q)
  }

  // Overlay painting lives in DocumentViewerOverlayPainter.js; kept as a thin forward
  // for callers that still go through the window holder.
  function paintPageOverlay(ctx, page, width, height) {
    OverlayPainter.paint(ctx, root, page, width, height)
  }

  // --- hit testing, pointer tools and selection ------------------------------

  function _widgetHit(page, x, y) {
    const ov = root.pageOverlays[page]
    if (!ov || !root._isList(ov.widgets)) return null
    const pad = 2 / Math.max(0.2, root.zoom)
    for (let i = ov.widgets.length - 1; i >= 0; i--) {
      const w = ov.widgets[i]
      if (w && root._isList(w.rect) && Geo.pointInRect(x, y, w.rect, pad))
        return { index: i, widget: w }
    }
    return null
  }

  function _annotQuadHit(a, x, y) {
    if (a === null || a === undefined || !root._isList(a.quads)) return false
    const t = String(a.type ?? "")
    if (t !== "highlight" && t !== "underline" && t !== "strikeout"
        && t !== "squiggly" && t !== "redact") return false
    const vpad = 1 / Math.max(0.2, root.zoom)
    for (let j = 0; j < a.quads.length; j++) {
      const r = root._quadRect(a.quads[j])
      if (r === null) continue
      if (x >= r[0] && x <= r[2] && y >= r[1] - vpad && y <= r[3] + vpad)
        return true
    }
    return false
  }

  function _noteRecentMarkup(page, quads) {
    const list = root._list(quads)
    const rects = []
    for (let i = 0; i < list.length; i++) {
      const r = root._quadRect(list[i])
      if (r !== null) rects.push(r)
    }
    if (rects.length > 0) {
      root._recentMarkup = { page: Number(page) || 0, rects: rects }
      root.recentMarkupTimer.restart()
    } else {
      root._recentMarkup = null
      root.recentMarkupTimer.stop()
    }
  }

  function _recentMarkupAt(page, x, y) {
    const m = root._recentMarkup
    if (m === null || m === undefined) return false
    if (Number(m.page) !== page || !root._isList(m.rects)) return false
    const vpad = 1 / Math.max(0.2, root.zoom)
    for (let i = 0; i < m.rects.length; i++) {
      const r = m.rects[i]
      if (x >= r[0] && x <= r[2] && y >= r[1] - vpad && y <= r[3] + vpad)
        return true
    }
    return false
  }

  function _annotHit(page, x, y) {
    const ov = root.pageOverlays[page]
    if (!ov || !root._isList(ov.annots)) return null
    const pad = 3 / Math.max(0.2, root.zoom)
    for (let i = ov.annots.length - 1; i >= 0; i--) {
      const a = ov.annots[i]
      if (!a) continue
      const t = String(a.type ?? "")
      if (t === "highlight" || t === "underline" || t === "strikeout"
          || t === "squiggly" || t === "redact") {
        if (root._annotQuadHit(a, x, y))
          return { index: i, annot: a }
        if (root._isList(a.quads) && a.quads.length > 0)
          continue
      }
      if (root._isList(a.rect) && Geo.pointInRect(x, y, a.rect, pad))
        return { index: i, annot: a }
    }
    return null
  }

  function _hitWidget(page, x, y) {
    const hit = root._widgetHit(page, x, y)
    return hit === null ? -1 : hit.index
  }

  function _annotResizable(annot) {
    if (annot === null || annot === undefined) return false
    const t = String(annot.type ?? "")
    return t === "square" || t === "circle" || t === "line" || t === "freetext"
      || t === "ink" || t === "stamp"
  }

  function _sameLink(a, b) {
    if (a === b) return true
    if (a === null || a === undefined || b === null || b === undefined) return false
    if (String(a.uri ?? "") !== String(b.uri ?? "")) return false
    const pa = Number(a.page), pb = Number(b.page)
    if ((isFinite(pa) ? pa : -1) !== (isFinite(pb) ? pb : -1)) return false
    const ar = root._isList(a.rect) ? a.rect : null
    const br = root._isList(b.rect) ? b.rect : null
    if (ar === null || br === null || ar.length < 4 || br.length < 4) return false
    for (let i = 0; i < 4; i++) {
      if (Math.abs(Number(ar[i]) - Number(br[i])) > 0.6) return false
    }
    return true
  }

  function _setHoverLink(page, link, sx, sy) {
    const nextPage = link !== null && link !== undefined ? Number(page) : -1
    const uri = link !== null && link !== undefined ? String(link.uri ?? "") : ""
    const targetPage = link !== null && link !== undefined ? Number(link.page) : -1
    const externalUrl = isFinite(targetPage) && targetPage >= 0 ? false
      : /^(https?|ftp):\/\//i.test(uri)
    const tip = uri !== "" && externalUrl
      ? { text: uri, x: Number(sx) || 0, y: Number(sy) || 0 } : null
    if (root._sameLink(link, root.hoverLink)
        && Number(root.hoverLinkPage) === nextPage) {
      if (tip !== null) {
        const cur = root.hoverLinkTip
        if (cur === null || cur === undefined || String(cur.text) !== tip.text
            || Number(cur.x) !== tip.x || Number(cur.y) !== tip.y)
          root.hoverLinkTip = tip
      } else if (root.hoverLinkTip !== null && root.hoverLinkTip !== undefined) {
        root.hoverLinkTip = null
      }
      return
    }
    const oldPage = Number(root.hoverLinkPage)
    root.hoverLink = link
    root.hoverLinkPage = nextPage
    root.hoverLinkTip = tip
    root.hoverRev++
    root.bumpPageOverlay(oldPage)
    root.bumpPageOverlay(nextPage)
  }

  function _annotRect(annot) {
    return Utils.annotRect(annot)
  }

  function _resizeHandlePoints(rect) {
    const x0 = rect[0], y0 = rect[1], x1 = rect[2], y1 = rect[3]
    const mx = (x0 + x1) / 2, my = (y0 + y1) / 2
    return {
      nw: [x0, y0], n: [mx, y0], ne: [x1, y0], e: [x1, my],
      se: [x1, y1], s: [mx, y1], sw: [x0, y1], w: [x0, my]
    }
  }

  function _resizeHandleAt(page, cx, cy) {
    const sa = root.selectedAnnot
    if (sa === null || sa === undefined || Number(sa.page) !== page || !sa.annot) return ""
    if (!root._annotResizable(sa.annot)) return ""
    const pts = root._resizeHandlePoints(root._annotRect(sa.annot))
    const tol = 8 / Math.max(0.2, root.zoom)
    let best = ""
    let bestDist = tol
    const order = ["nw", "ne", "se", "sw", "n", "e", "s", "w"]
    for (let i = 0; i < order.length; i++) {
      const name = order[i]
      const p = pts[name]
      const dist = Math.hypot(cx - p[0], cy - p[1])
      const limit = name.length === 2 ? bestDist * 1.15 : bestDist
      if (dist <= limit && (best === "" || dist < bestDist)) {
        best = name
        bestDist = dist
      }
    }
    return best
  }

  function _annotAspectLocked(annot) {
    if (annot === null || annot === undefined) return false
    if (annot.signature === true) return true
    const t = String(annot.type ?? "")
    return t === "stamp" && annot.imageStamp === true
      && annot.imageStretch !== true
  }

  function _resizeRectFor(d, cx, cy) {
    const rect = d.rect0
    const handle = String(d.handle ?? "")
    const size = root._overlaySize(Number(d.page) || 0)
    let x0 = rect[0], y0 = rect[1], x1 = rect[2], y1 = rect[3]
    const w = Math.max(1, x1 - x0)
    const h = Math.max(1, y1 - y0)
    const aspect = w / h
    const minSize = 6
    const locked = root._annotAspectLocked(d.annot) || d.proportional === true
    if (handle.length === 2 || locked) {
      const west = handle.indexOf("w") >= 0
      const east = handle.indexOf("e") >= 0
      const north = handle.indexOf("n") >= 0
      const south = handle.indexOf("s") >= 0
      const isEdge = handle.length === 1
      let ax = 0, ay = 0
      if (isEdge && (handle === "e" || handle === "w")) {
        ax = handle === "w" ? x1 : x0
        ay = (y0 + y1) / 2
      } else if (isEdge && (handle === "n" || handle === "s")) {
        ax = (x0 + x1) / 2
        ay = handle === "n" ? y1 : y0
      } else {
        ax = west ? x1 : x0
        ay = north ? y1 : y0
      }
      const dirX = handle === "e" || (handle.length === 2 && east) ? 1
        : (handle === "w" || (handle.length === 2 && west) ? -1 : 0)
      const dirY = handle === "s" || (handle.length === 2 && south) ? 1
        : (handle === "n" || (handle.length === 2 && north) ? -1 : 0)
      const minScale = Math.max(minSize / w, minSize / h)
      let wantScale = 1
      let sMax = 1
      if (isEdge && dirX !== 0) {
        wantScale = Math.max(minSize / w, Math.abs(cx - ax) / w)
        const maxW = dirX > 0 ? size.w - ax : ax
        const maxH = 2 * Math.min(ay, size.h - ay)
        sMax = Math.min(maxW / w, Math.max(0.0001, maxH / h))
      } else if (isEdge && dirY !== 0) {
        wantScale = Math.max(minSize / h, Math.abs(cy - ay) / h)
        const maxH = dirY > 0 ? size.h - ay : ay
        const maxW = 2 * Math.min(ax, size.w - ax)
        sMax = Math.min(maxH / h, Math.max(0.0001, maxW / w))
      } else {
        wantScale = Math.max(Math.abs(cx - ax) / w, Math.abs(cy - ay) / h)
        const maxW = dirX > 0 ? size.w - ax : ax
        const maxH = dirY > 0 ? size.h - ay : ay
        sMax = Math.min(maxW / w, maxH / h)
      }
      let s = Math.min(Math.max(wantScale, minScale), Math.max(0.0001, sMax))
      const nw = w * s, nh = h * s
      if (isEdge && dirX !== 0) {
        x0 = dirX > 0 ? ax : ax - nw
        x1 = dirX > 0 ? ax + nw : ax
        y0 = ay - nh / 2
        y1 = ay + nh / 2
      } else if (isEdge && dirY !== 0) {
        y0 = dirY > 0 ? ay : ay - nh
        y1 = dirY > 0 ? ay + nh : ay
        x0 = ax - nw / 2
        x1 = ax + nw / 2
      } else {
        x0 = dirX > 0 ? ax : ax - nw
        x1 = dirX > 0 ? ax + nw : ax
        y0 = dirY > 0 ? ay : ay - nh
        y1 = dirY > 0 ? ay + nh : ay
      }
      x0 = Utils.clamp(x0, 0, size.w)
      x1 = Utils.clamp(x1, 0, size.w)
      y0 = Utils.clamp(y0, 0, size.h)
      y1 = Utils.clamp(y1, 0, size.h)
      if (x1 - x0 < 2 || y1 - y0 < 2) return rect
      return [x0, y0, x1, y1]
    }
    if (handle === "n") {
      y0 = Utils.clamp(cy, 0, Math.max(0, y1 - minSize))
    } else if (handle === "s") {
      y1 = Utils.clamp(cy, Math.min(size.h, y0 + minSize), size.h)
    } else if (handle === "w") {
      x0 = Utils.clamp(cx, 0, Math.max(0, x1 - minSize))
    } else if (handle === "e") {
      x1 = Utils.clamp(cx, Math.min(size.w, x0 + minSize), size.w)
    }
    return [Math.max(0, x0), Math.max(0, y0), Math.min(size.w, x1), Math.min(size.h, y1)]
  }

  // Map a pointer position on `fromPage` (local page coordinates) to a
  // canonical point on whichever page is nearest, so an annotation can be
  // dragged across page boundaries with the Select tool.
  function _dropTargetAt(fromPage, x, y) {
    const cw = Math.max(viewportFrame.viewWidth, root.maxDispWidth + 48)
    const dimFrom = root._pageDisplaySize(fromPage)
    const tops = root._list(root.pageTops)
    const lefts = root._list(root.pageLefts)
    const topFrom = Number(tops[fromPage]) || 0
    const leftFrom = Number(lefts[fromPage] ?? ((cw - dimFrom.w) / 2))
    const contentX = leftFrom + Number(x)
    const contentY = topFrom + 12 + Number(y)
    let p = fromPage
    if (tops.length > 0) {
      let bestDist = Infinity
      for (let i = 0; i < root.pageCount && i < tops.length; i++) {
        const top = Number(tops[i]) || 0
        const dim = root._pageDisplaySize(i)
        const left = Number(lefts[i] ?? ((cw - dim.w) / 2))
        const y0 = top + 12
        const y1 = y0 + dim.h
        const dy = contentY < y0 ? y0 - contentY : (contentY > y1 ? contentY - y1 : 0)
        const dx = contentX < left ? left - contentX
          : (contentX > left + dim.w ? contentX - left - dim.w : 0)
        const dist = dx + dy
        if (dist < bestDist) { bestDist = dist; p = i }
      }
    }
    p = Utils.clamp(p, 0, Math.max(0, root.pageCount - 1))
    const dim = root._pageDisplaySize(p)
    const top = tops.length > 0 ? Number(tops[p]) || 0 : 0
    const left = Number(lefts[p] ?? ((cw - dim.w) / 2))
    const localX = Utils.clamp(contentX - left, 0, dim.w)
    const localY = Utils.clamp(contentY - (top + 12), 0, dim.h)
    const size = root._overlaySize(p)
    const c = Geo.normToCanonical(localX / Math.max(1, dim.w), localY / Math.max(1, dim.h),
      size.w, size.h, root.viewRotation)
    return { page: p, x: c[0], y: c[1] }
  }

  // --- context menus and hover tips ------------------------------------------

  function closeContextMenus() {
    if (typeof pageMenu !== "undefined" && pageMenu !== null) pageMenu.close()
    if (typeof tabMenu !== "undefined" && tabMenu !== null) tabMenu.close()
    if (typeof sidebarMenu !== "undefined" && sidebarMenu !== null) sidebarMenu.close()
    root.contextMenuOpen = false
    root.tabMenuOpen = false
    root.sidebarMenuOpen = false
  }

  function _openContextMenu(x, y, entries) {
    root.tabMenuOpen = false
    root.sidebarMenuOpen = false
    if (typeof tabMenu !== "undefined" && tabMenu !== null) tabMenu.close()
    if (typeof sidebarMenu !== "undefined" && sidebarMenu !== null) sidebarMenu.close()
    root.contextMenuEntries = entries
    root.contextMenuPoint = Qt.point(Number(x) || 0, Number(y) || 0)
    root.contextMenuOpen = true
    if (typeof pageMenu !== "undefined" && pageMenu !== null)
      pageMenu.openAt(Number(x) || 0, Number(y) || 0)
  }

  function _openSidebarPageMenu(page, x, y) {
    const p = Number(page)
    if (!root.hasDoc || !isFinite(p) || p < 0 || p >= root.pageCount) return
    root.contextMenuOpen = false
    root.tabMenuOpen = false
    if (typeof pageMenu !== "undefined" && pageMenu !== null) pageMenu.close()
    if (typeof tabMenu !== "undefined" && tabMenu !== null) tabMenu.close()
    root.sidebarMenuEntries = root._pageMenuEntries(p)
    root.sidebarMenuPoint = Qt.point(Number(x) || 0, Number(y) || 0)
    root.sidebarMenuOpen = true
    if (typeof sidebarMenu !== "undefined" && sidebarMenu !== null)
      sidebarMenu.openAt(Number(x) || 0, Number(y) || 0)
  }

  function _recentMenuEntries() {
    const files = root._list(root.recentFiles)
    const out = []
    for (let i = 0; i < files.length; i++) {
      const p = String(files[i] ?? "")
      if (p === "") continue
      out.push({
        id: "recent:" + p,
        label: root._fileName(p),
        icon: "file",
        payload: { act: "openRecent", path: p }
      })
    }
    if (out.length === 0)
      out.push({ label: "No recent documents", icon: "file", enabled: false })
    return out
  }

  function _linkMenuEntries(link) {
    return [
      { label: "Copy URL", icon: "copy", payload: { act: "copyUrl", link: link } },
      { label: "Open URL", icon: "link", payload: { act: "openUrl", link: link } }
    ]
  }

  function _ocrLanguages() {
    const src = root._list(root.ocrInfo?.languages)
    const out = []
    for (let i = 0; i < src.length; i++) {
      const code = String(src[i] ?? "")
      if (code !== "") out.push(code)
    }
    return out
  }

  function _effectiveOcrLanguage() {
    const code = String(root.ocrLanguage ?? "").trim()
    const langs = root._ocrLanguages()
    if (code !== "" && langs.indexOf(code) >= 0) return code
    return String(root.ocrInfo?.defaultLanguage ?? "")
  }

  function _ocrLanguageValue() {
    const code = String(root.ocrLanguage ?? "").trim()
    return root._ocrLanguages().indexOf(code) >= 0 ? code : ""
  }

  function _ocrLanguageLabel() {
    const langs = root._ocrLanguages()
    if (langs.length === 0) return "Not available"
    const code = root._ocrLanguageValue()
    if (code !== "") return code
    const fallback = String(root.ocrInfo?.defaultLanguage ?? "")
    return fallback !== "" ? "Automatic (" + fallback + ")" : "Automatic"
  }

  function _ocrLanguageEntries() {
    const langs = root._ocrLanguages()
    const out = [{ id: "", label: "Automatic",
      detail: String(root.ocrInfo?.defaultLanguage ?? "") }]
    for (let i = 0; i < langs.length; i++)
      out.push({ id: langs[i], label: langs[i] })
    return out
  }

  function _ocrStatusSummary() {
    const langs = root._ocrLanguages()
    if (langs.length === 0) return "No OCR language data installed"
    if (langs.length === 1) return "OCR ready · " + langs[0]
    return "OCR ready · " + langs.length + " languages"
  }

  function _refreshOcrInfo() {
    if (vbDocumentViewer === null || vbDocumentViewer === undefined) return
    const info = vbDocumentViewer.ocrInfo()
    root.ocrInfo = info !== null && typeof info === "object" ? info : ({})
  }

  function _refreshOcrDiagnostics() {
    root._refreshOcrInfo()
    if (vbDocumentViewer === null || vbDocumentViewer === undefined) return
    const report = vbDocumentViewer.ocrDiagnostics()
    root.ocrDiagnostics = report !== null && typeof report === "object" ? report : ({})
  }

  function _ocrDiagColor(state) {
    if (state === "healthy") return Ui.solid("green")
    if (state === "degraded") return Ui.solid("yellow")
    return Ui.solid("red")
  }

  function _ocrDiagSummaryColor(state) {
    if (state === "healthy") return Ui.solid("green")
    if (state === "partial") return Ui.solid("yellow")
    if (state === "degraded") return Ui.solid("red")
    return Ui.tint("foreground_1", 0.5)
  }

  function _ocrDiagSummaryLabel(state) {
    if (state === "healthy") return "Operational"
    if (state === "partial") return "Partially operational"
    if (state === "degraded") return "Degraded"
    return "Unknown"
  }

  function _ocrDiagCountRows() {
    const summary = root.ocrDiagnostics?.summary ?? ({})
    const counts = summary.counts ?? ({})
    const rows = []
    const states = ["healthy", "degraded", "missing", "blocked"]
    for (let i = 0; i < states.length; i++) {
      const count = Number(counts[states[i]] ?? 0)
      if (count > 0) rows.push({ state: states[i], count: count })
    }
    return rows
  }

  function _ocrDiagReport() {
    const summary = root.ocrDiagnostics?.summary ?? ({})
    const total = Number(summary.total ?? 0)
    const lines = ["OCR diagnostics", "",
      root._ocrDiagSummaryLabel(String(summary.state ?? "")) + " · " + total + " checks"]
    const counts = root._ocrDiagCountRows()
    if (counts.length > 0)
      lines.push(counts.map(row => row.count + " " + row.state).join("   "))
    const groups = root._list(root.ocrDiagnostics?.groups)
    for (let g = 0; g < groups.length; g++) {
      const group = groups[g]
      lines.push("", String(group.title ?? "").toUpperCase())
      const checks = root._list(group.checks)
      for (let c = 0; c < checks.length; c++) {
        const check = checks[c]
        const id = String(check.id ?? "")
        const description = String(check.description ?? "")
        let head = id
        if (description !== "") head += (head !== "" ? " · " : "") + description
        lines.push(head + " — " + String(check.state ?? ""))
        const message = String(check.message ?? "")
        if (message !== "") lines.push("  " + message)
        const details = root._list(check.details)
        for (let d = 0; d < details.length; d++)
          lines.push("  " + String(details[d] ?? ""))
        const impact = String(check.impact ?? "")
        if (impact !== "") lines.push("  Impact: " + impact)
        const resolution = String(check.resolution ?? "")
        if (resolution !== "") lines.push("  Resolution: " + resolution)
      }
    }
    return lines.join("\n") + "\n"
  }

  function _copyOcrDiagReport() {
    if (root._list(root.ocrDiagnostics?.groups).length === 0) return
    vbDocumentViewer.copyText(root._ocrDiagReport())
    root.notify("Diagnostics report copied")
  }

  function _startOcr(page) {
    if (!root.hasDoc || root.ocrBusy) return
    const p = Number(page)
    if (!isFinite(p) || p < 0 || p >= root.pageCount) return
    const id = String(vbDocumentViewer.startOcrWithLanguage(p, root._effectiveOcrLanguage()))
    if (id === "") {
      root.notifyError("Could not recognize text", "OCR is unavailable")
      return
    }
    root._ocrRequestId = id
    root.ocrBusy = true
    root.notify("Recognizing text...")
  }

  function _handleOcrFinished(requestId, page, ok, error) {
    if (String(requestId) !== root._ocrRequestId) return
    root._ocrRequestId = ""
    root.ocrBusy = false
    if (ok === true) {
      const p = Number(page)
      root.notify("Text recognized on page " + (isFinite(p) ? p + 1 : ""))
      root.bumpPageOverlay(p)
      if (String(root.searchQuery ?? "").trim() !== "") root._runSearchNow()
    } else {
      root.notifyError("Could not recognize text", String(error ?? "Unknown error"))
    }
  }

  function _pageMenuEntries(page) {
    const p = Number.isFinite(Number(page)) ? Number(page) : root.currentPage
    return [
      { label: "Rotate page clockwise", icon: "rotate-cw",
        enabled: root.editableDocument,
        payload: { act: "pageCommand", id: "rotatePageCW", page: p } },
      { label: "Rotate page counter-clockwise", icon: "rotate-ccw",
        enabled: root.editableDocument,
        payload: { act: "pageCommand", id: "rotatePageCCW", page: p } },
      { separator: true },
      { label: "Insert blank page after", icon: "plus",
        enabled: root.editableDocument,
        payload: { act: "pageCommand", id: "insertPage", page: p } },
      { label: "Move page up", icon: "arrow-down", iconRotation: 180,
        enabled: root.editableDocument && p > 0,
        payload: { act: "pageCommand", id: "movePageUp", page: p } },
      { label: "Move page down", icon: "arrow-down",
        enabled: root.editableDocument && p < root.pageCount - 1,
        payload: { act: "pageCommand", id: "movePageDown", page: p } },
      { label: "Delete page", icon: "trash", iconColor: "red",
        enabled: root.editableDocument && root.pageCount > 1,
        payload: { act: "pageCommand", id: "deletePage", page: p } },
      { separator: true },
      { label: "Apply all redactions", icon: "shredder",
        enabled: root.editableDocument && root.hasAnyRedactions,
        payload: { act: "pageCommand", id: "applyRedactions", page: p } },
      { separator: true },
      { label: "Recognize text (OCR)", icon: "text-input",
        enabled: root.hasDoc && !root.ocrBusy,
        payload: { act: "pageCommand", id: "ocrPage", page: p } }
    ]
  }

  function _openTabContextMenu(tabId, x, y) {
    const id = Number(tabId) || 0
    if (id <= 0) return
    const tabs = root._list(root.tabList)
    let tab = null
    for (let i = 0; i < tabs.length; i++) {
      if (tabs[i] !== null && tabs[i] !== undefined && Number(tabs[i].id) === id) {
        tab = tabs[i]
        break
      }
    }
    if (tab === null) return
    const path = String(tab.path ?? "")
    const pinned = root._tabPinned(path)
    root.contextMenuOpen = false
    root.sidebarMenuOpen = false
    if (typeof pageMenu !== "undefined" && pageMenu !== null) pageMenu.close()
    if (typeof sidebarMenu !== "undefined" && sidebarMenu !== null) sidebarMenu.close()
    root.tabMenuTabId = id
    root.tabMenuPoint = Qt.point(Number(x) || 0, Number(y) || 0)
    root.tabMenuEntries = [
      { label: pinned ? "Unpin tab" : "Pin tab", icon: "pin", enabled: path !== "",
        payload: { act: "pinTab", path: path } },
      { separator: true },
      { label: "Close tab", icon: "xmark", payload: { act: "closeTab", tabId: id } },
      { label: "Close other tabs", icon: "xmark", enabled: tabs.length > 1,
        payload: { act: "closeOtherTabs", tabId: id } },
      { label: "Discard all changes", icon: "undo-2", enabled: tab.dirty === true,
        payload: { act: "discardTab", tabId: id } }
    ]
    root.tabMenuOpen = true
    if (typeof tabMenu !== "undefined" && tabMenu !== null)
      tabMenu.openAt(Number(x) || 0, Number(y) || 0)
  }

  function closeOtherTabs(id) {
    const keep = Number(id) || 0
    const tabs = root._list(root.tabList).slice()
    for (let i = 0; i < tabs.length; i++) {
      const tid = Number(tabs[i]?.id) || 0
      if (tid > 0 && tid !== keep) root._closeTab(tid)
    }
    if (root.hasDoc && Number(vbDocumentViewer.activeTabId) !== keep) root._activateTab(keep)
  }

  function _selectionMenuEntries() {
    const entries = [
      { label: "Copy selected", icon: "copy", payload: { act: "copy" } },
      { separator: true },
      { label: "Highlight", icon: "highlighter", payload: { act: "markup", tool: "highlight" } },
      { label: "Underline", icon: "underline", payload: { act: "markup", tool: "underline" } },
      { label: "Strikeout", icon: "strikethrough", payload: { act: "markup", tool: "strikeout" } },
      { label: "Squiggly underline", icon: "squiggly", payload: { act: "markup", tool: "squiggly" } },
      { separator: true },
      { label: "Clear selection", icon: "xmark", payload: { act: "clear" } }
    ]
    return entries
  }

  function _annotMenuEntries(page, index, annot) {
    const a = annot ?? ({})
    const entries = []
    const type = String(a.type ?? "")
    const hasText = type === "note" || type === "freetext"
    const isImageStamp = type === "stamp" && a.imageStamp === true
    if (hasText) {
      entries.push({ label: "Edit text", icon: "pencil", payload: { act: "edit", page: page, index: index, annot: a } })
      entries.push({ label: "Copy text", icon: "copy", payload: { act: "copyText", text: String(a.text ?? "") } })
    }
    if (isImageStamp) {
      entries.push({ label: "Keep aspect ratio", indicator: "radio",
        checked: a.imageStretch !== true,
        payload: { act: "imageMode", page: page, index: index, stretch: false } })
      entries.push({ label: "Stretch to fill", indicator: "radio",
        checked: a.imageStretch === true,
        payload: { act: "imageMode", page: page, index: index, stretch: true } })
      entries.push({ separator: true })
      entries.push({ label: "Drop shadow", indicator: "check",
        checked: a.imageShadow === true,
        payload: { act: "imageShadow", page: page, index: index,
          shadow: a.imageShadow !== true } })
    }
    if (entries.length > 0)
      entries.push({ separator: true })
    entries.push({ label: "Delete", icon: "trash", iconColor: "red",
      payload: { act: "delete", page: page, index: index } })
    return entries
  }

  function _runContextAction(entry) {
    const payload = entry !== null && entry !== undefined ? entry.payload : null
    if (payload === null || payload === undefined) return
    const act = String(payload.act ?? "")
    if (act === "copy") {
      root.copySelection()
    } else if (act === "markup") {
      root._applyMarkupTypeToSelection(String(payload.tool ?? "highlight"))
    } else if (act === "clear") {
      root.clearSelection()
    } else if (act === "copyText") {
      const text = String(payload.text ?? "")
      if (text.trim() !== "") {
        vbDocumentViewer.copyText(text)
        root.notify("Copied annotation text")
      }
    } else if (act === "edit") {
      root.openEditAnnot(Number(payload.page) || 0, Number(payload.index) || 0, payload.annot)
    } else if (act === "color") {
      const page = Number(payload.page) || 0
      const res = vbDocumentViewer.setAnnotationColor(page,
        Number(payload.index) || 0, String(payload.color ?? ""))
      if (res?.ok === true) {
        root._markPageEdited(page)
        root._refreshAfterPageMutation(page)
      } else {
        root.notifyError("Could not change the annotation color",
          String(res?.error ?? "Unknown error"))
      }
    } else if (act === "imageMode") {
      const page = Number(payload.page) || 0
      const res = vbDocumentViewer.setImageStampMode(page,
        Number(payload.index) || 0, payload.stretch === true)
      if (res?.ok === true) {
        root._markPageEdited(page)
        root._refreshAfterPageMutation(page)
      } else {
        root.notifyError("Could not change the image size mode",
          String(res?.error ?? "Unknown error"))
      }
    } else if (act === "imageShadow") {
      const page = Number(payload.page) || 0
      const enable = payload.shadow === true
      const res = vbDocumentViewer.setImageShadow(page, Number(payload.index) || 0, enable)
      if (res?.ok === true) {
        root._markPageEdited(page)
        root._refreshAfterPageMutation(page, true)
        root.notify(enable ? "Drop shadow added" : "Drop shadow removed")
      } else {
        root.notifyError("Could not change drop shadow",
          String(res?.error ?? "Unknown error"))
      }
    } else if (act === "delete") {
      const page = Number(payload.page) || 0
      const res = vbDocumentViewer.deleteAnnotation(page,
        Number(payload.index) || 0)
      if (res?.ok === true) {
        root._markPageEdited(page)
        root._refreshAfterPageMutation(page)
      } else {
        root.notifyError("Could not delete annotation", String(res?.error ?? "Unknown error"))
      }
    } else if (act === "copyUrl") {
      const uri = String(payload.link?.uri ?? payload.url ?? "")
      if (uri !== "") {
        vbDocumentViewer.copyText(uri)
        root.notify("Copied URL")
      }
    } else if (act === "openUrl") {
      root._followLink(payload.link ?? { uri: String(payload.url ?? "") })
    } else if (act === "pageCommand") {
      const target = payload.page !== undefined ? Number(payload.page) : root.currentPage
      const id = String(payload.id ?? "")
      if (id === "deletePage") {
        root.requestDeletePage(target)
      } else if (id === "ocrPage") {
        root._startOcr(target)
      } else {
        if (isFinite(target) && target >= 0 && target < root.pageCount
            && target !== root.currentPage) {
          root.currentPage = target
          root._syncPageField()
          root._recomputeLayout(true)
        }
        root.runMenu(id)
      }
    } else if (act === "openRecent") {
      root.requestOpenPath(String(payload.path ?? ""))
    } else if (act === "pinTab") {
      root.togglePinnedTab(String(payload.path ?? ""))
    } else if (act === "closeTab") {
      root._closeTab(Number(payload.tabId) || 0)
    } else if (act === "closeOtherTabs") {
      root.closeOtherTabs(Number(payload.tabId) || 0)
    } else if (act === "discardTab") {
      root.requestDiscardTab(Number(payload.tabId) || 0)
    }
  }

  function _applyMarkupTypeToSelection(tool) {
    if (!root.hasSelectionText || root.selection === null) return false
    const quads = root._list(root.selection.quads)
    if (quads.length === 0) return false
    const page = Number(root.selection.page) || root.currentPage
    return root._applyMarkupQuads(page, tool, quads)
  }

  function pageRightClicked(page, x, y, sx, sy) {
    root.hoverNote = null
    root._setHoverLink(-1, null)
    if (!root.hasDoc || root.activeDialog !== "" || root.menuOpen
        || root.externalPickerOpen) return
    const p = root._toCanonical(page, x, y)
    const ah = root._annotHit(page, p[0], p[1])
    if (ah !== null) {
      root.selectedAnnot = { page: page, index: ah.index, annot: ah.annot }
      root.bumpPageOverlay(page)
      root._openContextMenu(sx, sy, root._annotMenuEntries(page, ah.index, ah.annot))
      return
    }
    const link = root._linkHit(page, p[0], p[1])
    if (link !== null && String(link.uri ?? "") !== "") {
      root._openContextMenu(sx, sy, root._linkMenuEntries(link))
      return
    }
    if (root.hasSelectionText) {
      root._openContextMenu(sx, sy, root._selectionMenuEntries())
      return
    }
    if (page >= 0 && page < root.pageCount) {
      if (root.currentPage !== page) {
        root.currentPage = page
        root._syncPageField()
        root.bumpPageOverlay(page)
      }
      root._openContextMenu(sx, sy, root._pageMenuEntries(page))
    } else if (root.contextMenuOpen) {
      root.closeContextMenus()
    }
  }

  function pageHovered(page, x, y, sx, sy) {
    if (!root.hasDoc || root.modalOpen || root.draft !== null) {
      if (root.hoverNote !== null) {
        root.hoverNote = null
        root.bumpPageOverlay(page)
      }
      root._setHoverLink(-1, null)
      return
    }
    const p = root._toCanonical(page, x, y)
    const link = root.tool === "select" ? root._linkHit(page, p[0], p[1]) : null
    root._setHoverLink(page, link, sx, sy)
    const ah = root._annotHit(page, p[0], p[1])
    if (ah !== null && String(ah.annot.type ?? "") === "note") {
      const text = String(ah.annot.text ?? "").trim()
      if (text !== "") {
        const cur = root.hoverNote
        if (cur !== null && cur !== undefined && cur.text === text
            && Number(cur.x) === Number(sx) && Number(cur.y) === Number(sy))
          return
        root.hoverNote = { text: text, x: Number(sx) || 0, y: Number(sy) || 0 }
        root.bumpPageOverlay(page)
        return
      }
    }
    if (root.hoverNote !== null) {
      root.hoverNote = null
      root.bumpPageOverlay(page)
    }
  }

  function pageHoverExited() {
    if (root.hoverNote !== null) {
      root.hoverNote = null
      root.bumpPageOverlay(root.currentPage)
    }
    root._setHoverLink(-1, null)
  }

  function _linkHit(page, x, y) {
    const ov = root.pageOverlays[page]
    if (!ov || !root._isList(ov.links)) return null
    const pad = 1 / Math.max(0.2, root.zoom)
    for (let i = ov.links.length - 1; i >= 0; i--) {
      const link = ov.links[i]
      if (link && root._isList(link.rect) && Geo.pointInRect(x, y, link.rect, pad))
        return link
    }
    return null
  }

  function _followLink(link) {
    if (link === null || link === undefined) return
    const targetPage = Number(link.page)
    if (isFinite(targetPage) && targetPage >= 0 && targetPage < root.pageCount) {
      root.goToPage(targetPage)
      return
    }
    const uri = String(link.uri ?? "")
    if (uri === "") return
    if (uri.charAt(0) === "#") {
      const at = uri.indexOf("page=")
      if (at >= 0) {
        const n = parseInt(uri.substring(at + 5), 10)
        if (!isNaN(n)) {
          root.goToPage(Math.max(0, n - 1))
          return
        }
      }
      return
    }
    Qt.openUrlExternally(uri)
  }

  function _hasPendingRedactions() {
    const map = root.pendingRedactions
    if (map === null || map === undefined) return false
    for (const key in map) {
      const list = map[key]
      if (root._isList(list) && list.length > 0) return true
    }
    return false
  }

  function discardPendingRedactions() {
    if (!root.hasDoc || !root._hasPendingRedactions()) return false
    const res = vbDocumentViewer.discardRedactions()
    if (res?.ok !== true) {
      root.notifyError("Could not discard redactions", String(res?.error ?? "Unknown error"))
      return false
    }
    root.pendingRedactions = ({})
    root._refreshAfterMutation(true)
    return true
  }

  function _cancelLiveResize() {
    if (!root._resizeLive) return
    root._resizeLive = false
    root._liveRenderPending = false
    const res = vbDocumentViewer.cancelResizeAnnotation()
    if (res?.ok === true && root.hasDoc)
      root._refreshAfterMutation(true)
  }

  function _cancelLiveMove() {
    if (!root._moveLive) return
    root._moveLive = false
    root._liveRenderPending = false
    const res = vbDocumentViewer.cancelMoveAnnotation()
    if (res?.ok === true && root.hasDoc)
      root._refreshAfterMutation(true)
  }

  function recolorSelectedAnnot(color) {
    const sa = root.selectedAnnot
    if (sa === null || sa === undefined || !root.selectedAnnotRecolorable) return false
    const page = Number(sa.page) || 0
    const index = Number(sa.index) || 0
    const res = vbDocumentViewer.setAnnotationColor(page, index, String(color ?? ""))
    if (res?.ok !== true) {
      root.notifyError("Could not change the annotation color",
        String(res?.error ?? "Unknown error"))
      return false
    }
    const old = sa.annot ?? {}
    root._markPageEdited(page)
    root.selectedAnnot = { page: page, index: index,
      annot: Object.assign({}, old, { color: String(color ?? "") }) }
    root._refreshAfterPageMutation(page, true)
    return true
  }

  function _moveSnap(page, d, rawDx, rawDy) {
    const rect = root._annotRect(d.originAnnot)
    const size = root._overlaySize(page)
    const thr = 6 / Math.max(0.2, root.zoom)
    let dx = Utils.clamp(rawDx, -rect[0], Math.max(-rect[0], size.w - rect[2]))
    let dy = Utils.clamp(rawDy, -rect[1], Math.max(-rect[1], size.h - rect[3]))
    let gridX = null
    let gridY = null
    let bestX = thr + 0.01
    let bestY = thr + 0.01
    const tryX = function(delta, guide) {
      if (Math.abs(delta) < bestX) {
        bestX = Math.abs(delta)
        dx = Utils.clamp(rawDx + delta, -rect[0], Math.max(-rect[0], size.w - rect[2]))
        gridX = guide
      }
    }
    const tryY = function(delta, guide) {
      if (Math.abs(delta) < bestY) {
        bestY = Math.abs(delta)
        dy = Utils.clamp(rawDy + delta, -rect[1], Math.max(-rect[1], size.h - rect[3]))
        gridY = guide
      }
    }
    const x0 = rect[0] + dx
    const x1 = rect[2] + dx
    const cx = (x0 + x1) / 2
    const y0 = rect[1] + dy
    const y1 = rect[3] + dy
    const cy = (y0 + y1) / 2
    tryX(-x0, 0)
    tryX(size.w - x1, size.w)
    tryX(size.w / 2 - cx, size.w / 2)
    tryY(-y0, 0)
    tryY(size.h - y1, size.h)
    tryY(size.h / 2 - cy, size.h / 2)
    // Snap element edges or center to the drawn 8-column / 12-row grid.
    for (let c = 1; c < 8; c++) {
      const gx = size.w * c / 8
      tryX(gx - x0, gx)
      tryX(gx - cx, gx)
      tryX(gx - x1, gx)
    }
    for (let r = 1; r < 12; r++) {
      const gy = size.h * r / 12
      tryY(gy - y0, gy)
      tryY(gy - cy, gy)
      tryY(gy - y1, gy)
    }
    const ov = root.pageOverlays[page]
    if (ov && root._isList(ov.annots)) {
      for (let i = 0; i < ov.annots.length; i++) {
        if (i === Number(d.index)) continue
        const a = ov.annots[i]
        if (!a || !root._isList(a.rect)) continue
        const r = root._annotRect(a)
        tryX(r[0] - x0, r[0])
        tryX(r[2] - x1, r[2])
        tryY(r[1] - y0, r[1])
        tryY(r[3] - y1, r[3])
      }
    }
    return { dx: dx, dy: dy, gridX: gridX, gridY: gridY }
  }

  function setTool(id) {
    root._applyTool(id, false)
  }

  function _applyTool(id, keepSelection) {
    const next = String(id ?? "select")
    let valid = false
    for (let i = 0; i < root.tools.length; i++) {
      if (root.tools[i].id === next) { valid = true; break }
    }
    if (!valid) return
    if (next === "signature" && root.hasDoc && !root.editableDocument) return
    const keep = keepSelection === true
    const discard = next !== "redact" && root._hasPendingRedactions()
    if (root._resizeLive) root._cancelLiveResize()
    if (root._moveLive) root._cancelLiveMove()
    if (!keep) root._pendingSelect = null
    root.tool = next
    root.draft = null
    root.drag = null
    root._selectionPending = null
    root.selectionTimer.stop()
    root._invalidateSelectionRequests()
    root.spaceHeld = false
    if (!keep) {
      root.selectedAnnot = null
      root.selection = null
    }
    root.hoverLink = null
    root.hoverLinkPage = -1
    if (discard) root.discardPendingRedactions()
    root.overlayRev++
    if (content !== null && content !== undefined)
      content.forceActiveFocus()
  }

  function pagePressed(page, x, y) {
    if (!root.hasDoc || root.modalOpen || root.spaceHeld || root.tool === "hand") return
    if (root.metadata?.isPdf === false && root.tool !== "select") {
      root.notify("This document format is view-only")
      return
    }
    if (root.hoverNote !== null) root.hoverNote = null
    const p = root._toCanonical(page, x, y)
    const cx = p[0]
    const cy = p[1]
    const tool = root.tool
    if (tool !== "select" && root.selectedAnnot !== null) {
      const selPage = Number(root.selectedAnnot.page)
      root.selectedAnnot = null
      root._pendingSelect = null
      root.bumpPageOverlay(selPage)
    }

    if (tool === "select") {
      const handle = root._resizeHandleAt(page, cx, cy)
      if (handle !== "") {
        const sa = root.selectedAnnot
        const rect0 = root._annotRect(sa.annot)
        const d0 = { kind: "resizeAnnot", page: page, index: Number(sa.index) || 0,
          annot: sa.annot, rect0: rect0, handle: handle, proportional: handle.length === 2 }
        root._resizeLive = false
        root.draft = Object.assign(d0, { rect: root._resizeRectFor(d0, cx, cy),
          bx: cx, by: cy, live: false })
        root.bumpPageOverlay(page)
        return
      }
      const wh = root._widgetHit(page, cx, cy)
      if (wh !== null) {
        root.activateWidget(page, wh.index)
        return
      }
      const ah = root._annotHit(page, cx, cy)
      if (ah !== null) {
        root._pendingSelect = null
        root.selectedAnnot = { page: page, index: ah.index, annot: ah.annot }
        const r = root._annotRect(ah.annot)
        const x0 = r[0], y0 = r[1], x1 = r[2], y1 = r[3]
        root._moveLive = false
        root.draft = { kind: "moveAnnot", page: page, index: ah.index,
          startX: cx, startY: cy, dx: 0, dy: 0,
          toPage: page, toX: cx, toY: cy,
          grabX: cx - x0, grabY: cy - y0,
          ghostW: Math.max(1, x1 - x0), ghostH: Math.max(1, y1 - y0),
          originAnnot: ah.annot, liveMove: false, liveDx: 0, liveDy: 0,
          gridX: null, gridY: null }
        const oldSel = root.selection
        root.selection = null
        root._invalidateSelectionRequests()
        root.bumpPageOverlay(page)
        if (oldSel !== null && oldSel !== undefined && Number(oldSel.page) !== page)
          root.bumpPageOverlay(Number(oldSel.page))
        return
      }
      root.selectedAnnot = null
      root._pendingSelect = null
      const oldSel = root.selection
      root.selection = null
      root._selectionPending = null
      root._invalidateSelectionRequests()
      root._pendingLink = root._linkHit(page, cx, cy)
      root.draft = { kind: "select", page: page, ax: cx, ay: cy, bx: cx, by: cy }
      root.bumpPageOverlay(page)
      if (oldSel !== null && oldSel !== undefined && Number(oldSel.page) !== page)
        root.bumpPageOverlay(Number(oldSel.page))
      return
    }

    // Tools that stay active after applying should select an existing
    // element instead of creating another one on top of it.
    if (tool === "highlight" || tool === "underline" || tool === "strikeout"
        || tool === "squiggly" || tool === "ink" || tool === "text"
        || tool === "note" || tool === "redact") {
      const markupTool = tool === "highlight" || tool === "underline"
        || tool === "strikeout" || tool === "squiggly"
      const existing = markupTool && root._recentMarkupAt(page, cx, cy)
        ? null : root._annotHit(page, cx, cy)
      if (existing !== null) {
        root.selectedAnnot = { page: page, index: existing.index, annot: existing.annot }
        root._applyTool("select", true)
        root.bumpPageOverlay(page)
        return
      }
    }

    if (tool === "eraser") {
      const ah = root._annotHit(page, cx, cy)
      if (ah !== null) {
        root.selectedAnnot = { page: page, index: ah.index, annot: ah.annot }
        root.deleteSelectedAnnot()
      }
      return
    }

    if (tool === "highlight" || tool === "underline" || tool === "strikeout" || tool === "squiggly") {
      root._selectionPending = null
      root.selectionTimer.stop()
      root._invalidateSelectionRequests()
      root.draft = { kind: "markup", page: page, tool: tool, ax: cx, ay: cy, bx: cx, by: cy,
        quads: [], rects: [], text: "" }
      root.bumpPageOverlay(page)
      return
    }

    if (tool === "ink") {
      root.draft = { kind: "ink", page: page, points: [[cx, cy]] }
      root.bumpPageOverlay(page)
      return
    }

    if (tool === "shape") {
      root.draft = { kind: "shape", page: page, ax: cx, ay: cy, bx: cx, by: cy,
        shapeType: root.shapeType }
      root.bumpPageOverlay(page)
      return
    }

    if (tool === "redact") {
      root.draft = { kind: "redact", page: page, ax: cx, ay: cy, bx: cx, by: cy }
      root.bumpPageOverlay(page)
      return
    }

    if (tool === "text") {
      root.draft = { kind: "textBox", page: page, ax: cx, ay: cy, bx: cx, by: cy }
      root.bumpPageOverlay(page)
      return
    }

    if (tool === "note") {
      root.dialogData = { page: page, x: cx, y: cy }
      root.dlgText = ""
      root.dlgAuthor = root.defaultNoteAuthor
      root.dlgColor = root.noteColor
      root.activeDialog = "note"
      return
    }

    if (tool === "signature") {
      if (!root.hasSignature) {
        root._sigPlace = { page: page, x: cx, y: cy }
        root.pendingSignatureWidget = null
        root.openSignatureDialog(false, true)
      } else {
        root._placeSignature(page, cx, cy)
      }
      return
    }

    if (tool === "image") {
      if (String(root.stampImagePath) === "") {
        root.openImagePicker()
        return
      }
      root._pasteImageAt(page, cx, cy, String(root.stampImagePath))
    }
  }

  function pageMoved(page, x, y) {
    if (!root.hasDoc || root.draft === null || root.draft === undefined) return
    if (Number(root.draft.page) !== page) return
    const p = root._toCanonical(page, x, y)
    const cx = p[0]
    const cy = p[1]
    const d = root.draft
    if (d.kind === "ink") {
      const pts = root._isList(d.points) ? d.points : []
      const last = pts.length > 0 ? pts[pts.length - 1] : null
      const minDist = 1.1 / Math.max(0.2, root.zoom)
      if (last !== null && Math.hypot(cx - last[0], cy - last[1]) < minDist) return
      const next = pts.slice()
      next.push([cx, cy])
      root.draft = Object.assign({}, d, { points: next })
      root.bumpPageOverlay(page)
      return
    }
    if (d.kind === "resizeAnnot") {
      const rect = root._resizeRectFor(d, cx, cy)
      let live = d.live === true
      if (!live) {
        const changed = root._isList(d.rect)
          && (Math.abs(rect[0] - d.rect[0]) > 0.01
            || Math.abs(rect[1] - d.rect[1]) > 0.01
            || Math.abs(rect[2] - d.rect[2]) > 0.01
            || Math.abs(rect[3] - d.rect[3]) > 0.01)
        if (changed) {
          const begun = vbDocumentViewer.beginResizeAnnotation(page, Number(d.index) || 0)
          if (begun?.ok === true) {
            live = true
            root._resizeLive = true
          }
        }
      }
      root.draft = Object.assign({}, d, { rect: rect, bx: cx, by: cy,
        live: live, liveRect: d.liveRect !== undefined ? d.liveRect : null })
      if (live && !root._liveRenderPending)
        root._applyLiveResizeStep(page)
      root.bumpPageOverlay(page)
      return
    }
    if (d.kind === "moveAnnot") {
      const drop = root._dropTargetAt(page, x, y)
      const same = drop.page === page
      const appliedX = Number(d.liveDx) || 0
      const appliedY = Number(d.liveDy) || 0
      let ddx = appliedX
      let ddy = appliedY
      let gridX = null
      let gridY = null
      let live = d.liveMove === true
      if (same) {
        const snap = root._moveSnap(page, d, drop.x - d.startX, drop.y - d.startY)
        ddx = snap.dx
        ddy = snap.dy
        gridX = snap.gridX
        gridY = snap.gridY
        const incX = ddx - appliedX
        const incY = ddy - appliedY
        if (Math.abs(incX) > 0.001 || Math.abs(incY) > 0.001) {
          if (!live) {
            const begun = vbDocumentViewer.beginMoveAnnotation(page, Number(d.index) || 0)
            if (begun?.ok === true) {
              live = true
              root._moveLive = true
            }
          }
        }
      }
      const oldToPage = Number(d.toPage)
      root.draft = Object.assign({}, d, {
        toPage: drop.page, toX: drop.x, toY: drop.y,
        dx: ddx, dy: ddy, gridX: gridX, gridY: gridY,
        liveMove: live, liveDx: appliedX, liveDy: appliedY
      })
      if (same && live && !root._liveRenderPending)
        root._applyLiveMoveStep(page)
      root.bumpPageOverlay(page)
      root.bumpPageOverlay(drop.page)
      if (isFinite(oldToPage) && oldToPage !== Number(drop.page))
        root.bumpPageOverlay(oldToPage)
      return
    }
    if (d.kind === "select" || d.kind === "markup" || d.kind === "shape"
        || d.kind === "redact" || d.kind === "textBox") {
      root.draft = Object.assign({}, d, { bx: cx, by: cy })
      if (d.kind === "select" || d.kind === "markup") {
        root._selectionPending = { page: page, ax: d.ax, ay: d.ay, bx: cx, by: cy }
        if (!root.selectionTimer.running) root.selectionTimer.start()
      }
      root.bumpPageOverlay(page)
    }
  }

  function pageReleased(page, x, y) {
    if (!root.hasDoc || root.draft === null || root.draft === undefined) return
    const d = root.draft
    if (Number(d.page) !== page) return
    const p = root._toCanonical(page, x, y)
    const cx = p[0]
    const cy = p[1]
    const dx = cx - (d.ax !== undefined ? d.ax : cx)
    const dy = cy - (d.ay !== undefined ? d.ay : cy)
    const dragLen = Math.hypot(dx, dy)

    if (d.kind === "select") {
      const clickThreshold = 2 / Math.max(0.2, root.zoom)
      const link = root._pendingLink
      root._pendingLink = null
      root.selectionTimer.stop()
      root._selectionPending = null
      root.draft = null
      if (dragLen < clickThreshold) {
        // A plain click must not select the character under the cursor;
        // word selection stays on double-click and range selection on drag.
        const oldSel = root.selection
        root._invalidateSelectionRequests()
        root.selection = null
        root.bumpPageOverlay(page)
        if (oldSel !== null && oldSel !== undefined && Number(oldSel.page) !== page)
          root.bumpPageOverlay(Number(oldSel.page))
        if (link !== null && link !== undefined)
          root._followLink(link)
        return
      }
      root._selectionPending = { page: page, ax: d.ax, ay: d.ay, bx: cx, by: cy }
      root._flushSelectionPreview(true)
      root.bumpPageOverlay(page)
      return
    }

    if (d.kind === "resizeAnnot") {
      const rect = root._isList(d.rect) ? d.rect : root._resizeRectFor(d, cx, cy)
      if (d.live === true || root._resizeLive) {
        root._resizeLive = false
        root._liveRenderPending = false
        root.draft = null
        root.bumpPageOverlay(page)
        if (d.live === true) {
          const applied = d.liveRect
          let same = root._isList(applied) && applied.length >= 4
          if (same) {
            for (let i = 0; i < 4; i++) {
              if (Math.abs(Number(rect[i]) - Number(applied[i])) > 0.001) {
                same = false
                break
              }
            }
          }
          if (!same) {
            const proportional = root._annotAspectLocked(d.annot) || d.proportional === true
            vbDocumentViewer.resizeAnnotationLive(page, Number(d.index) || 0,
              rect[0], rect[1], rect[2], rect[3], proportional)
          }
        }
        const ended = vbDocumentViewer.endResizeAnnotation()
        if (ended?.ok === true) {
          const sa = root.selectedAnnot
          if (sa !== null && sa !== undefined && Number(sa.page) === page)
            root.selectedAnnot = { page: page, index: Number(sa.index) || 0,
              annot: Object.assign({}, sa.annot ?? {}, { rect: rect }) }
          root._markPageEdited(page)
          root._refreshAfterPageMutation(page, true)
        } else {
          root.notifyError("Could not resize annotation",
            String(ended?.error ?? "Unknown error"))
        }
        return
      }
      const sa = root.selectedAnnot
      if (sa !== null && sa !== undefined && Number(sa.page) === page)
        root.selectedAnnot = { page: page, index: Number(sa.index) || 0,
          annot: Object.assign({}, sa.annot ?? {}, { rect: rect }) }
      root.draft = null
      root.bumpPageOverlay(page)
      const proportional = root._annotAspectLocked(d.annot) || d.proportional === true
      const res = vbDocumentViewer.resizeAnnotation(page, Number(d.index) || 0,
        rect[0], rect[1], rect[2], rect[3], proportional)
      if (res?.ok === true) {
        root._markPageEdited(page)
        root._refreshAfterPageMutation(page, true)
      } else {
        root.notifyError("Could not resize annotation", String(res?.error ?? "Unknown error"))
      }
      return
    }

    if (d.kind === "moveAnnot") {
      root.draft = null
      const drop = root._dropTargetAt(page, x, y)
      const index = Number(d.index) || 0
      if (drop.page !== page) {
        if (root._moveLive || d.liveMove === true) {
          root._moveLive = false
          root._liveRenderPending = false
          vbDocumentViewer.cancelMoveAnnotation()
        }
        root.bumpPageOverlay(page)
        root.bumpPageOverlay(drop.page)
        const size = root._overlaySize(drop.page)
        const nx = Utils.clamp(drop.x - Number(d.grabX || 0), 0,
          Math.max(0, size.w - Number(d.ghostW || 0)))
        const ny = Utils.clamp(drop.y - Number(d.grabY || 0), 0,
          Math.max(0, size.h - Number(d.ghostH || 0)))
        const res = vbDocumentViewer.moveAnnotationToPage(page, index, drop.page, nx, ny)
        if (res?.ok === true) {
          root._pendingSelect = { page: drop.page, index: index }
          root._markPageEdited(page)
          root._markPageEdited(drop.page)
          root._refreshAfterPageMutation([page, drop.page])
          root.notify("Moved to page " + (drop.page + 1))
        } else {
          root.notifyError("Could not move annotation", String(res?.error ?? "Unknown error"))
        }
        return
      }
      const mdx = Number(d.dx) || 0
      const mdy = Number(d.dy) || 0
      const minDist = 0.5 / Math.max(0.2, root.zoom)
      if (d.liveMove === true || root._moveLive) {
        root._moveLive = false
        root._liveRenderPending = false
        root.bumpPageOverlay(page)
        if (Math.hypot(mdx, mdy) < minDist) {
          const cancelled = vbDocumentViewer.cancelMoveAnnotation()
          if (cancelled?.ok === true) {
            root._refreshAfterPageMutation(page, true)
            root.ensurePageRender(page)
          }
          return
        }
        const incX = mdx - (Number(d.liveDx) || 0)
        const incY = mdy - (Number(d.liveDy) || 0)
        if (Math.abs(incX) > 0.001 || Math.abs(incY) > 0.001)
          vbDocumentViewer.moveAnnotationLive(page, index, incX, incY)
        const ended = vbDocumentViewer.endMoveAnnotation()
        if (ended?.ok === true) {
          const sa = root.selectedAnnot
          if (sa !== null && sa !== undefined && Number(sa.page) === page) {
            const r0 = root._annotRect(d.originAnnot)
            const nr = [r0[0] + mdx, r0[1] + mdy, r0[2] + mdx, r0[3] + mdy]
            root.selectedAnnot = { page: page, index: index,
              annot: Object.assign({}, sa.annot ?? d.originAnnot ?? {}, { rect: nr }) }
          }
          root._markPageEdited(page)
          root._refreshAfterPageMutation(page, true)
        } else {
          root.notifyError("Could not move annotation", String(ended?.error ?? "Unknown error"))
        }
        return
      }
      if (Math.hypot(mdx, mdy) < minDist) {
        root.bumpPageOverlay(page)
        return
      }
      const res = vbDocumentViewer.moveAnnotation(page, index, mdx, mdy)
      if (res?.ok === true) {
        const sa = root.selectedAnnot
        if (sa !== null && sa !== undefined && Number(sa.page) === page) {
          const r0 = root._annotRect(d.originAnnot)
          const nr = [r0[0] + mdx, r0[1] + mdy, r0[2] + mdx, r0[3] + mdy]
          root.selectedAnnot = { page: page, index: index,
            annot: Object.assign({}, sa.annot ?? d.originAnnot ?? {}, { rect: nr }) }
        }
        root._markPageEdited(page)
        root._refreshAfterPageMutation(page, true)
      } else {
        root.bumpPageOverlay(page)
        root.notifyError("Could not move annotation", String(res?.error ?? "Unknown error"))
      }
      return
    }

    if (d.kind === "markup") {
      root.selectionTimer.stop()
      root._selectionPending = null
      root.draft = null
      const minDist = 2 / Math.max(0.2, root.zoom)
      if (dragLen < minDist) {
        // Plain clicks do not highlight a word; drag a range or double-click
        // a word to apply markup.
        const oldSel = root.selection
        root._invalidateSelectionRequests()
        root.selection = null
        root.bumpPageOverlay(page)
        if (oldSel !== null && oldSel !== undefined && Number(oldSel.page) !== page)
          root.bumpPageOverlay(Number(oldSel.page))
        return
      }
      root._invalidateSelectionRequests()
      root.bumpPageOverlay(page)
      root._queueSelectionRequest({
        kind: "range",
        mode: "markupRelease",
        tool: d.tool,
        page: page,
        ax: d.ax,
        ay: d.ay,
        bx: cx,
        by: cy,
        final: true,
        generation: root._selectionGeneration
      })
      return
    }

    if (d.kind === "ink") {
      root.draft = null
      const pts = root._isList(d.points) ? d.points.slice() : []
      if (pts.length > 0) {
        const last = pts[pts.length - 1]
        if (Math.hypot(cx - last[0], cy - last[1]) > 0.01) pts.push([cx, cy])
      }
      root.bumpPageOverlay(page)
      if (pts.length < 2) return
      const width = Math.max(0.4, Number(root.inkWidth) / Math.max(0.2, root.zoom))
      const res = vbDocumentViewer.addInk(page, [pts], String(root.drawingColor), width, 0.95)
      if (res?.ok === true) {
        root._markPageEdited(page)
        root._refreshAfterPageMutation(page)
      } else {
        root.notifyError("Could not draw", String(res?.error ?? "Unknown error"))
      }
      return
    }

    if (d.kind === "shape") {
      root.draft = null
      const type = String(d.shapeType ?? root.shapeType)
      const minDist = 2 / Math.max(0.2, root.zoom)
      root.bumpPageOverlay(page)
      if (type !== "line" && type !== "arrow" && (Math.abs(dx) < minDist || Math.abs(dy) < minDist))
        return
      if (dragLen < minDist) return
      const width = Math.max(0.4, Number(root.inkWidth) / Math.max(0.2, root.zoom))
      const res = vbDocumentViewer.addShape(page, type, d.ax, d.ay, cx, cy,
        String(root.drawingColor), width, 1.0, root.shapeFill === true)
      if (res?.ok === true) {
        if (root.tool !== "select") root._applyTool("select", true)
        root._markPageEdited(page)
        root._refreshAfterPageMutation(page)
      } else {
        root.notifyError("Could not draw shape", String(res?.error ?? "Unknown error"))
      }
      return
    }

    if (d.kind === "redact") {
      root.draft = null
      const minDist = 2 / Math.max(0.2, root.zoom)
      root.bumpPageOverlay(page)
      if (Math.abs(dx) < minDist || Math.abs(dy) < minDist) return
      const x0 = Math.min(d.ax, cx)
      const y0 = Math.min(d.ay, cy)
      const x1 = Math.max(d.ax, cx)
      const y1 = Math.max(d.ay, cy)
      const res = vbDocumentViewer.addRedaction(page, x0, y0, x1, y1)
      if (res?.ok === true) {
        const next = Object.assign({}, root.pendingRedactions)
        const list = root._isList(next[page]) ? next[page].slice() : []
        list.push([x0, y0, x1, y1])
        next[page] = list
        root.pendingRedactions = next
        root._markPageEdited(page)
        root._refreshAfterPageMutation(page)
        root.notify("Redaction marked — choose Apply redactions to remove the content")
      } else {
        root.notifyError("Could not mark redaction", String(res?.error ?? "Unknown error"))
      }
      return
    }

    if (d.kind === "textBox") {
      root.draft = null
      root.bumpPageOverlay(page)
      const minDist = 3 / Math.max(0.2, root.zoom)
      let data = { page: page, x: d.ax, y: d.ay }
      let dragFontSize = root.fontSize > 0 ? root.fontSize : 16
      if (Math.hypot(cx - d.ax, cy - d.ay) >= minDist) {
        const w = Math.abs(cx - d.ax)
        const h = Math.abs(cy - d.ay)
        if (w >= 12 && h >= 10) {
          data = {
            page: page,
            x: Math.min(d.ax, cx), y: Math.min(d.ay, cy),
            w: Math.max(20, w), h: Math.max(16, h)
          }
          dragFontSize = Utils.clamp(Math.round(data.h / 1.9), 6, 144)
        }
      }
      root.dialogData = data
      root.dlgText = ""
      root.dlgFontSize = dragFontSize
      root.dlgColor = root.textColor
      root.activeDialog = "text"
      return
    }

    root.draft = null
    root.bumpPageOverlay(page)
  }

  function pageCanceled() {
    const affected = []
    if (root.draft !== null && root.draft !== undefined) {
      const dp = Number(root.draft.page)
      if (isFinite(dp)) affected.push(dp)
      const tp = Number(root.draft.toPage)
      if (isFinite(tp) && tp !== dp) affected.push(tp)
    }
    if (root.hoverLinkPage >= 0) affected.push(Number(root.hoverLinkPage))
    if (root._resizeLive) root._cancelLiveResize()
    if (root._moveLive) root._cancelLiveMove()
    root._invalidateSelectionRequests()
    root.draft = null
    root.drag = null
    root._pendingLink = null
    root._selectionPending = null
    root.selectionTimer.stop()
    root.hoverLink = null
    root.hoverLinkPage = -1
    root.bumpPageOverlays(affected)
  }

  function pageDoubleClicked(page, x, y) {
    if (!root.hasDoc || root.modalOpen) return
    const p = root._toCanonical(page, x, y)
    const wh = root._widgetHit(page, p[0], p[1])
    if (wh !== null) {
      root.activateWidget(page, wh.index)
      return
    }
    const tool = root.tool
    const markupTool = tool === "highlight" || tool === "underline"
      || tool === "strikeout" || tool === "squiggly"
    if (!(markupTool && root._recentMarkupAt(page, p[0], p[1]))) {
      const ah = root._annotHit(page, p[0], p[1])
      if (ah !== null) {
        root.openEditAnnot(page, ah.index, ah.annot)
        return
      }
    }
    if (tool === "select") {
      root.draft = null
      root._selectionPending = null
      root.selectionTimer.stop()
      root.bumpPageOverlay(page)
      root._requestWordSelection(page, p[0], p[1], "select", "")
      return
    }
    if (tool === "highlight" || tool === "underline" || tool === "strikeout"
        || tool === "squiggly") {
      root.draft = null
      root._selectionPending = null
      root.selectionTimer.stop()
      root.bumpPageOverlay(page)
      root._requestWordSelection(page, p[0], p[1], "markup", tool)
      return
    }
  }

  function _invalidateSelectionRequests() {
    root._selectionGeneration++
    root.selectionRequestId = ""
    root._selectionInFlight = false
    root._selectionQueued = null
    root._selectionMeta = null
    if (vbDocumentViewer !== null && vbDocumentViewer !== undefined)
      vbDocumentViewer.cancelSelection()
  }

  function _requestWordSelection(page, cx, cy, action, tool) {
    root._invalidateSelectionRequests()
    root._queueSelectionRequest({
      kind: "word",
      mode: action === "markup" ? "markupWord" : "select",
      tool: String(tool ?? ""),
      page: Number(page) || 0,
      x: Number(cx) || 0,
      y: Number(cy) || 0,
      generation: root._selectionGeneration
    })
  }

  function _queueSelectionRequest(request) {
    if (root._selectionInFlight) {
      root._selectionQueued = request
      return
    }
    root._selectionQueued = request
    root._pumpSelectionRequest()
  }

  function _pumpSelectionRequest() {
    if (root._selectionInFlight) return
    const req = root._selectionQueued
    if (req === null || req === undefined) return
    root._selectionQueued = null
    if (!root.hasDoc) return
    root._selectionInFlight = true
    root._selectionMeta = req
    let id = ""
    if (req.kind === "word") {
      id = String(vbDocumentViewer.requestWordSelection(Number(req.page) || 0,
        Number(req.x) || 0, Number(req.y) || 0))
    } else {
      id = String(vbDocumentViewer.requestTextSelection(Number(req.page) || 0,
        Number(req.ax) || 0, Number(req.ay) || 0,
        Number(req.bx) || 0, Number(req.by) || 0))
    }
    root.selectionRequestId = id
    if (id === "") {
      root._selectionInFlight = false
      root._selectionMeta = null
    }
  }

  function _handleSelectionFinished(requestId, result) {
    if (String(requestId) !== String(root.selectionRequestId)
        || !root._selectionInFlight)
      return
    const meta = root._selectionMeta
    root._selectionInFlight = false
    root._selectionMeta = null
    root.selectionRequestId = ""
    if (meta !== null && meta !== undefined
        && Number(meta.generation) === root._selectionGeneration)
      root._applySelectionResult(result, meta)
    root._pumpSelectionRequest()
  }

  function _applySelectionResult(res, meta) {
    const page = Number(meta.page) || 0
    const mode = String(meta.mode ?? "select")
    const ok = res !== null && res !== undefined && res.ok === true
    if (meta.kind === "word") {
      if (!ok) return
      const text = String(res.text ?? "")
      const rects = Utils.list(res.rects)
      const quads = Utils.list(res.quads)
      if (text.trim() === "" || rects.length === 0) return
      if (mode === "markupWord") {
        if (quads.length > 0)
          root._applyMarkupQuads(page, String(meta.tool ?? "highlight"), quads)
        return
      }
      const old = root.selection
      root.selectedAnnot = null
      root._pendingSelect = null
      root.selection = { page: page, text: text, quads: quads, rects: rects }
      root.bumpPageOverlay(page)
      if (old !== null && old !== undefined && Number(old.page) !== page)
        root.bumpPageOverlay(Number(old.page))
      if (root.copyOnSelect) root.copySelection()
      return
    }
    if (mode === "markupRelease") {
      root.bumpPageOverlay(page)
      const quads = ok ? Utils.list(res.quads) : []
      if (quads.length === 0) {
        root.notify("Select text to " + String(meta.tool ?? "highlight"))
        return
      }
      root._applyMarkupQuads(page, String(meta.tool ?? "highlight"), quads)
      return
    }
    if (!ok) return
    const text = String(res.text ?? "")
    const rects = Utils.list(res.rects)
    const quads = Utils.list(res.quads)
    const d = root.draft
    if (d !== null && d !== undefined && d.kind === "markup" && Number(d.page) === page) {
      root.draft = Object.assign({}, d, { quads: quads, rects: rects, text: text })
      root.bumpPageOverlay(page)
      return
    }
    const old = root.selection
    if (text.trim() === "" || rects.length === 0) {
      if (meta.final === true) root.selection = null
      root.bumpPageOverlay(page)
      if (old !== null && old !== undefined && Number(old.page) !== page)
        root.bumpPageOverlay(Number(old.page))
      return
    }
    root.selection = { page: page, text: text, quads: quads, rects: rects }
    root.bumpPageOverlay(page)
    if (old !== null && old !== undefined && Number(old.page) !== page)
      root.bumpPageOverlay(Number(old.page))
    if (meta.final === true && root.copyOnSelect) root.copySelection()
  }

  function _applyMarkupQuads(page, tool, quads) {
    const list = root._list(quads)
    if (list.length === 0) {
      root.notify("Select text to " + String(tool ?? "highlight"))
      return false
    }
    const opacity = tool === "highlight" ? 0.42 : 0.92
    const res = vbDocumentViewer.addMarkup(page, String(tool ?? "highlight"), list,
      String(root.markupColor), opacity)
    if (res?.ok === true) {
      root._noteRecentMarkup(page, list)
      const sel = root.selection
      root.selection = null
      if (res.unchanged === true) {
        root.bumpPageOverlay(page)
        if (sel !== null && sel !== undefined && Number(sel.page) !== page)
          root.bumpPageOverlay(Number(sel.page))
        return true
      }
      root._markPageEdited(page)
      root._refreshAfterPageMutation(page)
      return true
    }
    root.notifyError("Could not add annotation", String(res?.error ?? "Unknown error"))
    return false
  }

  function _flushSelectionPreview(final) {
    const pending = root._selectionPending
    if (pending === null || pending === undefined) return
    root._selectionPending = null
    if (!root.hasDoc) return
    const page = Number(pending.page) || 0
    root._queueSelectionRequest({
      kind: "range",
      mode: "select",
      page: page,
      ax: Number(pending.ax) || 0,
      ay: Number(pending.ay) || 0,
      bx: Number(pending.bx) || 0,
      by: Number(pending.by) || 0,
      final: final === true,
      generation: root._selectionGeneration
    })
  }

  function clearSelection() {
    const old = root.selection
    root._invalidateSelectionRequests()
    root.selection = null
    root._selectionPending = null
    root.selectionTimer.stop()
    if (old !== null && old !== undefined)
      root.bumpPageOverlay(Number(old.page))
    else
      root.bumpPageOverlay(root.currentPage)
  }

  function copySelection() {
    if (!root.hasSelectionText) return
    vbDocumentViewer.copyText(String(root.selection.text))
    root.notify("Copied " + String(root.selection.text).length + " characters")
  }

  function highlightSelection() {
    if (!root.hasSelectionText || root.selection === null) return
    const quads = root._list(root.selection.quads)
    if (quads.length === 0) return
    const page = Number(root.selection.page) || root.currentPage
    const res = vbDocumentViewer.addMarkup(page, "highlight", quads, String(root.markupColor), 0.42)
    if (res?.ok === true) {
      const sel = root.selection
      root.selection = null
      if (res.unchanged === true) {
        root.bumpPageOverlay(page)
        if (sel !== null && sel !== undefined && Number(sel.page) !== page)
          root.bumpPageOverlay(Number(sel.page))
      } else {
        root._markPageEdited(page)
        root._refreshAfterPageMutation(page)
      }
    } else {
      root.notifyError("Could not highlight", String(res?.error ?? "Unknown error"))
    }
  }

  // --- annotations, signatures and dialogs ----------------------------------

  function _colorString(c) {
    if (c === null || c === undefined) return "#ffd54a"
    if (typeof c === "string") return c
    const s = String(c)
    return /^#[0-9a-fA-F]{6,8}$/.test(s) ? s : "#ffd54a"
  }

  function openEditAnnot(page, index, annot) {
    const p = Number(page) || 0
    const idx = Number(index) || 0
    const a = annot !== null && annot !== undefined ? annot : ({})
    const t = String(a.type ?? "")
    if (t === "note") {
      root.openNoteEditor(p, idx, a)
      return
    }
    root.selectedAnnot = { page: p, index: idx, annot: a }
    if (t !== "freetext" && t !== "stamp") {
      root.bumpPageOverlay(p)
      return
    }
    root.dialogData = { page: p, index: idx, type: t, annot: a }
    root.dlgText = String(a.text ?? "")
    root.dlgColor = root._colorString(a.color)
    root.activeDialog = "editAnnot"
  }

  function commitEditAnnot() {
    const page = Number(root.dialogData.page)
    const index = Number(root.dialogData.index)
    if (!isFinite(page) || !isFinite(index)) {
      root.cancelDialog()
      return
    }
    const old = root.dialogData.annot ?? {}
    let ok = true
    let err = ""
    let changed = false
    if (root.editAnnotHasText) {
      const text = String(root.dlgText ?? "")
      if (text !== String(old.text ?? "")) {
        const res = vbDocumentViewer.setAnnotationContents(page, index, text)
        if (res?.ok !== true) {
          ok = false
          err = String(res?.error ?? "Could not update the annotation text")
        } else {
          changed = true
        }
      }
    }
    if (ok) {
      const nextColor = String(root.dlgColor ?? "").toLowerCase()
      const oldColor = root._colorString(old.color).toLowerCase()
      if (nextColor !== "" && nextColor !== oldColor) {
        const res = vbDocumentViewer.setAnnotationColor(page, index, nextColor)
        if (res?.ok !== true) {
          ok = false
          err = String(res?.error ?? "Could not change the annotation color")
        } else {
          changed = true
        }
      }
    }
    if (!ok) {
      root.notifyError("Could not edit annotation", err)
      return
    }
    root.cancelDialog()
    if (changed) {
      root._markPageEdited(page)
      root._refreshAfterPageMutation(page)
    }
  }

  function deleteEditAnnot() {
    const page = Number(root.dialogData.page)
    const index = Number(root.dialogData.index)
    root.cancelDialog()
    if (!isFinite(page) || !isFinite(index)) return
    const res = vbDocumentViewer.deleteAnnotation(page, index)
    if (res?.ok === true) {
      root._markPageEdited(page)
      root._refreshAfterPageMutation(page)
    } else {
      root.notifyError("Could not delete annotation", String(res?.error ?? "Unknown error"))
    }
  }

  function deleteSelectedAnnot() {
    const sa = root.selectedAnnot
    if (sa === null || sa === undefined) return false
    const page = Number(sa.page) || 0
    const index = Number(sa.index) || 0
    const res = vbDocumentViewer.deleteAnnotation(page, index)
    if (res?.ok === true) {
      root._markPageEdited(page)
      root._refreshAfterPageMutation(page)
      return true
    }
    root.notifyError("Could not delete annotation", String(res?.error ?? "Unknown error"))
    return false
  }

  function openSignatureDialog(fromWidget, keepPlace) {
    if (keepPlace !== true) root._sigPlace = null
    if (fromWidget !== true) root.pendingSignatureWidget = null
    root.dialogData = {}
    root.dlgText = String(root.signatureText ?? "")
    root.dlgStyle = String(root.signatureStyle ?? "script")
    root.dlgColor = String(root.signatureColor ?? "#1d1d1d")
    root.dlgSigKind = root.signatureKind === "drawn" ? "drawn"
      : (root.signatureKind === "key" ? "key" : "typed")
    root.dlgStrokes = root._deepList(root.signatureStrokes)
    root.dlgSigAspect = root.signatureAspect > 0.2 ? root.signatureAspect : 3.0
    root.dlgKeyCert = String(root.signatureCertPath ?? "")
    root.dlgKeyKey = String(root.signatureKeyPath ?? "")
    root.dlgKeyPassword = String(root.signatureKeyPassword ?? "")
    root.dlgKeyReason = String(root.signatureKeyReason ?? "")
    root.dlgKeyLocation = String(root.signatureKeyLocation ?? "")
    root.dlgKeySubject = root.signatureKeyValid ? String(root.signatureKeySubject ?? "") : ""
    root.dlgKeyError = ""
    root.dlgSavedIndex = -1
    root.sigRev++
    root.activeDialog = "signature"
  }

  function sigPickKind(kind) {
    root.dlgSigKind = kind === "drawn" ? "drawn"
      : (kind === "key" ? "key" : "typed")
    root.dlgSavedIndex = -1
    root.dlgKeyError = ""
    root.sigRev++
  }

  function pickSigningCert() {
    root._startPicker("Choose signing certificate", [
      { name: "Certificate files - PKCS#12 or PEM",
        globs: ["*.p12", "*.pfx", "*.pem", "*.crt", "*.cer"] }
    ], root.dlgKeyCert !== "" ? root.dlgKeyCert : Paths.home + "/", false, function(chosen) {
      if (chosen !== "") {
        root.dlgKeyCert = chosen
        root.dlgKeySubject = ""
        root.dlgKeyError = ""
      }
    })
  }

  function pickSigningKey() {
    root._startPicker("Choose private key", [
      { name: "Private key files - PEM or DER",
        globs: ["*.pem", "*.key", "*.der"] }
    ], root.dlgKeyKey !== "" ? root.dlgKeyKey : Paths.home + "/", false, function(chosen) {
      if (chosen !== "") {
        root.dlgKeyKey = chosen
        root.dlgKeySubject = ""
        root.dlgKeyError = ""
      }
    })
  }

  function selectSavedSignature(index) {
    const lib = root._list(root.signatureLibrary)
    const i = Number(index)
    if (!(i >= 0 && i < lib.length)) return
    const item = lib[i] ?? ({})
    root.dlgSavedIndex = i
    root.dlgSigKind = String(item.kind ?? "typed") === "drawn" ? "drawn" : "typed"
    root.dlgText = String(item.text ?? "")
    root.dlgStyle = String(item.style ?? "script")
    root.dlgColor = String(item.color ?? root.dlgColor)
    root.dlgStrokes = root._deepList(item.strokes)
    root.dlgSigAspect = Number(item.aspect) > 0.2 ? Number(item.aspect) : 3.0
    root.sigRev++
  }

  function removeSavedSignature(index) {
    const lib = root._list(root.signatureLibrary).slice()
    const i = Number(index)
    if (!(i >= 0 && i < lib.length)) return
    lib.splice(i, 1)
    root.signatureLibrary = lib
    if (root.dlgSavedIndex === i) root.dlgSavedIndex = -1
    else if (root.dlgSavedIndex > i) root.dlgSavedIndex--
    root._persistPrefs()
    root.sigRev++
  }

  function openSignatureFromSettings(index) {
    root.openSignatureDialog(false, false)
    const i = Number(index)
    if (i >= 0) {
      root.selectSavedSignature(i)
    } else {
      root.dlgSavedIndex = -1
      root.dlgText = ""
      root.dlgStrokes = []
      root.sigRev++
    }
  }

  function signatureMatchesCurrent(item) {
    if (item === null || item === undefined) return false
    const kind = root.signatureKind === "drawn" ? "drawn" : "typed"
    const current = {
      kind: kind,
      text: kind === "typed" ? String(root.signatureText ?? "") : "",
      style: String(root.signatureStyle ?? "script"),
      color: String(root.signatureColor ?? "#1d1d1d"),
      strokes: kind === "drawn" ? root._deepList(root.signatureStrokes) : [],
      aspect: Number(root.signatureAspect) > 0.2 ? Number(root.signatureAspect) : 3.0
    }
    return root._signatureFingerprint(current) === root._signatureFingerprint(item)
  }

  function useSavedSignature(index) {
    const lib = root._list(root.signatureLibrary)
    const i = Number(index)
    if (!(i >= 0 && i < lib.length)) return false
    const item = lib[i] ?? ({})
    const kind = String(item.kind ?? "typed") === "drawn" ? "drawn" : "typed"
    root.signatureKind = kind
    if (kind === "drawn") {
      root.signatureStrokes = root._deepList(item.strokes)
      root.signatureAspect = Number(item.aspect) > 0.2 ? Number(item.aspect) : 3.0
    } else {
      root.signatureText = String(item.text ?? "")
    }
    root.signatureStyle = String(item.style ?? "script")
    root.signatureColor = String(item.color ?? "#1d1d1d")
    root._persistPrefs()
    root.sigRev++
    root.notify("Signature selected")
    return true
  }

  function sigUndoStroke() {
    const strokes = root._deepList(root.dlgStrokes)
    if (strokes.length === 0) return
    root.dlgStrokes = strokes.slice(0, strokes.length - 1)
    root.dlgSavedIndex = -1
    root.sigRev++
  }

  function sigStrokeStart(u, v) {
    const strokes = root._deepList(root.dlgStrokes)
    const next = strokes.slice()
    next.push([[Utils.clamp(Number(u) || 0, 0, 1), Utils.clamp(Number(v) || 0, 0, 1)]])
    root.dlgStrokes = next
    root.dlgSavedIndex = -1
    root.sigRev++
  }

  function sigStrokeMove(u, v) {
    const strokes = root._deepList(root.dlgStrokes)
    if (strokes.length === 0) return
    const lastStroke = root._list(strokes[strokes.length - 1])
    if (lastStroke.length === 0) return
    const last = root._list(lastStroke[lastStroke.length - 1])
    const uu = Utils.clamp(Number(u) || 0, 0, 1)
    const vv = Utils.clamp(Number(v) || 0, 0, 1)
    if (Math.hypot(uu - Number(last[0]), vv - Number(last[1])) < 0.004) return
    const next = strokes.slice()
    const stroke = lastStroke.slice()
    stroke.push([uu, vv])
    next[next.length - 1] = stroke
    root.dlgStrokes = next
    root.sigRev++
  }

  function clearSignatureDraft() {
    root.dlgStrokes = []
    root.dlgSavedIndex = -1
    root.sigRev++
  }

  function _placeSignature(page, cx, cy) {
    if (root.signatureKind === "drawn") return root._placeDrawnSignature(page, cx, cy)
    if (root.signatureKind === "key") return root._placeKeySignature(page, cx, cy, 0, 0)
    return root._placeTypedSignature(page, cx, cy)
  }

  function _placeKeySignature(page, cx, cy, customW, customH) {
    if (!root.hasDoc || root.signatureKind !== "key" || !root.signatureKeyValid) return false
    const size = root._overlaySize(page)
    const w = Number(customW) > 0 ? Number(customW)
      : Math.min(210, Math.max(130, size.w * 0.4))
    const h = Number(customH) > 0 ? Number(customH) : Math.max(42, w * 0.34)
    const x = Utils.clamp(cx - w / 2, 0, Math.max(0, size.w - w))
    const y = Utils.clamp(cy - h / 2, 0, Math.max(0, size.h - h))
    const res = vbDocumentViewer.addDigitalSignature(page, x, y, w, h,
      String(root.signatureCertPath), String(root.signatureKeyPath),
      String(root.signatureKeyPassword), String(root.signatureKeyReason),
      String(root.signatureKeyLocation))
    if (res?.ok === true) {
      if (root.tool !== "select") root._applyTool("select", true)
      root.selectedAnnot = null
      root._markPageEdited(page)
      root._refreshAfterPageMutation(page)
      root.notify("Digital signature added. Save to finalize it.")
      return true
    }
    root.notifyError("Could not add digital signature",
      String(res?.error ?? "Unknown error"))
    return false
  }

  function _placeTypedSignature(page, cx, cy) {
    if (!root.hasDoc || String(root.signatureText).trim() === "") return false
    const size = root._overlaySize(page)
    const w = Math.min(210, Math.max(110, size.w * 0.4))
    const h = Math.max(36, w * 0.34)
    const x = Utils.clamp(cx - w / 2, 0, Math.max(0, size.w - w))
    const y = Utils.clamp(cy - h / 2, 0, Math.max(0, size.h - h))
    const res = vbDocumentViewer.addTypedSignature(page, x, y, w, h, String(root.signatureText),
      String(root.signatureStyle), String(root.signatureColor))
    if (res?.ok === true) {
      if (root.tool !== "select") root._applyTool("select", true)
      root._pendingSelect = { page: page, index: Number(res.index) || 0 }
      root.selectedAnnot = null
      root._markPageEdited(page)
      root._refreshAfterPageMutation(page)
      root.notify("Signature placed")
      return true
    }
    root.notifyError("Could not place signature", String(res?.error ?? "Unknown error"))
    return false
  }

  function _placeDrawnSignature(page, cx, cy) {
    if (!root.hasDoc) return false
    const strokesSrc = root._deepList(root.signatureStrokes)
    if (!root._hasStroke(strokesSrc)) return false
    const size = root._overlaySize(page)
    const aspect = Math.max(1.2, Math.min(6, Number(root.signatureAspect) || 3.0))
    const w = Math.min(230, Math.max(120, size.w * 0.42))
    const h = Math.max(32, w / aspect)
    const x = Utils.clamp(cx - w / 2, 0, Math.max(0, size.w - w))
    const y = Utils.clamp(cy - h / 2, 0, Math.max(0, size.h - h))
    const out = []
    for (let i = 0; i < strokesSrc.length; i++) {
      const src = root._list(strokesSrc[i])
      if (src.length < 2) continue
      const dst = []
      for (let j = 0; j < src.length; j++) {
        const pt = root._list(src[j])
        const u = Utils.clamp(Number(pt[0]) || 0, 0, 1)
        const v = Utils.clamp(Number(pt[1]) || 0, 0, 1)
        dst.push([x + u * w, y + v * h])
      }
      out.push(dst)
    }
    if (out.length === 0) return false
    const res = vbDocumentViewer.addSignatureInk(page, out, String(root.signatureColor), 1.8, 0.95)
    if (res?.ok === true) {
      if (root.tool !== "select") root._applyTool("select", true)
      root._pendingSelect = { page: page, index: Number(res.index) || 0 }
      root.selectedAnnot = null
      root._markPageEdited(page)
      root._refreshAfterPageMutation(page)
      root.notify("Signature placed")
      return true
    }
    root.notifyError("Could not place signature", String(res?.error ?? "Unknown error"))
    return false
  }

  function commitSignatureDialog() {
    if (!root.signatureDraftReady) return
    const kind = root.dlgSigKind === "drawn" ? "drawn"
      : (root.dlgSigKind === "key" ? "key" : "typed")
    const widgetRef = root.pendingSignatureWidget
    const placeRef = root._sigPlace
    if (kind === "key") {
      const cert = String(root.dlgKeyCert ?? "").trim()
      const key = String(root.dlgKeyKey ?? "").trim()
      const pass = String(root.dlgKeyPassword ?? "")
      if (!root.signingSupported) {
        root.dlgKeyError = "Key signing needs OpenSSL support in this build."
        return
      }
      if (cert === "") {
        root.dlgKeyError = "Choose a certificate file."
        return
      }
      root.dlgKeyError = ""
      const check = vbDocumentViewer.validateSigningKey(cert, key, pass)
      if (check?.ok !== true) {
        root.dlgKeyError = String(check?.error ?? "Could not unlock the signing key.")
        return
      }
      root.signatureKind = "key"
      root.signatureCertPath = cert
      root.signatureKeyPath = key
      root.signatureKeyPassword = pass
      root.signatureKeyReason = String(root.dlgKeyReason ?? "").trim()
      root.signatureKeyLocation = String(root.dlgKeyLocation ?? "").trim()
      root.signatureKeySubject = String(check.subject ?? "")
      root.signatureKeyValid = true
      root._persistPrefs()
      root.cancelDialog()
      if (widgetRef !== null && widgetRef !== undefined) {
        const wPage = Number(widgetRef.page) || 0
        const ov = root.pageOverlays[wPage]
        let cx = root._overlaySize(wPage).w / 2
        let cy = root._overlaySize(wPage).h / 2
        let ww = 0, hh = 0
        if (ov && root._isList(ov.widgets) && Number(widgetRef.index) >= 0
            && Number(widgetRef.index) < ov.widgets.length) {
          const r = ov.widgets[Number(widgetRef.index)].rect
          if (root._isList(r) && r.length >= 4) {
            cx = (Number(r[0]) + Number(r[2])) / 2
            cy = (Number(r[1]) + Number(r[3])) / 2
            ww = Number(r[2]) - Number(r[0])
            hh = Number(r[3]) - Number(r[1])
          }
        }
        root._placeKeySignature(wPage, cx, cy, ww, hh)
      } else if (placeRef !== null && placeRef !== undefined) {
        root._placeKeySignature(Number(placeRef.page) || 0,
          Number(placeRef.x) || 0, Number(placeRef.y) || 0, 0, 0)
      }
      return
    }
    const text = String(root.dlgText ?? "").trim()
    const strokes = root._deepList(root.dlgStrokes)
    if (kind === "typed" && text === "") return
    if (kind === "drawn" && !root._hasStroke(strokes)) return
    const widget = root.pendingSignatureWidget
    const place = root._sigPlace
    root.signatureKind = kind
    if (kind === "typed") {
      root.signatureText = text
    } else {
      root.signatureStrokes = strokes
      root.signatureAspect = Number(root.dlgSigAspect) > 0.2 ? Number(root.dlgSigAspect) : 3.0
    }
    root.signatureStyle = String(root.dlgStyle ?? "script")
    root.signatureColor = String(root.dlgColor ?? "#1d1d1d")
    const item = {
      kind: kind,
      text: kind === "typed" ? root.signatureText : "",
      style: root.signatureStyle,
      color: root.signatureColor,
      strokes: kind === "drawn" ? root._deepList(root.signatureStrokes) : [],
      aspect: root.signatureAspect
    }
    const lib = root._list(root.signatureLibrary).slice()
    const editAt = Number(root.dlgSavedIndex)
    if (editAt >= 0 && editAt < lib.length) {
      lib[editAt] = item
    } else {
      const fp = root._signatureFingerprint(item)
      let at = -1
      for (let i = 0; i < lib.length; i++) {
        if (root._signatureFingerprint(lib[i]) === fp) { at = i; break }
      }
      if (at >= 0) lib.splice(at, 1)
      lib.unshift(item)
      if (lib.length > 12) lib.length = 12
    }
    root.signatureLibrary = lib
    root._persistPrefs()
    root.cancelDialog()
    if (widget !== null && widget !== undefined) {
      const wPage = Number(widget.page) || 0
      if (kind === "typed") {
        const res = vbDocumentViewer.setWidgetValue(wPage, Number(widget.index) || 0, text)
        if (res?.ok === true) {
          root._refreshAfterPageMutation(wPage)
          root.notify("Signature field filled")
        } else {
          root.notifyError("Could not fill signature field",
            String(res?.error ?? "Unknown error"))
        }
      } else {
        const ov = root.pageOverlays[wPage]
        let cx = root._overlaySize(wPage).w / 2
        let cy = root._overlaySize(wPage).h / 2
        if (ov && root._isList(ov.widgets) && Number(widget.index) >= 0
            && Number(widget.index) < ov.widgets.length) {
          const r = ov.widgets[Number(widget.index)].rect
          if (root._isList(r) && r.length >= 4) {
            cx = (Number(r[0]) + Number(r[2])) / 2
            cy = (Number(r[1]) + Number(r[3])) / 2
          }
        }
        root._placeDrawnSignature(wPage, cx, cy)
      }
      return
    }
    if (place !== null && place !== undefined)
      root._placeSignature(Number(place.page) || 0, Number(place.x) || 0, Number(place.y) || 0)
  }

  function commitTextDialog() {
    const text = String(root.dlgText ?? "").trim()
    if (text === "") return
    const page = Number(root.dialogData.page)
    if (!isFinite(page)) { root.cancelDialog(); return }
    const size = root._overlaySize(page)
    const fs = Math.max(6, Number(root.dlgFontSize) || 16)
    const dw = Number(root.dialogData.w)
    const dh = Number(root.dialogData.h)
    let w = (isFinite(dw) && dw >= 20) ? dw
      : Utils.clamp(fs * Math.max(4, text.length * 0.58) + fs, 80, Math.max(100, size.w * 0.75))
    let h = (isFinite(dh) && dh >= 16) ? dh : Math.max(fs * 1.9, 28)
    w = Math.min(w, Math.max(24, size.w))
    h = Math.min(h, Math.max(20, size.h))
    const x = Utils.clamp(Number(root.dialogData.x) || 0, 0, Math.max(0, size.w - w))
    const y = Utils.clamp(Number(root.dialogData.y) || 0, 0, Math.max(0, size.h - h))
    const res = vbDocumentViewer.addFreeText(page, x, y, w, h, text, fs, String(root.dlgColor))
    if (res?.ok === true) {
      root.cancelDialog()
      root._pendingSelect = { page: page, index: Number(res.index) || 0 }
      root._markPageEdited(page)
      root._refreshAfterPageMutation(page)
      root.notify("Text box added")
    } else {
      root.notifyError("Could not add text", String(res?.error ?? "Unknown error"))
    }
  }

  function commitNoteDialog() {
    if (root.activeDialog === "noteEdit") {
      root.saveNoteEditor()
      return
    }
    const text = String(root.dlgText ?? "").trim()
    if (text === "") return
    const page = Number(root.dialogData.page)
    if (!isFinite(page)) { root.cancelDialog(); return }
    const res = vbDocumentViewer.addNoteWithAuthor(page, Number(root.dialogData.x) || 0,
      Number(root.dialogData.y) || 0, text, String(root.dlgColor),
      String(root.dlgAuthor ?? "").trim())
    if (res?.ok === true) {
      root.cancelDialog()
      root._pendingSelect = { page: page, index: Number(res.index) || 0 }
      root._markPageEdited(page)
      root._refreshAfterPageMutation(page)
      root.notify("Note added")
    } else {
      root.notifyError("Could not add note", String(res?.error ?? "Unknown error"))
    }
  }

  function openNoteEditor(page, index, annot) {
    const a = annot ?? {}
    root.noteEditPage = Number(page) || 0
    root.noteEditIndex = Number(index) || 0
    root.noteEditText = String(a.text ?? "")
    root.noteEditAuthor = String(a.author ?? "")
    root.dlgText = root.noteEditText
    root.dlgAuthor = root.noteEditAuthor
    root.dlgColor = root._colorString(a.color ?? root.noteColor)
    root.selectedAnnot = { page: root.noteEditPage, index: root.noteEditIndex, annot: a }
    root.activeDialog = "noteEdit"
    root.bumpPageOverlay(root.noteEditPage)
  }

  function closeNoteEditor() {
    root.activeDialog = ""
    root.dialogData = {}
  }

  function saveNoteEditor() {
    const text = String(root.dlgText ?? root.noteEditText ?? "").trim()
    if (text === "") return
    const page = root.noteEditPage
    const index = root.noteEditIndex
    const author = String(root.dlgAuthor ?? root.noteEditAuthor ?? "").trim()
    const res = vbDocumentViewer.setAnnotationDetails(page, index, text, author)
    if (res?.ok === true) {
      root.cancelDialog()
      root._pendingSelect = { page: page, index: index }
      root._markPageEdited(page)
      root._refreshAfterPageMutation(page, true)
      root.notify("Note updated")
    } else {
      root.notifyError("Could not update note", String(res?.error ?? "Unknown error"))
    }
  }

  function deleteNoteEditor() {
    const page = root.noteEditPage
    const index = root.noteEditIndex
    const res = vbDocumentViewer.deleteAnnotation(page, index)
    if (res?.ok === true) {
      root.cancelDialog()
      root._markPageEdited(page)
      root._refreshAfterPageMutation(page)
      root.notify("Note deleted")
    } else {
      root.notifyError("Could not delete note", String(res?.error ?? "Unknown error"))
    }
  }

  function formWidgetIsText() {
    return root.formWidgetType === "text"
  }

  function formWidgetIsChoice() {
    return root.formWidgetType === "combo" || root.formWidgetType === "list"
  }

  function formWidgetIsToggle() {
    return root.formWidgetType === "checkbox" || root.formWidgetType === "radio"
  }

  function formWidgetUnsupported() {
    const t = root.formWidgetType
    return t !== "text" && t !== "combo" && t !== "list"
      && t !== "checkbox" && t !== "radio"
  }

  function formWidgetOnValue() {
    const w = root.dialogData.widget
    if (w && w.onValue !== undefined && String(w.onValue) !== "") return String(w.onValue)
    return "Yes"
  }

  function activateWidget(page, index) {
    if (!root.hasDoc) return
    const ov = root.pageOverlays[page]
    if (!ov || !root._isList(ov.widgets) || index < 0 || index >= ov.widgets.length) return
    const w = ov.widgets[index]
    if (!w) return
    if (w.readonly === true) {
      root.notify("This field is read-only")
      return
    }
    const type = String(w.type ?? "")
    if (type === "signature") {
      root.pendingSignatureWidget = { page: page, index: index }
      root._sigPlace = null
      root.openSignatureDialog(true, false)
      return
    }
    root.dialogData = { page: page, index: index, widget: w }
    root.dlgText = String(w.value ?? "")
    root.activeDialog = "form"
  }

  function setWidgetValueAndClose(value) {
    const page = Number(root.dialogData.page)
    const index = Number(root.dialogData.index)
    if (!isFinite(page) || !isFinite(index)) { root.cancelDialog(); return }
    const res = vbDocumentViewer.setWidgetValue(page, index, String(value ?? ""))
    if (res?.ok === true) {
      root.cancelDialog()
      root._markPageEdited(page)
      root._refreshAfterPageMutation(page)
    } else {
      root.notifyError("Could not update field", String(res?.error ?? "Unknown error"))
    }
  }

  function commitFormDialog() {
    if (!root.formWidgetIsText()) return
    root.setWidgetValueAndClose(root.dlgText)
  }

  function openPropertiesDialog() {
    const m = root.metadata || {}
    const sigRes = vbDocumentViewer.documentSignatures()
    root.signatureList = root._isList(sigRes?.signatures)
      ? sigRes.signatures : []
    root.metaDraft = {
      title: String(m.title ?? ""),
      author: String(m.author ?? ""),
      subject: String(m.subject ?? ""),
      keywords: String(m.keywords ?? ""),
      creator: String(m.creator ?? ""),
      producer: String(m.producer ?? "")
    }
    root.activeDialog = "properties"
  }

  function setMetaDraft(key, text) {
    const next = Object.assign({}, root.metaDraft)
    next[String(key)] = String(text ?? "")
    root.metaDraft = next
  }

  function commitProperties() {
    const res = vbDocumentViewer.setMetadata(root.metaDraft)
    if (res?.ok === true) {
      root.cancelDialog()
      root.refreshInfo(true)
      root.notify("Document properties saved")
    } else {
      root.notifyError("Could not save properties", String(res?.error ?? "Unknown error"))
    }
  }

  // --- pages, undo/redo and redactions ---------------------------------------

  function rotatePageBy(delta) {
    if (!root.hasDoc) return false
    const res = vbDocumentViewer.rotatePage(root.currentPage, Number(delta) || 90)
    if (res?.ok === true) {
      root._resetSearchResults()
      root._markPageEdited(root.currentPage)
      root.refreshInfo(true)
      root._refreshAfterMutation(true)
      root.notify("Page rotated")
      return true
    }
    root.notifyError("Could not rotate page", String(res?.error ?? "Unknown error"))
    return false
  }

  function insertBlankPage() {
    if (!root.hasDoc) return false
    const at = Math.min(root.pageCount, root.currentPage + 1)
    const res = vbDocumentViewer.insertBlankPage(at)
    if (res?.ok === true) {
      root.pendingRedactions = ({})
      root._resetSearchResults()
      root._shiftEditedAfterInsert(at)
      root.currentPage = at
      root.refreshInfo(true)
      root._refreshAfterMutation(false)
      root._syncPageField()
      root._markPageEdited(at)
      root.notify("Blank page inserted")
      return true
    }
    root.notifyError("Could not insert page", String(res?.error ?? "Unknown error"))
    return false
  }

  function _askConfirm(title, message, confirmLabel, action, data) {
    root.dialogData = {
      title: String(title ?? "Confirm"),
      message: String(message ?? ""),
      confirmLabel: String(confirmLabel ?? "Confirm"),
      action: String(action ?? ""),
      data: data !== null && data !== undefined ? data : {}
    }
    root.activeDialog = "confirm"
  }

  function requestDeletePage(page) {
    if (!root.hasDoc || root.pageCount <= 1) return false
    const p = Utils.clamp(Number(page) || root.currentPage, 0, root.pageCount - 1)
    root._askConfirm("Delete page",
      "Delete page " + (p + 1) + "? This cannot be undone from the file unless you undo or discard the change.",
      "Delete page", "deletePage", { page: p })
    return true
  }

  function requestDiscardTab(tabId) {
    const id = Number(tabId) || Number(vbDocumentViewer.activeTabId) || 0
    if (id <= 0) return false
    const tabs = root._list(root.tabList)
    let dirty = id === Number(vbDocumentViewer.activeTabId) ? root.dirty === true : false
    for (let i = 0; i < tabs.length; i++) {
      if (tabs[i] && Number(tabs[i].id) === id) dirty = tabs[i].dirty === true
    }
    if (!dirty) return false
    root._askConfirm("Discard all changes",
      "Discard all changes in this tab? This removes every edit made since the document was opened or saved.",
      "Discard all changes", "discardTab", { tabId: id })
    return true
  }

  function confirmAccepted() {
    const data = root.dialogData
    const action = String(data.action ?? "")
    const payload = data.data ?? {}
    root.activeDialog = ""
    root.dialogData = {}
    if (action === "deletePage") {
      root.deletePageAt(Number(payload.page) || 0)
    } else if (action === "discardTab") {
      root.discardTabChanges(Number(payload.tabId) || 0)
    }
  }

  function deleteCurrentPage() {
    if (!root.hasDoc || root.pageCount <= 1) return false
    return root.requestDeletePage(root.currentPage)
  }

  function deletePageAt(page) {
    if (!root.hasDoc || root.pageCount <= 1) return false
    const p = Utils.clamp(Number(page) || 0, 0, root.pageCount - 1)
    const res = vbDocumentViewer.deletePage(p)
    if (res?.ok === true) {
      root.pendingRedactions = ({})
      root._resetSearchResults()
      root._shiftEditedAfterDelete(p)
      root.refreshInfo(false)
      root.currentPage = Math.min(root.currentPage, Math.max(0, root.pageCount - 1))
      root._refreshAfterMutation(false)
      root._syncPageField()
      root.notify("Page deleted")
      return true
    }
    root.notifyError("Could not delete page", String(res?.error ?? "Unknown error"))
    return false
  }

  function movePageBy(delta) {
    if (!root.hasDoc) return false
    const from = root.currentPage
    const to = from + (Number(delta) || 0)
    if (to < 0 || to >= root.pageCount || to === from) return false
    return root.movePageTo(from, to)
  }

  function movePageTo(from, to) {
    if (!root.editableDocument) return false
    const a = Math.round(Number(from))
    const b = Math.round(Number(to))
    if (!isFinite(a) || !isFinite(b) || a < 0 || b < 0 || a >= root.pageCount
        || b >= root.pageCount || a === b) return false
    const res = vbDocumentViewer.movePage(a, b)
    if (res?.ok === true) {
      root.pendingRedactions = ({})
      root._resetSearchResults()
      root._remapEditedAfterMove(a, b)
      root.currentPage = b
      root.refreshInfo(true)
      root._refreshAfterMutation(false)
      root._syncPageField()
      root.notify("Page " + (a + 1) + " moved to " + (b + 1))
      return true
    }
    root.notifyError("Could not move page", String(res?.error ?? "Unknown error"))
    return false
  }

  function applyRedactionsCurrent() { return root.applyRedactionsAll() }

  function applyRedactionsAll() {
    if (!root.hasDoc || !root.hasAnyRedactions) return false
    const pages = []
    const pending = root.pendingRedactions
    for (const key in pending) {
      const list = pending[key]
      if (root._isList(list) && list.length > 0) pages.push(Number(key))
    }
    const overlays = root.pageOverlays
    for (const key in overlays) {
      if (root.pageHasRedactions(Number(key)) && pages.indexOf(Number(key)) < 0)
        pages.push(Number(key))
    }
    const res = vbDocumentViewer.applyRedactionsAll()
    if (res?.ok === true) {
      root.pendingRedactions = ({})
      for (let i = 0; i < pages.length; i++) root._markPageEdited(pages[i])
      root._resetSearchResults()
      root.refreshInfo(false)
      root._refreshAfterMutation(false)
      root.notify("Redactions applied")
      return true
    }
    root.notifyError("Could not apply redactions", String(res?.error ?? "Unknown error"))
    return false
  }

  function undo() {
    if (!root.hasDoc) return false
    const res = vbDocumentViewer.undo()
    if (res?.ok !== true) {
      if (String(res?.error ?? "") !== "Nothing to undo")
        root.notifyError("Could not undo", String(res?.error ?? "Unknown error"))
      return false
    }
    root.pendingRedactions = ({})
    root.selection = null
    root._clearEditedPages()
    root._resetSearchResults()
    root.refreshInfo(false)
    root._refreshAfterMutation(false)
    return true
  }

  function redo() {
    if (!root.hasDoc) return false
    const res = vbDocumentViewer.redo()
    if (res?.ok !== true) {
      if (String(res?.error ?? "") !== "Nothing to redo")
        root.notifyError("Could not redo", String(res?.error ?? "Unknown error"))
      return false
    }
    root.pendingRedactions = ({})
    root.selection = null
    root._clearEditedPages()
    root._resetSearchResults()
    root.refreshInfo(false)
    root._refreshAfterMutation(false)
    return true
  }

  // --- search -----------------------------------------------------------------

  function _rebuildSearchIndex() {
    const idx = {}
    const list = root._list(root.searchMatches)
    for (let i = 0; i < list.length; i++) {
      const m = list[i]
      if (m === null || m === undefined) continue
      const page = Number(m.page) || 0
      const entries = idx[page] !== undefined ? idx[page] : []
      entries.push({ match: m, index: i })
      idx[page] = entries
    }
    root.searchByPage = idx
  }

  function _resetSearchResults() {
    root.searchTimer.stop()
    vbDocumentViewer.cancelSearch()
    root.searching = false
    root.activeSearchId = ""
    root.searchMatches = []
    root.searchByPage = ({})
    root.searchCount = 0
    root.searchTruncated = false
    root.activeMatch = -1
    root.searchRev++
  }

  function onSearchEdited(text) {
    root.searchQuery = String(text ?? "")
    if (root.searchQuery.trim() === "") {
      root._resetSearchResults()
      return
    }
    root.activeMatch = -1
    root.searchTimer.restart()
  }

  function onSearchAccepted(text) {
    root.searchQuery = String(text ?? "")
    root.searchTimer.stop()
    if (root.searchQuery.trim() === "") {
      root._resetSearchResults()
      return
    }
    root._runSearchNow()
  }

  function onSearchEscape() {
    root.searchQuery = ""
    root._resetSearchResults()
    if (content !== null && content !== undefined)
      content.forceActiveFocus()
  }

  function _runSearchNow() {
    if (!root.hasDoc) return
    const q = String(root.searchQuery ?? "").trim()
    if (q === "") {
      root._resetSearchResults()
      return
    }
    root.searching = true
    root.activeMatch = -1
    root.searchMatches = []
    root.searchByPage = ({})
    root.searchCount = 0
    root.searchTruncated = false
    root.activeSearchId = String(vbDocumentViewer.startSearch(q))
    if (root.activeSearchId === "") root.searching = false
    root.searchRev++
  }

  function _scrollToCanonicalRect(page, rect) {
    if (!root._isList(rect) || rect.length < 4) return
    const tops = root.pageTops
    if (!root._isList(tops) || page < 0 || page >= tops.length) return
    const size = root._overlaySize(page)
    const n = Geo.rectToDisplayNorm(rect, size.w, size.h, root.viewRotation)
    const dim = root._pageDisplaySize(page)
    const top = Number(tops[page]) || 0
    const centerX = ((n[0] + n[2]) / 2) * dim.w
    const centerY = ((n[1] + n[3]) / 2) * dim.h
    const maxY = Math.max(0, viewportFrame.contentHeight - viewportFrame.viewHeight)
    const nextTop = page + 1 < tops.length ? Number(tops[page + 1]) : Infinity
    const maxPageY = Math.min(maxY, Math.max(top, nextTop - 12))
    viewportFrame.contentY = Utils.clamp(top + centerY - viewportFrame.viewHeight / 2,
      Math.min(top, maxY), maxPageY)
    const cw = Math.max(viewportFrame.viewWidth, root.maxDispWidth + 48)
    const pageLeft = (cw - dim.w) / 2
    const maxX = Math.max(0, cw - viewportFrame.viewWidth)
    viewportFrame.contentX = Utils.clamp(pageLeft + centerX - viewportFrame.viewWidth / 2, 0, maxX)
  }

  function goToMatch(index) {
    const matches = root.searchMatches
    if (!root._isList(matches) || index < 0 || index >= matches.length) return
    root.activeMatch = index
    root.searchRev++
    const m = matches[index]
    const page = Utils.clamp(Number(m.page) || 0, 0, Math.max(0, root.pageCount - 1))
    root.goToPage(page)
    const rects = root._isList(m.rects) ? m.rects : []
    if (rects.length > 0) root._scrollToCanonicalRect(page, rects[0])
    root._updateVisiblePages()
  }

  function nextMatch() {
    const matches = root.searchMatches
    if (!root._isList(matches) || matches.length === 0) {
      if (String(root.searchQuery ?? "").trim() !== "") root._runSearchNow()
      return
    }
    root.goToMatch((root.activeMatch + 1) % matches.length)
  }

  function prevMatch() {
    const matches = root.searchMatches
    if (!root._isList(matches) || matches.length === 0) return
    const len = matches.length
    const next = root.activeMatch <= 0 ? len - 1 : root.activeMatch - 1
    root.goToMatch(next)
  }

  function openOutlineEntry(entry, index) {
    if (entry === null || entry === undefined) return
    if (index !== null && index !== undefined) {
      const i = Number(index)
      if (isFinite(i) && i >= 0) root.outlineActiveIndex = Math.floor(i)
    }
    const page = Number(entry.page)
    if (isFinite(page) && page >= 0 && page < root.pageCount) {
      root.goToPage(page)
      return
    }
    const uri = String(entry.uri ?? "")
    if (uri !== "") {
      const idx = Math.max(0, uri.lastIndexOf("#page="))
      if (idx >= 0 && uri.indexOf("#page=") >= 0) {
        const n = parseInt(uri.substring(uri.indexOf("#page=") + 6), 10)
        if (!isNaN(n)) root.goToPage(Math.max(0, n - 1))
      }
    }
  }

  // --- menu and keyboard -------------------------------------------------------

  function runMenu(id) {
    const what = String(id ?? "")
    if (what === "open") root.requestOpenPicker()
    else if (what === "save") root.save()
    else if (what === "saveAs") root.saveAs()
    else if (what === "exportPng") root.openExportPicker()
    else if (what === "undo") root.undo()
    else if (what === "redo") root.redo()
    else if (what === "fitWidth") root.setFitMode("fitWidth")
    else if (what === "fitPage") root.setFitMode("fitPage")
    else if (what === "zoomReset") root.setZoomPercent(100)
    else if (what === "zoomIn") root.zoomIn()
    else if (what === "zoomOut") root.zoomOut()
    else if (what === "rotateView") root.rotateView()
    else if (what === "invert") root.toggleInvert()
    else if (what === "sidebar") root.toggleSidebar()
    else if (what === "rotatePageCW") root.rotatePageBy(90)
    else if (what === "rotatePageCCW") root.rotatePageBy(-90)
    else if (what === "insertPage") root.insertBlankPage()
    else if (what === "movePageUp") root.movePageBy(-1)
    else if (what === "movePageDown") root.movePageBy(1)
    else if (what === "deletePage") root.deleteCurrentPage()
    else if (what === "applyRedactions") root.applyRedactionsAll()
    else if (what === "properties") root.openPropertiesDialog()
    else if (what === "settings") root.openSettings()
    else if (what === "shortcuts") root.activeDialog = "shortcuts"
  }

  function _scrollViewportBy(dx, dy) {
    const maxY = Math.max(0, viewportFrame.contentHeight - viewportFrame.viewHeight)
    const maxX = Math.max(0, viewportFrame.contentWidth - viewportFrame.viewWidth)
    viewportFrame.contentY = Utils.clamp(viewportFrame.contentY + dy, 0, maxY)
    viewportFrame.contentX = Utils.clamp(viewportFrame.contentX + dx, 0, maxX)
  }

  function handleKey(event) {
    if (root.activeDialog !== "") {
      if (event.key === Qt.Key_Escape) {
        root.cancelDialog()
        event.accepted = true
      }
      return
    }
    if (root.ocrDiagOpen) {
      if (event.key === Qt.Key_Escape) {
        root.closeOcrDiagnostics()
        event.accepted = true
      }
      return
    }
    if (root.settingsOpen) {
      if (event.key === Qt.Key_Escape) {
        root.closeSettings()
        event.accepted = true
      }
      return
    }
    if (root.contextMenuOpen || root.tabMenuOpen || root.sidebarMenuOpen) {
      if (event.key === Qt.Key_Escape) {
        root.closeContextMenus()
        event.accepted = true
      }
      return
    }
    if (root.menuOpen) {
      if (event.key === Qt.Key_Escape) {
        root.menuOpen = false
        event.accepted = true
      }
      return
    }
    if (event.key === Qt.Key_Space) {
      if (!event.isAutoRepeat) root.spaceHeld = true
      event.accepted = true
      return
    }
    const mods = Number(event.modifiers) || 0
    if ((mods & Qt.ControlModifier) !== 0 || (mods & Qt.AltModifier) !== 0)
      return
    const key = event.key
    if (key === Qt.Key_Escape) {
      if (root.draft !== null && root.draft !== undefined) {
        root.pageCanceled()
      } else if (root.selectedAnnot !== null && root.selectedAnnot !== undefined) {
        const sa = root.selectedAnnot
        root.selectedAnnot = null
        root.bumpPageOverlay(Number(sa.page))
      } else if (root.selection !== null) {
        root.clearSelection()
      } else if (root.tool !== "select") {
        root.setTool("select")
      }
      event.accepted = true
      return
    }
    if (key === Qt.Key_Return || key === Qt.Key_Enter) {
      if (root.selectedAnnot !== null && root.selectedAnnot !== undefined) {
        const sa = root.selectedAnnot
        root.openEditAnnot(Number(sa.page) || 0, Number(sa.index) || 0, sa.annot)
        event.accepted = true
      }
      return
    }
    if (key === Qt.Key_Delete || key === Qt.Key_Backspace) {
      if (root.selectedAnnot !== null && root.selectedAnnot !== undefined) {
        root.deleteSelectedAnnot()
        event.accepted = true
      }
      return
    }
    if (key === Qt.Key_PageUp) {
      root.goToAdjacentPage(-1)
      event.accepted = true
      return
    }
    if (key === Qt.Key_PageDown) {
      root.goToAdjacentPage(1)
      event.accepted = true
      return
    }
    if (key === Qt.Key_Home) {
      if (root.hasDoc) root.goToPage(0)
      event.accepted = true
      return
    }
    if (key === Qt.Key_End) {
      if (root.hasDoc) root.goToPage(root.pageCount - 1)
      event.accepted = true
      return
    }
    if (key === Qt.Key_Up) {
      root._scrollViewportBy(0, -72)
      event.accepted = true
      return
    }
    if (key === Qt.Key_Down) {
      root._scrollViewportBy(0, 72)
      event.accepted = true
      return
    }
    if (key === Qt.Key_Left) {
      root._scrollViewportBy(-72, 0)
      event.accepted = true
      return
    }
    if (key === Qt.Key_Right) {
      root._scrollViewportBy(72, 0)
      event.accepted = true
      return
    }
    if (!root.hasDoc) return
    let tool = ""
    if (key === Qt.Key_V) tool = "select"
    else if (key === Qt.Key_H) tool = "hand"
    else if (key === Qt.Key_M) tool = "highlight"
    else if (key === Qt.Key_U) tool = "underline"
    else if (key === Qt.Key_S) tool = "strikeout"
    else if (key === Qt.Key_G) tool = "squiggly"
    else if (key === Qt.Key_D) tool = "ink"
    else if (key === Qt.Key_E) tool = "eraser"
    else if (key === Qt.Key_T) tool = "text"
    else if (key === Qt.Key_N) tool = "note"
    else if (key === Qt.Key_K) tool = "signature"
    else if (key === Qt.Key_I) tool = "image"
    else if (key === Qt.Key_R) tool = "shape"
    else if (key === Qt.Key_X) tool = "redact"
    if (tool !== "") {
      root.setTool(tool)
      event.accepted = true
    }
  }
}
