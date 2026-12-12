pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import QtQml.Models
import Qt.labs.folderlistmodel
import Quickshell
import Quickshell.Io
import qs.common
import "FilePickerModel.js" as Model
import "../../../common/theme/FileIcons.js" as FileIcons
import "../../../common/text/Clock.js" as ClockFmt
import "../../../common/text/FileUri.js" as FileUri

// The picker window. The root is a holder rather than the Window itself for
// the same reason every app window in the shell is: a Window built inside a
// loaded Item is a rendered sub-surface, not a compositor toplevel.
//
// Listing rows are a JS projection of one FolderListModel. Name filters and
// the size gate run in the projection, so switching "All files" never
// re-walks the directory and a folder mode does not pay for a second model.
// Previews are native only: Image decodes image rows at thumbnail size, and a
// small text row is read through FileView; nothing else is previewed.
QtObject {
  id: root

  property Window window: nativeWindow
  property var request: FilePicker.current
  readonly property var prefs: FilePicker.prefs
  readonly property string mode: root.request?.mode ?? "open"
  readonly property bool saveMode: root.mode === "save"
  readonly property bool folderMode: root.mode === "folder"
  readonly property bool multiple: root.request?.multiple === true
  readonly property var filters: root.request?.filters ?? [{ name: "All files", globs: ["*"] }]
  readonly property int filterIndex: Math.min(root._filterIndex,
    Math.max(0, root.filters.length - 1))
  readonly property var activeFilter: root.filters[root.filterIndex] ?? { name: "All files", globs: ["*"] }

  property int _filterIndex: 0
  property string dir: ""
  property string fileName: ""
  property string selectedPath: ""
  property var selectedPaths: []
  // O(1) membership for every visible delegate and the accept path. This is
  // rebuilt only when the selected set changes, not once per row repaint.
  readonly property var _selectedLookup: {
    const map = Object.create(null)
    for (let i = 0; i < root.selectedPaths.length; i++)
      map[root.selectedPaths[i]] = true
    return map
  }
  property int anchorIndex: -1
  property string anchorPath: ""
  property var rows: []
  // The views read this mirror, not `rows` directly. A tree edit is then an
  // insert/remove on a ListModel; replacing a JS array model rebuilds the
  // ListView content item and snaps contentY to 0 for a frame, which is the
  // jump seen at both ends of a branch collapse.
  property ListModel _viewModel: ListModel { id: viewModel }
  property var _baseRows: []
  property string _scannedDir: ""
  property bool truncated: false
  property string notice: ""
  property string previewText: ""
  property var mediaRows: []
  property string _mediaPath: ""
  property string _mediaProbeTarget: ""
  property bool _mediaQueued: false
  property string pathText: ""
  property bool targetExists: false
  // The Replace verdict is asynchronous too. Save stays disabled until it has
  // answered, so a quick click cannot overwrite a file the probe has not seen.
  property bool _targetProbed: false
  property string _existsProbeTarget: ""
  property bool _existsProbeQueued: false
  property string _kindProbeTarget: ""
  property bool _kindProbeQueued: false
  property bool replaceConfirmed: false
  property bool _scanQueued: false
  property var _back: []
  property var _forward: []
  property var _pendingSelect: null

  // Tree mode keeps one sorted top level and a lazy cache per expanded folder.
  // `rows` is the rendered flattening, so selection, keyboard stepping and the
  // delegates stay on one index space.
  property var _treeCache: ({})
  property var _treeExpanded: ({})
  // A tree sheet stops at this many entries; the flat view still lists the
  // whole folder. Rendering thousands of disclosure rows at once is what made
  // a large branch freeze the window.
  readonly property int treeChildLimit: 300
  // Branches past this flattened size switch modes without the collapse
  // animation, which would otherwise leave the viewport on collapsing rows.
  readonly property int treeAnimateMax: 200
  // Above this many children, open at full height instead of animating every
  // row from zero; the stagger is what makes a big sheet feel frozen.
  readonly property int treeOpenAnimateMax: 120
  property var _treeTruncated: ({})
  property string _treeLoadingPath: ""
  property var _treeQueue: []
  readonly property bool treeActive: root._treeModeOn()

  // The pref-derived mode, callable mid-change. Do not use `treeActive` from a
  // signal handler on `prefs`: its binding is one notification behind there.
  function _treeModeOn() {
    return root.prefs.tree === true && root.prefs.view === "details"
  }

  // The top path bar's completion state. The dropdown is a separate folder
  // model aimed at the directory being typed.
  property bool pathPopupOpen: false
  property string pathDraft: ""
  property var pathSuggestions: []
  property string _pathSuggestionBase: ""
  property int pathSuggestIndex: -1
  readonly property bool pathSuggestLoading: root.pathPopupOpen
    && (completionModel.status !== FolderListModel.Ready
      || root._pathSuggestionBase !== root.pathBase)
  readonly property var pathQuery: {
    const raw = String(root.pathDraft)
    if (raw.trim() === "") return { base: root.dir, prefix: "" }
    const expanded = Model.expandHome(raw, Paths.home)
    const absolute = Model.isAbsolutePath(expanded) ? expanded : Model.joinPath(root.dir, expanded)
    if (raw.endsWith("/")) return { base: Model.normalizePath(absolute), prefix: "" }
    return { base: Model.parentPath(absolute), prefix: Model.basename(absolute) }
  }
  readonly property string pathBase: root.pathQuery.base
  readonly property string pathPrefix: root.pathQuery.prefix

  property real sidebarWidth: 202
  property real _resizeSceneX: 0
  property real _resizeStartWidth: 202
  // The file projection never paints against the panel edges. The two side
  // gutters are user-resizable in detailed mode; the top/bottom gutter is the
  // same 8px rhythm everywhere.
  readonly property real viewInset: Ui.s
  // Folder changes and view swaps fade faster than the shared fast beat.
  readonly property int fadeMs: Math.max(56, Math.round(Ui.fastMs * 0.55))
  // One wheel notch eases through this short step; trackpads stay direct.
  readonly property int scrollMs: Math.max(70, Math.round(Ui.fastMs * 0.75))
  readonly property real leftViewMargin: Ui.s
  readonly property real rightViewMargin: Ui.s
  readonly property real viewWidth: Math.max(1,
    listingArea.width - root.leftViewMargin - root.rightViewMargin)
  // Tree mode's disclosure slot eases in and out instead of changing the
  // table geometry in one frame.
  property real treeChevronWidth: root.treeActive ? root.chevronSize : 0
  Behavior on treeChevronWidth {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }
  property string _hoverPath: ""
  // A double click delivers two presses. Remember the first chevron press so
  // the second cannot toggle the branch straight back closed.
  property string _chevronPath: ""
  property double _chevronAt: 0

  readonly property bool use12h: TimeFormat.use12h
  readonly property int zoom: FilePicker.prefs.zoom ?? 0
  readonly property int viewFont: Math.max(11, Ui.fontS + 1 + root.zoom)
  readonly property int rowHeight: Math.max(24, 34 + root.zoom * 4)
  readonly property int rowIconSize: Math.max(14, 18 + root.zoom * 2)
  readonly property int chevronSize: 14
  readonly property real cellWidth: Math.max(84, 116 + root.zoom * 16)
  readonly property real cellHeight: Math.max(84, 112 + root.zoom * 14)
  readonly property bool detailsActive: root.prefs.view === "details"
  readonly property real tableWidth: {
    if (root.prefs.view === "icons") return root.viewWidth
    if (root.detailsActive) {
      return Math.max(root.viewWidth, 16 + 48 + root.rowIconSize
        + root.treeChevronWidth
        + root.sizeColumnWidth + root.typeColumnWidth + root.modifiedColumnWidth + 120)
    }
    return Math.max(root.viewWidth, 16 + 32 + root.rowIconSize
      + root.sizeColumnWidth + 120)
  }
  readonly property real rowWidth: root.tableWidth
  property int sizeColumnWidth: FilePicker.prefs.columns.size
  property int typeColumnWidth: FilePicker.prefs.columns.type
  property int modifiedColumnWidth: FilePicker.prefs.columns.modified
  readonly property int nameColumnWidth: root.detailsActive
    ? Math.max(120, root.tableWidth - 16 - 48 - root.rowIconSize
      - root.treeChevronWidth
      - root.sizeColumnWidth - root.typeColumnWidth - root.modifiedColumnWidth)
    : Math.max(120, root.tableWidth - 16 - 32 - root.rowIconSize - root.sizeColumnWidth)
  property real _columnStartX: 0
  property int _columnStartWidth: 0
  property int _columnStartNameWidth: 0
  property int _columnStartSiblingWidth: 0
  property string _columnKey: ""
  property string _pendingNavPath: ""
  property string _pendingView: ""
  property bool _pendingNavRemember: true
  property bool pathIsDir: false
  // Save is disabled until the kind probe answers for the current spelling.
  // Otherwise a target that is really a folder could be accepted in the gap
  // between typing and the asynchronous `test -d` result.
  property bool _kindProbed: false
  property string _layoutKey: ""
  property bool _holdRows: false
  property bool _scrollReset: true
  property bool _treeOpening: false
  property string _treeOpeningPath: ""
  // Large sheets keep their full height and fade in; staggering every row's
  // height is what made a big branch feel frozen.
  property bool _treeOpenFade: false
  property string _treeClosingPath: ""
  property bool _treeModeClosing: false
  property bool _treeWasActive: false
  property bool _treeHold: false
  property real _treeHoldY: 0
  property bool _viewHold: false
  property real _viewHoldY: 0
  property int _viewHoldGen: 0

  property bool _rubberActive: false
  property real _rubberStartX: 0
  property real _rubberStartY: 0
  property real _rubberX: 0
  property real _rubberY: 0

  property var mountedDevices: []
  property var _existingPlaces: null

  readonly property var stats: {
    let folders = 0
    let files = 0
    let bytes = 0
    for (let i = 0; i < root.rows.length; i++) {
      if (root.rows[i].isDir === true) folders++
      else {
        files++
        bytes += Number(root.rows[i].size) || 0
      }
    }
    return { folders: folders, files: files, bytes: bytes }
  }
  property real freeBytes: -1
  property string _freeProbeDir: ""
  property real viewOpacity: 1
  Behavior on viewOpacity {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: root.fadeMs; easing.type: Easing.OutCubic }
  }

  readonly property var selectedRow: {
    const path = root.selectedPath
    const list = root.rows
    for (let i = 0; i < list.length; i++) {
      if (list[i].path === path) return list[i]
    }
    return null
  }
  readonly property string placeLabel: root.dir === "" ? "Home" : root.dir

  Component.onCompleted: {
    if (FilePicker.current !== null) root._begin(FilePicker.current)
    root._probePlaces()
  }

  property Connections pickerLink: Connections {
    target: FilePicker
    function onCurrentChanged() {
      if (FilePicker.current !== null) root._begin(FilePicker.current)
    }
  }

  onDirChanged: {
    root._syncFooter()
    root._probeFree()
  }
  onPrefsChanged: {
    root._refreshPreview()
    const key = [root.prefs.view, root.prefs.tree, root.prefs.sortKey,
      root.prefs.sortDescending, root.prefs.showHidden, root.prefs.hiddenLast,
      root.prefs.foldersFirst].join("|")
    if (key !== root._layoutKey) {
      const wasTreeActive = root._treeWasActive
      const treeOn = root._treeModeOn()
      root._layoutKey = key
      root._resortBase()
      root._resortTreeCache()
      // Read the mode from `prefs` itself. `treeActive` is a derived binding
      // and is still stale inside this change handler, which is why turning
      // tree mode off used to fall into the render-branch and leave every
      // expanded row on screen.
      if (wasTreeActive && !treeOn && root.prefs.tree !== true
          && MotionPolicy.enabled && root._scannedDir === root.dir) {
        if (root.rows.length > root.treeAnimateMax) root._closeTreeModeNow()
        else root._beginTreeModeClose()
      } else {
        treeModeTimer.stop()
        root._treeModeClosing = false
        root._treeHold = false
        if (root.prefs.tree !== true) root._treeExpanded = ({})
        root._renderTree()
        root._pruneSelection()
      }
    }
    root._treeWasActive = root._treeModeOn()
  }
  onSelectedPathChanged: {
    // Rubber dragging updates selectedPath on every pointer move. Preview and
    // footer resolution only matter for the settled selection; doing them per
    // move restarted the text/media probes continuously.
    if (!root._rubberActive) {
      root._refreshPreview()
      root._syncFooter()
    }
  }
  onPathTextChanged: {
    if (root.replaceConfirmed) root.replaceConfirmed = false
    root.targetExists = false
    root._targetProbed = false
    root._kindProbed = false
    root._probeLater()
    root._probePathKindSoon()
  }
  onPathDraftChanged: {
    // A completion highlighted for the previous keystrokes must never become
    // the target of the next Enter: typing a folder path and pressing Enter
    // used to open a child of that folder instead.
    root.pathSuggestIndex = -1
    if (root.pathBase !== root._pathSuggestionBase) root.pathSuggestions = []
    root._refreshPathSuggestions()
    if (root.pathPopupOpen) pathRetry.restart()
  }

  function _begin(req) {
    root._stopWheelScroll()
    root._back = []
    root._forward = []
    root._filterIndex = Number(req.filterIndex) || 0
    // Leave an in-flight find alone; its onExited handler drains any queued
    // path for this visit. Killing it here let a second collector start before
    // the old exit arrived, mixing one folder's output into another's rows.
    root._treeCache = ({})
    root._treeExpanded = ({})
    root._treeTruncated = ({})
    root._treeLoadingPath = ""
    root._treeQueue = []
    root.pathPopupOpen = false
    root._closeMenus()
    root._menuEntries = []
    root._menuTarget = null
    root._rubberActive = false
    navFade.stop()
    viewFade.stop()
    root._pendingNavPath = ""
    root._pendingView = ""
    root.viewOpacity = 1
    root._treeOpening = false
    root._treeOpeningPath = ""
    root._treeOpenFade = false
    root._treeClosingPath = ""
    root._treeModeClosing = false
    root._treeWasActive = false
    root._treeHold = false
    root._viewHold = false
    root._viewHoldY = 0
    root._viewHoldGen += 1
    treeModeTimer.stop()
    root._columnKey = ""
    root.mediaRows = []
    root._mediaPath = ""
    root._mediaProbeTarget = ""
    root._mediaQueued = false
    mediaTimer.stop()
    if (mediaProbe.running) mediaProbe.running = false
    probeTimer.stop()
    pathKindTimer.stop()
    root._holdRows = false
    root._scrollReset = true
    treeOpenTimer.stop()
    treeCloseTimer.stop()
    root.sidebarWidth = FilePicker.prefs.sidebarWidth
    root.sizeColumnWidth = FilePicker.prefs.columns.size
    root.typeColumnWidth = FilePicker.prefs.columns.type
    root.modifiedColumnWidth = FilePicker.prefs.columns.modified
    root.selectedPath = ""
    root.selectedPaths = []
    root.anchorIndex = -1
    root.anchorPath = ""
    root._pendingSelect = null
    root.rows = []
    root._syncRowModel([])
    root._baseRows = []
    root.previewText = ""
    root.notice = ""
    root.truncated = false
    root._hoverPath = ""
    root._chevronPath = ""
    root._chevronAt = 0
    root.fileName = String(req.name ?? "")
    root.pathText = ""
    root.targetExists = false
    root._targetProbed = false
    root._kindProbed = false
    root._existsProbeTarget = ""
    root._existsProbeQueued = false
    root._kindProbeTarget = ""
    root._kindProbeQueued = false
    root.replaceConfirmed = false
    root._navigate(String(req.dir ?? Paths.home), false)
    // Establish the mode owner for the first tree close animation; without
    // this the first toggle after a visit took the non-animated branch.
    root._treeWasActive = root._treeModeOn()
    if (root.saveMode) {
      root.pathText = Model.joinPath(root.dir, root.fileName)
      // A save target is a file unless the path itself is a folder. Starting
      // from the open-mode "folder" answer made an immediate Save look like a
      // directory replacement before the kind probe had run.
      root.pathIsDir = root.pathText.endsWith("/")
      probeTimer.stop()
      root._probeTarget()
    } else {
      root.pathIsDir = true
    }
    Qt.callLater(root._focusView)
  }

  function _focusView() {
    if (root.pathPopupOpen) {
      root.pathPopupOpen = false
      root.pathSuggestIndex = -1
      pathRetry.stop()
    }
    if (pickerWindow.visible) content.forceActiveFocus()
  }

  function _clearSelection() {
    root.selectedPath = ""
    root.selectedPaths = []
    root.anchorIndex = -1
    root.anchorPath = ""
    root.previewText = ""
  }

  function _navigate(path, remember) {
    const home = Paths.home
    const p = Model.normalizePath(Model.expandHome(String(path ?? ""), home), home)
    if (p === "") return false
    if (p === root.dir) {
      root.pathPopupOpen = false
      navFade.stop()
      root._pendingNavPath = ""
      root.viewOpacity = 1
      // Reopening the picker in the same folder takes this branch, so the
      // footer still needs its path even though dir never emitted a change.
      root._syncFooter()
      root._scheduleScan()
      return true
    }
    if (MotionPolicy.enabled && root.dir !== "" && pickerWindow.visible) {
      root._pendingNavPath = p
      root._pendingNavRemember = remember !== false
      root.viewOpacity = 0
      navFade.restart()
      return true
    }
    return root._commitNavigate(p, remember)
  }

  function _commitNavigate(path, remember) {
    const p = String(path)
    if (p === "" || p === root.dir) return false
    root._stopWheelScroll()
    if (remember !== false && root.dir !== "" && p !== root.dir) {
      root._back = root._back.concat([root.dir])
      root._forward = []
    }
    root.pathPopupOpen = false
    viewFade.stop()
    root._pendingView = ""
    root._viewHold = false
    root.dir = p
    root._treeLoadingPath = ""
    root._treeQueue = []
    root._treeCache = ({})
    root._treeExpanded = ({})
    root._treeTruncated = ({})
    root._treeOpening = false
    root._treeOpeningPath = ""
    root._treeOpenFade = false
    root._treeClosingPath = ""
    root._treeModeClosing = false
    root._treeWasActive = false
    treeModeTimer.stop()
    treeOpenTimer.stop()
    treeCloseTimer.stop()
    root.selectedPath = ""
    root.selectedPaths = []
    root.anchorIndex = -1
    root.anchorPath = ""
    root.previewText = ""
    root._pendingSelect = null
    root._holdRows = false
    root._scrollReset = true
    root.viewOpacity = MotionPolicy.enabled ? 0 : 1
    root._scheduleScan()
    FilePicker.noteDirectory(p)
    root._treeWasActive = root._treeModeOn()
    return true
  }

  function _goBack() {
    if (root._back.length === 0) return
    const prev = root._back[root._back.length - 1]
    root._back = root._back.slice(0, -1)
    root._forward = root._forward.concat([root.dir])
    root._navigate(prev, false)
  }

  function _goForward() {
    if (root._forward.length === 0) return
    const next = root._forward[root._forward.length - 1]
    root._forward = root._forward.slice(0, -1)
    root._back = root._back.concat([root.dir])
    root._navigate(next, false)
  }

  function _goUp() {
    if (root.dir === "" || root.dir === "/") return
    root._navigate(Model.parentPath(root.dir), true)
  }

  function _scheduleScan() {
    if (root._scanQueued) return
    root._scanQueued = true
    Qt.callLater(root._scan)
  }

  function _warmFileIcons() {
    const names = ["file-folder", "file", "file-code", "file-image", "file-music",
      "file-archive", "file-pdf", "file-font", "file-xls", "file-db", "file-diff",
      "file-svg", "file-network"]
    const list = []
    for (let i = 0; i < names.length; i++) {
      list.push({ name: names[i], colorKey: "foreground_1" })
      if (names[i] === "file-folder") list.push({ name: names[i], colorKey: "accent" })
    }
    fileIconWarmer.warm(list)
  }

  function _kindOf(name, isDir) {
    if (isDir) return "folder"
    const ext = Model.leafExtension(name)
    if (FileIcons.ok(name) && !FileIcons.isAnimatedExt(ext)) return "image"
    if (FileIcons.MUSIC_EXTS[ext] === 1) return "audio"
    if (FileIcons.VIDEO_EXTS[ext] === 1) return "video"
    if (FileIcons.ARCHIVE_EXTS[ext] === 1) return "archive"
    if (FileIcons.PDF_EXTS[ext] === 1) return "pdf"
    if (FileIcons.FONT_EXTS[ext] === 1) return "font"
    if (FileIcons.CODE_EXTS[ext] === 1) return "text"
    if (ext === "txt" || ext === "md" || ext === "log" || ext === "csv"
      || ext === "tsv") return "text"
    return "file"
  }

  function _iconOf(row) {
    if (row.isDir) return "file-folder"
    const icon = FileIcons.extIconName(row.name)
    return icon !== "" ? icon : row.kind === "text" ? "file-code" : "file"
  }

  function _typeLabel(name, isDir) {
    if (isDir) return "Folder"
    const ext = Model.leafExtension(name)
    return ext === "" ? "File" : ext.toUpperCase() + " file"
  }

  function _isText(row) {
    if (!row || row.isDir || row.size > 1048576) return false
    return row.kind === "text"
  }

  function _makeRow(name, path, isDir, size, modified) {
    const kind = root._kindOf(name, isDir)
    const row = {
      name: name,
      path: path,
      isDir: isDir,
      size: size,
      modified: modified,
      kind: kind,
      typeLabel: root._typeLabel(name, isDir),
      icon: "",
      previewable: kind === "image" || kind === "text",
      depth: 0,
      expanded: false,
      stripe: 0,
      opening: false,
      closing: false
    }
    row.icon = root._iconOf(row)
    return row
  }

  function _rowAllowed(name, isDir, size) {
    if (root.folderMode && !isDir) return false
    if (!isDir && !Model.nameMatchesFilter(name, root.activeFilter)) return false
    if (!isDir && !Model.sizeAllowed(size, root.request?.minSize, root.request?.maxSize)) return false
    return true
  }

  function _sortOptions() {
    return {
      foldersFirst: root.prefs.foldersFirst !== false,
      hiddenLast: root.prefs.hiddenLast === true
    }
  }

  // Sort-option changes do not need a directory rescan: the projection is
  // already in memory, so reorder it and let the tree re-sort its levels.
  function _resortBase() {
    if (root._baseRows.length === 0) return
    root._baseRows = Model.sortRows(root._baseRows, root.prefs.sortKey,
      root.prefs.sortDescending, root._sortOptions())
  }

  // Cache sheets are sorted when they land. Re-sort them only when a sort
  // preference actually changes, not on every tree render.
  function _resortTreeCache() {
    const keys = Object.keys(root._treeCache)
    for (let i = 0; i < keys.length; i++) {
      const list = root._treeCache[keys[i]]
      if (Array.isArray(list))
        root._treeCache[keys[i]] = Model.sortRows(list, root.prefs.sortKey,
          root.prefs.sortDescending, root._sortOptions())
    }
  }

  function _viewPathAt(index) {
    if (index < 0 || index >= viewModel.count) return ""
    const row = viewModel.get(index)
    return row ? String(row.path ?? "") : ""
  }

  // Diff `rows` against the view model and apply only the changed slice. The
  // row objects carry every role from birth (see _makeRow), so a ListModel
  // append can never be missing a property that a later setProperty needs.
  function _syncRowModel(next) {
    const out = Array.isArray(next) ? next : []
    const count = viewModel.count
    let prefix = 0
    while (prefix < out.length && prefix < count
      && String(viewModel.get(prefix).path ?? "")
        === String(out[prefix].path ?? "")) prefix++
    let suffix = 0
    while (suffix < out.length - prefix && suffix < count - prefix
      && String(viewModel.get(count - 1 - suffix).path ?? "")
        === String(out[out.length - 1 - suffix].path ?? "")) suffix++
    const removeCount = count - prefix - suffix
    const insertCount = out.length - prefix - suffix
    if (removeCount > 0) viewModel.remove(prefix, removeCount)
    if (insertCount > 0) viewModel.insert(prefix, out.slice(prefix, prefix + insertCount))
    const keys = ["name", "path", "isDir", "size", "modified", "kind",
      "typeLabel", "icon", "previewable", "depth", "expanded", "stripe",
      "opening", "closing"]
    // Paths are the structural identity, so surviving rows keep their
    // delegates. Every role still has to be compared: a rescan can change a
    // file's size or modified time at the same moment another entry is added
    // or removed, and tree flags move whenever a row shifts. setProperty only
    // runs for an actual difference.
    for (let i = 0; i < viewModel.count; i++) {
      const row = out[i]
      const current = viewModel.get(i)
      if (row === undefined || current === undefined) continue
      for (let k = 0; k < keys.length; k++) {
        const key = keys[k]
        if (current[key] !== row[key]) viewModel.setProperty(i, key, row[key])
      }
    }
  }

  function _pathSelected(path) {
    if (path === undefined || path === null || path === "") return false
    return root._selectedLookup[path] === true
  }

  function _viewLabel(view) {
    return view === "icons" ? "Icons" : view === "list" ? "List" : "Details"
  }

  function _viewIcon(view) {
    return view === "icons" ? "grid" : view === "list" ? "rows-3" : "list"
  }

  // One toolbar button walks the three projections forward; a right click walks
  // the same ring backwards instead of opening a menu.
  function _cycleView(delta) {
    const order = ["icons", "list", "details"]
    const at = Math.max(0, order.indexOf(String(root.prefs.view)))
    const next = order[(at + delta + order.length) % order.length]
    root._setView(next)
  }

  function _scan() {
    root._scanQueued = false
    root._scannedDir = root.dir
    const model = listing
    if (model.status !== FolderListModel.Ready) {
      // Keep the previous projection on screen while the model swaps folders
      // or hidden-file policy. Blanking here is what produced a one-frame
      // "This folder is empty" flash.
      if (root._holdRows && root._baseRows.length > 0) return
      root._baseRows = []
      root.rows = []
      root._syncRowModel([])
      root.truncated = false
      root.notice = ""
      if (model.status === FolderListModel.Null) root.viewOpacity = 1
      return
    }
    const req = root.request
    if (req === null) return
    if (root._holdRows && listing.showHidden !== (root.prefs.showHidden === true)) return
    root._holdRows = false
    const limit = 6000
    const out = []
    const count = Math.min(model.count, limit)
    for (let i = 0; i < count; i++) {
      const name = String(model.get(i, "fileName") ?? "")
      if (name === "") continue
      const isDir = model.get(i, "fileIsDir") === true
      const size = Number(model.get(i, "fileSize")) || 0
      if (!root._rowAllowed(name, isDir, size)) continue
      const path = String(model.get(i, "filePath") ?? "")
      if (path === "") continue
      const modifiedRaw = model.get(i, "fileModified")
      const modified = modifiedRaw instanceof Date ? modifiedRaw.getTime()
        : Number(new Date(modifiedRaw).getTime()) || 0
      out.push(root._makeRow(name, path, isDir, size, modified))
    }
    root._baseRows = Model.sortRows(out, root.prefs.sortKey, root.prefs.sortDescending,
      root._sortOptions())
    root._renderTree()
    root.truncated = model.count > limit || root.rows.length >= limit
    root._pruneSelection()
    if (root._pendingSelect !== null) {
      const wanted = root._pendingSelect
      root._pendingSelect = null
      let found = -1
      for (let i = 0; i < root.rows.length; i++) {
        if (root.rows[i].path === wanted) {
          found = i
          break
        }
      }
      if (found >= 0) root._selectIndex(found, 0, true)
      else root._showNotice("Not found")
    }
    root.viewOpacity = 1
  }

  function _renderTree() {
    if (root._scannedDir !== root.dir) return
    root._stopWheelScroll()
    const keepY = root._scrollReset ? 0
      : root._viewHold ? root._viewHoldY
      : root._treeHold ? root._treeHoldY : listView.contentY
    root._scrollReset = false
    const treeOn = root._treeModeOn()
    let next = root._baseRows
    if (treeOn) {
      next = []
      root._appendTreeRows(next, root._baseRows, 0)
    } else {
      // The flat projection still carries a stripe role so the delegate never
      // has to switch sources when tree mode toggles.
      for (let i = 0; i < next.length; i++) next[i].stripe = i % 2
    }
    root.rows = next
    root._syncRowModel(next)
    // Replacing a JS array model makes ListView rebuild its content item. Lay
    // it out and restore contentY in the same event pass; waiting for the
    // next tick renders one frame at the clamped position, which reads as a
    // hard list jump. The deferred pass covers delegates still materialising.
    if (root.prefs.view !== "icons") {
      listView.forceLayout()
      root._restoreListHold(keepY)
      root._clampListScroll()
      Qt.callLater(function() {
        root._restoreListHold(keepY)
        root._clampListScroll()
      })
    }
  }

  function _clampListScroll() {
    const maxY = Math.max(0, listView.contentHeight - listView.height)
    if (listView.contentY > maxY) listView.contentY = maxY
    const maxX = Math.max(0, listView.contentWidth - listView.width)
    if (listView.contentX > maxX) listView.contentX = maxX
  }

  function _restoreListHold(fallbackY) {
    let targetY = 0
    if (root._viewHold) targetY = root._viewHoldY
    else if (root._treeHold) targetY = root._treeHoldY
    else if (fallbackY !== undefined) targetY = fallbackY
    else return
    const maxY = Math.max(0, listView.contentHeight - listView.height)
    const target = Math.min(targetY, maxY)
    if (Math.abs(listView.contentY - target) > 0.5) listView.contentY = target
  }

  function _appendTreeRows(out, list, depth, openingBranch, closingBranch, parentStripe) {
    if (depth > 24) return
    // Callers pass sheets in their current sort: _scan/_resortBase own the
    // root and _treeLanded/_resortTreeCache own every cached child. Sorting
    // the 6,000-row root again on each disclosure was pure repeated work.
    // Striping by sibling sheet, not by flattened index: collapsing a branch
    // removes rows without recoloring every row below it. Each sibling
    // alternates with the one above, and a child alternates with its parent.
    let stripe = Number.isFinite(parentStripe) ? parentStripe : -1
    for (let i = 0; i < list.length && out.length < 6000; i++) {
      stripe = stripe === 1 ? 0 : 1
      const row = Object.assign({}, list[i])
      row.depth = depth
      row.stripe = stripe
      row.expanded = root._treeExpanded[row.path] === true
      row.opening = openingBranch === true
      row.closing = closingBranch === true
      out.push(row)
      if (row.isDir && row.expanded && root._treeCache[row.path]) {
        root._appendTreeRows(out, root._treeCache[row.path], depth + 1,
          openingBranch === true || (root._treeOpening && root._treeOpeningPath === row.path),
          closingBranch === true || root._treeClosingPath === row.path,
          stripe)
      }
    }
  }

  function _pruneSelection() {
    const present = Object.create(null)
    for (let i = 0; i < root.rows.length; i++) present[root.rows[i].path] = true
    const keep = []
    for (let i = 0; i < root.selectedPaths.length; i++) {
      const p = root.selectedPaths[i]
      if (present[p] === true) keep.push(p)
    }
    root.selectedPaths = keep
    root.selectedPath = keep.length > 0 ? keep[keep.length - 1] : ""
    if (keep.length === 0) {
      root.anchorIndex = -1
      root.anchorPath = ""
    } else if (root.anchorIndex < 0 || root.anchorIndex >= root.rows.length
      || root.rows[root.anchorIndex].path !== root.anchorPath) {
      root.anchorIndex = -1
      for (let i = 0; i < root.rows.length; i++) {
        if (root.rows[i].path === root.anchorPath || root.rows[i].path === root.selectedPath) {
          root.anchorIndex = i
          root.anchorPath = root.rows[i].path
          break
        }
      }
    }
    return keep.length
  }

  function _beginTreeModeClose() {
    root._treeModeClosing = true
    root._treeOpening = false
    root._treeOpeningPath = ""
    treeOpenTimer.stop()
    treeCloseTimer.stop()
    root._treeClosingPath = ""
    root._treeHoldY = listView.contentY
    root._treeHold = true
    const out = []
    root._appendTreeRows(out, root._baseRows, 0)
    for (let i = 0; i < out.length; i++) {
      if ((out[i].depth ?? 0) > 0) {
        out[i].opening = false
        out[i].closing = true
      }
    }
    root.rows = out
    root._syncRowModel(out)
    treeModeTimer.restart()
  }

  function _finishTreeModeClose() {
    if (!root._treeModeClosing) return
    root._treeModeClosing = false
    root._treeExpanded = ({})
    treeModeTimer.stop()
    root._renderTree()
    root._pruneSelection()
    // Hold the viewport through the flattening pass, then let the list settle
    // before releasing it, so the collapsed rows cannot snap the scroll. A
    // newer collapse owns the hold now; its own release must not be undone by
    // this deferred callback from the previous mode close.
    Qt.callLater(function() { Qt.callLater(function() {
      if (root._treeModeClosing || root._treeClosingPath !== "") return
      root._treeHold = false
      root._clampListScroll()
    }) })
  }

  // Large branches skip the row-by-row collapse: the visible rows are all
  // closing children, so animating them leaves the viewport blank until the
  // list finishes flattening. Return to the flat projection in one pass.
  function _closeTreeModeNow() {
    treeModeTimer.stop()
    treeOpenTimer.stop()
    treeCloseTimer.stop()
    root._treeModeClosing = false
    root._treeOpening = false
    root._treeOpeningPath = ""
    root._treeClosingPath = ""
    root._treeExpanded = ({})
    root._treeHold = false
    root._scrollReset = true
    root._renderTree()
    root._pruneSelection()
    root._clampListScroll()
    Qt.callLater(function() { root._clampListScroll() })
  }

  function _finishTreeClose() {
    if (root._treeClosingPath === "") return
    root._treeHoldY = listView.contentY
    root._treeHold = true
    delete root._treeExpanded[root._treeClosingPath]
    root._treeClosingPath = ""
    treeCloseTimer.stop()
    root._renderTree()
    root._pruneSelection()
    // Let the list settle one layout pass before releasing the viewport. If
    // another branch has already started closing (or tree mode is flushing),
    // that owner holds the newer offset and must release it itself.
    Qt.callLater(function() { Qt.callLater(function() {
      if (root._treeClosingPath !== "" || root._treeModeClosing) return
      root._treeHold = false
      root._clampListScroll()
    }) })
  }

  function _toggleTreeRow(row) {
    if (!row || row.isDir !== true || !root.treeActive) return
    root._focusView()
    root._finishTreeClose()
    root._treeHold = false
    if (root._treeExpanded[row.path] === true) {
      root._treeOpening = false
      root._treeOpeningPath = ""
      treeOpenTimer.stop()
      root._treeHoldY = listView.contentY
      root._treeHold = true
      root._treeClosingPath = row.path
      root._renderTree()
      treeCloseTimer.restart()
      return
    }
    root._treeExpanded[row.path] = true
    const cached = root._treeCache[row.path]
    const fadeOnly = cached !== undefined && cached.length > root.treeOpenAnimateMax
    root._treeOpening = true
    root._treeOpeningPath = row.path
    root._treeOpenFade = fadeOnly
    root._renderTree()
    if (cached) {
      if (root._treeTruncated[row.path] === true)
        root._showNotice("Showing the first " + root.treeChildLimit + " entries")
      root._pruneSelection()
      treeOpenTimer.restart()
      return
    }
    root._treeLoad(row.path)
  }

  function _treeLoad(path) {
    if (path === "" || root._treeCache[path] !== undefined) return
    // One collector at a time. A navigation may leave the previous find alive
    // briefly; queue behind it instead of racing two processes into one
    // stdout buffer, which would parse the old folder as the new one.
    if (treeProbe.running || root._treeLoadingPath !== "") {
      if (!root._treeQueue.includes(path)) root._treeQueue = root._treeQueue.concat([path])
      return
    }
    root._treeLoadingPath = path
    // Direct argv: no wrapper shell to launch before find can walk the folder.
    // -L follows directory symlinks so a linked folder is still expandable.
    treeProbe.command = ["find", "-L", path + "/.", "-mindepth", "1", "-maxdepth", "1",
      "-printf", "%y\\t%Y\\t%s\\t%T@\\t%f\\0"]
    treeProbe.running = true
  }

  function _treePrefetch(path) {
    if (!root.treeActive || path === "" || root._treeCache[path] !== undefined) return
    if (treeProbe.running || root._treeLoadingPath !== "" || root._treeQueue.length > 0) return
    root._treeLoad(path)
  }

  function _treeLanded(path) {
    if (path === "" || path !== root._treeLoadingPath) return
    const raw = String(treeOut.text ?? "")
    const rows = []
    const entries = raw.split("\u0000")
    for (let i = 0; i < entries.length && rows.length < 6000; i++) {
      const entry = entries[i]
      if (entry === "") continue
      const parts = entry.split("\t")
      if (parts.length < 5) continue
      const isDir = parts[1] === "d"
      const name = parts.slice(4).join("\t")
      if (name === "" || name === "." || name === "..") continue
      if (root.prefs.showHidden !== true && name.startsWith(".")) continue
      const size = Number(parts[2]) || 0
      if (!root._rowAllowed(name, isDir, size)) continue
      const modified = (Number(parts[3]) || 0) * 1000
      // Keep the parse row light. Icons, kinds and previewability are only
      // needed for the entries that survive the cap below.
      rows.push({
        name: name,
        path: Model.joinPath(path, name),
        isDir: isDir,
        size: size,
        modified: modified,
        typeLabel: root._typeLabel(name, isDir)
      })
    }
    const sorted = Model.sortRows(rows, root.prefs.sortKey,
      root.prefs.sortDescending, root._sortOptions())
    // Keep the sheet bounded. Sort first so the cap shows the first entries in
    // the chosen order, not whichever ones find happened to print last.
    const keptCount = Math.min(sorted.length, root.treeChildLimit)
    const kept = []
    for (let i = 0; i < keptCount; i++) {
      const item = sorted[i]
      kept.push(root._makeRow(item.name, item.path, item.isDir, item.size, item.modified))
    }
    root._treeCache[path] = kept
    const clipped = sorted.length > kept.length
    if (clipped) root._treeTruncated[path] = true
    else delete root._treeTruncated[path]
    root._treeLoadingPath = ""
    // A hover prefetch only fills the cache. Repainting the whole tree for a
    // branch that is not open was pure work and could disturb the viewport.
    if (root._treeExpanded[path] === true) {
      if (root._treeOpening && root._treeOpeningPath === path)
        root._treeOpenFade = kept.length > root.treeOpenAnimateMax
      root._renderTree()
      root._pruneSelection()
      if (clipped) root._showNotice("Showing the first " + root.treeChildLimit + " entries")
      if (root._treeOpening && root._treeOpeningPath === path) treeOpenTimer.restart()
    }
    // Start the next collector on the next event turn, after the Process has
    // finished its exited transition. Starting one synchronously from its own
    // onExited handler can be ignored by the process runner.
    Qt.callLater(root._treeNext)
  }

  // Drain only paths that are still expanded; a branch collapsed while its
  // prefetch waited must not trigger a wasteful background walk.
  function _treeNext() {
    // onExited normally reports running false, but a queued start can still
    // observe the old process for one event turn. Retry then instead of losing
    // the queue entry to a no-op _treeLoad.
    if (treeProbe.running) {
      if (root._treeQueue.length > 0) Qt.callLater(root._treeNext)
      return
    }
    while (root._treeQueue.length > 0) {
      const next = root._treeQueue[0]
      root._treeQueue = root._treeQueue.slice(1)
      if (root._treeExpanded[next] === true && root._treeCache[next] === undefined) {
        root._treeLoad(next)
        return
      }
    }
  }

  function _clearTreeCache() {
    root._treeCache = ({})
    root._treeExpanded = ({})
    root._treeTruncated = ({})
    root._treeLoadingPath = ""
    root._treeQueue = []
    root._treeOpening = false
    root._treeOpeningPath = ""
    root._treeOpenFade = false
    root._treeClosingPath = ""
    root._treeModeClosing = false
    root._treeWasActive = false
    root._treeHold = false
    treeModeTimer.stop()
    treeOpenTimer.stop()
    treeCloseTimer.stop()
    root._renderTree()
  }

  function _selectIndex(index, modifiers, silent) {
    if (index < 0 || index >= root.rows.length) return
    const row = root.rows[index]
    const ctrl = (modifiers & Qt.ControlModifier) !== 0
    const shift = (modifiers & Qt.ShiftModifier) !== 0
    root.selectedPath = row.path
    if (root.multiple && shift && root.anchorIndex >= 0) {
      const from = Math.min(root.anchorIndex, index)
      const to = Math.max(root.anchorIndex, index)
      const next = []
      for (let i = from; i <= to; i++) next.push(root.rows[i].path)
      root.selectedPaths = next
    } else if (root.multiple && ctrl) {
      const next = root.selectedPaths.slice()
      const at = next.indexOf(row.path)
      if (at >= 0) next.splice(at, 1)
      else next.push(row.path)
      root.selectedPaths = next
      if (next.length === 0) root.selectedPath = ""
      root.anchorIndex = index
      root.anchorPath = row.path
    } else {
      root.selectedPaths = [row.path]
      root.anchorIndex = index
      root.anchorPath = row.path
    }
    if (silent !== true) root._reveal(index)
    if (root.saveMode && row.isDir !== true) {
      root.fileName = row.name
      root.pathText = row.path
    }
  }

  function _reveal(index) {
    if (root.prefs.view === "icons") gridView.positionViewAtIndex(index, GridView.Contain)
    else listView.positionViewAtIndex(index, ListView.Contain)
  }

  function _clickRow(index, modifiers) {
    root._focusView()
    root._selectIndex(index, modifiers || 0, false)
  }

  function _activateRow(row) {
    if (!row) return
    if (row.isDir) {
      root._navigate(row.path, true)
      return
    }
    if (root.saveMode) {
      root.fileName = row.name
      root.pathText = row.path
      return
    }
    FilePicker.finish([row.path])
  }

  function _step(delta) {
    if (root.rows.length === 0) return
    let at = -1
    for (let i = 0; i < root.rows.length; i++) {
      if (root.rows[i].path === root.selectedPath) {
        at = i
        break
      }
    }
    // With no current row, Down selects the first entry and Up the last.
    // The old `at < 0 ? 0 : at + delta` skipped the first row on Down.
    if (at < 0) at = delta > 0 ? 0 : root.rows.length - 1
    else at = Math.max(0, Math.min(root.rows.length - 1, at + delta))
    root._selectIndex(at, 0, false)
  }

  function _selectedFiles() {
    const files = Object.create(null)
    for (let i = 0; i < root.rows.length; i++) {
      const row = root.rows[i]
      if (row.isDir !== true) files[row.path] = true
    }
    const out = []
    for (let i = 0; i < root.selectedPaths.length; i++) {
      const p = root.selectedPaths[i]
      if (files[p] === true) out.push(p)
    }
    return out
  }

  function _acceptSelection() {
    if (root.folderMode) {
      const selected = root.selectedRow
      const target = selected !== null && selected.isDir ? selected.path : root.dir
      if (target !== "") FilePicker.finish([target])
      return
    }
    if (root.saveMode) {
      root._acceptTarget(root.pathText)
      return
    }
    const files = root._selectedFiles()
    if (files.length > 0) {
      FilePicker.finish(files)
      return
    }
    if (root.selectedRow !== null && root.selectedRow.isDir) root._navigate(root.selectedRow.path, true)
  }

  function _saveTarget(raw) {
    const text = String(raw ?? "").trim()
    if (text === "") return ""
    const expanded = Model.expandHome(text, Paths.home)
    const absolute = Model.isAbsolutePath(expanded)
      ? expanded : Model.joinPath(root.dir, expanded)
    return Model.normalizePath(absolute, root.dir)
  }

  function _acceptTarget(raw) {
    const target = root._saveTarget(raw)
    if (target === "" || target === root.dir) {
      root._showNotice("Choose a file name")
      return
    }
    if (!root._kindProbed || !root._targetProbed) {
      root._showNotice("Checking the target...")
      return
    }
    if (root.pathIsDir) {
      root._showNotice("That is a folder. Choose a file name.")
      return
    }
    if (root.targetExists && !root.replaceConfirmed) {
      root.replaceConfirmed = true
      root._showNotice("Press Save again to replace the existing file")
      return
    }
    FilePicker.finish([target])
  }

  function _syncFooter() {
    if (root.request === null) return
    if (root.saveMode) {
      if (root.fileName !== "") root.pathText = Model.joinPath(root.dir, root.fileName)
      else if (root.pathText === "") root.pathText = root.dir + "/"
      return
    }
    root.pathText = root.selectedPath !== "" ? root.selectedPath : root.dir
  }

  function _pathAccepted(raw) {
    const text = String(raw ?? "").trim()
    if (text === "") return
    if (root.saveMode) {
      root._acceptTarget(text)
      return
    }
    const expanded = Model.expandHome(text, Paths.home)
    const p = Model.normalizePath(expanded, root.dir)
    if (p === "") return
    if (p === root.dir) return
    const selected = root.selectedRow
    if (selected !== null && selected.path === p) {
      root._activateRow(selected)
      return
    }
    const parent = Model.parentPath(p)
    root._pendingSelect = p
    if (parent !== root.dir) root._navigate(parent, true)
    else root._scheduleScan()
  }

  function _showNotice(message) {
    root.notice = String(message ?? "")
    if (root.notice !== "") noticeTimer.restart()
  }

  function _refreshPreview() {
    const row = root.selectedRow
    root.previewText = ""
    root.mediaRows = []
    root._mediaQueued = false
    mediaTimer.stop()
    if (mediaProbe.running) mediaProbe.running = false
    if (FilePicker.prefs.preview !== true || row === null) {
      root._mediaPath = ""
      previewFile.path = ""
      return
    }
    if (root._isText(row)) previewFile.path = row.path
    else previewFile.path = ""
    if (row.kind === "audio" || row.kind === "video") {
      root._mediaPath = row.path
      mediaTimer.restart()
    } else {
      root._mediaPath = ""
    }
  }

  function _loadMediaInfo() {
    const path = root._mediaPath
    if (path === "" || path !== root.selectedRow?.path) return
    // One mediainfo process at a time. Replacing it while it ran let the old
    // JSON land under the new selection's path and describe the wrong file.
    if (mediaProbe.running) {
      root._mediaQueued = true
      return
    }
    const command = Exec.setsidTimeoutCmd(["mediainfo", "--Full", "--Output=JSON", "--", path], 5)
    if (command === null) {
      root.mediaRows = []
      return
    }
    root._mediaProbeTarget = path
    mediaProbe.command = command
    mediaProbe.running = true
  }

  function _previewLanded(path) {
    if (path !== root.selectedRow?.path) return
    const text = String(previewFile.text() ?? "")
    root.previewText = text.slice(0, 6000)
  }

  function _setView(view) {
    if (!["icons", "list", "details"].includes(String(view))
        || String(view) === root.prefs.view) return
    // The details view puts a header row above the list, moving its top edge
    // down by exactly one row. Carrying contentY across unchanged would move
    // every visible row down with it, which is the one-frame jump seen when
    // list and details swap. Shift the held offset by the header's height.
    const next = String(view)
    const headerShift = (next === "details" && root.prefs.view !== "details")
      ? root.rowHeight
      : (next !== "details" && root.prefs.view === "details") ? -root.rowHeight : 0
    root._stopWheelScroll()
    // A switch that takes the direct path must retire an older fade, or that
    // timer would later apply the superseded view and its hold release.
    viewFade.stop()
    root._pendingView = ""
    const heldY = Math.max(0, listView.contentY + headerShift)
    // A second view switch can start before an earlier release callback runs;
    // only the latest switch may release the hold it owns.
    const generation = root._viewHoldGen + 1
    root._viewHoldGen = generation
    if (!MotionPolicy.enabled || !pickerWindow.visible) {
      root._viewHoldY = heldY
      root._viewHold = true
      root.viewOpacity = 1
      FilePicker.setPref("view", next)
      Qt.callLater(function() {
        if (generation === root._viewHoldGen) root._viewHold = false
      })
      return
    }
    // Hold contentY through the layout pass so the first frame does not render
    // at the clamped position and then jump.
    root._viewHoldY = heldY
    root._viewHold = true
    root._pendingView = next
    root.viewOpacity = 0
    viewFade.restart()
  }

  function _toggleHidden() {
    root._holdRows = true
    FilePicker.setPref("showHidden", FilePicker.prefs.showHidden !== true)
    root._clearTreeCache()
    root._scheduleScan()
  }

  function _setFilter(index) {
    root._focusView()
    root._filterIndex = index
    root.selectedPath = ""
    root.selectedPaths = []
    root.anchorIndex = -1
    root.anchorPath = ""
    root._clearTreeCache()
    root._scheduleScan()
  }

  function _setSort(key) {
    root._focusView()
    const prefs = FilePicker.prefs
    if (prefs.sortKey === key) FilePicker.setPref("sortDescending", prefs.sortDescending !== true)
    else {
      FilePicker.setPref("sortKey", key)
      FilePicker.setPref("sortDescending", false)
    }
    // onPrefsChanged re-sorts the in-memory projection and re-renders the
    // tree. A full FolderListModel rescan here repeated the same work for every
    // sort click, including a 6,000-row rebuild in large folders.
  }

  function _openSortMenu(rect) {
    sortMenu.entries = [
      { label: "Name", icon: "text", indicator: "radio", checked: root.prefs.sortKey === "name", payload: "name" },
      { label: "Size", icon: "package", indicator: "radio", checked: root.prefs.sortKey === "size", payload: "size" },
      { label: "Modified", icon: "clock", indicator: "radio", checked: root.prefs.sortKey === "modified", payload: "modified" },
      { label: "Type", icon: "file", indicator: "radio", checked: root.prefs.sortKey === "type", payload: "type" },
      { separator: true },
      { label: "Hidden files last", icon: "eye-closed", indicator: "check",
        checked: root.prefs.hiddenLast === true, payload: "hiddenLast" },
      { label: "Folders first", icon: "file-folder", indicator: "check",
        checked: root.prefs.foldersFirst !== false, payload: "foldersFirst" },
      { separator: true },
      { label: root.prefs.sortDescending ? "Ascending" : "Descending",
        icon: "sort", payload: "direction" }
    ]
    sortMenu.openFor(rect)
  }

  function _modifiedLabel(ms) {
    return Number(ms) > 0 ? ClockFmt.formatTime(Number(ms), undefined, root.use12h) : ""
  }

  function _seekHorizontal(x) {
    const track = horizontalBar.width
    const maxX = Math.max(0, listView.contentWidth - listView.width)
    if (track <= 1 || maxX <= 0) return
    listScrollX.stop()
    listView.contentX = Math.max(0, Math.min(maxX, (x / track) * maxX))
  }

  function _wheelScroll(wheel) {
    const pixel = wheel.pixelDelta
    const angle = wheel.angleDelta
    const view = root.prefs.view === "icons" ? gridView : listView
    const step = root.prefs.view === "icons"
      ? Math.max(48, root.cellHeight * 0.6) : Math.max(48, root.rowHeight * 3)
    // A full notch often also carries a small pixel delta; prefer the angle
    // distance so one notch does not shrink to a few pixels. Pure pixel
    // deltas are a trackpad and are already the distance to travel.
    const fullNotch = Math.abs(angle.y) >= 120 || Math.abs(angle.x) >= 120
    const angleDy = (angle.y / 120) * step
    const angleDx = (angle.x / 120) * step
    const dy = angle.y !== 0 && (pixel.y === 0 || fullNotch) ? angleDy : pixel.y
    const dx = angle.x !== 0 && (pixel.x === 0 || fullNotch) ? angleDx : pixel.x
    if (dy === 0 && dx === 0) return
    const maxY = Math.max(0, view.contentHeight - view.height)
    const maxX = Math.max(0, view.contentWidth - view.width)
    const direct = (pixel.y !== 0 || pixel.x !== 0) && !fullNotch
    // Traditional wheel direction: rolling away from the user moves toward
    // the top.
    if (direct) {
      root._stopWheelScroll()
      view.contentY = Math.max(0, Math.min(maxY, view.contentY - dy))
      view.contentX = Math.max(0, Math.min(maxX, view.contentX - dx))
      return
    }
    // A notch eases through a short step. Targets accumulate from the running
    // animation, so a burst of notches keeps its full distance instead of
    // restarting from the pixels already painted.
    const yAnim = root._scrollAnim(view, true)
    const xAnim = root._scrollAnim(view, false)
    const targetY = Math.max(0, Math.min(maxY,
      (yAnim.running ? yAnim.to : view.contentY) - dy))
    const targetX = Math.max(0, Math.min(maxX,
      (xAnim.running ? xAnim.to : view.contentX) - dx))
    yAnim.stop()
    xAnim.stop()
    if (Math.abs(targetY - view.contentY) > 0.5) {
      yAnim.from = view.contentY
      yAnim.to = targetY
      yAnim.restart()
    }
    if (Math.abs(targetX - view.contentX) > 0.5) {
      xAnim.from = view.contentX
      xAnim.to = targetX
      xAnim.restart()
    }
  }

  function _scrollAnim(view, vertical) {
    if (view === gridView) return vertical ? gridScrollY : gridScrollX
    return vertical ? listScrollY : listScrollX
  }

  function _stopWheelScroll() {
    listScrollY.stop()
    listScrollX.stop()
    gridScrollY.stop()
    gridScrollX.stop()
  }

  function _openPathPopup() {
    root.pathDraft = root.dir.endsWith("/") ? root.dir : root.dir + "/"
    root.pathSuggestIndex = -1
    root.pathPopupOpen = true
    if (root.pathBase !== root._pathSuggestionBase) root.pathSuggestions = []
    root._refreshPathSuggestions()
    pathRetry.restart()
    Qt.callLater(function() {
      pathSuggestField.grabFocus()
      pathSuggestField.input.selectAll()
    })
  }

  function _closePathPopup() {
    root.pathPopupOpen = false
    root.pathSuggestIndex = -1
    pathRetry.stop()
    root._focusView()
  }

  function _refreshPathSuggestions() {
    // Completion is asynchronous. Keep the last populated list while the new
    // folder model loads; replacing it with [] here is what made reopening the
    // already-open field look empty until something else forced a refresh.
    if (completionModel.status !== FolderListModel.Ready) return
    if (String(completionModel.folder) !== FileUri.toUri(root.pathBase)) return
    const out = []
    const prefix = root.pathPrefix.toLowerCase()
    const current = Model.normalizePath(root.dir)
    for (let i = 0; i < completionModel.count && out.length < 12; i++) {
      const name = String(completionModel.get(i, "fileName") ?? "")
      if (name === "" || !name.toLowerCase().startsWith(prefix)) continue
      const path = Model.joinPath(root.pathBase, name)
      if (Model.normalizePath(path) === current) continue
      out.push({ name: name, path: path, icon: "file-folder" })
    }
    root._pathSuggestionBase = root.pathBase
    root.pathSuggestions = out
    root.pathSuggestIndex = root.pathSuggestIndex >= 0 && root.pathSuggestIndex < out.length
      ? root.pathSuggestIndex : -1
  }

  property Timer _pathRetry: Timer {
    id: pathRetry
    interval: 80
    repeat: false
    onTriggered: {
      if (!root.pathPopupOpen) return
      root._refreshPathSuggestions()
      if (root._pathSuggestionBase !== root.pathBase
          || completionModel.status === FolderListModel.Loading) pathRetry.restart()
    }
  }

  function _pathPicked(path) {
    root.pathDraft = String(path).endsWith("/") ? String(path) : String(path) + "/"
    root._closePathPopup()
    root._navigate(String(path), true)
  }

  function _pathAccept() {
    const picked = root.pathSuggestIndex >= 0
      ? root.pathSuggestions[root.pathSuggestIndex] : null
    if (picked !== null && picked !== undefined) {
      root._pathPicked(picked.path)
      return
    }
    const path = root._saveTarget(root.pathDraft)
    root._closePathPopup()
    if (path !== "") root._navigate(path, true)
  }

  function _pathNavKey(key) {
    if (key === Qt.Key_Down || key === Qt.Key_Up) {
      if (root.pathSuggestions.length === 0) return
      const count = root.pathSuggestions.length
      if (root.pathSuggestIndex < 0) {
        root.pathSuggestIndex = key === Qt.Key_Down ? 0 : count - 1
      } else {
        const delta = key === Qt.Key_Down ? 1 : -1
        root.pathSuggestIndex = (root.pathSuggestIndex + delta + count) % count
      }
      return
    }
    if (key === Qt.Key_Tab && root.pathSuggestions.length > 0) {
      if (root.pathSuggestIndex < 0) root.pathSuggestIndex = 0
      const row = root.pathSuggestions[root.pathSuggestIndex]
      if (row) root.pathDraft = row.path + "/"
    }
  }

  function _probeFree() {
    if (root.dir === "") return
    if (freeProbe.running) freeProbe.running = false
    root._freeProbeDir = root.dir
    freeProbe.command = ["df", "-B1", "--output=avail", root.dir]
    freeProbe.running = true
  }

  function _resizeSidebar(x) {
    root.sidebarWidth = Math.max(140, Math.min(360, x))
  }

  function _commitSidebarWidth() {
    FilePicker.setPref("sidebarWidth", Math.round(root.sidebarWidth))
  }

  function _zoomBy(delta) {
    FilePicker.setPref("zoom", Math.max(-3, Math.min(6, root.zoom + delta)))
  }

  function _resetZoom() {
    FilePicker.setPref("zoom", 0)
  }

  function _beginColumnResize(key, sceneX, startWidth) {
    root._focusView()
    root._columnKey = key
    root._columnStartX = sceneX
    root._columnStartWidth = startWidth
    root._columnStartNameWidth = root.nameColumnWidth
    root._columnStartSiblingWidth = root.sizeColumnWidth
  }

  function _moveColumnResize(sceneX) {
    if (root._columnKey === "") return
    const delta = sceneX - root._columnStartX
    if (root._columnKey === "name") {
      const maxName = root._columnStartNameWidth + root._columnStartSiblingWidth - 64
      const width = Math.max(120, Math.min(maxName, root._columnStartNameWidth + delta))
      root.sizeColumnWidth = Math.max(64, root._columnStartSiblingWidth
        - (width - root._columnStartNameWidth))
      return
    }
    const max = Math.max(64, root._columnStartNameWidth + root._columnStartWidth - 120)
    const width = Math.max(64, Math.min(max, Math.min(320,
      root._columnStartWidth + delta)))
    if (root._columnKey === "size") root.sizeColumnWidth = width
    else if (root._columnKey === "type") root.typeColumnWidth = width
    else if (root._columnKey === "modified") root.modifiedColumnWidth = width
  }

  function _endColumnResize() {
    if (root._columnKey === "") return
    root._columnKey = ""
    FilePicker.setPref("columns", {
      size: root.sizeColumnWidth,
      type: root.typeColumnWidth,
      modified: root.modifiedColumnWidth
    })
  }

  function _rubberBegin(x, y) {
    root._focusView()
    root._rubberActive = true
    root._rubberStartX = x
    root._rubberStartY = y
    root._rubberX = x
    root._rubberY = y
    root._clearSelection()
  }

  function _rubberSelect() {
    let picked = []
    if (root.prefs.view === "icons") {
      const a = gridView.mapFromItem(rubberBand, root._rubberStartX, root._rubberStartY)
      const b = gridView.mapFromItem(rubberBand, root._rubberX, root._rubberY)
      const left = Math.min(a.x, b.x)
      const right = Math.max(a.x, b.x)
      const top = Math.min(a.y, b.y) + gridView.contentY
      const bottom = Math.max(a.y, b.y) + gridView.contentY
      const columns = Math.max(1, Math.floor(gridView.width / root.cellWidth))
      const firstCol = Math.max(0, Math.floor((left + gridView.contentX) / root.cellWidth))
      const lastCol = Math.max(0, Math.floor((right + gridView.contentX) / root.cellWidth))
      const firstRow = Math.max(0, Math.floor(top / root.cellHeight))
      const lastRow = Math.max(0, Math.floor(bottom / root.cellHeight))
      for (let r = firstRow; r <= lastRow; r++) {
        for (let c = firstCol; c <= lastCol && c < columns; c++) {
          const index = r * columns + c
          if (index >= 0 && index < root.rows.length) picked.push(root.rows[index].path)
        }
      }
    } else {
      const a = listView.mapFromItem(rubberBand, root._rubberStartX, root._rubberStartY)
      const b = listView.mapFromItem(rubberBand, root._rubberX, root._rubberY)
      const top = Math.min(a.y, b.y) + listView.contentY
      const bottom = Math.max(a.y, b.y) + listView.contentY
      const first = Math.max(0, Math.floor((top - listView.originY) / root.rowHeight))
      const last = Math.min(root.rows.length - 1,
        Math.floor((bottom - listView.originY) / root.rowHeight))
      for (let i = first; i <= last; i++) picked.push(root.rows[i].path)
    }
    root.selectedPaths = picked
    root.selectedPath = picked.length > 0 ? picked[picked.length - 1] : ""
    root.anchorIndex = picked.length > 0 ? root.rows.findIndex(row => row.path === picked[0]) : -1
    root.anchorPath = picked.length > 0 ? picked[0] : ""
  }

  function _rubberMove(x, y) {
    if (!root._rubberActive) return
    root._rubberX = x
    root._rubberY = y
    root._rubberSelect()
  }

  function _rubberEnd() {
    if (!root._rubberActive) return
    // The band highlights every row it touches while dragging. A single-file
    // request only resolves to the last touched row when the drag ends.
    if (!root.multiple && root.selectedPaths.length > 1) {
      const last = root.selectedPaths[root.selectedPaths.length - 1]
      root.selectedPaths = [last]
      root.selectedPath = last
      root.anchorIndex = root.rows.findIndex(row => row.path === last)
      root.anchorPath = last
    }
    root._rubberActive = false
    root._refreshPreview()
    root._syncFooter()
  }

  function _rowIndexAt(x, y) {
    if (root.prefs.view === "icons") {
      const p = gridView.mapFromItem(rubberBand, x, y)
      if (p.x < 0 || p.y < 0 || p.x >= gridView.width || p.y >= gridView.height) return -1
      const columns = Math.max(1, Math.floor(gridView.width / root.cellWidth))
      const col = Math.floor((p.x + gridView.contentX) / root.cellWidth)
      const row = Math.floor((p.y + gridView.contentY) / root.cellHeight)
      const index = row * columns + col
      return index >= 0 && index < root.rows.length ? index : -1
    }
    const p = listView.mapFromItem(rubberBand, x, y)
    if (p.x < 0 || p.y < 0 || p.x >= listView.width || p.y >= listView.height) return -1
    const index = Math.floor((p.y + listView.contentY) / root.rowHeight)
    return index >= 0 && index < root.rows.length ? index : -1
  }

  function _placeRows() {
    const home = Paths.home
    const env = (name) => String(Quickshell.env(name) ?? "")
    return [
      { label: "Home", path: home, icon: "home" },
      { label: "Desktop", path: env("XDG_DESKTOP_DIR") || home + "/Desktop", icon: "monitor" },
      { label: "Documents", path: env("XDG_DOCUMENTS_DIR") || home + "/Documents", icon: "file" },
      { label: "Downloads", path: env("XDG_DOWNLOAD_DIR") || home + "/Downloads", icon: "download" },
      { label: "Pictures", path: env("XDG_PICTURES_DIR") || home + "/Pictures", icon: "image" },
      { label: "Music", path: env("XDG_MUSIC_DIR") || home + "/Music", icon: "sticky-note" },
      { label: "Videos", path: env("XDG_VIDEOS_DIR") || home + "/Videos", icon: "clapperboard" },
      { label: "File System", path: "/", icon: "monitor" }
    ]
  }

  // Places are shortcuts, not promises: a desktop with no Music folder should
  // not offer a Music row that fails on click. The probe runs once on load and
  // again whenever the window is shown, so a folder created in another app
  // appears without restarting the shell.
  function _probePlaces() {
    const rows = root._placeRows()
    // -L follows the usual ~/Documents -> /media/... symlink; without it the
    // type test sees a link and silently drops a place that opens fine.
    const args = ["find", "-L"]
    for (let i = 0; i < rows.length; i++) args.push(String(rows[i].path))
    args.push("-maxdepth", "0", "-type", "d", "-print")
    if (placeProbe.running) placeProbe.running = false
    placeProbe.command = args
    placeProbe.running = true
  }

  function _mountsLanded() {
    root.mountedDevices = Model.parseMounts(String(mountTable.text() ?? ""))
  }

  readonly property var bookmarkedRows: {
    const out = []
    const placePaths = {}
    for (let p = 0; p < root.places.length; p++) {
      placePaths[Model.normalizePath(root.places[p].path)] = true
    }
    const seen = {}
    const list = FilePicker.bookmarks
    for (let i = 0; i < list.length; i++) {
      if (list[i].local !== true || list[i].path === "") continue
      const p = Model.normalizePath(list[i].path)
      // Places and GTK bookmarks overlap on most desktops. Keep the GTK file
      // untouched but show each destination once, preferring the Places row.
      if (placePaths[p] === true || seen[p] === true) continue
      seen[p] = true
      out.push(list[i])
    }
    return out
  }
  readonly property var places: {
    const all = root._placeRows()
    if (root._existingPlaces === null) return all
    const out = []
    const seen = {}
    for (let i = 0; i < all.length; i++) {
      const path = Model.normalizePath(all[i].path)
      // A desktop with XDG_DESKTOP_DIR pointed at $HOME gives Places two rows
      // for one folder. Keep the first (Home) and drop the alias.
      if (seen[path] === true) continue
      seen[path] = true
      // Home and the filesystem root are never probed away: they are the two
      // rows that must exist for the picker to be navigable at all.
      if (path === Model.normalizePath(Paths.home) || path === "/"
          || root._existingPlaces[path] === true) out.push(all[i])
    }
    return out
  }

  property var _menuEntries: []
  readonly property bool menusOpen: folderMenu.open || filterMenu.open
    || sortMenu.open
  onMenusOpenChanged: if (root.menusOpen) root._hoverPath = ""
  property var _menuTarget: null

  function _openFolderMenu(row, point) {
    if (!row) return
    root._focusView()
    if (root.selectedPaths.indexOf(row.path) === -1) {
      for (let i = 0; i < root.rows.length; i++) {
        if (root.rows[i].path === row.path) {
          root._selectIndex(i, 0, true)
          break
        }
      }
    }
    const bookmarkPath = row.isDir === true ? row.path : Model.parentPath(row.path)
    if (bookmarkPath === "") return
    const bookmarkLabel = row.isDir === true ? row.name : Model.basename(bookmarkPath)
    const prefix = row.isDir === true ? "" : "parent folder "
    const items = []
    if (FilePicker.isBookmarked(bookmarkPath)) {
      items.push({ label: "Remove " + prefix + "bookmark", icon: "book", payload: "remove" })
    } else {
      items.push({ label: "Add " + prefix + "to bookmarks", icon: "book", payload: "add" })
    }
    if (row.isDir === true) {
      items.push({ separator: true })
      items.push({ label: "Open in this window", icon: "file-folder", payload: "open" })
    }
    root._menuEntries = items
    root._menuTarget = { path: bookmarkPath, label: bookmarkLabel, isDir: true }
    folderMenu.openAt(point.x, point.y)
  }

  function _openBookmarkMenu(bookmark, point) {
    root._menuEntries = [{ label: "Remove bookmark", icon: "book", payload: "remove" }]
    root._menuTarget = bookmark
    folderMenu.openAt(point.x, point.y)
  }

  function _menuActivated(entry) {
    const target = root._menuTarget
    if (!entry || target === null) return
    if (entry.payload === "open") root._navigate(target.path, true)
    else if (entry.payload === "add") FilePicker.addBookmark(target.path, target.label)
    else if (entry.payload === "remove") FilePicker.removeBookmark(target.path)
  }

  function _closeMenus() {
    if (folderMenu.open) folderMenu.open = false
    if (filterMenu.open) filterMenu.open = false
    if (sortMenu.open) sortMenu.open = false
  }

  function _escape() {
    if (root.pathPopupOpen) {
      root._closePathPopup()
      return
    }
    if (folderMenu.open || filterMenu.open || sortMenu.open) {
      root._closeMenus()
      return
    }
    FilePicker.dismiss()
  }

  function _keyPressed(event) {
    if (event.key === Qt.Key_Escape) {
      event.accepted = true
      root._escape()
      return
    }
    if (event.key === Qt.Key_L && (event.modifiers & Qt.ControlModifier) !== 0) {
      event.accepted = true
      root._openPathPopup()
      return
    }
    if (event.key === Qt.Key_H && (event.modifiers & Qt.ControlModifier) !== 0) {
      event.accepted = true
      root._toggleHidden()
      return
    }
    const ctrl = (event.modifiers & Qt.ControlModifier) !== 0
    if (ctrl && (event.key === Qt.Key_Plus || event.key === Qt.Key_Equal)) {
      event.accepted = true
      root._zoomBy(1)
      return
    }
    if (ctrl && event.key === Qt.Key_Minus) {
      event.accepted = true
      root._zoomBy(-1)
      return
    }
    if (ctrl && event.key === Qt.Key_0) {
      event.accepted = true
      root._resetZoom()
      return
    }
    if (pathField.focused || pathSuggestField.focused) return
    if (event.key === Qt.Key_Down) {
      event.accepted = true
      root._step(1)
    } else if (event.key === Qt.Key_Up) {
      event.accepted = true
      root._step(-1)
    } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
      event.accepted = true
      root._acceptSelection()
    } else if (event.key === Qt.Key_Backspace) {
      event.accepted = true
      root._goUp()
    } else if (event.key === Qt.Key_A && ctrl && root.multiple) {
      event.accepted = true
      const next = []
      for (let i = 0; i < root.rows.length; i++) next.push(root.rows[i].path)
      root.selectedPaths = next
      // Keep the focus and range anchor coherent with the new selection;
      // otherwise Shift-click after Ctrl+A extended from a stale row.
      root.selectedPath = next.length > 0 ? next[next.length - 1] : ""
      root.anchorIndex = next.length > 0 ? 0 : -1
      root.anchorPath = next.length > 0 ? next[0] : ""
    }
  }

  property Timer _noticeTimer: Timer {
    id: noticeTimer
    interval: 4200
    onTriggered: root.notice = ""
  }

  property Timer _probeTimer: Timer {
    id: probeTimer
    interval: 220
    onTriggered: root._probeTarget()
  }

  property Timer _pathKindTimer: Timer {
    id: pathKindTimer
    interval: 140
    onTriggered: root._probePathKind()
  }

  property Timer _navFade: Timer {
    id: navFade
    interval: root.fadeMs
    onTriggered: {
      const path = root._pendingNavPath
      const remember = root._pendingNavRemember
      root._pendingNavPath = ""
      root._commitNavigate(path, remember)
    }
  }

  property Timer _viewFade: Timer {
    id: viewFade
    interval: root.fadeMs
    onTriggered: {
      const view = root._pendingView
      const generation = root._viewHoldGen
      root._pendingView = ""
      if (view !== "") FilePicker.setPref("view", view)
      Qt.callLater(function() {
        if (generation !== root._viewHoldGen) return
        root.viewOpacity = 1
        Qt.callLater(function() {
          if (generation === root._viewHoldGen) root._viewHold = false
        })
      })
    }
  }

  property Timer _treeOpenTimer: Timer {
    id: treeOpenTimer
    interval: Ui.fastMs + 20
    onTriggered: {
      root._treeOpening = false
      root._treeOpeningPath = ""
      root._treeOpenFade = false
    }
  }

  property Timer _treeCloseTimer: Timer {
    id: treeCloseTimer
    interval: Ui.fastMs + 80
    onTriggered: root._finishTreeClose()
  }

  property Timer _treeModeTimer: Timer {
    id: treeModeTimer
    interval: Ui.fastMs + 80
    onTriggered: root._finishTreeModeClose()
  }

  property Timer _mediaTimer: Timer {
    id: mediaTimer
    interval: 180
    onTriggered: root._loadMediaInfo()
  }

  // One notch per axis eases for a short beat; trackpads bypass these.
  property NumberAnimation _listScrollY: NumberAnimation {
    id: listScrollY
    target: listView
    property: "contentY"
    duration: root.scrollMs
    easing.type: Easing.OutCubic
  }

  property NumberAnimation _listScrollX: NumberAnimation {
    id: listScrollX
    target: listView
    property: "contentX"
    duration: root.scrollMs
    easing.type: Easing.OutCubic
  }

  property NumberAnimation _gridScrollY: NumberAnimation {
    id: gridScrollY
    target: gridView
    property: "contentY"
    duration: root.scrollMs
    easing.type: Easing.OutCubic
  }

  property NumberAnimation _gridScrollX: NumberAnimation {
    id: gridScrollX
    target: gridView
    property: "contentX"
    duration: root.scrollMs
    easing.type: Easing.OutCubic
  }

  property FileView _mountTable: FileView {
    id: mountTable
    path: "/proc/mounts"
    printErrors: false
    watchChanges: true
    onLoaded: root._mountsLanded()
    onFileChanged: mountTable.reload()
  }

  // `find` with several starting points prints each one that exists and exits
  // nonzero for the rest. One process answers the whole Places list.
  property Process _placeProbe: Process {
    id: placeProbe
    stdout: StdioCollector { id: placeOut; waitForEnd: true }
    stderr: StdioCollector {}
    onExited: (code) => {
      const found = {}
      const lines = String(placeOut.text ?? "").split("\n")
      for (let i = 0; i < lines.length; i++) {
        const path = Model.normalizePath(lines[i])
        if (path !== "") found[path] = true
      }
      root._existingPlaces = found
    }
  }

  property Process _mediaProbe: Process {
    id: mediaProbe
    stdout: StdioCollector { id: mediaOut; waitForEnd: true }
    stderr: StdioCollector {}
    onExited: (code) => {
      const target = root._mediaProbeTarget
      root._mediaProbeTarget = ""
      if (code === 0 && target !== "" && target === root._mediaPath
          && target === root.selectedRow?.path) {
        root.mediaRows = Model.mediaSummary(String(mediaOut.text ?? ""))
      } else if (target === root._mediaPath) {
        root.mediaRows = []
      }
      if (root._mediaQueued) {
        root._mediaQueued = false
        Qt.callLater(root._loadMediaInfo)
      }
    }
  }

  property Process _existsProbe: Process {
    id: existsProbe
    onExited: (code) => {
      const target = root._existsProbeTarget
      root._existsProbeTarget = ""
      // A probe that finished after the path changed must not overwrite the
      // new target's verdict. The serialized queue then probes the current
      // value once more.
      if (target !== "" && target === root._saveTarget(root.pathText)) {
        root.targetExists = code === 0
        root._targetProbed = true
      }
      if (root._existsProbeQueued) {
        root._existsProbeQueued = false
        Qt.callLater(root._probeTarget)
      }
    }
  }

  property Process _pathKindProbe: Process {
    id: pathKindProbe
    onExited: (code) => {
      const target = root._kindProbeTarget
      root._kindProbeTarget = ""
      if (target !== "" && target === root._saveTarget(root.pathText)) {
        root.pathIsDir = code === 0
        root._kindProbed = true
      }
      if (root._kindProbeQueued) {
        root._kindProbeQueued = false
        Qt.callLater(root._probePathKind)
      }
    }
  }

  property Process _treeProbe: Process {
    id: treeProbe
    stdout: StdioCollector { id: treeOut; waitForEnd: true }
    stderr: StdioCollector {}
    onExited: (code) => {
      if (root._treeLoadingPath !== "") root._treeLanded(root._treeLoadingPath)
      else Qt.callLater(root._treeNext)
    }
  }

  property Process _freeProbe: Process {
    id: freeProbe
    stdout: StdioCollector { id: freeOut; waitForEnd: true }
    stderr: StdioCollector {}
    onExited: (code) => {
      if (root._freeProbeDir !== root.dir) return
      const lines = String(freeOut.text ?? "").trim().split("\n")
      const value = Number(lines[lines.length - 1])
      root.freeBytes = Number.isFinite(value) ? value : -1
    }
  }

  function _probeLater() {
    if (!root.saveMode) return
    probeTimer.restart()
  }

  function _probePathKindSoon() {
    pathKindTimer.restart()
  }

  function _probePathKind() {
    if (root.request === null) return
    const target = root._saveTarget(root.pathText)
    if (target === "") {
      root.pathIsDir = true
      root._kindProbed = true
      root._kindProbeQueued = false
      return
    }
    if (pathKindProbe.running) {
      root._kindProbeQueued = true
      return
    }
    root._kindProbeTarget = target
    pathKindProbe.command = ["test", "-d", target]
    pathKindProbe.running = true
  }

  function _probeTarget() {
    const target = root._saveTarget(root.pathText)
    if (target === "" || root.request === null) {
      root._existsProbeQueued = false
      root.targetExists = false
      root._targetProbed = false
      return
    }
    if (existsProbe.running) {
      root._existsProbeQueued = true
      return
    }
    root._existsProbeTarget = target
    existsProbe.command = ["test", "-e", target]
    existsProbe.running = true
  }

  property FileView _previewFile: FileView {
    id: previewFile
    printErrors: false
    onLoaded: root._previewLanded(path)
    // No load-failure handler: _refreshPreview already cleared the pane for
    // this path, and a late failure from the previous selection must not wipe
    // the preview that replaced it.
  }

  property FolderListModel _completion: FolderListModel {
    id: completionModel
    folder: root.pathBase === "" ? "file:///" : FileUri.toUri(root.pathBase)
    showDirs: true
    showFiles: false
    showHidden: root.prefs.showHidden === true
    showDotAndDotDot: false
    showOnlyReadable: true
    caseSensitive: false
    sortField: FolderListModel.Name
    onStatusChanged: root._refreshPathSuggestions()
    onCountChanged: root._refreshPathSuggestions()
  }

  property FolderListModel _listing: FolderListModel {
    id: listing
    folder: root.dir === "" ? "file:///dev" : FileUri.toUri(root.dir)
    showDirs: true
    showFiles: root.folderMode !== true
    showHidden: FilePicker.prefs.showHidden === true
    showDotAndDotDot: false
    showOnlyReadable: true
    caseSensitive: false
    sortField: FolderListModel.Name
    onStatusChanged: root._scheduleScan()
    onCountChanged: root._scheduleScan()
  }

  property Window nativeWindow: Window {
    id: pickerWindow

    visible: FilePicker.visible && FilePicker.current !== null
    screen: WindowScreen.forScreen(Ui.primaryScreen)
    color: Ui.solid("background_0")
    title: "File Picker"
    width: 1040
    height: 700
    minimumWidth: 780
    minimumHeight: 520

    onVisibleChanged: {
      if (!pickerWindow.visible) {
        // A close during a folder/view fade must not let the timer commit a
        // navigation into a request that no longer exists.
        navFade.stop()
        viewFade.stop()
        root._pendingNavPath = ""
        root._pendingView = ""
        root.viewOpacity = 1
        root.notice = ""
        root.previewText = ""
        previewFile.path = ""
        root.mediaRows = []
        root._mediaPath = ""
        root._mediaQueued = false
        mediaTimer.stop()
        if (mediaProbe.running) mediaProbe.running = false
      } else {
        root._probePlaces()
        mountTable.reload()
        Qt.callLater(root._focusView)
      }
    }
    onClosing: (close) => {
      close.accepted = false
      FilePicker.dismiss()
    }

          Item {
        id: content

        anchors.fill: parent
        focus: true

        Keys.onPressed: (event) => root._keyPressed(event)

        IconWarmer {
          id: fileIconWarmer
          visible: false
          side: root.rowIconSize
          Component.onCompleted: root._warmFileIcons()
        }

      component ToolbarButton: Rectangle {
        id: tool
        property string iconName: ""
        property string tip: ""
        property bool active: false
        property bool usable: true
        signal clicked()
        signal alternateClicked()
        width: 30
        height: 30
        radius: RoundingPolicy.radius
        color: tool.active ? Ui.tint("accent", 0.2)
          : hover.containsMouse && tool.usable ? Ui.tint("foreground_1", 0.1) : "transparent"
        opacity: tool.usable ? 1 : 0.38
        Behavior on color {
          enabled: MotionPolicy.enabled
          ColorAnim {}
        }
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        CrossfadeIcon {
          anchors.centerIn: parent
          size: 16
          name: tool.iconName
          colorKey: tool.active ? "accent" : "foreground_1"
          animate: MotionPolicy.enabled
        }
        MouseArea {
          id: hover
          anchors.fill: parent
          hoverEnabled: true
          enabled: tool.usable
          acceptedButtons: Qt.LeftButton | Qt.RightButton
          cursorShape: Qt.PointingHandCursor
          onClicked: (mouse) => {
            root._focusView()
            if (mouse.button === Qt.RightButton) tool.alternateClicked()
            else tool.clicked()
          }
        }
        ToolTip {
          anchorItem: tool
          text: tool.tip
          open: hover.containsMouse && tool.usable && tool.tip !== ""
          side: "bottom"
          maxWidth: 220
        }
      }

      component ColumnHeader: Item {
        id: column
        property string label: ""
        property string key: ""
        property int colWidth: 100
        property bool alignRight: false
        property bool resizable: false
        readonly property bool sorted: column.key !== "" && column.key === root.prefs.sortKey
        width: column.colWidth

        Item {
          id: sortGlyphSlot

                      width: column.sorted ? 20 : 0
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          anchors.right: column.alignRight ? undefined : parent.right
          anchors.left: column.alignRight ? parent.left : undefined
          clip: true

          Behavior on width {
            enabled: MotionPolicy.enabled
            NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }

          Icon {
            anchors.centerIn: parent
            size: 11
            name: "chevron-right"
            colorKey: "foreground_1"
            rotation: root.prefs.sortDescending ? -90 : 90
          }
        }

        SortHeader {
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          anchors.left: column.alignRight ? sortGlyphSlot.right : parent.left
          anchors.right: column.alignRight ? parent.right : sortGlyphSlot.left
          text: column.label
          sortKey: column.key
          activeKey: root.prefs.sortKey
          activeColorKey: "foreground_0"
          emphasizeActive: true
          fontSize: root.viewFont
          alignRight: column.alignRight
          rightPadding: column.alignRight ? 7 : 0
          onClicked: root._setSort(column.key)
        }
        MouseArea {
          id: columnHandle
          visible: column.resizable
          width: 7
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          cursorShape: Qt.SplitHCursor
          onPressed: (mouse) => root._beginColumnResize(column.key,
            mapToItem(content, mouse.x, 0).x, column.width)
          onPositionChanged: (mouse) => {
            if (pressed) root._moveColumnResize(mapToItem(content, mouse.x, 0).x)
          }
          onReleased: root._endColumnResize()
          onCanceled: root._endColumnResize()
        }
        Rectangle {
          width: 1
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          visible: column.resizable
          color: columnHandle.containsMouse || columnHandle.pressed
            ? Ui.solid("accent") : Ui.tint("foreground_1", 0.16)
        }
      }

      component SidebarRow: Rectangle {
        id: side
        width: parent ? parent.width : 0
        property string iconName: "file-folder"
        property string label: ""
        property string path: ""
        property bool active: false
        property bool usable: true
        signal activated()
        signal contextMenu(point p)
        height: 30
        radius: RoundingPolicy.radius
        // The current folder stays fully drawn even when it is also the
        // disabled Home shortcut (same rule as the faded toolbar button).
        opacity: side.active ? 1 : side.usable ? 1 : 0.38
        color: side.active ? Ui.tint("accent", 0.16)
          : side.usable && sideHover.containsMouse ? Ui.tint("foreground_1", 0.07) : "transparent"
        Behavior on color {
          enabled: MotionPolicy.enabled
          ColorAnim {}
        }
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        Row {
          anchors.left: parent.left
          anchors.leftMargin: Ui.s
          anchors.right: parent.right
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          spacing: Ui.s
          Icon {
            width: 16
            height: 16
            anchors.verticalCenter: parent.verticalCenter
            size: 16
            name: side.iconName
            colorKey: side.active ? "accent" : "foreground_1"
          }
          Text {
            width: Math.max(0, parent.width - 40)
            anchors.verticalCenter: parent.verticalCenter
            text: side.label
            color: side.active ? Ui.solid("foreground_0") : Ui.tint("foreground_1", 0.8)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            elide: Text.ElideMiddle
            textFormat: Text.PlainText
          }
        }
        MouseArea {
          id: sideHover
          anchors.fill: parent
          enabled: side.usable
          hoverEnabled: true
          acceptedButtons: Qt.LeftButton | Qt.RightButton
          cursorShape: Qt.PointingHandCursor
          onClicked: (mouse) => {
            if (mouse.button === Qt.RightButton) side.contextMenu(mapToItem(content, mouse.x, mouse.y))
            else side.activated()
          }
        }
      }

      component FileRow: Rectangle {
        id: row
        required property int index
        required property var modelData
        readonly property bool picked: root._selectedLookup[modelData.path] === true
        readonly property bool abovePicked: row.picked && row.index > 0
          && root._pathSelected(root._viewPathAt(row.index - 1))
        readonly property bool belowPicked: row.picked
          && row.index + 1 < root.rows.length
          && root._pathSelected(root._viewPathAt(row.index + 1))
        readonly property bool hiddenName: String(modelData.name).startsWith(".")
        readonly property real treeIndent: (root.treeActive || root._treeModeClosing)
          ? (modelData.depth ?? 0) * 14 : 0
        readonly property bool opening: modelData.opening === true
        readonly property bool closing: modelData.closing === true
        property bool _settled: false
        property bool _collapsed: false
        width: root.rowWidth
        height: !row._settled && row.opening && !root._treeOpenFade ? 0
          : row._collapsed && row.closing ? 0 : root.rowHeight
        opacity: !row._settled && row.opening ? 0
          : row._collapsed && row.closing ? 0 : 1
        clip: true
        color: row.picked ? Ui.tint("accent", 0.16)
          : !root.menusOpen && (rowHover.containsMouse
            || root._hoverPath === row.modelData.path)
            ? Ui.tint("foreground_1", 0.06)
          : row.modelData.stripe !== undefined
            ? (row.modelData.stripe === 1 ? Ui.tint("foreground_1", 0.035) : "transparent")
            : index % 2 === 1 ? Ui.tint("foreground_1", 0.035) : "transparent"
        Behavior on height {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        function _armTransition() {
          if (row.opening) {
            row._settled = false
            Qt.callLater(function() { row._settled = true })
          }
          if (row.closing) {
            // Keep the row at full height for the first pass. Flipping this
            // in the same signal as `closing` would let the height binding
            // collapse before the Behavior can start.
            row._collapsed = false
            Qt.callLater(function() { row._collapsed = true })
          }
        }
        Component.onCompleted: {
          if (row.opening || row.closing) row._armTransition()
        }
        // ListView reuses delegates by index, so a row that already exists
        // when a branch closes never reruns Component.onCompleted. Arm the
        // height transition when the reused modelData flips the flag, or the
        // row stays at full height and disappears in one hard jump when the
        // model finally drops it.
        onOpeningChanged: if (row.opening) row._armTransition()
        onClosingChanged: {
          if (row.closing) row._armTransition()
          else row._collapsed = false
        }
        onModelDataChanged: {
          if (row.closing) row._armTransition()
          else row._collapsed = false
        }
        Row {
          anchors.left: parent.left
          anchors.leftMargin: Ui.s
          anchors.right: parent.right
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          spacing: Ui.s
          // Dot entries stay reachable but read as secondary in every mode.
          opacity: row.hiddenName ? 0.7 : 1
          Item { width: row.treeIndent; height: 1 }
          Item {
            width: root.treeChevronWidth
            height: root.chevronSize
            anchors.verticalCenter: parent.verticalCenter
            clip: true
            rotation: row.modelData.expanded === true && !row.closing
              && root._treeClosingPath !== row.modelData.path ? 90 : 0
            Behavior on rotation {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
            CrossfadeIcon {
              anchors.centerIn: parent
              visible: row.modelData.isDir === true
              size: root.chevronSize
              name: "chevron-right"
              opacity: root.treeChevronWidth > 0.5 ? 1 : 0
              colorKey: row.modelData.expanded === true
                || rowHover.containsMouse || root._hoverPath === row.modelData.path
                ? "accent" : "foreground_1"
              animate: MotionPolicy.enabled
              Behavior on opacity {
                enabled: MotionPolicy.enabled
                NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
              }
            }
          }
          Icon {
            width: root.rowIconSize
            height: root.rowIconSize
            anchors.verticalCenter: parent.verticalCenter
            size: root.rowIconSize
            name: row.modelData.icon
            colorKey: row.modelData.isDir ? "accent" : "foreground_1"
            asynchronous: false
          }
          Text {
            width: Math.max(60, root.nameColumnWidth - row.treeIndent)
            anchors.verticalCenter: parent.verticalCenter
            text: row.modelData.name
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: root.viewFont
            elide: Text.ElideMiddle
            textFormat: Text.PlainText
          }
          Text {
            visible: root.prefs.view === "details" || root.prefs.view === "list"
            width: root.sizeColumnWidth
            anchors.verticalCenter: parent.verticalCenter
            text: row.modelData.isDir ? "" : Model.formatSize(row.modelData.size)
            color: Ui.tint("foreground_1", 0.68)
            font.family: Ui.fontFamily
            font.pixelSize: root.viewFont
            horizontalAlignment: Text.AlignRight
            rightPadding: 7
            textFormat: Text.PlainText
          }
          Text {
            visible: root.prefs.view === "details"
            width: root.typeColumnWidth
            anchors.verticalCenter: parent.verticalCenter
            text: row.modelData.typeLabel
            color: Ui.tint("foreground_1", 0.68)
            font.family: Ui.fontFamily
            font.pixelSize: root.viewFont
            elide: Text.ElideRight
            textFormat: Text.PlainText
          }
          Text {
            visible: root.prefs.view === "details"
            width: root.modifiedColumnWidth
            anchors.verticalCenter: parent.verticalCenter
            text: root._modifiedLabel(row.modelData.modified)
            color: Ui.tint("foreground_1", 0.68)
            font.family: Ui.fontFamily
            font.pixelSize: root.viewFont
            elide: Text.ElideRight
            rightPadding: 7
            textFormat: Text.PlainText
          }
        }
        // One outline per contiguous run of selected rows: the shared edges
        // between neighbours are omitted, so a multi-row selection is framed
        // once. The rectangles sit inside the row, so the row height is
        // unchanged.
        Rectangle {
          visible: row.picked
          anchors.left: parent.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: 1
          color: Ui.tint("accent", 0.5)
        }
        Rectangle {
          visible: row.picked
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: 1
          color: Ui.tint("accent", 0.5)
        }
        Rectangle {
          visible: row.picked && !row.abovePicked
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          height: 1
          color: Ui.tint("accent", 0.5)
        }
        Rectangle {
          visible: row.picked && !row.belowPicked
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          height: 1
          color: Ui.tint("accent", 0.5)
        }
        MouseArea {
          id: rowHover
          anchors.fill: parent
          hoverEnabled: true
          // Left clicks, double clicks and rubber-band drags belong to the
          // full-surface rubberBand overlay; each row only owns its context
          // menu. Keeping a second left-click path here made the two surfaces
          // disagree about double clicks and chevrons.
          acceptedButtons: Qt.RightButton
          onEntered: {
            if (root.menusOpen) return
            root._hoverPath = row.modelData.path
            if (root.treeActive && row.modelData.isDir === true
              && row.modelData.expanded !== true) root._treePrefetch(row.modelData.path)
          }
          onExited: {
            if (root._hoverPath === row.modelData.path) root._hoverPath = ""
          }
          onClicked: (mouse) => {
            if (mouse.button === Qt.RightButton)
              root._openFolderMenu(row.modelData, mapToItem(content, mouse.x, mouse.y))
          }
        }
      }

      component GridCell: Item {
        id: cell
        required property int index
        required property var modelData
        readonly property bool picked: root._selectedLookup[modelData.path] === true
        readonly property bool thumb: modelData.kind === "image" && modelData.size < 67108864
        readonly property bool hiddenName: String(modelData.name).startsWith(".")
        readonly property real artSize: Math.max(40, Math.min(96, 58 + root.zoom * 8))
        width: gridView.cellWidth
        height: gridView.cellHeight
        // The cell keeps the grid's measure; the tile inside it is inset so
        // neighbouring entries have air between them. The inset never changes
        // the cell height the grid lays out.
        Rectangle {
          id: cellBody
          anchors.fill: parent
          anchors.margins: 3
          radius: RoundingPolicy.radius
          color: cell.picked ? Ui.tint("accent", 0.16)
            : !root.menusOpen && cellHover.containsMouse
              ? Ui.tint("foreground_1", 0.06) : "transparent"
          border.width: cell.picked ? 1 : 0
          border.color: Ui.tint("accent", 0.5)
          Column {
            anchors.top: parent.top
            // The selection fill fills the whole cell, so the preview needs
            // its own inset or the top edge crowds the image.
            anchors.topMargin: Ui.s
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: 6
            opacity: cell.hiddenName ? 0.7 : 1
            Rectangle {
              width: cell.artSize
              height: cell.artSize
              anchors.horizontalCenter: parent.horizontalCenter
              radius: RoundingPolicy.radius
              color: cell.thumb ? "transparent" : Ui.solid("background_2")
              clip: true
              Image {
                anchors.fill: parent
                visible: cell.thumb
                source: cell.thumb ? FileUri.toUri(cell.modelData.path) : ""
                asynchronous: true
                sourceSize.width: Math.ceil(cell.artSize * 2)
                sourceSize.height: Math.ceil(cell.artSize * 2)
                fillMode: Image.PreserveAspectCrop
                cache: true
              }
              Icon {
                anchors.centerIn: parent
                visible: !cell.thumb
                size: Math.round(cell.artSize * 0.52)
                name: cell.modelData.icon
                colorKey: cell.modelData.isDir ? "accent" : "foreground_1"
                asynchronous: false
              }
            }
            Text {
              width: gridView.cellWidth - 20
              anchors.horizontalCenter: parent.horizontalCenter
              text: cell.modelData.name
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Math.max(10, Ui.fontS + root.zoom)
              horizontalAlignment: Text.AlignHCenter
              elide: Text.ElideMiddle
              maximumLineCount: 2
              wrapMode: Text.Wrap
              textFormat: Text.PlainText
            }
          }
        }
        MouseArea {
          id: cellHover
          anchors.fill: parent
          hoverEnabled: true
          // As with rows, rubberBand owns left input; the cell keeps the
          // context menu and hover state.
          acceptedButtons: Qt.RightButton
          onClicked: (mouse) => {
            if (mouse.button === Qt.RightButton)
              root._openFolderMenu(cell.modelData, mapToItem(content, mouse.x, mouse.y))
          }
        }
      }

      // ------------------------------------------------------------- header
      Rectangle {
        id: header

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        height: 48
        color: Ui.solid("background_1")

        Rectangle {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          height: 1
          color: Ui.tint("foreground_1", 0.12)
        }
        MouseArea {
          anchors.fill: parent
          onClicked: root._focusView()
        }

        Row {
          anchors.left: parent.left
          anchors.leftMargin: Ui.m
          anchors.verticalCenter: parent.verticalCenter
          spacing: 2
          ToolbarButton {
            iconName: "chevron-left"
            tip: "Back"
            usable: root._back.length > 0
            onClicked: root._goBack()
          }
          ToolbarButton {
            iconName: "chevron-right"
            tip: "Forward"
            usable: root._forward.length > 0
            onClicked: root._goForward()
          }
          ToolbarButton {
            iconName: "arrow"
            tip: "Up one folder"
            usable: root.dir !== "" && root.dir !== "/"
            onClicked: root._goUp()
          }
          ToolbarButton {
            iconName: "home"
            tip: "Home"
            usable: root.dir !== Paths.home
            onClicked: root._navigate(Paths.home, true)
          }
        }

        Rectangle {
          id: pathBar

          anchors.left: parent.left
          anchors.leftMargin: 146
          anchors.right: controls.left
          anchors.rightMargin: Ui.m
          anchors.verticalCenter: parent.verticalCenter
          height: 30
          radius: RoundingPolicy.radius
          // A field sits below its strip, never above it. The hover lift is
          // the border only; tinting the fill made the pointer flash twice.
          color: Ui.solid("background_0")
          border.width: root.pathPopupOpen ? 0 : 1
          bottomLeftRadius: root.pathPopupOpen ? 0 : radius
          bottomRightRadius: root.pathPopupOpen ? 0 : radius
          border.color: root.pathPopupOpen || pathBarHover.containsMouse
            ? Ui.tint("accent", 0.5) : Ui.tint("foreground_1", 0.18)

          Behavior on border.color {
            enabled: MotionPolicy.enabled
            ColorAnim {}
          }

          Row {
            visible: !root.pathPopupOpen
            anchors.fill: parent
            anchors.leftMargin: Ui.s
            anchors.rightMargin: Ui.s
            spacing: Ui.s
            Icon {
              width: 16
              height: 16
              anchors.verticalCenter: parent.verticalCenter
              size: 16
              name: "file-folder"
              colorKey: "accent"
            }
            Text {
              width: Math.max(0, parent.width - 40)
              anchors.verticalCenter: parent.verticalCenter
              text: root.placeLabel
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              elide: Text.ElideMiddle
              textFormat: Text.PlainText
            }
          }
          MouseArea {
            id: pathBarHover
            anchors.fill: parent
            enabled: !root.pathPopupOpen
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root._openPathPopup()
          }
          InputField {
            id: pathSuggestField
            visible: root.pathPopupOpen
            anchors.fill: parent
            anchors.margins: 1
            anchors.rightMargin: 28
            placeholder: "Type a path"
            leadingIcon: "file-folder"
            fieldColor: Ui.solid("background_0")
            focusColor: "transparent"
            showBorder: false
            pathSegmentKeys: true
            fontSize: Ui.fontS
            clearable: false
            forwardNavigation: true
            value: root.pathDraft
            onEdited: (text) => { root.pathDraft = text }
            onAccepted: root._pathAccept()
            onEscaped: root._closePathPopup()
            onNavigationRequested: (key, modifiers) => root._pathNavKey(key)
          }
          Rectangle {
            width: 24
            height: 24
            anchors.right: parent.right
            anchors.rightMargin: 3
            anchors.verticalCenter: parent.verticalCenter
            radius: RoundingPolicy.radius
            color: pathCloseHover.containsMouse ? Ui.tint("foreground_1", 0.12) : "transparent"
            Icon {
              anchors.centerIn: parent
              size: 13
              name: "chevron"
              rotation: root.pathPopupOpen ? -90 : 90
              colorKey: "foreground_1"
              Behavior on rotation {
                enabled: MotionPolicy.enabled
                NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
              }
            }
            MouseArea {
              id: pathCloseHover
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: {
                if (root.pathPopupOpen) root._closePathPopup()
                else root._openPathPopup()
              }
            }
            ToolTip {
              anchorItem: pathCloseHover
              text: root.pathPopupOpen ? "Close path" : "Open path"
              open: pathCloseHover.containsMouse
              side: "bottom"
              maxWidth: 140
            }
          }
          ToolTip {
            anchorItem: pathBar
            text: "Type a path"
            open: pathBarHover.containsMouse && !root.pathPopupOpen && !pathCloseHover.containsMouse
            side: "bottom"
            maxWidth: 180
          }
        }

        Row {
          id: controls

          anchors.right: parent.right
          anchors.rightMargin: Ui.m
          anchors.verticalCenter: parent.verticalCenter
          spacing: 3

          ToolbarButton {
            iconName: root._viewIcon(root.prefs.view)
            tip: "View: " + root._viewLabel(root.prefs.view)
              + " (right-click for previous)"
            onClicked: root._cycleView(1)
            onAlternateClicked: root._cycleView(-1)
          }
          ToolbarButton {
            iconName: "folder-tree"
            tip: "Tree view"
            usable: root.prefs.view === "details"
            active: root.prefs.tree && root.prefs.view === "details"
            onClicked: FilePicker.setPref("tree", FilePicker.prefs.tree !== true)
          }

          ToolbarButton {
            iconName: "sort"
            tip: "Sort: " + (root.prefs.sortKey === "name" ? "Name"
              : root.prefs.sortKey === "size" ? "Size"
              : root.prefs.sortKey === "modified" ? "Modified" : "Type")
            active: sortMenu.open
            onClicked: {
              root._focusView()
              if (sortMenu.open) {
                sortMenu.close()
                return
              }
              root._openSortMenu(mapToItem(content, 0, 0, width, height))
            }
          }

          ToolbarButton {
            iconName: FilePicker.prefs.showHidden ? "eye" : "eye-closed"
            tip: FilePicker.prefs.showHidden ? "Hide hidden files" : "Show hidden files"
            active: FilePicker.prefs.showHidden
            onClicked: root._toggleHidden()
          }
          ToolbarButton {
            iconName: "image"
            tip: FilePicker.prefs.preview ? "Hide preview pane" : "Show preview pane"
            active: FilePicker.prefs.preview
            onClicked: FilePicker.setPref("preview", FilePicker.prefs.preview !== true)
          }
          ToolbarButton {
            iconName: "book"
            tip: FilePicker.prefs.bookmarksOpen ? "Hide bookmarks panel" : "Show bookmarks panel"
            active: FilePicker.prefs.bookmarksOpen
            onClicked: FilePicker.setPref("bookmarksOpen", FilePicker.prefs.bookmarksOpen !== true)
          }
        }
      }

      Divider {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: header.bottom
      }

      // ------------------------------------------------------------- body
      Item {
        id: body

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: header.bottom
        anchors.bottom: footer.top

        Rectangle {
          id: sidebar

          anchors.left: parent.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: FilePicker.prefs.bookmarksOpen ? root.sidebarWidth : 0
          visible: width > 0.5
          clip: true
          color: Ui.solid("background_1")

          Behavior on width {
            enabled: MotionPolicy.enabled
            NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }

          Rectangle {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            height: 1
            color: Ui.tint("foreground_1", 0.1)
          }

          Flickable {
            id: sideFlick
            anchors.fill: parent
            anchors.margins: Ui.s
            contentWidth: width
            contentHeight: sideColumn.height
            clip: true
            boundsBehavior: Flickable.StopAtBounds

            TapHandler { onTapped: root._focusView() }

            Column {
              id: sideColumn
              width: sideFlick.width
              spacing: 1

              Item {
                width: parent.width
                height: 24
                Text {
                  anchors.left: parent.left
                  anchors.leftMargin: Ui.s
                  anchors.verticalCenter: parent.verticalCenter
                  text: "PLACES"
                  color: Ui.tint("foreground_1", 0.5)
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontXs
                  font.bold: true
                  font.letterSpacing: 1.2
                  textFormat: Text.PlainText
                }
              }

              Repeater {
                model: root.places
                delegate: SidebarRow {
                  required property var modelData
                  iconName: modelData.icon
                  label: modelData.label
                  path: modelData.path
                  active: root.dir === modelData.path
                  usable: modelData.path !== Paths.home || root.dir !== Paths.home
                  onActivated: {
                    root._focusView()
                    root._navigate(modelData.path, true)
                  }
                }
              }

              Item {
                width: parent.width
                height: 26
                Text {
                  anchors.left: parent.left
                  anchors.leftMargin: Ui.s
                  anchors.verticalCenter: parent.verticalCenter
                  text: "BOOKMARKS"
                  color: Ui.tint("foreground_1", 0.5)
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontXs
                  font.bold: true
                  font.letterSpacing: 1.2
                  textFormat: Text.PlainText
                }
              }

              Repeater {
                model: root.bookmarkedRows
                delegate: SidebarRow {
                  required property var modelData
                  iconName: "book"
                  label: modelData.label !== "" ? modelData.label : Model.basename(modelData.path)
                  path: modelData.path
                  active: root.dir === modelData.path
                  onActivated: {
                    root._focusView()
                    root._navigate(modelData.path, true)
                  }
                  onContextMenu: (point) => root._openBookmarkMenu(modelData, point)
                }
              }

              Item {
                width: parent.width
                height: root.bookmarkedRows.length === 0 ? 34 : 0
                Text {
                  anchors.left: parent.left
                  anchors.leftMargin: Ui.s
                  anchors.verticalCenter: parent.verticalCenter
                  text: FilePicker.bookmarksReady ? "No bookmarks" : "Reading bookmarks..."
                  color: Ui.tint("foreground_1", 0.45)
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontXs
                  textFormat: Text.PlainText
                }
              }

              Item {
                visible: root.mountedDevices.length > 0
                width: parent.width
                height: 26
                Text {
                  anchors.left: parent.left
                  anchors.leftMargin: Ui.s
                  anchors.verticalCenter: parent.verticalCenter
                  text: "DEVICES"
                  color: Ui.tint("foreground_1", 0.5)
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontXs
                  font.bold: true
                  font.letterSpacing: 1.2
                  textFormat: Text.PlainText
                }
              }

              Repeater {
                model: root.mountedDevices
                delegate: SidebarRow {
                  required property var modelData
                  iconName: modelData.icon
                  label: modelData.label
                  path: modelData.path
                  active: root.dir === modelData.path
                  onActivated: {
                    root._focusView()
                    root._navigate(modelData.path, true)
                  }
                }
              }
            }
          }

          Item {
            anchors.right: parent.right
            anchors.rightMargin: 1
            anchors.top: parent.top
            anchors.topMargin: Ui.s
            anchors.bottom: parent.bottom
            anchors.bottomMargin: Ui.s
            width: 3
            visible: sideFlick.contentHeight > sideFlick.height
            ScrollBar { anchors.fill: parent; flickable: sideFlick; thickness: 3; restingOpacity: 0 }
          }
        }

        Divider {
          anchors.left: sidebar.right
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: 1
          visible: sidebar.width > 0.5
        }

        Rectangle {
          id: sidebarResizer

          x: sidebar.right - 2
          width: 4
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          z: 3
          visible: sidebar.width > 0.5
          color: resizerHover.containsMouse || resizerHover.pressed
            ? Ui.tint("accent", 0.4) : "transparent"

          MouseArea {
            id: resizerHover
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.SplitHCursor
            onPressed: (mouse) => {
              root._resizeSceneX = mapToItem(content, mouse.x, 0).x
              root._resizeStartWidth = sidebar.width
            }
            onPositionChanged: (mouse) => {
              if (!pressed) return
              const x = mapToItem(content, mouse.x, 0).x
              root._resizeSidebar(root._resizeStartWidth + x - root._resizeSceneX)
            }
            onReleased: root._commitSidebarWidth()
          }
        }

        Rectangle {
          id: listingArea

          anchors.left: sidebar.right
          anchors.right: previewPane.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          color: Ui.solid("background_0")
          clip: true

          MouseArea {
            anchors.fill: parent
            onClicked: root._focusView()
          }

          Row {
            id: detailsHeader

            visible: root.prefs.view === "details"
            anchors.left: parent.left
            anchors.top: parent.top
            anchors.leftMargin: root.leftViewMargin + Ui.s - listView.contentX
            anchors.topMargin: 0
            width: root.tableWidth - 2 * Ui.s
            height: root.rowHeight
            spacing: Ui.s
            z: 4

            WheelHandler {
              acceptedModifiers: Qt.NoModifier
              onWheel: (wheel) => {
                root._wheelScroll(wheel)
                wheel.accepted = true
              }
            }
            WheelHandler {
              acceptedModifiers: Qt.ControlModifier
              onWheel: (wheel) => {
                root._zoomBy(wheel.angleDelta.y > 0 ? 1 : -1)
                wheel.accepted = true
              }
            }

            Item { width: 0; height: 1 }
            Item { width: root.treeChevronWidth; height: 1 }
            Item { width: root.rowIconSize; height: 1 }
            ColumnHeader {
              label: "Name"
              key: "name"
              colWidth: root.nameColumnWidth
              height: detailsHeader.height
              resizable: true
            }
            ColumnHeader {
              label: "Size"
              key: "size"
              colWidth: root.sizeColumnWidth
              height: detailsHeader.height
              alignRight: true
              resizable: true
            }
            ColumnHeader {
              label: "Type"
              key: "type"
              colWidth: root.typeColumnWidth
              height: detailsHeader.height
              resizable: true
            }
            ColumnHeader {
              label: "Modified"
              key: "modified"
              colWidth: root.modifiedColumnWidth
              height: detailsHeader.height
              resizable: true
            }
          }

          MouseArea {
            id: rubberBand

            anchors.fill: parent
            z: 2
            acceptedButtons: Qt.LeftButton
            preventStealing: true
            onPressed: (mouse) => {
              const index = root._rowIndexAt(mouse.x, mouse.y)
              if (index >= 0) {
                const row = root.rows[index]
                              if (root.treeActive && row.isDir === true
                && mouse.x < (row.depth ?? 0) * 14 + Ui.s + root.chevronSize + 6) {
                  const now = Date.now()
                  if (root._chevronPath === row.path && now - root._chevronAt < 260) {
                    root._chevronPath = ""
                    root._chevronAt = 0
                    return
                  }
                  root._chevronPath = row.path
                  root._chevronAt = now
                  root._toggleTreeRow(row)
                  return
                }
                root._clickRow(index, mouse.modifiers)
                return
              }
              if (root.prefs.view === "details" && mouse.y < listView.y) {
                mouse.accepted = false
                return
              }
              root._rubberBegin(mouse.x, mouse.y)
            }
            onPositionChanged: (mouse) => root._rubberMove(mouse.x, mouse.y)
            onReleased: root._rubberEnd()
            onCanceled: root._rubberEnd()
            onWheel: (wheel) => {
              if ((wheel.modifiers & Qt.ControlModifier) !== 0)
                root._zoomBy(wheel.angleDelta.y > 0 ? 1 : -1)
              else
                root._wheelScroll(wheel)
              wheel.accepted = true
            }
            onDoubleClicked: (mouse) => {
              if (mouse.button !== Qt.LeftButton) return
              const index = root._rowIndexAt(mouse.x, mouse.y)
              if (index < 0) return
              const row = root.rows[index]
              // The first click already toggled the chevron on press; a
              // double click must not toggle it a second time.
              if (root.treeActive && row.isDir === true
                && mouse.x < (row.depth ?? 0) * 14 + Ui.s + root.chevronSize + 6)
                return
              if (root.treeActive && row.isDir === true) {
                root._toggleTreeRow(row)
                return
              }
              root._activateRow(row)
            }
          }

          Rectangle {
            visible: root._rubberActive
            opacity: root.viewOpacity
            z: 5
            x: Math.min(root._rubberStartX, root._rubberX)
            y: Math.min(root._rubberStartY, root._rubberY)
            width: Math.abs(root._rubberX - root._rubberStartX)
            height: Math.abs(root._rubberY - root._rubberStartY)
            color: Ui.tint("accent", 0.1)
            border.width: 1
            border.color: Ui.tint("accent", 0.55)
          }

          ListView {
            id: listView

            visible: root.prefs.view !== "icons"
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: root.prefs.view === "details" ? detailsHeader.bottom : parent.top
            anchors.bottom: parent.bottom
            anchors.leftMargin: root.leftViewMargin
            anchors.rightMargin: root.rightViewMargin
            anchors.topMargin: root.prefs.view === "details" ? 0 : root.viewInset
            anchors.bottomMargin: root.viewInset
            clip: true
            model: viewModel
            reuseItems: false
            boundsBehavior: Flickable.StopAtBounds
            // Dragging is reserved for rubber-band selection; wheel and the
            // scrollbars remain the scrolling paths.
            interactive: false
            flickableDirection: Flickable.HorizontalAndVerticalFlick
            contentWidth: Math.max(width, root.rowWidth)
            opacity: root.viewOpacity
            delegate: FileRow {}

            onContentHeightChanged: root._restoreListHold()
            onHeightChanged: root._restoreListHold()
            // Input lives on rubberBand above, which owns clicks, rubber-band
            // drags and the wheel for both projections. Handlers here were
            // unreachable duplicates (and the tap coordinate shape was wrong).
          }

          GridView {
            id: gridView

            visible: root.prefs.view === "icons"
            anchors.fill: parent
            anchors.leftMargin: root.leftViewMargin
            anchors.rightMargin: root.rightViewMargin
            anchors.topMargin: root.viewInset
            anchors.bottomMargin: root.viewInset
            clip: true
            model: viewModel
            cellWidth: root.cellWidth
            cellHeight: root.cellHeight
            reuseItems: false
            boundsBehavior: Flickable.StopAtBounds
            interactive: false
            opacity: root.viewOpacity
            delegate: GridCell {}
            // See listView: rubberBand is the single pointer and wheel path.
          }

          Item {
            anchors.right: parent.right
            anchors.rightMargin: 1
            anchors.top: listView.top
            anchors.topMargin: 4
            anchors.bottom: parent.bottom
            anchors.bottomMargin: 4
            width: 3
            z: 4
            opacity: root.viewOpacity
            visible: listView.visible
            ScrollBar { anchors.fill: parent; flickable: listView; thickness: 3; restingOpacity: 0 }
          }

          Item {
            anchors.right: parent.right
            anchors.rightMargin: 1
            anchors.top: parent.top
            anchors.topMargin: 4
            anchors.bottom: parent.bottom
            anchors.bottomMargin: 4
            width: 3
            z: 4
            opacity: root.viewOpacity
            visible: gridView.visible
            ScrollBar { anchors.fill: parent; flickable: gridView; thickness: 3; restingOpacity: 0 }
          }

          Item {
            id: horizontalBar

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.bottomMargin: 4
            height: 4
            z: 5
            opacity: root.viewOpacity * (horizontalHover.containsMouse
              || horizontalHover.pressed || listView.moving ? 1 : 0)
            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.InOutQuad }
            }
            visible: root.prefs.view !== "icons"
              && listView.contentWidth > listView.width + 0.5

            Rectangle {
              anchors.fill: parent
              radius: RoundingPolicy.radius
              color: Ui.tint("foreground_1", 0.08)
            }
            Rectangle {
              id: horizontalThumb
              height: parent.height
              width: Math.max(24, horizontalBar.width * listView.width
                / Math.max(1, listView.contentWidth))
              x: Math.max(0, Math.min(horizontalBar.width - width,
                (horizontalBar.width - width) * listView.contentX
                / Math.max(1, listView.contentWidth - listView.width)))
              radius: RoundingPolicy.radius
              color: horizontalHover.containsMouse || horizontalHover.pressed
                ? Ui.tint("accent", 0.75) : Ui.tint("foreground_1", 0.4)
            }
            MouseArea {
              id: horizontalHover
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onPressed: (mouse) => root._seekHorizontal(mouse.x)
              onPositionChanged: (mouse) => {
                if (pressed) root._seekHorizontal(mouse.x)
              }
            }
          }

          EmptyState {
            anchors.centerIn: parent
            opacity: root.viewOpacity
            visible: root.rows.length === 0
            iconName: root.notice !== "" ? "circle-alert" : "file-folder"
            text: root.notice !== "" ? root.notice
              : FilePicker.bookmarksReady ? "This folder is empty" : "Loading"
            textSize: Ui.fontS
            iconSize: 42
          }

          Text {
            anchors.left: parent.left
            anchors.leftMargin: Ui.m
            anchors.bottom: parent.bottom
            anchors.bottomMargin: Ui.s
            visible: root.truncated
            opacity: root.viewOpacity
            text: "Showing the first 6000 entries"
            color: Ui.tint("foreground_1", 0.45)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            textFormat: Text.PlainText
          }
        }

        Divider {
          anchors.left: previewPane.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: 1
          visible: previewPane.width > 0.5
        }

        Rectangle {
          id: previewPane

          anchors.right: parent.right
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: FilePicker.prefs.preview ? 256 : 0
          visible: width > 0.5
          clip: true
          color: Ui.solid("background_1")

          Rectangle {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            height: 1
            color: Ui.tint("foreground_1", 0.1)
          }

          TapHandler { onTapped: root._focusView() }

          Behavior on width {
            enabled: MotionPolicy.enabled
            NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }

          Column {
            anchors.fill: parent
            anchors.margins: Ui.m
            spacing: Ui.m

            Rectangle {
              id: previewFrame

              width: parent.width
              height: previewImage.visible && previewImage.implicitWidth > 0
                ? Math.max(90, Math.min(260, width * previewImage.implicitHeight
                  / previewImage.implicitWidth))
                : 138
              radius: RoundingPolicy.radius
              color: Ui.solid("background_2")
              clip: true

              Image {
                id: previewImage

                anchors.fill: parent
                visible: root.selectedRow !== null && root.selectedRow.kind === "image"
                  && root.selectedRow.size < 67108864
                source: visible ? FileUri.toUri(root.selectedRow.path) : ""
                asynchronous: true
                sourceSize.width: 512
                sourceSize.height: 512
                fillMode: Image.PreserveAspectFit
                cache: true
              }
              Icon {
                anchors.centerIn: parent
                visible: root.selectedRow === null || (!previewImage.visible)
                size: 48
                name: root.selectedRow !== null ? root.selectedRow.icon : "file"
                colorKey: "foreground_1"
              }
            }

            ScrollLabel {
              width: parent.width
              height: implicitHeight
              text: root.selectedRow !== null ? root.selectedRow.name : "No selection"
              color: Ui.solid("foreground_0")
              fontSize: Ui.fontM
              fontBold: true
              idleElide: Text.ElideMiddle
              opticalCenter: false
              startPauseMs: 900
              textFormat: Text.PlainText
            }

            Text {
              width: parent.width
              visible: root.selectedRow !== null
              text: {
                const row = root.selectedRow
                if (row === null) return ""
                const size = row.isDir ? "Folder" : Model.formatSize(row.size)
                const modified = root._modifiedLabel(row.modified)
                return size + (modified !== "" ? "  -  " + modified : "")
              }
              color: Ui.tint("foreground_1", 0.6)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              textFormat: Text.PlainText
            }

            Text {
              width: parent.width
              visible: root.selectedRow !== null
              text: root.selectedRow !== null ? root.selectedRow.typeLabel : ""
              color: Ui.tint("foreground_1", 0.6)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              textFormat: Text.PlainText
            }

            Divider { width: parent.width; visible: root.mediaRows.length > 0 }

            Column {
              width: parent.width
              visible: root.mediaRows.length > 0
              spacing: 3

              Repeater {
                model: root.mediaRows

                delegate: Item {
                  id: mediaRow
                  required property var modelData
                  width: parent.width
                  height: 17

                  Row {
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: Ui.s

                    Icon {
                      width: 12
                      height: 12
                      size: 12
                      name: mediaRow.modelData.icon
                      colorKey: "foreground_1"
                    }
                    Text {
                      width: Math.max(0, parent.width - 20)
                      anchors.verticalCenter: parent.verticalCenter
                      text: mediaRow.modelData.value
                      color: Ui.tint("foreground_1", 0.68)
                      font.family: Ui.fontFamily
                      font.pixelSize: Ui.fontXs
                      elide: Text.ElideRight
                      textFormat: Text.PlainText
                    }
                  }
                  ToolTip {
                    anchorItem: mediaRow
                    text: mediaRow.modelData.label + ": " + mediaRow.modelData.value
                    open: mediaHover.containsMouse
                    side: "left"
                    maxWidth: 220
                  }
                  MouseArea {
                    id: mediaHover
                    anchors.fill: parent
                    hoverEnabled: true
                  }
                }
              }
            }

            Divider { width: parent.width; visible: root.previewText !== "" }

            Flickable {
              width: parent.width
              height: Math.max(0, parent.height - previewFrame.height - Ui.m * 3 - 66)
              visible: root.previewText !== ""
              clip: true
              contentHeight: previewTextBlock.height
              boundsBehavior: Flickable.StopAtBounds

              Text {
                id: previewTextBlock
                width: parent.width
                text: root.previewText
                color: Ui.tint("foreground_1", 0.75)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                wrapMode: Text.Wrap
                textFormat: Text.PlainText
              }
            }

            Text {
              width: parent.width
              visible: root.selectedRow === null
              text: "Select a file to preview it here. Images and small text files render natively; other formats keep their icon."
              color: Ui.tint("foreground_1", 0.45)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              wrapMode: Text.Wrap
              textFormat: Text.PlainText
            }
          }
        }
      }

      // ------------------------------------------------------------ statusbar
      Rectangle {
        id: statusBar

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        height: 26
        color: Ui.solid("background_1")

        MouseArea {
          anchors.fill: parent
          onClicked: root._focusView()
        }

        Divider {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
        }

        Row {
          anchors.left: parent.left
          anchors.leftMargin: Ui.m
          // A hidden label must not reserve its text width. Anchoring to the
          // visible label only while it shows keeps the row at the right edge
          // without the width: implicitWidth binding loop the engine reports.
          anchors.right: selectedLabel.visible ? selectedLabel.left : parent.right
          anchors.rightMargin: Ui.m
          anchors.verticalCenter: parent.verticalCenter
          spacing: 6

          Icon { size: 12; name: "file-folder"; colorKey: "foreground_1" }
          Text {
            anchors.verticalCenter: parent.verticalCenter
            text: root.stats.folders + (root.stats.folders === 1 ? " folder" : " folders")
            color: Ui.tint("foreground_1", 0.58)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            textFormat: Text.PlainText
          }
          Text {
            text: "|"
            color: Ui.tint("foreground_1", 0.22)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            textFormat: Text.PlainText
          }
          Icon { size: 12; name: "file"; colorKey: "foreground_1" }
          Text {
            anchors.verticalCenter: parent.verticalCenter
            text: root.stats.files + (root.stats.files === 1 ? " file" : " files")
              + (root.stats.files > 0 ? ": " + Model.formatSize(root.stats.bytes) : "")
            color: Ui.tint("foreground_1", 0.58)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            textFormat: Text.PlainText
          }
          Text {
            visible: root.freeBytes >= 0
            text: "|"
            color: Ui.tint("foreground_1", 0.22)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            textFormat: Text.PlainText
          }
          Icon {
            visible: root.freeBytes >= 0
            size: 12
            name: "hard-drive"
            colorKey: "foreground_1"
          }
          Text {
            visible: root.freeBytes >= 0
            anchors.verticalCenter: parent.verticalCenter
            text: "Free space: " + Model.formatSize(root.freeBytes)
            color: Ui.tint("foreground_1", 0.58)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            textFormat: Text.PlainText
          }
        }

        Text {
          id: selectedLabel

          anchors.right: parent.right
          anchors.rightMargin: Ui.m
          anchors.verticalCenter: parent.verticalCenter
          visible: root.selectedPaths.length > 0
          text: root.selectedPaths.length + " selected"
          color: Ui.tint("accent", 0.85)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          textFormat: Text.PlainText
        }
      }

      // -------------------------------------------------------- path dropdown
      Rectangle {
        visible: root.pathPopupOpen
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: header.bottom
        anchors.bottom: footer.top
        z: 30
        color: "#66000000"

        MouseArea {
          anchors.fill: parent
          onClicked: root._closePathPopup()
        }
      }

      Rectangle {
        id: pathPopup

        visible: root.pathPopupOpen
        x: pathBar.x
        width: pathBar.width
        anchors.top: parent.top
        anchors.topMargin: pathBar.y + pathBar.height
        height: Math.min(300, Math.max(38, root.pathSuggestions.length * 30 + Ui.m * 2))
        z: 31
        color: Ui.solid("background_1")
        topLeftRadius: 0
        topRightRadius: 0

        MouseArea { anchors.fill: parent }

        Text {
          anchors.centerIn: parent
          visible: root.pathSuggestions.length === 0
          text: root.pathSuggestLoading ? "Loading folders..." : "No matching folders"
          color: Ui.tint("foreground_1", 0.45)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          textFormat: Text.PlainText
        }

        ListView {
          id: pathSuggestList

          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          anchors.leftMargin: Ui.m
          anchors.rightMargin: Ui.m
          anchors.topMargin: Ui.s
          anchors.bottomMargin: Ui.m
          clip: true
          model: root.pathSuggestions
          boundsBehavior: Flickable.StopAtBounds

          delegate: Rectangle {
            id: suggestionRow
            required property int index
            required property var modelData
            width: pathSuggestList.width
            height: 30
            radius: RoundingPolicy.radius
            color: suggestionRow.index === root.pathSuggestIndex ? Ui.tint("accent", 0.14)
              : pathHover.containsMouse ? Ui.tint("foreground_1", 0.07) : "transparent"
            Row {
              anchors.left: parent.left
              anchors.leftMargin: Ui.s
              anchors.verticalCenter: parent.verticalCenter
              spacing: Ui.s
              Icon { size: 15; name: "file-folder"; colorKey: "accent" }
              Text {
                width: Math.max(0, pathPopup.width - 80)
                text: suggestionRow.modelData.path
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
                elide: Text.ElideMiddle
                textFormat: Text.PlainText
              }
            }
            MouseArea {
              id: pathHover
              anchors.fill: parent
              hoverEnabled: true
              onClicked: root._pathPicked(suggestionRow.modelData.path)
            }
          }
        }

        Item {
          anchors.right: pathSuggestList.right
          anchors.rightMargin: 1
          anchors.top: pathSuggestList.top
          anchors.bottom: pathSuggestList.bottom
          width: 3
          visible: pathSuggestList.contentHeight > pathSuggestList.height
          ScrollBar { anchors.fill: parent; flickable: pathSuggestList; thickness: 3; restingOpacity: 0 }
        }
      }

      Rectangle {
        id: pathOutline

        visible: root.pathPopupOpen
        x: pathBar.x
        y: pathBar.y
        width: pathBar.width
        height: pathBar.height + pathPopup.height
        z: 32
        radius: RoundingPolicy.radius
        color: "transparent"
        border.width: 1
        border.color: Ui.tint("accent", 0.5)
      }

      // ------------------------------------------------------------- footer
      Rectangle {
        id: footer

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: statusBar.top
        height: 54
        color: Ui.solid("background_1")

        Divider {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
        }

        MouseArea {
          anchors.fill: parent
          onClicked: root._focusView()
        }

        InputField {
          id: pathField

          anchors.left: parent.left
          anchors.leftMargin: Ui.s
          anchors.right: filterField.left
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          height: 30
          placeholder: root.saveMode ? "Save as" : root.folderMode ? "Folder" : "Path"
          leadingIcon: root.pathIsDir ? "file-folder" : "file"
          fieldColor: Ui.solid("background_0")
          clearable: false
          pathSegmentKeys: true
          trailingInset: root.pathText !== "" ? 28 : 0
          fontSize: Ui.fontS
          value: root.pathText
          onEdited: (text) => { root.pathText = text }
          onAccepted: (text) => root._pathAccepted(text)
          onEscaped: root._escape()
        }

        Rectangle {
          id: pathClear

          width: 24
          height: 24
          anchors.right: pathField.right
          anchors.rightMargin: 3
          anchors.verticalCenter: parent.verticalCenter
          radius: RoundingPolicy.radius
          visible: root.pathText !== ""
          color: clearHover.containsMouse ? Ui.tint("red", 0.12) : "transparent"

          Icon {
            anchors.centerIn: parent
            size: 13
            name: "xmark"
            colorKey: "foreground_1"
            opacity: clearHover.containsMouse ? 0 : 1
            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
          }
          Icon {
            anchors.centerIn: parent
            size: 13
            name: "xmark"
            colorKey: "red"
            opacity: clearHover.containsMouse ? 1 : 0
            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
          }
          MouseArea {
            id: clearHover
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: {
              root.pathText = ""
              pathField.grabFocus()
            }
          }
          ToolTip {
            anchorItem: clearHover
            text: "Clear path"
            open: clearHover.containsMouse
            side: "top"
            maxWidth: 120
          }
        }

        Rectangle {
          id: filterField

          anchors.right: cancelButton.left
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          width: Math.max(190, Math.min(filterFooterLabel.implicitWidth, 160) + 72)
          height: 28
          radius: RoundingPolicy.radius
          color: filterFooterHover.containsMouse || filterMenu.open
            ? Ui.tint("foreground_1", 0.1) : Ui.solid("background_1")
          border.width: 1
          border.color: filterFooterHover.containsMouse || filterMenu.open
            ? Ui.tint("accent", 0.5) : Ui.tint("foreground_1", 0.18)

          Row {
            anchors.centerIn: parent
            spacing: Ui.s
            Icon {
              width: 14
              height: 14
              size: 14
              name: "filter"
              colorKey: "foreground_1"
            }
            Text {
              id: filterFooterLabel
              width: Math.min(implicitWidth, 150)
              text: root.activeFilter.name ?? "All files"
              color: Ui.tint("foreground_1", 0.82)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              elide: Text.ElideRight
              textFormat: Text.PlainText
            }
            Icon {
              width: 12
              height: 12
              size: 12
              name: "chevron-right"
              colorKey: "foreground_1"
              rotation: filterMenu.open ? -90 : 90
            }
          }

          MouseArea {
            id: filterFooterHover
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: {
              if (filterMenu.open) {
                filterMenu.close()
                return
              }
              const entries = []
              for (let i = 0; i < root.filters.length; i++) {
                entries.push({
                  label: root.filters[i].name,
                  indicator: "radio",
                  checked: i === root.filterIndex,
                  payload: i
                })
              }
              filterMenu.entries = entries
              filterMenu.openFor(mapToItem(content, 0, 0, width, height))
            }
          }
          ToolTip {
            anchorItem: filterFooterHover
            text: "File type filter"
            open: filterFooterHover.containsMouse
            side: "top"
            maxWidth: 180
          }
        }

        Button {
          id: cancelButton

          anchors.right: actionButton.left
          anchors.rightMargin: 6
          anchors.verticalCenter: parent.verticalCenter
          height: 28
          variant: "outline"
          label: "Cancel"
          onClicked: FilePicker.dismiss()
        }

        Button {
          id: actionButton

          anchors.right: parent.right
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          height: 28
          variant: "primary"
          enabled: root.folderMode ? root.dir !== ""
            : root.saveMode ? root.pathText.trim() !== ""
              && root._kindProbed && root._targetProbed
            : root._selectedFiles().length > 0
          label: {
            if (root.saveMode) return root.targetExists && !root.replaceConfirmed ? "Replace" : "Save"
            if (root.folderMode) return "Select Folder"
            if (root.multiple && root.selectedPaths.length > 1) return "Open " + root.selectedPaths.length
            return "Open"
          }
          onClicked: root._acceptSelection()
        }

        Text {
          anchors.left: pathField.left
          anchors.right: pathField.right
          anchors.bottom: pathField.top
          anchors.bottomMargin: 1
          visible: root.notice !== ""
          text: root.notice
          color: Ui.solid("red")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          elide: Text.ElideRight
          textFormat: Text.PlainText
        }
      }

      MouseArea {
        visible: folderMenu.open || filterMenu.open || sortMenu.open
        anchors.fill: parent
        z: 40
        onClicked: root._closeMenus()
        onWheel: (wheel) => wheel.accepted = true
      }

      ContextMenu {
        id: folderMenu
        entries: root._menuEntries
        boundWidth: content.width
        boundHeight: content.height
        z: 41
        onActivated: (entry) => root._menuActivated(entry)
      }

      ContextMenu {
        id: filterMenu
        entries: []
        width: filterField.width
        boundWidth: content.width
        boundHeight: content.height
        preferred: "top"
        align: "right"
        gap: 4
        z: 41
        onActivated: (entry) => root._setFilter(Number(entry.payload))
      }

      ContextMenu {
        id: sortMenu
        entries: []
        boundWidth: content.width
        boundHeight: content.height
        z: 41
        onActivated: (entry) => {
          if (entry.payload === "direction") {
            FilePicker.setPref("sortDescending", FilePicker.prefs.sortDescending !== true)
            root._scheduleScan()
          } else if (entry.payload === "hiddenLast") {
            FilePicker.setPref("hiddenLast", FilePicker.prefs.hiddenLast !== true)
          } else if (entry.payload === "foldersFirst") {
            FilePicker.setPref("foldersFirst", FilePicker.prefs.foldersFirst === false)
          } else {
            root._setSort(String(entry.payload))
          }
        }
      }
    }
  }
}
