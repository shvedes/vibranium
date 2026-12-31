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
import "DocumentViewerNavigation.js" as Nav
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri

// The Document Viewer window holder. Like Paint, the holder is a plain QtObject owning
// the Window as a property; the controller loads it. All document state,
// rendering orchestration, pointer tools, dialogs and session checkpointing
// live here and the chrome components bind/call into this object.
QtObject {
  id: root

  property Window window: nativeWindow
  readonly property Item content: contentLoader.item
  readonly property Item viewportFrame: content ? content.viewportRef : null
  readonly property Item sidebarLoader: content ? content.sidebarLoaderRef : null
  readonly property var pageMenu: content ? content.pageMenuRef : null
  readonly property var tabMenu: content ? content.tabMenuRef : null
  readonly property var sidebarMenu: content ? content.sidebarMenuRef : null
  readonly property var dialogs: content ? content.dialogsRef : null
  property var controller: null

  property QtObject menus: DocumentViewerMenus {
    win: root
  }

  property QtObject signatures: DocumentViewerSignatures {
    win: root
  }

  property QtObject hitTesting: DocumentViewerHitTesting {
    win: root
  }

  property QtObject pointerActions: DocumentViewerPointerActions {
    win: root
  }

  property QtObject selectionActions: DocumentViewerSelection {
    win: root
  }

  property QtObject documentActions: DocumentViewerDocumentActions {
    win: root
  }

  property QtObject preferences: DocumentViewerPreferences {
    win: root
  }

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

    Loader {
      id: contentLoader

      anchors.fill: parent
      active: true
      sourceComponent: Component {
        DocumentViewerWindowChrome {
          win: root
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

  // Preferences helpers delegate to the extracted component
  function _osUsername() { return preferences._osUsername() }
  function _loadPrefs() { return preferences._loadPrefs() }
  function _recordRecent(path) { return preferences._recordRecent(path) }
  function _persistPrefs() { return preferences._persistPrefs() }
  function setMarkupColor(color) { return preferences.setMarkupColor(color) }
  function setDrawingColor(color) { return preferences.setDrawingColor(color) }
  function setShapeType(shape) { return preferences.setShapeType(shape) }
  function setTextColor(color) { return preferences.setTextColor(color) }
  function setNoteColor(color) { return preferences.setNoteColor(color) }
  function setInkWidth(width) { return preferences.setInkWidth(width) }
  function toggleInvert() { return preferences.toggleInvert() }
  function setCopyOnSelect(on) { return preferences.setCopyOnSelect(on) }
  function setOcrLanguage(code) { return preferences.setOcrLanguage(code) }
  function setDefaultFit(fit) { return preferences.setDefaultFit(fit) }
  function setTwoPageView(on) { return preferences.setTwoPageView(on) }
  function setHideTabsOnScroll(on) { return preferences.setHideTabsOnScroll(on) }
  function setRestoreLastDocument(on) { return preferences.setRestoreLastDocument(on) }
  function setRememberLastPage(on) { return preferences.setRememberLastPage(on) }
  function setDefaultNoteAuthor(name) { return preferences.setDefaultNoteAuthor(name) }
  function setSidebarVisible(on) { return preferences.setSidebarVisible(on) }
  function focusTabNumber(n) { return preferences.focusTabNumber(n) }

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
    return Nav.pageDisplaySize(page, root.pageSizes, root.viewRotation, zoomValue, Geo)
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
    return Nav.layoutRectForPage(page, tops, lefts, root.pageSizes,
      root.viewRotation, zoomValue, Geo)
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
    const from = tr === null || tr === undefined ? null
      : root._layoutRectForPage(page, tr.fromTops, tr.fromLefts, tr.fromZoom)
    return Nav.visualTransform(to, from, root._layoutTransitionProgress, Utils.clamp)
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
    // Use the viewport center as the reading position: it stays on the page
    // the user is looking at even when a portion of the previous row is
    // visible at the top (two-page view and layout transitions).
    const probeY = viewportFrame.contentY + viewportFrame.viewHeight / 2
    const viewCx = viewportFrame.contentX + viewportFrame.viewWidth / 2
    const idx = Nav.currentPageFromScroll(root.pageTops, root.pageLefts,
      probeY, viewCx, root.pageCount, root.twoPageView, root.currentPage,
      root.pageSizes, root.viewRotation, root.zoom, Geo, Utils.clamp)
    if (idx === null || idx === undefined || idx === root.currentPage) return
    root.currentPage = idx
    root._syncPageField()
    if (root.selectedAnnot !== null) {
      const selPage = Number(root.selectedAnnot.page)
      root.selectedAnnot = null
      root.bumpPageOverlay(selPage)
    }
    root._scheduleSessionSave()
  }

  function _visiblePagesAt(contentY) {
    if (!root.hasDoc || root.pageCount <= 0) return []
    return Nav.visiblePagesAt(root.pageTops, root.pageSizes, contentY,
      viewportFrame.viewHeight, root.pageCount, root.viewRotation, root.zoom, Geo)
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

  // HitTesting helpers delegate to the extracted component
  function _widgetHit(page, x, y) { return hitTesting._widgetHit(page, x, y) }
  function _annotQuadHit(a, x, y) { return hitTesting._annotQuadHit(a, x, y) }
  function _noteRecentMarkup(page, quads) { return hitTesting._noteRecentMarkup(page, quads) }
  function _recentMarkupAt(page, x, y) { return hitTesting._recentMarkupAt(page, x, y) }
  function _annotHit(page, x, y) { return hitTesting._annotHit(page, x, y) }
  function _hitWidget(page, x, y) { return hitTesting._hitWidget(page, x, y) }
  function _annotResizable(annot) { return hitTesting._annotResizable(annot) }
  function _sameLink(a, b) { return hitTesting._sameLink(a, b) }
  function _setHoverLink(page, link, sx, sy) { return hitTesting._setHoverLink(page, link, sx, sy) }
  function _annotRect(annot) { return hitTesting._annotRect(annot) }
  function _resizeHandlePoints(rect) { return hitTesting._resizeHandlePoints(rect) }
  function _resizeHandleAt(page, cx, cy) { return hitTesting._resizeHandleAt(page, cx, cy) }
  function _annotAspectLocked(annot) { return hitTesting._annotAspectLocked(annot) }
  function _resizeRectFor(d, cx, cy) { return hitTesting._resizeRectFor(d, cx, cy) }
  function _dropTargetAt(fromPage, x, y) { return hitTesting._dropTargetAt(fromPage, x, y) }
  function _linkHit(page, x, y) { return hitTesting._linkHit(page, x, y) }
  function _hasPendingRedactions() { return hitTesting._hasPendingRedactions() }
  function discardPendingRedactions() { return hitTesting.discardPendingRedactions() }
  function _cancelLiveResize() { return hitTesting._cancelLiveResize() }
  function _cancelLiveMove() { return hitTesting._cancelLiveMove() }
  function recolorSelectedAnnot(color) { return hitTesting.recolorSelectedAnnot(color) }
  function _moveSnap(page, d, rawDx, rawDy) { return hitTesting._moveSnap(page, d, rawDx, rawDy) }
  function closeContextMenus() { return menus.closeContextMenus() }
  function _openContextMenu(x, y, entries) { return menus._openContextMenu(x, y, entries) }
  function _openSidebarPageMenu(page, x, y) { return menus._openSidebarPageMenu(page, x, y) }
  function _recentMenuEntries() { return menus._recentMenuEntries() }
  function _linkMenuEntries(link) { return menus._linkMenuEntries(link) }
  function _ocrLanguages() { return menus._ocrLanguages() }
  function _effectiveOcrLanguage() { return menus._effectiveOcrLanguage() }
  function _ocrLanguageValue() { return menus._ocrLanguageValue() }
  function _ocrLanguageLabel() { return menus._ocrLanguageLabel() }
  function _ocrLanguageEntries() { return menus._ocrLanguageEntries() }
  function _ocrStatusSummary() { return menus._ocrStatusSummary() }
  function _refreshOcrInfo() { return menus._refreshOcrInfo() }
  function _refreshOcrDiagnostics() { return menus._refreshOcrDiagnostics() }
  function _ocrDiagColor(state) { return menus._ocrDiagColor(state) }
  function _ocrDiagSummaryColor(state) { return menus._ocrDiagSummaryColor(state) }
  function _ocrDiagSummaryLabel(state) { return menus._ocrDiagSummaryLabel(state) }
  function _ocrDiagCountRows() { return menus._ocrDiagCountRows() }
  function _ocrDiagReport() { return menus._ocrDiagReport() }
  function _copyOcrDiagReport() { return menus._copyOcrDiagReport() }
  function _startOcr(page) { return menus._startOcr(page) }
  function _handleOcrFinished(requestId, page, ok, error) { return menus._handleOcrFinished(requestId, page, ok, error) }
  function _pageMenuEntries(page) { return menus._pageMenuEntries(page) }
  function _openTabContextMenu(tabId, x, y) { return menus._openTabContextMenu(tabId, x, y) }
  function closeOtherTabs(id) { return menus.closeOtherTabs(id) }
  function _selectionMenuEntries() { return menus._selectionMenuEntries() }
  function _annotMenuEntries(page, index, annot) { return menus._annotMenuEntries(page, index, annot) }
  function _runContextAction(entry) { return menus._runContextAction(entry) }
  function _applyMarkupTypeToSelection(tool) { return menus._applyMarkupTypeToSelection(tool) }
  // PointerActions helpers delegate to the extracted component
  function pageRightClicked(page, x, y, sx, sy) { return pointerActions.pageRightClicked(page, x, y, sx, sy) }
  function pageHovered(page, x, y, sx, sy) { return pointerActions.pageHovered(page, x, y, sx, sy) }
  function pageHoverExited() { return pointerActions.pageHoverExited() }
  function _followLink(link) { return pointerActions._followLink(link) }
  function setTool(id) { return pointerActions.setTool(id) }
  function _applyTool(id, keepSelection) { return pointerActions._applyTool(id, keepSelection) }
  function pagePressed(page, x, y) { return pointerActions.pagePressed(page, x, y) }
  function pageMoved(page, x, y) { return pointerActions.pageMoved(page, x, y) }
  function pageReleased(page, x, y) { return pointerActions.pageReleased(page, x, y) }
  function pageCanceled() { return pointerActions.pageCanceled() }
  function pageDoubleClicked(page, x, y) { return pointerActions.pageDoubleClicked(page, x, y) }
  // Selection helpers delegate to the extracted component
  function _invalidateSelectionRequests() { return selectionActions._invalidateSelectionRequests() }
  function _requestWordSelection(page, cx, cy, action, tool) { return selectionActions._requestWordSelection(page, cx, cy, action, tool) }
  function _queueSelectionRequest(request) { return selectionActions._queueSelectionRequest(request) }
  function _pumpSelectionRequest() { return selectionActions._pumpSelectionRequest() }
  function _handleSelectionFinished(requestId, result) { return selectionActions._handleSelectionFinished(requestId, result) }
  function _applySelectionResult(res, meta) { return selectionActions._applySelectionResult(res, meta) }
  function _applyMarkupQuads(page, tool, quads) { return selectionActions._applyMarkupQuads(page, tool, quads) }
  function _flushSelectionPreview(final) { return selectionActions._flushSelectionPreview(final) }
  function clearSelection() { return selectionActions.clearSelection() }
  function copySelection() { return selectionActions.copySelection() }
  function highlightSelection() { return selectionActions.highlightSelection() }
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

  // DocumentActions helpers delegate to the extracted component
  function rotatePageBy(delta) { return documentActions.rotatePageBy(delta) }
  function insertBlankPage() { return documentActions.insertBlankPage() }
  function _askConfirm(title, message, confirmLabel, action, data) { return documentActions._askConfirm(title, message, confirmLabel, action, data) }
  function requestDeletePage(page) { return documentActions.requestDeletePage(page) }
  function requestDiscardTab(tabId) { return documentActions.requestDiscardTab(tabId) }
  function confirmAccepted() { return documentActions.confirmAccepted() }
  function deleteCurrentPage() { return documentActions.deleteCurrentPage() }
  function deletePageAt(page) { return documentActions.deletePageAt(page) }
  function movePageBy(delta) { return documentActions.movePageBy(delta) }
  function movePageTo(from, to) { return documentActions.movePageTo(from, to) }
  function applyRedactionsCurrent() { return documentActions.applyRedactionsCurrent() }
  function applyRedactionsAll() { return documentActions.applyRedactionsAll() }
  function undo() { return documentActions.undo() }
  function redo() { return documentActions.redo() }
  function _rebuildSearchIndex() { return documentActions._rebuildSearchIndex() }
  function _resetSearchResults() { return documentActions._resetSearchResults() }
  function onSearchEdited(text) { return documentActions.onSearchEdited(text) }
  function onSearchAccepted(text) { return documentActions.onSearchAccepted(text) }
  function onSearchEscape() { return documentActions.onSearchEscape() }
  function _runSearchNow() { return documentActions._runSearchNow() }
  function _scrollToCanonicalRect(page, rect) { return documentActions._scrollToCanonicalRect(page, rect) }
  function goToMatch(index) { return documentActions.goToMatch(index) }
  function nextMatch() { return documentActions.nextMatch() }
  function prevMatch() { return documentActions.prevMatch() }
  function openOutlineEntry(entry, index) { return documentActions.openOutlineEntry(entry, index) }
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

  // Signature helpers delegate to the extracted signatures component
  function _validateStoredSigningKey() { return signatures._validateStoredSigningKey() }
  function _hasStroke(value) { return signatures._hasStroke(value) }
  function _signatureFingerprint(item) { return signatures._signatureFingerprint(item) }
  function openSignatureDialog(fromWidget, keepPlace) { signatures.openSignatureDialog(fromWidget, keepPlace) }
  function sigPickKind(kind) { signatures.sigPickKind(kind) }
  function pickSigningCert() { signatures.pickSigningCert() }
  function pickSigningKey() { signatures.pickSigningKey() }
  function selectSavedSignature(index) { signatures.selectSavedSignature(index) }
  function removeSavedSignature(index) { signatures.removeSavedSignature(index) }
  function openSignatureFromSettings(index) { signatures.openSignatureFromSettings(index) }
  function signatureMatchesCurrent(item) { return signatures.signatureMatchesCurrent(item) }
  function useSavedSignature(index) { return signatures.useSavedSignature(index) }
  function sigUndoStroke() { signatures.sigUndoStroke() }
  function sigStrokeStart(u, v) { signatures.sigStrokeStart(u, v) }
  function sigStrokeMove(u, v) { signatures.sigStrokeMove(u, v) }
  function clearSignatureDraft() { signatures.clearSignatureDraft() }
  function _placeSignature(page, cx, cy) { return signatures._placeSignature(page, cx, cy) }
  function _placeKeySignature(page, cx, cy, customW, customH) { return signatures._placeKeySignature(page, cx, cy, customW, customH) }
  function _placeTypedSignature(page, cx, cy) { return signatures._placeTypedSignature(page, cx, cy) }
  function _placeDrawnSignature(page, cx, cy) { return signatures._placeDrawnSignature(page, cx, cy) }
  function commitSignatureDialog() { signatures.commitSignatureDialog() }
}
